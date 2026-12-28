#!/bin/bash
# Shared discovery for local tests, archives and exports. Source once per
# entrypoint; the selected runner owns each individual Xcode action, never
# the surrounding deploy/test script (which would nest the shared lock).
resolve_native_xcode_runner() {
    local helper="${SLASHDO_NATIVE_XCODE:-}" candidate
    if [[ -n "$helper" ]]; then
        if [[ ! -f "$helper" || ! -r "$helper" ]]; then
            echo "Invalid SLASHDO_NATIVE_XCODE helper path." >&2
            return 2
        fi
    else
        for candidate in "$HOME/.codex/skills/do-pr/lib/native-xcode.sh" \
            "$HOME/.claude/lib/native-xcode.sh" "$HOME/.config/opencode/lib/native-xcode.sh"; do
            if [[ -f "$candidate" && -r "$candidate" ]]; then helper="$candidate"; break; fi
        done
    fi
    if [[ -n "$helper" ]]; then
        NATIVE_XCODE_RUNNER=(bash "$helper")
    else
        echo "Warning: slashdo native lane unavailable; running serial local Xcode actions without a host-wide lock. A simulator may remain booted." >&2
        NATIVE_XCODE_RUNNER=(xcodebuild)
    fi
}
