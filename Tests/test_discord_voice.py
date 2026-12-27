import os
from pathlib import Path
import select
import socket
import struct
import subprocess
import sys
import threading
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import discord_relay as relay
import discord_route as route
import discord_voice as voice


class VoiceTests(unittest.TestCase):
    @patch.object(route, "signed_discord", return_value=True)
    def test_media_port_boundaries(self, verify):
        self.assertEqual(relay.MEDIA_PORTS, route.MEDIA_PORTS)
        self.assertIn("dst portrange 19294-19344", route.WATCH[-1])
        for port in (19293, 19294, 19344, 19345, 49999, 50000, 65535):
            expected = port in (19294, 19344, 50000, 65535)
            line = f"(proc Discord:123) IP 192.0.2.1.59001 > 1.1.1.1.{port}: UDP, length 74".encode()
            self.assertEqual(route.endpoint(line) is not None, expected)
            self.assertEqual(relay.public_voice(socket.inet_aton("1.1.1.1"), port), expected)
        verify.assert_called_with("123")

    def test_unverified_process_cannot_claim_discord(self):
        line = b"(proc Discord Helper (:123) IP 192.0.2.1.59001 > 1.1.1.1.19294: UDP, length 74"
        with patch.object(route, "run_command", return_value=False) as check:
            self.assertIsNone(route.endpoint(line))
            check.assert_called_once_with("/usr/bin/codesign", "--verify", "-R=" + route.DISCORD_REQUIREMENT, "123")
            self.assertIsNone(route.endpoint(line.replace(b":123", b"")))
            self.assertIsNone(route.endpoint(line.replace(b":123", b":0")))
            self.assertIsNone(route.endpoint(line.replace(b":123", b":123:456")))
        with patch.object(route, "run_command", side_effect=subprocess.TimeoutExpired("codesign", 3)):
            self.assertIsNone(route.endpoint(line))

    @unittest.skipUnless(sys.platform == "darwin" and os.geteuid() != 0, "macOS peer credentials")
    def test_local_unprivileged_peer_cannot_take_transport(self):
        from unittest.mock import Mock
        import time
        peer, other = socket.socketpair()
        with peer, other:
            admin, listener = Mock(), Mock()
            admin.poll.side_effect = [None, 1]
            listener.accept.return_value = (peer, None)
            with patch.object(voice.select, "select", return_value=([listener], [], [])):
                with self.assertRaises(RuntimeError):
                    voice.connect(listener, admin, time.monotonic() + 1)
            self.assertEqual(peer.fileno(), -1)

    @patch.object(route, "signed_discord", return_value=True)
    def test_only_public_voice_destinations(self, verify):
        for host, port in [("127.0.0.1", 50001), ("10.0.0.10", 50100), ("169.254.169.254", 51000),
                           ("224.0.0.1", 55000), ("203.0.113.1", 50122), ("1.1.1.1", 443)]:
            line = f"(proc Discord:123) IP 192.0.2.1.59001 > {host}.{port}: UDP, length 74".encode()
            self.assertIsNone(route.endpoint(line))
            self.assertFalse(relay.public_voice(socket.inet_aton(host), port))
        line = b"IP 192.0.2.1.59001 > 1.1.1.1.50001: UDP, length 74"
        for label in [b"Discord", b"Discord Helper (", b"Discord Helper (Renderer)"]:
            self.assertIsNotNone(route.endpoint(b"(proc " + label + b":123) " + line))
        self.assertIsNone(route.endpoint(b"(proc OtherApp:123) " + line))
        self.assertIsNone(route.endpoint(line))
        self.assertIn("dir=out", route.WATCH)
        self.assertIn("udp[8:4] = 0x00010046", route.WATCH[-1])

    def test_frame_boundaries(self):
        key = socket.inet_aton("192.0.2.1"), 50001, 56789
        frame = relay.HEADER.pack(*key, 3) + b"abc"
        data = bytearray(frame[:-1])
        self.assertEqual(list(relay.frames(data)), [])
        data.extend(frame[-1:] + frame)
        self.assertEqual(list(relay.frames(data)), [(key, b"abc")] * 2)
        with self.assertRaises(ValueError):
            list(relay.frames(bytearray(relay.HEADER.pack(*key, 65535))))

    def test_only_the_observed_socket_gets_a_reply(self):
        # Socket pairs in place of utun and SSH. No OS routes or external calls.
        ctrl, client = socket.socketpair()
        ssh, peer = socket.socketpair()
        tun, kernel = socket.socketpair(type=socket.SOCK_DGRAM)
        rd, wr = os.pipe()
        monitor = type("Monitor", (), {"stdout": os.fdopen(rd, "rb"), "poll": lambda self: None})()
        self.addCleanup(os.close, wr)
        self.addCleanup(monitor.stdout.close)
        for sock in (ctrl, client, ssh, peer, tun, kernel):
            sock.settimeout(3)
            self.addCleanup(sock.close)
        ip = socket.inet_aton("1.1.1.1")
        local = socket.inet_aton("192.0.2.1")
        request = b"\0\1\0F" + bytes(70)
        with patch.object(route, "route", return_value=True) as change, patch.object(route, "signed_discord", return_value=True):
            worker = threading.Thread(target=route.forward, args=(tun, "utun9", ctrl, ssh, monitor), daemon=True)
            worker.start()
            try:
                self.assertEqual(client.recv(64), b"READY\n")
                os.write(wr, b"(proc Discord Helper (:123) IP 192.0.2.1.59001 > 1.1.1.1.50001: UDP, length 74\n")
                self.assertEqual(client.recv(64), b"ROUTE\n")
                change.assert_called_once_with("add", ip, "utun9")
                os.write(wr, b"  0x0020:  0000 0000 0000 0000\n")
                header = relay.HEADER.pack(ip, 50001, 59001, 74)
                self.assertEqual(peer.recv(512), header + request)
                response = b"\0\2\0F" + bytes(4) + b"192.0.2.1".ljust(64, b"\0") + b"\xca\xfe"
                kernel.send(route.reply((local, 59001, 50001), ip, b"premature"))
                peer.sendall(relay.HEADER.pack(ip, 50001, 59002, 74) + response + header + request)
                self.assertFalse(select.select([kernel, peer], [], [], 0.05)[0])
                peer.sendall(header + response)
                packet = kernel.recv(512)
                self.assertEqual(route.outgoing(packet), ((local, 59001, 50001), ip, response))
                self.assertEqual(sum(struct.unpack("!10H", packet[4:24])) % 65535, 0)
                self.assertIsNone(route.outgoing(packet[:-1]))
                self.assertEqual(client.recv(64), b"ACTIVE\n")
                kernel.send(route.reply((local, 59001, 50001), ip, b"synthetic"))
                self.assertEqual(peer.recv(512), relay.HEADER.pack(ip, 50001, 59001, 9) + b"synthetic")
                # A reconnect can send its discovery to the active utun first.
                kernel.send(route.reply((local, 59002, 50001), ip, request))
                self.assertFalse(select.select([client, peer], [], [], 0.05)[0])
                discovery = b"(proc Discord Helper (:123) IP 192.0.2.1.59002 > 1.1.1.1.50001: UDP, length 74\n"
                os.write(wr, discovery + b"  0x0020:  0000 0000 0000 0000\n")
                self.assertEqual(client.recv(64), b"ACTIVE\n")
                self.assertEqual(peer.recv(512), relay.HEADER.pack(ip, 50001, 59002, 74) + request)
                change.assert_called_once_with("add", ip, "utun9")
                # Go Live can use another UDP port on the same host as voice.
                video = discovery.replace(b"59002", b"59004").replace(b"50001", b"19294")
                kernel.send(route.reply((local, 59004, 19294), ip, request))
                os.write(wr, video + b"  0x0020:  0102 0304 0000 0000\n")
                self.assertEqual(client.recv(64), b"ACTIVE\n")
                probe = request[:4] + bytes.fromhex("01020304") + request[8:]
                self.assertEqual(peer.recv(512), relay.HEADER.pack(ip, 19294, 59004, 74) + probe)
                video_response = response[:4] + probe[4:8] + response[8:]
                peer.sendall(relay.HEADER.pack(ip, 19294, 59004, 74) + video_response)
                self.assertEqual(route.outgoing(kernel.recv(512)), ((local, 59004, 19294), ip, video_response))
                self.assertEqual(client.recv(64), b"ACTIVE\n")
                for src, dst, size in [(59004, 19294, 1200), (59001, 50001, 80), (59004, 19294, 1400)]:
                    payload = bytes(size)
                    kernel.send(route.reply((local, src, dst), ip, payload))
                    self.assertEqual(peer.recv(2048), relay.HEADER.pack(ip, dst, src, size) + payload)
                # If only the video handshake times out, a late packet from
                # that stream must not remove the sibling voice host route.
                late = video.replace(b"59004", b"59005") + b"  0x0020:  0102 0304 0000 0000\n"
                with patch.object(route, "HANDSHAKE_TIMEOUT", 0.15):
                    os.write(wr, late)
                    self.assertEqual(client.recv(64), b"ACTIVE\n")
                    self.assertEqual(peer.recv(512), relay.HEADER.pack(ip, 19294, 59005, 74) + probe)
                    self.assertEqual(client.recv(64), b"ACTIVE\n")
                kernel.send(route.reply((local, 59005, 19294), ip, b"late"))
                kernel.send(route.reply((local, 59001, 50001), ip, b"voice"))
                self.assertEqual(peer.recv(512), relay.HEADER.pack(ip, 50001, 59001, 5) + b"voice")
                os.write(wr, late)
                self.assertEqual(client.recv(64), b"ACTIVE\n")
                self.assertEqual(peer.recv(512), relay.HEADER.pack(ip, 19294, 59005, 74) + probe)
                change.assert_called_once_with("add", ip, "utun9")
                kernel.send(route.reply((local, 59003, 50001), ip, b"other"))
                self.assertEqual(client.recv(64), b"CONFLICT\n")
                change.assert_called_with("delete", ip, "utun9")
                # Unanswered discovery expires even if the client keeps sending.
                with patch.object(route, "HANDSHAKE_TIMEOUT", 0.15):
                    os.write(wr, discovery + b"  0x0020:  0000 0000 0000 0000\n")
                    self.assertEqual(client.recv(64), b"ROUTE\n")
                    self.assertEqual(peer.recv(512), relay.HEADER.pack(ip, 50001, 59002, 74) + request)
                    change.assert_called_with("add", ip, "utun9")
                    for _ in range(10):
                        kernel.send(route.reply((local, 59002, 50001), ip, b"early"))
                        if select.select([client], [], [], 0.05)[0]:
                            break
                    self.assertEqual(client.recv(64), b"READY\n")
                    self.assertFalse(select.select([peer], [], [], 0.05)[0])
                    change.assert_called_with("delete", ip, "utun9")
            finally:
                client.close()
                worker.join(3)
                self.assertFalse(worker.is_alive())

    def test_discovery_validation(self):
        request = b"\0\1\0F" + b"abcd" + bytes(66)
        response = b"\0\2\0F" + b"abcd" + b"192.0.2.1".ljust(64, b"\0") + b"\xca\xfe"
        self.assertTrue(relay.discovery(request))
        self.assertFalse(relay.discovery(request[:-1] + b"x"))
        self.assertTrue(relay.discovery_reply(response, b"abcd"))
        for invalid in [request, response[:-1], response + b"x", response[:-2] + b"\0\0",
                        response.replace(b"abcd", b"efgh"), response.replace(b"192", b"999")]:
            self.assertFalse(relay.discovery_reply(invalid, b"abcd"))
        flow = route.MediaFlow(b"addr", 0)
        flow.discover(request, b"addr", 0)
        self.assertTrue(flow.accepts(response))
        flow.confirmed = True
        flow.discover(request.replace(b"abcd", b"efgh"), b"addr", 5)
        self.assertFalse(flow.confirmed)
        self.assertFalse(flow.accepts(response))
        self.assertFalse(flow.accepts(bytes(1200)))
        self.assertLess(route.HANDSHAKE_TIMEOUT, relay.HANDSHAKE_TIMEOUT)

    def test_udp_round_trip_to_isolated_echo_peer(self):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as echo:
            echo.bind(("127.0.0.1", 0))
            echo.settimeout(3)
            port = echo.getsockname()[1]
            code = Path(relay.__file__).read_text().split('if __name__ == "__main__":')[0]
            code += f"\npublic_voice = lambda ip, port: ip == socket.inet_aton('127.0.0.1') and port == {port}\nrelay()"
            with subprocess.Popen([sys.executable, "-I", "-B", "-c", code], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, bufsize=0) as child:
                try:
                    self.assertTrue(select.select([child.stdout], [], [], 3)[0])
                    self.assertEqual(child.stdout.read(8), b"VOICE/1\n")
                    header = relay.HEADER.pack(socket.inet_aton("127.0.0.1"), port, 54321, 74)
                    packet = b"\0\1\0F" + b"abcd" + bytes(66)
                    low_port = relay.HEADER.pack(socket.inet_aton("127.0.0.1"), port, 22, 74)
                    child.stdin.write(header + bytes(74) + low_port + packet + header + packet)
                    child.stdin.flush()
                    data, address = echo.recvfrom(1024)
                    self.assertEqual(data, packet)
                    media = bytes(1200)
                    frame = relay.HEADER.pack(socket.inet_aton("127.0.0.1"), port, 54321, len(media)) + media
                    child.stdin.write(frame)
                    response = b"\0\2\0F" + b"abcd" + b"192.0.2.1".ljust(64, b"\0") + b"\xca\xfe"
                    echo.sendto(response.replace(b"abcd", b"efgh"), address)
                    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as other:
                        other.bind(("127.0.0.1", 0))
                        other.sendto(response, address)
                        self.assertFalse(select.select([child.stdout, echo], [], [], 0.15)[0])
                        echo.sendto(response, address)
                        self.assertTrue(select.select([child.stdout], [], [], 3)[0])
                        self.assertEqual(child.stdout.read(len(header) + len(response)), header + response)
                        other.sendto(media, address)
                        self.assertFalse(select.select([child.stdout], [], [], 0.1)[0])
                    child.stdin.write(frame)
                    self.assertEqual(echo.recvfrom(2048), (media, address))
                    echo.sendto(media, address)
                    self.assertTrue(select.select([child.stdout], [], [], 3)[0])
                    self.assertEqual(child.stdout.read(len(frame)), frame)
                finally:
                    child.stdin.close()
                    child.wait(timeout=3)
