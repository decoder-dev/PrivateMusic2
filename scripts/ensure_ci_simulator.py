#!/usr/bin/env python3
"""Select or provision the exact iOS simulator required by CI; never skip tests."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time
import uuid
from pathlib import Path
from typing import Any

RUNTIME_ID = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
RUNTIME_VERSION = "26.5"
DEVICE_TYPE = "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"


def available_runtime(state: dict[str, Any]) -> bool:
    return any(item.get("identifier") == RUNTIME_ID and item.get("isAvailable") is True
               for item in state.get("runtimes", []))


def available_device_type(state: dict[str, Any]) -> bool:
    return any(item.get("identifier") == DEVICE_TYPE for item in state.get("devicetypes", []))


def valid_uuid(value: object) -> str | None:
    if not isinstance(value, str):
        return None
    try:
        return str(uuid.UUID(value)).upper()
    except ValueError:
        return None


def select_device(state: dict[str, Any]) -> str | None:
    if not available_runtime(state):
        return None
    matches = []
    for device in state.get("devices", {}).get(RUNTIME_ID, []):
        if device.get("deviceTypeIdentifier") != DEVICE_TYPE or device.get("isAvailable") is not True:
            continue
        udid = valid_uuid(device.get("udid"))
        if udid is not None:
            matches.append((device.get("state") != "Booted", udid))
    return min(matches)[1] if matches else None


def read_state() -> dict[str, Any]:
    raw = subprocess.check_output(["xcrun", "simctl", "list", "--json"], text=True, timeout=60)
    state = json.loads(raw)
    if not isinstance(state, dict):
        raise ValueError("simctl returned an invalid state")
    return state


def ensure_device() -> str:
    state = read_state()
    if not available_runtime(state):
        print(f"iOS Simulator {RUNTIME_VERSION} missing; installing the exact runtime.", file=sys.stderr)
        subprocess.run(["xcodebuild", "-downloadPlatform", "iOS", "-buildVersion", RUNTIME_VERSION],
                       check=True, timeout=1800)
        # Runtime registration can lag the package installation.
        for _ in range(12):
            state = read_state()
            if available_runtime(state):
                break
            time.sleep(5)
    if not available_runtime(state):
        raise RuntimeError(f"Required iOS Simulator {RUNTIME_VERSION} is not available")
    device = select_device(state)
    if device:
        return device
    if not available_device_type(state):
        raise RuntimeError(f"Required simulator device type {DEVICE_TYPE} is not available")
    print("Creating a fresh iPhone 17 Pro on the exact iOS runtime.", file=sys.stderr)
    created = subprocess.check_output(["xcrun", "simctl", "create", "PrivateMusic CI iPhone 17 Pro",
                                       DEVICE_TYPE, RUNTIME_ID], text=True, timeout=120).strip()
    udid = valid_uuid(created)
    if udid is None:
        raise RuntimeError("simctl create returned an invalid device identifier")
    for _ in range(12):
        state = read_state()
        for device in state.get("devices", {}).get(RUNTIME_ID, []):
            if (available_runtime(state) and device.get("deviceTypeIdentifier") == DEVICE_TYPE
                    and device.get("isAvailable") is True and valid_uuid(device.get("udid")) == udid):
                return udid
        time.sleep(5)
    raise RuntimeError("Created simulator not available on the expected runtime")


if __name__ == "__main__":
    identifier = ensure_device()
    print(f"Verified iOS {RUNTIME_VERSION} iPhone 17 Pro simulator: {identifier}")
    if output := os.environ.get("GITHUB_OUTPUT"):
        with Path(output).open("a", encoding="utf-8") as handle:
            handle.write(f"udid={identifier}\n")
