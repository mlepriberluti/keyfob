#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="$SCRIPT_DIR/../Sources/KeyfobApp"
TMP_UNIT="$(mktemp "${TMPDIR:-/tmp}/keyfob_unit_tests.XXXXXX")"
TMP_UI="$(mktemp "${TMPDIR:-/tmp}/keyfob_ui_tests.XXXXXX")"
trap 'rm -f "$TMP_UNIT" "$TMP_UI"' EXIT

SDK_PATH="$(xcrun --show-sdk-path)"

# 1. Core unit tests (parser, formatting, redaction, exit codes, menu bar renderer)
swiftc -sdk "$SDK_PATH" \
    -framework Foundation \
    -framework Combine \
    -framework AppKit \
    "$SRC_DIR/KeyfobExit.swift" \
    "$SRC_DIR/LogRedactor.swift" \
    "$SRC_DIR/StatusData.swift" \
    "$SRC_DIR/ConfigManager.swift" \
    "$SRC_DIR/AWSParser.swift" \
    "$SRC_DIR/ProcessRunner.swift" \
    "$SRC_DIR/MenuBarIconRenderer.swift" \
    "$SCRIPT_DIR/KeyfobAppTests.swift" \
    -o "$TMP_UNIT"

"$TMP_UNIT"

# 2. Headless AppKit/SwiftUI layout, scale (250-profile), and edge-case tests
APP_SOURCES=()
for f in "$SRC_DIR"/*.swift; do
    if [ "$(basename "$f")" != "main.swift" ]; then
        APP_SOURCES+=("$f")
    fi
done

swiftc -sdk "$SDK_PATH" \
    -framework Foundation \
    -framework Combine \
    -framework AppKit \
    -framework SwiftUI \
    -framework UserNotifications \
    -framework Network \
    "${APP_SOURCES[@]}" \
    "$SCRIPT_DIR/KeyfobUITests.swift" \
    -o "$TMP_UI"

"$TMP_UI"
