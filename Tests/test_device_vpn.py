import asyncio
import json
from pathlib import Path
import runpy
import sys
import tempfile
import unittest
from unittest.mock import Mock, AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from portglide_desktop import NativeSession


class WorkProxyTests(unittest.IsolatedAsyncioTestCase):
    async def test_browser_hostname_uses_vpn_without_public_fallback(self):
        helper = runpy.run_path(str(Path(__file__).resolve().parents[1] / "scripts" / "portglide-proxy"))
        targets = helper["work_destinations"](["192.0.2.10", "jira.example=192.0.2.10"])
        proxy = helper["Proxy"]("123", targets, Mock(), authority=Mock())
        name = b"JIRA.Example."
        async with await asyncio.start_server(proxy.connection, "127.0.0.1", 0) as listener:
            port = listener.sockets[0].getsockname()[1]
            reader, writer = await asyncio.open_connection("127.0.0.1", port)
            writer.write(b"\x05\x01\x00")
            self.assertEqual(await reader.readexactly(2), b"\x05\x00")
            with patch.object(proxy, "open_work", new_callable=AsyncMock, side_effect=OSError("VPN required")) as work, \
                    patch("asyncio.open_connection", new_callable=AsyncMock) as public:
                writer.write(b"\x05\x01\x00\x03" + bytes([len(name)]) + name + (443).to_bytes(2, "big"))
                self.assertEqual((await asyncio.wait_for(reader.readexactly(10), 2))[:2], b"\x05\x01")
                work.assert_awaited_once_with("192.0.2.10", 443)
                public.assert_not_awaited()
            writer.close()
            await writer.wait_closed()
        self.assertEqual(targets[helper["destination_key"]("::ffff:192.0.2.10")], "192.0.2.10")
        self.assertNotIn("other.example", targets)
        with self.assertRaises(ValueError):
            helper["work_destinations"](["192.0.2.10", "jira.example=192.0.2.11"])
        with self.assertRaises(ValueError):
            helper["work_destinations"](["192.0.2.10", "jira.local=192.0.2.10"])


class NativeSessionTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        home = Path(temporary.name)
        root = home / "Library/Application Support/OpenVPN Connect"
        (root / "log").mkdir(parents=True)
        self.log = root / "log/ovpn.log"
        self.config = root / "config.json"
        self.connected = b"EVENT: CONNECTED user@127.0.0.1:11980 (127.0.0.1) via /UDPv4 on utun9/192.0.2.2/\n"
        self.log.write_bytes(self.connected)
        with patch.object(Path, "home", return_value=home):
            self.session = NativeSession("123", 11980, "192.0.2.10")
        self.set_active("123")

    def set_active(self, profile):
        status = json.dumps({"connectedProfile": {"id": profile}})
        self.config.write_text(json.dumps({"persist:root": json.dumps({"status": status})}))

    def test_only_new_connection_to_our_endpoint_on_its_own_interface(self):
        with patch("portglide_desktop.subprocess.run") as route:
            route.return_value.stdout = "destination: 192.0.2.10\ninterface: utun9\n"
            self.assertIsNone(self.session.current_interface())
            with self.log.open("ab") as log:
                log.write(self.connected.replace(b"11980", b"21000"))
            self.assertIsNone(self.session.current_interface())
            with self.log.open("ab") as log:
                log.write(self.connected)
            self.assertEqual(self.session.current_interface(), "utun9")
            route.return_value.stdout = "destination: 192.0.2.10\ninterface: utun1\n"
            self.assertIsNone(self.session.current_interface())
            self.assertEqual(self.session.authenticated_interface(), "utun9")
            route.return_value.stdout = "destination: 192.0.2.10\ninterface: utun9\n"
            self.set_active("456")
            self.assertIsNone(self.session.current_interface())
            self.set_active("123")
            with self.log.open("ab") as log:
                log.write(b"EVENT: DISCONNECTED\n")
            self.assertIsNone(self.session.current_interface())
