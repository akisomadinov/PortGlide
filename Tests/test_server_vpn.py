from pathlib import Path
import runpy
import os
import time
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

    def test_unfinished_credential_pipe_has_a_deadline(self):
        helper = Path(__file__).resolve().parents[1] / "scripts/remote/portglide-work-vpn"
        read_identity = runpy.run_path(str(helper))["read_identity"]
        reader, writer = os.pipe()
        try:
            started = time.monotonic()
            with self.assertRaises(TimeoutError):
                read_identity(reader, timeout=0.1)
            self.assertLess(time.monotonic() - started, 1)
        finally:
            os.close(reader)
            os.close(writer)
