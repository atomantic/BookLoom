"""Portable test-native.sh contract tests. All Xcode/simulator commands are mocked."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("test-native.sh")
UDID_SHUTDOWN = "11111111-1111-1111-1111-111111111111"
UDID_BOOTED = "22222222-2222-2222-2222-222222222222"
UDID_CUSTOM = "33333333-3333-3333-3333-333333333333"


def device(name, udid, state="Shutdown", available=True):
    return {
        "name": name, "udid": udid, "state": state, "isAvailable": available,
        "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
    }


class NativeScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / "checkout with spaces"
        self.root.mkdir()
        (self.root / "scripts").mkdir()
        shutil.copy(SCRIPT, self.root / "scripts" / "test-native.sh")
        shutil.copy(SCRIPT.with_name("native-xcode-runner.sh"), self.root / "scripts" / "native-xcode-runner.sh")
        self.home = Path(self.tmp.name) / "home"
        self.home.mkdir()
        self.bin = Path(self.tmp.name) / "bin"
        self.bin.mkdir()
        self.log = Path(self.tmp.name) / "calls.jsonl"
        self.inventory = Path(self.tmp.name) / "inventory.json"
        self.write_inventory([
            device("iPhone 17 Pro", UDID_BOOTED, "Booted"),
            device("iPhone 17 Pro", UDID_SHUTDOWN),
            device("iPhone My Custom Test", UDID_CUSTOM),
        ])
        mock = '''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
name = Path(sys.argv[0]).name
with open(os.environ["MOCK_LOG"], "a") as f:
    print(json.dumps([name, *sys.argv[1:]]), file=f)
if name == "xcrun":
    assert sys.argv[1:] == ["simctl", "list", "devices", "available", "-j"]
    print(Path(os.environ["MOCK_INVENTORY"]).read_text())
if name == "xcodebuild":
    sys.exit(int(os.environ.get("MOCK_XCODE_EXIT", "0")))
'''
        for command in ("xcrun", "xcodegen", "xcodebuild"):
            path = self.bin / command
            path.write_text(mock)
            path.chmod(0o755)
        self.env = {
            **os.environ, "HOME": str(self.home),
            "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
            "MOCK_LOG": str(self.log), "MOCK_INVENTORY": str(self.inventory),
        }
        self.env.pop("SLASHDO_NATIVE_XCODE", None)
        self.env.pop("BOOKLOOM_TEST_SIMULATOR_ID", None)

    def write_inventory(self, devices):
        self.inventory.write_text(json.dumps({"devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-27-2": devices,
        }}))

    def invoke(self, *args, **overrides):
        return subprocess.run(
            ["bash", str(self.root / "scripts/test-native.sh"), *args],
            cwd=self.tmp.name, env={**self.env, **overrides},
            capture_output=True, text=True, timeout=10,
        )

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def builds(self):
        return [call for call in self.calls() if call[0] == "xcodebuild"]

    def helper(self, path):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('#!/bin/bash\necho "mock shared lane" >&2\nexec xcodebuild "$@"\n')
        return path

    def assert_test(self, call, platform, selector, destination):
        self.assertEqual(call[1], "test")
        self.assertIn("-only-testing:" + selector, call)
        self.assertEqual(call[call.index("-scheme") + 1], "BookLoom_" + platform)
        self.assertEqual(call[call.index("-destination") + 1], destination)
        self.assertEqual(call[call.index("-derivedDataPath") + 1], str(self.root / ".build/TestDerivedData" / platform.lower()))
        self.assertEqual(call[call.index("-jobs") + 1], "3")
        self.assertEqual(call[call.index("-parallel-testing-enabled") + 1], "NO")
        self.assertIn("CODE_SIGNING_ALLOWED=NO", call)
        self.assertIn("CODE_SIGNING_REQUIRED=NO", call)

    def test_full_gate_fallback_exact_targets_serial_and_shutdown_preference(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("without a host-wide lock", result.stderr)
        self.assertEqual([c[0] for c in self.calls()], ["xcodegen", "xcrun", "xcodebuild", "xcodebuild"])
        ios, mac = self.builds()
        self.assert_test(ios, "iOS", "BookLoomTests_iOS", f"platform=iOS Simulator,id={UDID_SHUTDOWN}")
        self.assert_test(mac, "macOS", "BookLoomTests_macOS", "platform=macOS")

    def test_explicit_helper_preserves_full_gate(self):
        helper = self.helper(self.home / "override with spaces.sh")
        result = self.invoke("--all", "--project-ready", SLASHDO_NATIVE_XCODE=str(helper))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr.count("mock shared lane"), 2)
        self.assertNotIn("without a host-wide lock", result.stderr)
        self.assertEqual([c[0] for c in self.calls()], ["xcrun", "xcodebuild", "xcodebuild"])

    def test_autodiscovery_uses_installed_helper(self):
        self.helper(self.home / ".codex/skills/do-pr/lib/native-xcode.sh")
        result = self.invoke("--macos")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("mock shared lane", result.stderr)
        self.assertEqual([c[0] for c in self.calls()], ["xcodegen", "xcodebuild"])

    def test_bad_explicit_helper_does_not_fall_back_even_when_installed(self):
        self.helper(self.home / ".claude/lib/native-xcode.sh")
        result = self.invoke("--macos", SLASHDO_NATIVE_XCODE=str(self.home / "missing"))
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.calls(), [])

    def test_focused_only_one_platform_and_exact_selector(self):
        result = self.invoke("--ios", "--only-testing", "BookLoomTests_iOS/ReadingTests/testOne", "--simulator-id", UDID_CUSTOM)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_test(self.builds()[0], "iOS", "BookLoomTests_iOS/ReadingTests/testOne", f"platform=iOS Simulator,id={UDID_CUSTOM}")
        self.assertEqual(len(self.builds()), 1)

    def test_deployment_environment_selects_explicit_simulator(self):
        result = self.invoke("--ios", "--project-ready", BOOKLOOM_TEST_SIMULATOR_ID=UDID_CUSTOM)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([c[0] for c in self.calls()], ["xcrun", "xcodebuild"])
        self.assertIn(f"platform=iOS Simulator,id={UDID_CUSTOM}", self.builds()[0])
        self.assertIn("-only-testing:BookLoomTests_iOS", self.builds()[0])

    def test_helper_failure_propagates_without_second_platform(self):
        helper = self.helper(self.home / "failing helper.sh")
        result = self.invoke(SLASHDO_NATIVE_XCODE=str(helper), MOCK_XCODE_EXIT="64")
        self.assertEqual(result.returncode, 64)
        self.assertEqual(len(self.builds()), 1)

    def test_booted_device_preserved_in_fallback(self):
        self.write_inventory([device("iPhone 17 Pro", UDID_BOOTED, "Booted")])
        result = self.invoke("--ios")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([c[0] for c in self.calls()], ["xcodegen", "xcrun", "xcodebuild"])
        self.assertIn(f"platform=iOS Simulator,id={UDID_BOOTED}", self.builds()[0])

    def test_no_matching_stock_device_fails_without_native_tests(self):
        self.write_inventory([device("iPhone Custom User", UDID_CUSTOM), device("iPhone 17 Pro", UDID_SHUTDOWN, available=False)])
        result = self.invoke("--ios")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("No available matching", result.stderr)
        self.assertEqual(self.builds(), [])

    def test_failure_does_not_run_next_platform(self):
        result = self.invoke(MOCK_XCODE_EXIT="7")
        self.assertEqual(result.returncode, 7)
        self.assertEqual(len(self.builds()), 1)

    def test_invalid_focus_or_simulator_platform_rejected(self):
        for args in (
            ("--only-testing", "BookLoomTests_iOS/Suite"),
            ("--macos", "--only-testing", "BookLoomTests_iOS/Suite"),
            ("--ios", "--only-testing", "BookLoomUITests/Suite"),
            ("--macos", "--simulator-id", UDID_BOOTED),
        ):
            with self.subTest(args=args):
                self.assertNotEqual(self.invoke(*args).returncode, 0)
        self.assertEqual(self.calls(), [])


if __name__ == "__main__":
    unittest.main()
