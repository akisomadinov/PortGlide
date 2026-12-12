from pathlib import Path
import runpy
import unittest
from unittest.mock import Mock, mock_open, patch


class ServerVPNTests(unittest.TestCase):
    def test_waits_after_systemd_starts_until_tunnel_has_an_address(self):
        helper = Path(__file__).resolve().parents[1] / "scripts/remote/portglide-work-vpn"
        wait = runpy.run_path(str(helper))["await_tunnel"]
        ready = Mock(side_effect=[False, False, True])
        with patch.dict(wait.__globals__, {"ready": ready, "control": lambda _: 0}), patch("time.sleep"):
            self.assertTrue(wait())
            self.assertEqual(ready.call_count, 3)

    def test_refuses_unprotected_memory_before_reading_secrets(self):
        helper = Path(__file__).resolve().parents[1] / "scripts/remote/portglide-work-vpn"
        main = runpy.run_path(str(helper))["main"]
        stdin = Mock()
        with patch.dict(main.__globals__, {"protected_memory": lambda: False, "clean": lambda: None}), \
                patch("sys.argv", ["helper", "update"]), patch("sys.stdin", stdin), \
                patch("os.getuid", return_value=0), patch("os.umask"), patch("resource.setrlimit"), \
                patch("builtins.open", mock_open()), patch("fcntl.flock"):
            self.assertEqual(main(), 3)
            stdin.buffer.read.assert_not_called()
