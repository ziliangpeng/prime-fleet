#!/usr/bin/env python3
"""Test fleetctl path resolution and errors with no connection to a real app."""
import os
from pathlib import Path
import pwd
import runpy
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

FLEETCTL = Path(__file__).with_name("fleetctl")
control_path = runpy.run_path(str(FLEETCTL))["control_path"]


class FleetctlPathTests(unittest.TestCase):
    def test_default_ignores_home_and_root_overrides(self):
        home = Path(pwd.getpwuid(os.geteuid()).pw_dir)
        expected = home / "Library" / "Application Support" / "PrimeFleet" / "control.sock"
        homes = {"HOME": "/wrong-home", "CFFIXED_USER_HOME": "/wrong-cf-home"}
        with patch.dict(os.environ, homes, clear=True):
            self.assertNotEqual(Path.home(), home)
            self.assertEqual(control_path(), str(expected))
            os.environ["PRIME_FLEET_ROOT"] = "/some/fixture"
            self.assertEqual(control_path(), str(expected))
            os.environ["PRIME_FLEET_STATE"] = "/tmp/explicit/state.json"
            self.assertEqual(control_path(), "/tmp/explicit/control.sock")
            os.environ["PRIME_FLEET_CONTROL_SOCKET"] = "/tmp/direct.sock"
            self.assertEqual(control_path(), "/tmp/direct.sock")

    def test_socket_override_beats_state(self):
        self.assertEqual(control_path({
            "PRIME_FLEET_CONTROL_SOCKET": "/tmp/s%00 é.sock", "PRIME_FLEET_STATE": "~/invalid",
        }), "/tmp/s%00 é.sock")

    def test_empty_socket_override_uses_state_sibling(self):
        self.assertEqual(control_path({
            "PRIME_FLEET_CONTROL_SOCKET": "", "PRIME_FLEET_STATE": "/tmp/fixture/state.json",
        }), "/tmp/fixture/control.sock")
        self.assertEqual(control_path({"PRIME_FLEET_STATE": "/state.json"}), "/control.sock")

    def test_raw_edge_components_are_rejected(self):
        for key in ("PRIME_FLEET_CONTROL_SOCKET", "PRIME_FLEET_STATE"):
            for path in ("relative/sock", "~/sock", "/tmp/link/../sock", "/tmp/./sock",
                         "/tmp//sock", "/tmp/sock/", "/tmp/raw\0sock", "/"):
                with self.subTest(key=key, path=path), self.assertRaises(ValueError):
                    control_path({key: path})

    def test_socket_length_is_measured_in_utf8_bytes(self):
        accepted = "/" + "é" * 51
        self.assertEqual(control_path({"PRIME_FLEET_CONTROL_SOCKET": accepted}), accepted)
        with self.assertRaises(ValueError):
            control_path({"PRIME_FLEET_CONTROL_SOCKET": accepted + "x"})


class FleetctlResponseTests(unittest.TestCase):
    def test_response_errors_do_not_echo_peer_text(self):
        canary = b"UNTRUSTED_CONTROL_ERROR_CANARY"
        for reply in (
            b"HTTP/1.1 500 " + canary + b"\r\nContent-Length: 0\r\n\r\n",
            canary + b"\r\n",
            b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" + b"\xff" + canary,
        ):
            with self.subTest(reply=reply), tempfile.TemporaryDirectory(prefix="pf-cli.", dir="/tmp") as tmp:
                path = str(Path(tmp) / "control.sock")
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
                    server.settimeout(5)
                    server.bind(path)
                    server.listen(1)
                    with subprocess.Popen(
                        [sys.executable, str(FLEETCTL), "status"],
                        env={"PRIME_FLEET_CONTROL_SOCKET": path},
                        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                    ) as client:
                        try:
                            peer, _ = server.accept()
                            with peer:
                                peer.settimeout(5)
                                request = b""
                                while b"\r\n\r\n" not in request:
                                    chunk = peer.recv(4096)
                                    self.assertTrue(chunk, "CLI disconnected before sending its request")
                                    request += chunk
                                peer.sendall(reply)
                            out, err = client.communicate(timeout=5)
                        finally:
                            if client.poll() is None:
                                client.kill()
                    self.assertEqual(client.returncode, 1)
                    self.assertEqual(out, b"")
                    self.assertTrue(err.startswith(b"fleetctl: "))
                    self.assertNotIn(canary, err)


if __name__ == "__main__":
    unittest.main()
