"""One temporary macOS utun. Learn media endpoints only from Discord's UDP discovery."""
import errno
import ipaddress
import os
import re
import select
import socket
import struct
import subprocess
import sys
import time

HEADER = struct.Struct("!4sHHH")
FAMILY = struct.pack("!I", socket.AF_INET)
IDLE = 40
HANDSHAKE_TIMEOUT = 7
MAX_SIZE = 2048
MAX_BUFFER = 128 * 1024
MAX_FLOWS = 8
TUN_ADDRESS = "198.18.254.253"
TUN_IP = socket.inet_aton(TUN_ADDRESS)
MEDIA_PORTS = ((19294, 19344), (50000, 65535))
PORT_FILTER = " or ".join(f"dst portrange {lo}-{hi}" for lo, hi in MEDIA_PORTS)
DISCORD_REQUIREMENT = (
    'anchor apple generic and certificate leaf[subject.OU] = "53Q6R32WPB" and '
    '(identifier "com.hnc.Discord" or identifier "com.hnc.Discord.helper" '
    'or identifier "com.hnc.Discord.helper.Renderer")'
)
# Only outbound headers of Discord's 74-byte IP discovery request. No audio,
# packet dumps, DNS, HTTP headers or data from other applications are recorded.
WATCH = ["/usr/sbin/tcpdump", "-i", "pktap,all", "-Q", "dir=out", "-k", "NP",
         "-p", "-nn", "-t", "-l", "-q", "-x", "--immediate-mode", "-s", "384",
         "ip and udp and udp[4:2] = 82 and udp[8:4] = 0x00010046 and udp[16:4] = 0 "
         f"and udp[76:4] = 0 and ({PORT_FILTER})"]
TUPLE = re.compile(rb"\b(\d+\.\d+\.\d+\.\d+)\.(\d+) > (\d+\.\d+\.\d+\.\d+)\.(\d+):")


def signed_discord(pid):
    # Check running code, not a file or the untrusted process name.
    try:
        return run_command("/usr/bin/codesign", "--verify", "-R=" + DISCORD_REQUIREMENT, pid)
    except (OSError, subprocess.TimeoutExpired):
        return False


def endpoint(line):
    # macOS truncates the actual renderer name to "Discord Helper (".
    proc = re.match(rb"^\(proc Discord(?: Helper(?: \(Renderer\)| \()?)?:([1-9]\d{0,8})(?=[,)])", line)
    if not proc:
        return None
    found = TUPLE.search(line)
    if not found:
        return None
    try:
        source, source_port, destination, port = (part.decode("ascii") for part in found.groups())
        ipaddress.IPv4Address(source)
        ip = ipaddress.IPv4Address(destination)
        if (ip.is_global and not ip.is_multicast and not ip.is_reserved
                and any(lo <= int(port) <= hi for lo, hi in MEDIA_PORTS)
                and 1024 <= int(source_port) <= 65535 and signed_discord(proc[1].decode("ascii"))):
            return ip.packed, int(port), int(source_port)
    except ValueError:
        pass
    return None


def initial_request(line):
    # With -x the third IP line starts with the four-byte discovery SSRC.
    # Retain no dump. Reissue just the discovery, without waiting for a retry.
    match = re.match(rb"\s*0x0020:\s+([0-9a-f]{4}) ([0-9a-f]{4})\b", line)
    if match:
        return b"\x00\x01\x00\x46" + bytes.fromhex(b"".join(match.groups()).decode("ascii")) + bytes(66)


def outgoing(packet):
    if (len(packet) < 33 or packet[:4] != FAMILY or packet[4] != 0x45 or packet[13] != 17
            or packet[10] & 0x3f or packet[11] or int.from_bytes(packet[6:8], "big") != len(packet) - 4):
        return None
    source, dest, length = struct.unpack_from("!HHH", packet, 24)
    if length != len(packet) - 24 or length > MAX_SIZE + 8:
        return None
    return (packet[20:24], dest, source), packet[16:20], packet[32:]


def reply(key, local, data):
    ip, port, client = key
    udp = struct.pack("!HHHH", port, client, len(data) + 8, 0)
    header = struct.pack("!BBHHHBBH4s4s", 0x45, 0, len(data) + 28, 0, 0, 64, 17, 0, ip, local)
    total = sum(struct.unpack("!10H", header))
    while total > 65535:
        total = (total & 65535) + (total >> 16)
    return FAMILY + header[:10] + struct.pack("!H", 65535 - total) + header[12:] + udp + data


def run_command(*args):
    return subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL, timeout=3).returncode == 0


def route(action, ip, interface):
    return run_command("/sbin/route", "-n", action, "-host", socket.inet_ntoa(ip), "-interface", interface)


class MediaFlow:
    def __init__(self, local, now):
        self.local = local
        self.probe = None
        self.confirmed = False
        self.deadline = now + HANDSHAKE_TIMEOUT
        self.retry_at = None

    def discover(self, data, local, now):
        self.local = local
        if self.probe != data:
            self.probe = data
            self.confirmed = False
            self.deadline = now + HANDSHAKE_TIMEOUT
        self.retry_at = now + 2

    def accepts(self, data):
        if not self.probe:
            return False
        if len(data) == 74 and data[:4] == b"\x00\x02\x00\x46":
            return data[4:8] == self.probe[4:8]
        return self.confirmed


def forward(tun, interface, control, transport, monitor):
    flows = {}
    expired = {}
    routes = set()
    seed = None
    pending, incoming, lines = bytearray(), bytearray(), bytearray()
    transport.setblocking(False)
    tun.setblocking(False)

    def notify():
        active = any(flow.confirmed for flow in flows.values())
        control.sendall(b"ACTIVE\n" if active else b"ROUTE\n" if flows else b"READY\n")

    def enqueue(key, data):
        if len(pending) + HEADER.size + len(data) <= MAX_BUFFER:
            pending.extend(HEADER.pack(*key, len(data)) + data)

    def release(ip):
        if not route("delete", ip, interface):
            return False
        routes.discard(ip)
        for table in (flows, expired):
            for entry in list(table):
                if entry[0] == ip:
                    del table[entry]
        return True

    notify()
    while monitor.poll() is None:
        reads, writes, _ = select.select([tun, transport, control, monitor.stdout], [transport] if pending else [], [], 1)
        if control in reads:
            return
        now = time.monotonic()
        for key, (_, deadline) in list(expired.items()):
            if now >= deadline:
                del expired[key]
        for key, flow in list(flows.items()):
            if now >= flow.deadline:
                del flows[key]
                if not any(other[0] == key[0] for other in flows):
                    if not release(key[0]):
                        return
                else:
                    # Late packets from a closed stream must not remove the
                    # host route for an active call on a different port.
                    if len(expired) >= MAX_FLOWS:
                        del expired[next(iter(expired))]
                    expired[key] = flow.local, now + IDLE
                notify()
            elif not flow.confirmed and flow.probe and now >= flow.retry_at:
                # Only resend an observed discovery. Media cannot keep a
                # failed handshake alive once the peer has stopped replying.
                enqueue(key, flow.probe)
                flow.retry_at = now + 2
        if monitor.stdout in reads:
            chunk = os.read(monitor.stdout.fileno(), 4096)
            if not chunk:
                return
            lines.extend(chunk)
            if len(lines) > 16384:
                return
            while b"\n" in lines:
                line, _, lines = lines.partition(b"\n")
                if seed and line.lstrip().startswith(b"0x"):
                    data = initial_request(line)
                    if data and seed[0] in flows:
                        key, local = seed
                        flow = flows[key]
                        was_confirmed = flow.confirmed
                        flow.discover(data, local, now)
                        if was_confirmed and not flow.confirmed:
                            notify()
                        enqueue(key, data)
                        seed = None
                    continue
                seed = None
                key = endpoint(line)
                if key is None or (key not in flows and len(flows) >= MAX_FLOWS):
                    continue
                ip = key[0]
                if ip not in routes:
                    # Never replace an existing host route, and never install a default route.
                    if not route("add", ip, interface):
                        control.sendall(b"CONFLICT\n")
                        continue
                    routes.add(ip)
                seed = (key, socket.inet_aton(TUPLE.search(line).group(1).decode("ascii")))
                expired.pop(key, None)
                if key not in flows:
                    flows[key] = MediaFlow(seed[1], now)
                    notify()
        if tun in reads:
            packet = tun.recv(65536)
            parsed = outgoing(packet)
            # A second stream to the same host appears on both pktap and
            # utun in either order. Seed it once, always from signed pktap.
            if parsed and len(parsed[2]) == 74 and parsed[2][:4] == b"\x00\x01\x00\x46":
                pass
            elif parsed and parsed[0] in expired and parsed[1] in (expired[parsed[0]][0], TUN_IP):
                # This only extends suppression, never the route or a socket.
                expired[parsed[0]] = expired[parsed[0]][0], now + IDLE
            elif packet[20:24] in routes and (not parsed or parsed[0] not in flows):
                # An ICMP port-unreachable is normal when Discord closes a
                # socket. Never forward ICMP or let it tear down another call.
                if packet[13] == 1 and packet[24:26] == b"\x03\x03":
                    continue
                # Give back just the conflicting host. Keep listening for
                # the next verified Discord discovery, without another prompt.
                if not release(packet[20:24]):
                    return
                control.sendall(b"CONFLICT\n")
                continue
            elif parsed and parsed[0] in flows:
                key, local, data = parsed
                flow = flows[key]
                if flow.confirmed and local in (flow.local, TUN_IP):
                    flow.local = local
                    flow.deadline = now + IDLE
                    enqueue(key, data)
        if transport in writes:
            del pending[:transport.send(pending)]
        if transport in reads:
            chunk = transport.recv(65536)
            if not chunk:
                return
            incoming.extend(chunk)
            while len(incoming) >= HEADER.size:
                ip, port, client, size = HEADER.unpack_from(incoming)
                if not 0 < size <= MAX_SIZE:
                    return
                end = HEADER.size + size
                if len(incoming) < end:
                    break
                data = bytes(incoming[HEADER.size:end])
                del incoming[:end]
                key = (ip, port, client)
                flow = flows.get(key)
                if flow and flow.accepts(data):
                    try:
                        tun.send(reply(key, flow.local, data))
                    except OSError as err:
                        if err.errno not in (errno.EAGAIN, errno.EWOULDBLOCK, errno.ENOBUFS):
                            raise
                        continue
                    if not flow.confirmed:
                        flow.confirmed = True
                        flow.deadline = now + IDLE
                        notify()


def main(path):
    if not re.fullmatch(r"/private/tmp/pgv-[a-zA-Z0-9_]+/voice", path):
        raise ValueError("Invalid control path")
    with socket.socket(socket.AF_UNIX) as control, socket.socket(socket.AF_UNIX) as transport:
        control.connect(path)
        transport.connect(path)
        control.sendall(b"SSH\n")
        transport.settimeout(20)
        if transport.recv(8, socket.MSG_WAITALL) != b"VOICE/1\n":
            return
        # The kernel deletes the point-to-point interface and its routes on final close.
        with socket.socket(socket.AF_SYSTEM, socket.SOCK_DGRAM, socket.SYSPROTO_CONTROL) as tun:
            control.sendall(b"TUN\n")
            tun.connect("com.apple.net.utun_control")
            interface = tun.getsockopt(socket.SYSPROTO_CONTROL, 2, 32).split(b"\0")[0].decode("ascii")
            if not re.fullmatch(r"utun[0-9]+", interface):
                return
            if not run_command("/sbin/ifconfig", interface, "inet", TUN_ADDRESS, TUN_ADDRESS,
                               "netmask", "255.255.255.255", "up"):
                return
            control.sendall(b"WATCH\n")
            with subprocess.Popen(WATCH, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, bufsize=0) as monitor:
                try:
                    deadline = time.monotonic() + 5
                    while time.monotonic() < deadline:
                        if not select.select([monitor.stderr], [], [], 5)[0]:
                            return
                        message = os.read(monitor.stderr.fileno(), 4096)
                        if not message:
                            return
                        if b"listening on" in message:
                            break
                    else:
                        return
                    forward(tun, interface, control, transport, monitor)
                finally:
                    # The macOS authorization trampoline may ignore SIGTERM.
                    # Close only this child, then release the interface.
                    if monitor.poll() is None:
                        monitor.kill()


if __name__ == "__main__":
    main(sys.argv[1])
