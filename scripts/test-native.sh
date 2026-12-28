#!/bin/bash
# Local unit-test entry point. Never uploads, erases or signs out a simulator.
set -euo pipefail
usage() {
    cat <<'EOF'
Usage: scripts/test-native.sh [--ios|--macos|--all] [--simulator-id UDID]
                             [--only-testing TARGET/SUITE[/TEST]] [--project-ready]
Default: both complete unit-test bundles. Focused tests require one platform.
--project-ready skips XcodeGen when the caller has already generated the project.
EOF
}
IOS=false
MACOS=false
FOCUS=""
SIMULATOR=""
PROJECT_READY=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ios) IOS=true; shift ;;
        --macos) MACOS=true; shift ;;
        --all) IOS=true; MACOS=true; shift ;;
        --only-testing|--simulator-id)
            [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || { usage >&2; exit 2; }
            if [[ "$1" == --only-testing ]]; then FOCUS="$2"; else SIMULATOR="$2"; fi
            shift 2 ;;
        --project-ready) PROJECT_READY=true; shift ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
if ! $IOS && ! $MACOS; then IOS=true; MACOS=true; fi
if [[ -n "$SIMULATOR" ]] && ! $IOS; then
    echo "A simulator ID requires iOS tests." >&2; exit 2
fi
if [[ -n "$FOCUS" ]]; then
    if $IOS && ! $MACOS && [[ "${FOCUS}" == BookLoomTests_iOS/* ]]; then :
    elif $MACOS && ! $IOS && [[ "${FOCUS}" == BookLoomTests_macOS/* ]]; then :
    else echo "Focused tests require one platform and its unit-test bundle." >&2; exit 2
    fi
fi

cd "$(dirname "$0")/.."
PROJECT="$PWD/BookLoom.xcodeproj"

# The helper is optional for contributors, but an explicit invalid override is
# an error rather than a silent escape from the host's native admission lane.
HELPER="${SLASHDO_NATIVE_XCODE:-}"
if [[ -n "$HELPER" ]]; then
    [[ -f "$HELPER" && -r "$HELPER" ]] || { echo "Invalid SLASHDO_NATIVE_XCODE helper path." >&2; exit 2; }
else
    for candidate in "$HOME/.codex/skills/do-pr/lib/native-xcode.sh" \
        "$HOME/.claude/lib/native-xcode.sh" "$HOME/.config/opencode/lib/native-xcode.sh"; do
        if [[ -f "$candidate" && -r "$candidate" ]]; then HELPER="$candidate"; break; fi
    done
fi
if [[ -n "$HELPER" ]]; then
    RUNNER=(bash "$HELPER")
else
    echo "Warning: slashdo native lane unavailable; running serial local tests without a host-wide lock. A simulator may remain booted." >&2
    RUNNER=(xcodebuild)
fi

if ! $PROJECT_READY; then xcodegen generate; fi

if $IOS; then
    SIMULATOR="${SIMULATOR:-${BOOKLOOM_TEST_SIMULATOR_ID:-}}"
    # Resolve one concrete iPhone UDID. Prefer a shutdown stock-name device;
    # never automatically select a renamed test/personal device.
    UDID="$(xcrun simctl list devices available -j | python3 -c '
import json, re, sys
requested = sys.argv[1]
preferred = ["iPhone 17 Pro", "iPhone 17", "iPhone 16 Pro", "iPhone 16", "iPhone 15"]
devices = []
for runtime, entries in json.load(sys.stdin).get("devices", {}).items():
    if not runtime.startswith("com.apple.CoreSimulator.SimRuntime.iOS-"):
        continue
    try:
        version = tuple(map(int, runtime.rsplit(".iOS-", 1)[1].split("-")))
    except (IndexError, ValueError):
        continue
    for d in entries:
        if not d.get("isAvailable") or d.get("state") not in ("Shutdown", "Booted"):
            continue
        name = d.get("name", "")
        # Simulator inventory supplies deviceTypeIdentifier on recent Xcode.
        device_type = d.get("deviceTypeIdentifier", "")
        iphone = device_type.startswith("com.apple.CoreSimulator.SimDeviceType.iPhone-")
        stock_name = iphone and re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-") == device_type.rsplit(".", 1)[-1].lower()
        if requested:
            if d.get("udid") == requested and (iphone or (not device_type and name.startswith("iPhone "))):
                print(requested); sys.exit(0)
        elif stock_name or (not device_type and name in preferred):
            # A matching stock display name is the default. Explicit selection
            # remains available for custom names and unusual installed devices.
            rank = preferred.index(name) if name in preferred else len(preferred)
            devices.append((d.get("state") != "Shutdown", rank, tuple(-n for n in version), d["udid"]))
if not requested and devices:
    print(min(devices)[-1]); sys.exit(0)
sys.exit("No available matching iPhone simulator; specify --simulator-id UDID or install an iOS runtime.")
' "$SIMULATOR")"
    "${RUNNER[@]}" test \
        -project "$PROJECT" -scheme BookLoom_iOS \
        "-only-testing:${FOCUS:-BookLoomTests_iOS}" \
        -destination "platform=iOS Simulator,id=$UDID" \
        -configuration Debug -derivedDataPath "$PWD/.build/TestDerivedData/ios" \
        -jobs 3 -parallel-testing-enabled NO \
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO -quiet
fi
if $MACOS; then
    "${RUNNER[@]}" test \
        -project "$PROJECT" -scheme BookLoom_macOS \
        "-only-testing:${FOCUS:-BookLoomTests_macOS}" \
        -destination "platform=macOS" \
        -configuration Debug -derivedDataPath "$PWD/.build/TestDerivedData/macos" \
        -jobs 3 -parallel-testing-enabled NO \
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO -quiet
fi
