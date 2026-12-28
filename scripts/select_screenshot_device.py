#!/usr/bin/env python3
"""Print the first candidate simulator name that is installed.

Reads `xcrun simctl list devices available -j` JSON on stdin and prints the
first name from the argument list that has an available device. Exits 1 when
none is installed, so the caller can ask for an explicit override.
"""
import json
import sys


def installed_names(simctl_json):
    names = set()
    for devices in json.loads(simctl_json).get("devices", {}).values():
        for device in devices:
            if device.get("isAvailable", True):
                names.add(device.get("name"))
    return names


def main(argv, stdin):
    installed = installed_names(stdin.read())
    for candidate in argv:
        if candidate in installed:
            print(candidate)
            return 0
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], sys.stdin))
