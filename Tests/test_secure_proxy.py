import asyncio
import getpass
import json
import struct
from pathlib import Path
import runpy
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import AsyncMock, Mock, patch

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
sys.path.insert(0, str(SCRIPTS))
import portglide_peer as peer

HELPER = runpy.run_path(str(SCRIPTS / "portglide-proxy"))


class PeerTests(unittest.TestCase):
    def test_exact_socket_and_user(self):
        output = "p100\nu501\nf3\nn127.0.0.1:1234->127.0.0.1:4321\np101\nu501\nn127.0.0.1:4321->127.0.0.1:1234\n"
        self.assertEqual(peer.socket_owner(output, 1234, 4321, 501), 100)
        self.assertIsNone(peer.socket_owner(output, 1234, 4321, 502))
        self.assertIsNone(peer.socket_owner(output + "p102\nu501\nn127.0.0.1:1234->127.0.0.1:4321\n", 1234, 4321, 501))

    def test_account_policy_file_is_opt_in_and_rejects_unsafe_mode(self):
        import os
        with tempfile.TemporaryDirectory() as tmp, patch.object(peer, "APPROVALS", Path(tmp) / "approvals"):
            path = Path(tmp) / "proxy-access-policy"
            self.assertFalse(peer.trusts_current_user())
            path.write_bytes(b"trust-current-user\n")
            os.chmod(path, 0o600)
            self.assertTrue(peer.trusts_current_user())
            os.chmod(path, 0o644)
            self.assertFalse(peer.trusts_current_user())
            os.chmod(path, 0o600)
            path.write_bytes(b"confirm-applications\n")
            self.assertFalse(peer.trusts_current_user())
            path.unlink()
            path.symlink_to("missing")
            self.assertFalse(peer.trusts_current_user())

    def test_trust_current_user_skips_dialog_but_rejects_unverified_and_replaced_peer(self):
        identity = (100, 1, 0, "/usr/bin/example")
        replacement = (100, 2, 0, "/usr/bin/example")
        sockets = (("127.0.0.1", 1234), ("127.0.0.1", 4321))
        authority = peer.PeerAuthority()
        with patch.object(peer, "peer_pid", return_value=100), patch.object(peer, "trusts_current_user", return_value=True), patch.object(peer, "prompt") as prompt:
            with patch.object(peer, "process_identity", return_value=identity):
                self.assertTrue(authority.authorize(*sockets))
            with patch.object(peer, "process_identity", return_value=None):
                self.assertFalse(authority.authorize(*sockets))
            with patch.object(peer, "process_identity", side_effect=[identity, replacement]):
                self.assertFalse(authority.authorize(*sockets))
            authority.cancel()
            with patch.object(peer, "process_identity", return_value=identity):
                self.assertFalse(authority.authorize(*sockets))
            prompt.assert_not_called()

    def test_signed_app_approval_survives_pid_change_and_preserves_scope(self):
        scope = "proxy:00000000-0000-0000-0000-000000000001"
        path = "/Applications/Example.app/Contents/MacOS/Example"
        signatures = {100: "a" * 40, 101: "a" * 40, 102: "b" * 40}
        identities = {pid: (pid, pid, 0, path) for pid in signatures}
        current = [100]

        def codesign(args, **kwargs):
            digest = signatures[int(args[-1])]
            return subprocess.CompletedProcess(args, 0, "", f"CodeDirectory flags=0x10000(runtime)\nIdentifier=example\nTeamIdentifier=ABCDEFGHIJ\nCDHash={digest}\n")

        with tempfile.TemporaryDirectory() as tmp, patch.object(peer, "APPROVALS", Path(tmp) / "approvals"), \
                patch.object(peer, "peer_pid", side_effect=lambda *args: current[0]), \
                patch.object(peer, "process_identity", side_effect=lambda pid: identities.get(pid)), \
                patch.object(peer.subprocess, "run", side_effect=codesign), \
                patch.object(peer, "prompt", side_effect=[True, False, False]) as prompt:
            sockets = (("127.0.0.1", 1234), ("127.0.0.1", 4321))
            self.assertTrue(peer.PeerAuthority(scope=scope).authorize(*sockets))
            current[0] = 101
            self.assertTrue(peer.PeerAuthority(scope=scope).authorize(*sockets))
            self.assertEqual(prompt.call_count, 1)
            self.assertFalse(peer.PeerAuthority(scope=scope.replace("proxy:", "rdp:")).authorize(*sockets))
            current[0] = 102
            self.assertFalse(peer.PeerAuthority(scope=scope).authorize(*sockets))
            self.assertEqual(prompt.call_count, 3)

    @unittest.skipUnless(sys.platform == "darwin", "Darwin socket ownership")
    def test_actual_loopback_peer_is_current_process(self):
        import os
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
            with socket.socket() as client:
                client.connect(listener.getsockname())
                with listener.accept()[0] as connection:
                    authority = peer.PeerAuthority(os.getpid())
                    self.assertTrue(authority.authorize(connection.getpeername(), connection.getsockname()))


class RoutingTests(unittest.IsolatedAsyncioTestCase):
    async def request(self, proxy, host, denied=False):
        async with await asyncio.start_server(proxy.connection, "127.0.0.1", 0) as listener:
            reader, writer = await asyncio.open_connection("127.0.0.1", listener.sockets[0].getsockname()[1])
            try:
                writer.write(b"\x05\x01\x00")
                await writer.drain()
                greeting = await asyncio.wait_for(reader.read(2), 3)
                if denied:
                    self.assertEqual(greeting, b"")
                    return
                self.assertEqual(greeting, b"\x05\x00")
                address = host.encode("ascii")
                writer.write(b"\x05\x01\x00\x03" + bytes([len(address)]) + address + b"\x01\xbb")
                await writer.drain()
                self.assertEqual((await asyncio.wait_for(reader.readexactly(10), 3))[:2], b"\x05\x01")
            except ConnectionError:
                # Denial can close normally or reset an unread greeting; both must block the backend.
                if not denied:
                    raise
            finally:
                writer.close()
                try:
                    await writer.wait_closed()
                except ConnectionError:
                    if not denied:
                        raise

    async def test_unapproved_client_never_reaches_backend(self):
        backend = Mock(connect=AsyncMock())
        proxy = HELPER["Proxy"](None, {}, backend, authority=Mock(authorize=Mock(return_value=False)))
        await self.request(proxy, "example.com", denied=True)
        backend.connect.assert_not_awaited()

    async def test_split_alias_never_falls_back_to_personal_for_work(self):
        personal = Mock(connect=AsyncMock(side_effect=OSError("unavailable")))
        work = Mock(connect=AsyncMock(side_effect=OSError("unavailable")))
        proxy = HELPER["Proxy"](None, {"work.example": "work.example"}, personal,
                                work_backend=work, authority=Mock(authorize=Mock(return_value=True)))
        for host in ("WORK.Example.", "10.0.0.10", "desktop", "service.internal"):
            await self.request(proxy, host)
        self.assertEqual(work.connect.await_count, 4)
        for host in ("127.1", "0177.0.0.1", "0x7f.0.0.1"):
            self.assertFalse(HELPER["valid_host"](host))
        personal.connect.assert_not_awaited()
        await self.request(proxy, "public.example")
        personal.connect.assert_awaited_once_with("public.example", 443)


@unittest.skipUnless(sys.platform == "darwin" and Path("/usr/sbin/sshd").is_file(), "macOS OpenSSH")
class SSHTransportTests(unittest.IsolatedAsyncioTestCase):
    async def test_isolated_ssh_carries_tcp_and_refuses_unreachable_target(self):
        # Temporary keys and loopback-only server; never read the user's SSH configuration.
        with tempfile.TemporaryDirectory(prefix="pgtest-", dir="/private/tmp") as directory:
            root = Path(directory)
            host, client = root / "host", root / "client"
            for key in (host, client):
                subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key)],
                               check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
            with socket.socket() as reservation:
                reservation.bind(("127.0.0.1", 0))
                port = reservation.getsockname()[1]
            authorized = root / "authorized"
            authorized.write_bytes((root / "client.pub").read_bytes())
            authorized.chmod(0o600)
            sshd_config = root / "sshd_config"
            sshd_config.write_text(f"Port {port}\nListenAddress 127.0.0.1\nHostKey {host}\n"
                                   f"AuthorizedKeysFile {authorized}\nStrictModes no\nPasswordAuthentication no\n"
                                   "KbdInteractiveAuthentication no\nUsePAM no\nPermitRootLogin no\n"
                                   f"AllowTcpForwarding yes\nPidFile {root}/pid\n")
            known = root / "known"
            known.write_text(f"[127.0.0.1]:{port} " + (root / "host.pub").read_text())
            config = root / "ssh_config"
            config.write_text(f"Host example-vps\n HostName 127.0.0.1\n Port {port}\n User {getpass.getuser()}\n"
                              f" IdentityFile {client}\n IdentitiesOnly yes\n UserKnownHostsFile {known}\n"
                              " GlobalKnownHostsFile /dev/null\n StrictHostKeyChecking yes\n")
            server = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", str(sshd_config)],
                                      stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                for _ in range(40):
                    if server.poll() is not None:
                        self.fail("The isolated SSH server did not start")
                    try:
                        with socket.create_connection(("127.0.0.1", port), .2):
                            break
                    except OSError:
                        await asyncio.sleep(.1)
                else:
                    self.fail("The isolated SSH server did not become ready")

                async def echo(reader, writer):
                    try:
                        while data := await reader.read(4096):
                            writer.write(data)
                            await writer.drain()
                    finally:
                        writer.close()

                async with await asyncio.start_server(echo, "127.0.0.1", 0) as listener:
                    backend = HELPER["SSHBackend"]("example-vps", str(config))
                    try:
                        await backend.start()
                        target = listener.sockets[0].getsockname()[1]
                        source, sink, child, drain = await backend.connect("127.0.0.1", target)
                        try:
                            payload = b"synthetic TCP exchange"
                            sink.write(payload)
                            await sink.drain()
                            self.assertEqual(await asyncio.wait_for(source.readexactly(len(payload)), 3), payload)
                        finally:
                            sink.close()
                            await backend.finish(child)
                            drain.cancel()
                        with socket.socket() as unreachable:
                            unreachable.bind(("127.0.0.1", 0))
                            with self.assertRaises((OSError, asyncio.TimeoutError)):
                                await backend.connect("127.0.0.1", unreachable.getsockname()[1])
                        # Exercise the actual SOCKS listener, private configuration pipe, peer gate and direct SSH path.
                        with socket.socket() as local_reservation:
                            local_reservation.bind(("127.0.0.1", 0))
                            proxy_port = local_reservation.getsockname()[1]
                        code = """import asyncio, runpy, sys
sys.path.insert(0, sys.argv[1])
module = runpy.run_path(sys.argv[1] + '/portglide-proxy')
backend = module['SSHBackend']
module['main'].__globals__['SSHBackend'] = lambda alias: backend(alias, sys.argv[2])
asyncio.run(module['main']())
"""
                        wrapper = await asyncio.create_subprocess_exec(sys.executable, "-B", "-c", code, str(SCRIPTS), str(config),
                            stdin=asyncio.subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                        try:
                            payload = json.dumps({"alias": "example-vps", "port": proxy_port}).encode()
                            wrapper.stdin.write(struct.pack("!I", len(payload)) + payload)
                            await wrapper.stdin.drain()
                            for _ in range(80):
                                if wrapper.returncode is not None:
                                    self.fail("The SOCKS helper exited")
                                try:
                                    source, sink = await asyncio.open_connection("127.0.0.1", proxy_port)
                                    break
                                except OSError:
                                    await asyncio.sleep(.1)
                            else:
                                self.fail("The SOCKS helper did not become ready")
                            try:
                                sink.write(b"\x05\x01\x00")
                                await sink.drain()
                                self.assertEqual(await asyncio.wait_for(source.readexactly(2), 5), b"\x05\x00")
                                sink.write(b"\x05\x01\x00\x01" + socket.inet_aton("127.0.0.1") + struct.pack("!H", target))
                                await sink.drain()
                                self.assertEqual((await asyncio.wait_for(source.readexactly(10), 8))[:2], b"\x05\x00")
                                sink.write(b"working example")
                                await sink.drain()
                                self.assertEqual(await asyncio.wait_for(source.readexactly(15), 3), b"working example")
                            finally:
                                sink.close()
                                await sink.wait_closed()
                        finally:
                            wrapper.stdin.close()
                            try:
                                await asyncio.wait_for(wrapper.wait(), 8)
                            except asyncio.TimeoutError:
                                wrapper.kill()
                                await wrapper.wait()
                                self.fail("The SOCKS helper did not stop")
                    finally:
                        await backend.close()
            finally:
                server.terminate()
                try:
                    server.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    server.kill()
                    server.wait()
