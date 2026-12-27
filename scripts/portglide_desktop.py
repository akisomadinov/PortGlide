"""Loopback access to one desktop, bound to its dedicated macOS VPN route."""
import ipaddress
import json
import os
from pathlib import Path
import re
import select
import socket
import socketserver
import subprocess
import threading
import time
from portglide_peer import PeerAuthority


def has_host_route(host, interface):
    try:
        route = subprocess.run(["/sbin/route", "-n", "get", host], capture_output=True,
                               timeout=3, check=True, text=True)
        fields = dict(line.strip().split(": ", 1) for line in route.stdout.splitlines() if ": " in line)
        return fields.get("destination") == host and fields.get("interface") == interface
    except (OSError, subprocess.SubprocessError):
        return False


def selected_profile(config):
    try:
        root = json.loads(config.read_bytes())
        status = json.loads(json.loads(root["persist:root"])["status"])
        return str((status.get("connectedProfile") or {}).get("id", ""))
    except (OSError, KeyError, TypeError, ValueError):
        return ""


class NativeSession:
    """Observe the native client's own connection event for this relay, after startup."""
    def __init__(self, profile_id, port, host):
        root = Path.home() / "Library/Application Support/OpenVPN Connect"
        self.config = root / "config.json"
        self.log = root / "log/ovpn.log"
        self.profile_id, self.port, self.host = profile_id, port, str(ipaddress.IPv4Address(host))
        self.lock = threading.Lock()
        try:
            info = self.log.stat()
            self.inode, self.offset = info.st_ino, info.st_size
        except FileNotFoundError:
            self.inode, self.offset = None, 0
        self.interface = None
        self.tail = b""

    def owns_native_session(self):
        return selected_profile(self.config) == self.profile_id

    def observe_events(self):
        with self.log.open("rb") as file:
            info = os.fstat(file.fileno())
            if info.st_ino != self.inode or info.st_size < self.offset:
                self.inode, self.offset, self.interface, self.tail = info.st_ino, 0, None, b""
            if info.st_size - self.offset > 256 * 1024:
                self.offset, self.interface, self.tail = info.st_size - 256 * 1024, None, b""
            file.seek(self.offset)
            data = self.tail + file.read(256 * 1024)
            self.offset = file.tell()
        # OpenVPN Connect uses both native line endings and the return symbol.
        lines = re.split(rb"[\r\n]|\xe2\x8f\x8e", data)
        self.tail = lines.pop()[-2048:]
        for line in lines:
            event = re.search(rb"\bEVENT: (CONNECTED|DISCONNECTED|RECONNECTING|CONNECTING|AUTH_FAILED|PAUSE)\b(.*)", line)
            if event:
                self.interface = None
                if event[1] == b"CONNECTED":
                    peer = rb"(?<![.0-9])127\.0\.0\.1:" + str(self.port).encode() + rb"\b.*? on (utun[0-9]+)/"
                    match = re.search(peer, event[2])
                    if match:
                        self.interface = match[1].decode("ascii")

    def authenticated_interface(self):
        try:
            with self.lock:
                self.observe_events()
                interface = self.interface
            if interface and self.owns_native_session():
                return interface
        except (OSError, ValueError):
            pass
        return None

    def current_interface(self):
        interface = self.authenticated_interface()
        if interface and has_host_route(self.host, interface):
            return interface
        return None

    def report_changes(self):
        last = None
        while True:
            interface = self.authenticated_interface()
            if last != interface:
                os.write(1, (("UP " + interface if interface else "DOWN") + "\n").encode())
                last = interface
            time.sleep(1)


class DesktopHandler(socketserver.BaseRequestHandler):
    def handle(self):
        host, port = self.server.target
        try:
            if not self.server.authority.authorize(self.request.getpeername(), self.request.getsockname()):
                return
            interface = self.server.session.current_interface()
            if not interface or not self.server.enabled:
                return
            index = socket.if_nametoindex(interface)
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as upstream:
                # Darwin IP_BOUND_IF. Keep this socket on the VPN if routes change.
                upstream.setsockopt(socket.IPPROTO_IP, 25, index)
                upstream.settimeout(8)
                upstream.connect((host, port))
                if not self.server.enabled or self.server.session.current_interface() != interface:
                    return
                upstream.settimeout(30)
                self.request.settimeout(30)
                peers = {self.request: upstream, upstream: self.request}
                last_check = time.monotonic()
                while True:
                    if time.monotonic() - last_check >= 1:
                        if not self.server.enabled or self.server.session.current_interface() != interface:
                            return
                        last_check = time.monotonic()
                    readable, _, _ = select.select(list(peers), [], [], 1)
                    for source in readable:
                        data = source.recv(65536)
                        if not data:
                            return
                        peers[source].sendall(data)
        except (OSError, ValueError, subprocess.SubprocessError):
            return


class DesktopListener(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, port, target, target_port, session):
        self.session = session
        self.enabled = True
        self.target = (str(ipaddress.IPv4Address(target)), target_port)
        self.slots = threading.BoundedSemaphore(8)
        self.authority = PeerAuthority()
        self.active_requests = set()
        self.active_lock = threading.Lock()
        super().__init__(("127.0.0.1", port), DesktopHandler)

    def process_request(self, request, client_address):
        if self.enabled and self.slots.acquire(blocking=False):
            with self.active_lock:
                self.active_requests.add(request)
            super().process_request(request, client_address)
        else:
            self.shutdown_request(request)

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            with self.active_lock:
                self.active_requests.discard(request)
            self.slots.release()

    def start(self):
        threading.Thread(target=self.serve_forever, daemon=True).start()


class DesktopControl:
    def __init__(self, port, host, target_port, session):
        self.settings = (port, host, target_port, session)
        self.listener = None
        self.input = bytearray()

    def handle(self, data):
        self.input.extend(data)
        if len(self.input) > 1024:
            raise ValueError("Invalid control input")
        while b"\n" in self.input:
            line, _, self.input = self.input.partition(b"\n")
            if line == b"RDP ON":
                try:
                    if self.listener is None:
                        self.listener = DesktopListener(*self.settings)
                        self.listener.start()
                    os.write(1, b"RDP ON\n")
                except OSError:
                    os.write(1, b"RDP ERROR\n")
            elif line == b"RDP OFF":
                self.close()
                os.write(1, b"RDP OFF\n")

    def close(self):
        if self.listener:
            self.listener.enabled = False
            self.listener.authority.cancel()
            with self.listener.active_lock:
                for request in self.listener.active_requests:
                    try:
                        request.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass
            self.listener.shutdown()
            self.listener.server_close()
            self.listener = None
