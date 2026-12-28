#!/bin/bash
#
# take_screenshots.sh - Capture App Store screenshots for iPhone and iPad.
#
# Usage:
#   ./take_screenshots.sh
#   ./take_screenshots.sh --iphone-only
#   ./take_screenshots.sh --ipad-only
#   ./take_screenshots.sh --screen 01_books
#   ./take_screenshots.sh en
#

set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT="$PROJECT_DIR/BookLoom.xcodeproj"
SCHEME="BookLoom_iOS"
SCREENSHOTS_DIR="$PROJECT_DIR/screenshots"
CONFIG_FILE_PROJECT="$PROJECT_DIR/.screenshot_config.json"
CONFIG_FILE_TMP="/tmp/bookloom_screenshot_config.json"
trap 'rm -f "$CONFIG_FILE_PROJECT" "$CONFIG_FILE_TMP"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
DERIVED_DATA="$PROJECT_DIR/.build/DerivedData"

# Preferred simulators per screen class, first installed one wins unless the
# BOOKLOOM_IPHONE_DEVICE / BOOKLOOM_IPAD_DEVICE override is set.
IPHONE_CANDIDATES=("iPhone 18 Pro Max" "iPhone 17 Pro Max" "iPhone 16 Pro Max")
IPAD_CANDIDATES=("iPad Pro 13-inch (M5)" "iPad Pro 13-inch (M4)" "iPad Air 13-inch (M4)")

# Sets DEVICE_SPEC to "Simulator Name|OS version|folder_name|test_method".
device_spec() {
    local name os folder test_method override_var
    local -a candidates
    if [[ "$1" == "iphone" ]]; then
        name="${BOOKLOOM_IPHONE_DEVICE:-}"; os="${BOOKLOOM_IPHONE_OS:-}"
        folder="iphone_6.7"; test_method="testCaptureIPhoneScreenshots"
        override_var="BOOKLOOM_IPHONE_DEVICE"; candidates=("${IPHONE_CANDIDATES[@]}")
    else
        name="${BOOKLOOM_IPAD_DEVICE:-}"; os="${BOOKLOOM_IPAD_OS:-}"
        folder="ipad_13"; test_method="testCaptureIPadScreenshots"
        override_var="BOOKLOOM_IPAD_DEVICE"; candidates=("${IPAD_CANDIDATES[@]}")
    fi
    if [[ -z "$name" ]]; then
        name="$(xcrun simctl list devices available -j | python3 "$PROJECT_DIR/scripts/select_screenshot_device.py" "${candidates[@]}")" || {
            echo "Error: none of these simulators is installed: ${candidates[*]}." >&2
            echo "Create one in Xcode or set $override_var to an installed device." >&2
            exit 1
        }
    fi
    DEVICE_SPEC="$name|$os|$folder|$test_method"
}

ALL_LANGUAGES=("en")

LANGUAGES=()
DEVICES=()
SCREEN=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --iphone-only) device_spec iphone; DEVICES=("$DEVICE_SPEC"); shift ;;
        --ipad-only) device_spec ipad; DEVICES=("$DEVICE_SPEC"); shift ;;
        --screen)
            if [[ $# -lt 2 || "$2" == -* ]]; then
                echo "Error: --screen requires a screen name." >&2
                exit 2
            fi
            SCREEN="$2"
            shift 2
            ;;
        --help|-h)
            echo "Usage: $0 [--iphone-only|--ipad-only] [--screen <name>] [locale ...]"
            echo "Screens: 01_books 02_shelf 03_import 04_current_read 05_polls 06_vote 07_discussions 08_schedule 09_meeting 10_add_book"
            echo "Override devices with BOOKLOOM_IPHONE_DEVICE/BOOKLOOM_IPAD_DEVICE and BOOKLOOM_IPHONE_OS/BOOKLOOM_IPAD_OS."
            exit 0
            ;;
        *) LANGUAGES+=("$1"); shift ;;
    esac
done

[[ ${#LANGUAGES[@]} -eq 0 ]] && LANGUAGES=("${ALL_LANGUAGES[@]}")
if [[ ${#DEVICES[@]} -eq 0 ]]; then
    device_spec iphone; IPHONE_SPEC="$DEVICE_SPEC"
    device_spec ipad; DEVICES=("$IPHONE_SPEC" "$DEVICE_SPEC")
fi

if [[ ! -d "$PROJECT" ]]; then
    if ! command -v xcodegen >/dev/null 2>&1; then
        echo "Error: xcodegen is required to generate $PROJECT." >&2
        exit 1
    fi
    (cd "$PROJECT_DIR" && xcodegen generate >/dev/null)
fi

echo "=========================================="
echo "  BookLoom iOS Screenshot Capture"
echo "=========================================="
echo "  Languages: ${LANGUAGES[*]}"
echo "  Devices:   ${#DEVICES[@]}"
[[ -n "$SCREEN" ]] && echo "  Screen:    $SCREEN"
echo "  Output:    $SCREENSHOTS_DIR/{locale}/{device}/"
echo "=========================================="
echo ""

write_config() {
    local locale="$1"
    local device="$2"
    local output="$3"

    python3 - "$locale" "$device" "$output" "$SCREEN" > "$CONFIG_FILE_PROJECT" <<'PYTHON'
import json
import sys

keys = ("locale", "device", "output_dir", "target_screen")
json.dump(dict(zip(keys, sys.argv[1:])), sys.stdout)
PYTHON
    cp "$CONFIG_FILE_PROJECT" "$CONFIG_FILE_TMP"
}

destination_for() {
    local name="$1"
    local os="$2"
    if [[ -n "$os" ]]; then
        echo "platform=iOS Simulator,name=$name,OS=$os"
    else
        echo "platform=iOS Simulator,name=$name"
    fi
}

FAILED=()

for device_spec in "${DEVICES[@]}"; do
    IFS='|' read -r DEVICE_NAME DEVICE_OS DEVICE_FOLDER TEST_METHOD <<< "$device_spec"
    DESTINATION="$(destination_for "$DEVICE_NAME" "$DEVICE_OS")"

    echo "Building test bundle for $DEVICE_NAME..."
    xcodebuild build-for-testing \
        -project "$PROJECT" \
        -scheme "$SCHEME" \
        -destination "$DESTINATION" \
        -derivedDataPath "$DERIVED_DATA" \
        CODE_SIGNING_ALLOWED=NO \
        -quiet
    echo "Build complete for $DEVICE_NAME"
    echo ""

    for LANG in "${LANGUAGES[@]}"; do
        echo "Capturing $LANG on $DEVICE_NAME..."
        write_config "$LANG" "$DEVICE_FOLDER" "$SCREENSHOTS_DIR"

        if xcodebuild test-without-building \
            -project "$PROJECT" \
            -scheme "$SCHEME" \
            -destination "$DESTINATION" \
            -derivedDataPath "$DERIVED_DATA" \
            -only-testing:"BookLoomUITests_iOS/ScreenshotTests/$TEST_METHOD" \
            CODE_SIGNING_ALLOWED=NO \
            -quiet; then
            echo "  Complete: $LANG / $DEVICE_FOLDER"
        else
            echo "  Failed: $LANG / $DEVICE_FOLDER"
            FAILED+=("$LANG/$DEVICE_FOLDER")
        fi
    done
done

echo ""
echo "=========================================="
echo "  Screenshot Capture Complete"
echo "=========================================="

for LANG in "${LANGUAGES[@]}"; do
    for device_spec in "${DEVICES[@]}"; do
        IFS='|' read -r _ _ DEVICE_FOLDER _ <<< "$device_spec"
        DIR="$SCREENSHOTS_DIR/$LANG/$DEVICE_FOLDER"
        if [[ -d "$DIR" ]]; then
            COUNT=$(find "$DIR" -maxdepth 1 -name "*.png" | wc -l | tr -d ' ')
            echo "  $LANG/$DEVICE_FOLDER: $COUNT screenshots"
        fi
    done
done

if [[ ${#FAILED[@]} -gt 0 ]]; then
    echo ""
    echo "Runs with failures:"
    for failure in "${FAILED[@]}"; do
        echo "  - $failure"
    done
    exit 1
fi

echo ""
echo "Output directory: $SCREENSHOTS_DIR/"
