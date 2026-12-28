"""Device choice for take_screenshots.sh; no simulator or Xcode is touched."""
import json
from pathlib import Path
import subprocess
import sys
import unittest

SCRIPT = Path(__file__).resolve().parent / "select_screenshot_device.py"


def simctl(*names, unavailable=()):
    runtime = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
    devices = [{"name": name, "isAvailable": True} for name in names]
    devices += [{"name": name, "isAvailable": False} for name in unavailable]
    return json.dumps({"devices": {runtime: devices}})


def select(listing, *candidates):
    result = subprocess.run(
        [sys.executable, str(SCRIPT), *candidates],
        input=listing,
        capture_output=True,
        text=True,
        check=False,
    )
    return result.returncode, result.stdout.strip()


class SelectScreenshotDeviceTests(unittest.TestCase):
    def test_prefers_earlier_candidate_when_several_are_installed(self):
        listing = simctl("iPhone 16 Pro Max", "iPhone 17 Pro Max")
        code, out = select(listing, "iPhone 18 Pro Max", "iPhone 17 Pro Max", "iPhone 16 Pro Max")
        self.assertEqual((code, out), (0, "iPhone 17 Pro Max"))

    def test_falls_back_to_later_candidate(self):
        listing = simctl("iPad Air 13-inch (M4)", "iPad Pro 13-inch (M4)")
        code, out = select(listing, "iPad Pro 13-inch (M5)", "iPad Pro 13-inch (M4)", "iPad Air 13-inch (M4)")
        self.assertEqual((code, out), (0, "iPad Pro 13-inch (M4)"))

    def test_fails_when_no_candidate_is_installed(self):
        listing = simctl("iPhone 15")
        code, out = select(listing, "iPhone 18 Pro Max", "iPhone 17 Pro Max")
        self.assertEqual((code, out), (1, ""))

    def test_ignores_unavailable_devices(self):
        listing = simctl("iPhone 16 Pro Max", unavailable=("iPhone 17 Pro Max",))
        code, out = select(listing, "iPhone 17 Pro Max", "iPhone 16 Pro Max")
        self.assertEqual((code, out), (0, "iPhone 16 Pro Max"))

    def test_matches_names_exactly(self):
        listing = simctl("iPhone 16 Pro")
        code, out = select(listing, "iPhone 16 Pro Max")
        self.assertEqual((code, out), (1, ""))

    def test_no_devices_at_all(self):
        code, out = select(json.dumps({"devices": {}}), "iPhone 16 Pro Max")
        self.assertEqual((code, out), (1, ""))


if __name__ == "__main__":
    unittest.main()
