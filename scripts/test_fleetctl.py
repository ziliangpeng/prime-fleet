#!/usr/bin/env python3
"""Test fleetctl path resolution without connecting to any local endpoint."""
import runpy
from pathlib import Path
import unittest

control_path = runpy.run_path(str(Path(__file__).with_name("fleetctl")))["control_path"]


class FleetctlPathTests(unittest.TestCase):
    def test_root_alone_does_not_select_an_instance(self):
        expected = Path.home() / "Library" / "Application Support" / "PrimeFleet" / "control.sock"
        self.assertEqual(control_path({"PRIME_FLEET_ROOT": "/some/fixture"}), str(expected))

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
