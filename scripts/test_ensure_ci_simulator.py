import unittest
from unittest.mock import patch

import ensure_ci_simulator as simulator

A = "AAAAAAAA-AAAA-4AAA-AAAA-AAAAAAAAAAAA"
B = "BBBBBBBB-BBBB-4BBB-BBBB-BBBBBBBBBBBB"


def state(devices=(), runtime=True, device_type=True):
    return {"runtimes": [{"identifier": simulator.RUNTIME_ID, "isAvailable": runtime}],
            "devicetypes": [{"identifier": simulator.DEVICE_TYPE}] if device_type else [],
            "devices": {simulator.RUNTIME_ID: list(devices)}}


def device(identifier, *, available=True, kind=simulator.DEVICE_TYPE, booted=False):
    return {"udid": identifier, "isAvailable": available, "deviceTypeIdentifier": kind,
            "state": "Booted" if booted else "Shutdown"}


class SimulatorSelectionTests(unittest.TestCase):
    def test_prefers_booted_exact_simulator(self):
        self.assertEqual(simulator.select_device(state([device(A), device(B, booted=True)])), B)

    def test_does_not_substitute_unavailable_runtime_or_wrong_device(self):
        self.assertIsNone(simulator.select_device(state([device(A)], runtime=False)))
        self.assertIsNone(simulator.select_device(state([device(A, kind="another"), device(B, available=False)])))
        self.assertIsNone(simulator.select_device(state([device("injection\n")])) )

    @patch.object(simulator, "read_state", side_effect=[state(runtime=False), state([device(A)])])
    @patch.object(simulator.subprocess, "run")
    def test_installs_exact_runtime_when_missing(self, run, _read):
        self.assertEqual(simulator.ensure_device(), A)
        run.assert_called_once_with(["xcodebuild", "-downloadPlatform", "iOS", "-buildVersion", "26.5"],
                                    check=True, timeout=1800)

    @patch.object(simulator, "read_state", side_effect=[state(), state([device(A)])])
    @patch.object(simulator.subprocess, "check_output", return_value=A + "\n")
    def test_creates_exact_type_and_confirms_available_device(self, call, _read):
        self.assertEqual(simulator.ensure_device(), A)
        call.assert_called_once_with(["xcrun", "simctl", "create", "PrivateMusic CI iPhone 17 Pro",
                                      simulator.DEVICE_TYPE, simulator.RUNTIME_ID], text=True, timeout=120)

    @patch.object(simulator, "read_state", return_value=state(device_type=False))
    def test_missing_device_type_blocks_instead_of_skipping(self, _read):
        with self.assertRaises(RuntimeError):
            simulator.ensure_device()


if __name__ == "__main__":
    unittest.main()
