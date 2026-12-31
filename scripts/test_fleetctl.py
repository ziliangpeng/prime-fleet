#!/usr/bin/env python3
"""Test fleetctl path resolution without connecting to any local endpoint."""
import os
from pathlib import Path
import pwd
import runpy
import unittest
from unittest.mock import patch

control_path = runpy.run_path(str(Path(__file__).with_name("fleetctl")))["control_path"]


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


if __name__ == "__main__":
    unittest.main()
