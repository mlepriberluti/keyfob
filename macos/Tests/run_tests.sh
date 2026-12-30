#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="$SCRIPT_DIR/../Sources/KeyfobApp"
TMP_BIN="$(mktemp "${TMPDIR:-/tmp}/keyfob_tests.XXXXXX")"
trap 'rm -f "$TMP_BIN"' EXIT

SDK_PATH="$(xcrun --show-sdk-path)"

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
    -o "$TMP_BIN"

"$TMP_BIN"
