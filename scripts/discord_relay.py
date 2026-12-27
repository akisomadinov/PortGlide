"""Ephemeral, unprivileged endpoint on the personal VPS. No listening socket."""
import ipaddress
import os
import select
import socket
import struct
import time

# Data travels inside SSH. No raw IP packets or local addresses cross the stream.
HEADER = struct.Struct("!4sHHH")  # public IPv4, voice port, client port, length
MAX_SIZE = 2048
MAX_BUFFER = 128 * 1024
MAX_FLOWS = 8
IDLE = 45
HANDSHAKE_TIMEOUT = 8
MEDIA_PORTS = ((19294, 19344), (50000, 65535))


def public_voice(ip, port):
    address = ipaddress.IPv4Address(ip)
    return (address.is_global and not address.is_multicast and not address.is_reserved
            and any(lo <= port <= hi for lo, hi in MEDIA_PORTS))


def discovery(data):
    return len(data) == 74 and data[:4] == b"\x00\x01\x00\x46" and data[8:] == bytes(66)


def discovery_reply(data, ssrc):
    if (len(data) != 74 or data[:4] != b"\x00\x02\x00\x46" or data[4:8] != ssrc
            or b"\0" not in data[8:72] or data[72:] == b"\0\0"):
        return False
    try:
        ipaddress.IPv4Address(data[8:72].split(b"\0", 1)[0].decode("ascii"))
    except ValueError:
        return False
    return True


class Flow:
    def __init__(self, ip, port, ssrc, now):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            self.sock.setblocking(False)
            # A connected UDP socket accepts only replies from this IP:port.
            self.sock.connect((socket.inet_ntoa(ip), port))
        except OSError:
            self.sock.close()
            raise
        self.ssrc = ssrc
        self.confirmed = False
        self.deadline = now + HANDSHAKE_TIMEOUT

    def send(self, data, now):
        if not self.confirmed and (not discovery(data) or data[4:8] != self.ssrc):
            return
        try:
            self.sock.send(data)
            if self.confirmed:
                self.deadline = now + IDLE
        except OSError:
            pass  # Datagram loss. The voice client retries discovery.

    def receive(self, now):
        try:
            data = self.sock.recv(MAX_SIZE + 1)
        except OSError:
            return None
        if not 0 < len(data) <= MAX_SIZE:
            return None
        if not self.confirmed:
            if not discovery_reply(data, self.ssrc):
                return None
            self.confirmed = True
            self.deadline = now + IDLE
        return data


def frames(buffer):
    while len(buffer) >= HEADER.size:
        ip, port, client, size = HEADER.unpack_from(buffer)
        if not 0 < size <= MAX_SIZE:
            raise ValueError("Invalid datagram size")
        end = HEADER.size + size
        if len(buffer) < end:
            break
        yield (ip, port, client), bytes(buffer[HEADER.size:end])
        del buffer[:end]


def relay():
    flows = {}
    pending = bytearray(b"VOICE/1\n")
    incoming = bytearray()
    os.set_blocking(0, False)
    os.set_blocking(1, False)
    while True:
        peers = {flow.sock: key for key, flow in flows.items()}
        readers, writers, _ = select.select([0, *peers], [1] if pending else [], [], 1)
        now = time.monotonic()
        for key, flow in list(flows.items()):
            if now >= flow.deadline:
                flow.sock.close()
                del flows[key]
        if 1 in writers:
            del pending[:os.write(1, pending)]
        for source in readers:
            if source != 0:
                key = peers[source]
                flow = flows.get(key)
                if not flow or flow.sock is not source:
                    continue
                # Drain a short burst per socket without starving audio or stdin.
                for _ in range(32):
                    data = flow.receive(now)
                    if not data:
                        break
                    if len(pending) < MAX_BUFFER:
                        pending.extend(HEADER.pack(*key, len(data)) + data)
                continue
            chunk = os.read(0, 65536)
            if not chunk:
                return
            incoming.extend(chunk)
            for key, data in frames(incoming):
                ip, port, client = key
                if key in flows and discovery(data) and flows[key].ssrc != data[4:8]:
                    flows.pop(key).sock.close()
                if key not in flows:
                    if (len(flows) >= MAX_FLOWS or client < 1024
                            or not discovery(data) or not public_voice(ip, port)):
                        continue
                    try:
                        flows[key] = Flow(ip, port, data[4:8], now)
                    except OSError:
                        continue
                flows[key].send(data, now)


if __name__ == "__main__":
    relay()
