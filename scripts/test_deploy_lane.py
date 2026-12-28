"""Mock the actual local archive/export blocks, never contact Apple or Xcode."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
DEPLOY = (ROOT / "deploy.sh").read_text()
RUNNER = ROOT / "scripts/native-xcode-runner.sh"


def action_block(platform, stop_before):
    # Use the real deploy blocks up to package verification/upload. Close the
    # original platform condition for this isolated shell fixture.
    start = DEPLOY.index(f"# --- {platform} ---")
    end = DEPLOY.index(stop_before, start)
    return DEPLOY[start:end] + "fi\n"


class DeployLaneTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.home = root / "home"
        self.home.mkdir()
        self.bin = root / "bin"
        self.bin.mkdir()
        self.log = root / "calls.jsonl"
        self.build = root / "checkout space" / "build"
        self.key = root / "fake key.p8"
        self.key.write_text("synthetic only")
        self.helper = root / "optional helper.sh"
        self.helper.write_text('''#!/bin/bash
python3 - "$@" <<'PYHELPER'
import json, os, sys
with open(os.environ["MOCK_LOG"], "a") as output:
    print(json.dumps(["helper", *sys.argv[1:]]), file=output)
PYHELPER
exec xcodebuild "$@"
''')
        xcodebuild = self.bin / "xcodebuild"
        xcodebuild.write_text('''#!/usr/bin/env python3
import json, os, sys
with open(os.environ["MOCK_LOG"], "a") as output:
    print(json.dumps(["xcodebuild", *sys.argv[1:]]), file=output)
if sys.argv[1] == os.environ.get("FAIL_ACTION"):
    sys.exit(7)
''')
        xcodebuild.chmod(0o755)
        self.env = {
            **os.environ, "HOME": str(self.home),
            "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
            "MOCK_LOG": str(self.log), "BUILD_DIR": str(self.build),
            "SCRIPT_DIR": str(self.build.parent),
            "APP_NAME": "BookLoom", "PROJECT": "BookLoom.xcodeproj",
            "SCHEME_IOS": "BookLoom_iOS", "SCHEME_MACOS": "BookLoom_macOS",
            "KEY_PATH": str(self.key), "APPSTORE_API_KEY_ID": "SYNTHETIC_ID",
            "APPSTORE_ISSUER_ID": "SYNTHETIC_ISSUER",
            "EXPORT_PLIST": str(self.build / "exportOptions.plist"),
            "BUILD_IOS": "true", "BUILD_MACOS": "true", "FAIL_ACTION": "",
        }
        self.env.pop("SLASHDO_NATIVE_XCODE", None)

    def run_blocks(self, **overrides):
        script = """
set -euo pipefail
source "$1"
resolve_native_xcode_runner
verify_app_entitlements() {
    python3 - "$@" <<'PYVERIFY'
import json, os, sys
with open(os.environ["MOCK_LOG"], "a") as output:
    print(json.dumps(["verify_app_entitlements", *sys.argv[1:]]), file=output)
PYVERIFY
}
"""
        script += action_block("iOS", '    IPA_PATH=')
        script += action_block("macOS", '    PKG_PATH=')
        return subprocess.run(["bash", "-c", script, "fixture", str(RUNNER)],
                              env={**self.env, **overrides},
                              capture_output=True, text=True, timeout=10)

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def expected_archive(self, platform):
        return [
            "archive", "-project", "BookLoom.xcodeproj",
            "-scheme", "BookLoom_" + platform, "-configuration", "Release",
            "-destination", "generic/platform=" + platform,
            "-archivePath", str(self.build / f"BookLoom_{platform}.xcarchive"),
            "-derivedDataPath", str(self.build.parent / ".build/ArchiveDerivedData" / platform.lower()),
            "-jobs", "3", *self.expected_auth(),
        ]

    def expected_auth(self):
        return ["-allowProvisioningUpdates", "-authenticationKeyPath", str(self.key),
                "-authenticationKeyID", "SYNTHETIC_ID",
                "-authenticationKeyIssuerID", "SYNTHETIC_ISSUER", "-quiet"]

    def expected_export(self, platform):
        return ["-exportArchive", "-archivePath", str(self.build / f"BookLoom_{platform}.xcarchive"),
                "-exportOptionsPlist", str(self.build / "exportOptions.plist"),
                "-exportPath", str(self.build / ("export_" + platform.lower())),
                *self.expected_auth()]

    def expected_commands(self, with_helper, platforms=("iOS", "macOS")):
        calls = []
        for platform in platforms:
            for action in (self.expected_archive(platform), self.expected_export(platform)):
                if platform == "macOS" and action[0] == "-exportArchive":
                    calls.append(["verify_app_entitlements", "macOS",
                                  str(self.build / "BookLoom_macOS.xcarchive/Products/Applications/BookLoom.app")])
                if with_helper:
                    calls.append(["helper", *action])
                calls.append(["xcodebuild", *action])
        return calls

    def test_both_platforms_each_action_uses_one_helper_with_exact_signing_flags(self):
        result = self.run_blocks(SLASHDO_NATIVE_XCODE=str(self.helper))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("without a host-wide lock", result.stderr)
        self.assertEqual(self.calls(), self.expected_commands(True))

    def test_direct_fallback_preserves_platform_flags_and_bounds_archive_jobs(self):
        result = self.run_blocks(BUILD_MACOS="false")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("without a host-wide lock", result.stderr)
        self.assertEqual(self.calls(), self.expected_commands(False, ("iOS",)))

    def test_autodiscovered_helper_mac_only_preserves_verification_order(self):
        installed = self.home / ".codex/skills/do-pr/lib/native-xcode.sh"
        installed.parent.mkdir(parents=True)
        installed.write_bytes(self.helper.read_bytes())
        result = self.run_blocks(BUILD_IOS="false")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), self.expected_commands(True, ("macOS",)))

    def test_invalid_explicit_helper_fails_without_any_release_action(self):
        installed = self.home / ".claude/lib/native-xcode.sh"
        installed.parent.mkdir(parents=True)
        installed.write_bytes(self.helper.read_bytes())
        result = self.run_blocks(SLASHDO_NATIVE_XCODE=str(self.home / "missing"))
        self.assertEqual(result.returncode, 2)
        self.assertEqual(self.calls(), [])

    def test_archive_failure_never_exports_or_starts_next_platform(self):
        result = self.run_blocks(SLASHDO_NATIVE_XCODE=str(self.helper), FAIL_ACTION="archive")
        self.assertEqual(result.returncode, 7)
        self.assertEqual(self.calls(), [["helper", *self.expected_archive("iOS")],
                                        ["xcodebuild", *self.expected_archive("iOS")]])

    def test_export_failure_never_starts_next_platform_or_falls_back(self):
        result = self.run_blocks(SLASHDO_NATIVE_XCODE=str(self.helper), FAIL_ACTION="-exportArchive")
        self.assertEqual(result.returncode, 7)
        self.assertEqual(self.calls(), self.expected_commands(True, ("iOS",)))

    def test_actual_deploy_resolves_runner_before_signing_and_keeps_full_test_gate(self):
        self.assertLess(DEPLOY.index("resolve_native_xcode_runner"),
                        DEPLOY.index("for name in TEAM_ID"))
        self.assertLess(DEPLOY.index("if ! $SKIP_TESTS; then"),
                        DEPLOY.index("# --- iOS ---"))
        for flag in ("--all", "--ios", "--macos"):
            self.assertIn(f'./scripts/test-native.sh {flag} --project-ready', DEPLOY)
        self.assertEqual(DEPLOY.count('"${NATIVE_XCODE_RUNNER[@]}" archive'), 2)
        self.assertEqual(DEPLOY.count('"${NATIVE_XCODE_RUNNER[@]}" -exportArchive'), 2)
        self.assertNotIn("xcodebuild archive \\", DEPLOY)
        self.assertNotIn("xcodebuild -exportArchive \\", DEPLOY)


if __name__ == "__main__":
    unittest.main()
