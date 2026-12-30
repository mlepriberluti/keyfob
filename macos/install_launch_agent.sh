#!/bin/bash
#
# Install or remove the LaunchAgent that starts Keyfob at login.
#
set -euo pipefail

LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
LABEL="io.github.mlepriberluti.keyfob"
DEST_PLIST="$LAUNCH_AGENTS_DIR/$LABEL.plist"
LOG_DIR="$HOME/Library/Logs/Keyfob"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ -d "/Applications/Keyfob.app" ]; then
    APP_PATH="/Applications/Keyfob.app"
elif [ -d "$SCRIPT_DIR/Keyfob.app" ]; then
    APP_PATH="$SCRIPT_DIR/Keyfob.app"
else
    APP_PATH=""
fi

uninstall() {
    echo "Removing Keyfob LaunchAgent..."
    launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
    rm -f "$DEST_PLIST"
    echo "Done. Keyfob will no longer start at login."
}

if [ "${1:-}" = "--uninstall" ] || [ "${1:-}" = "-u" ]; then
    uninstall
    exit 0
fi

if [ -z "$APP_PATH" ]; then
    echo "error: Keyfob.app not found in /Applications or beside this script." >&2
    echo "Run ./macos/build.sh first." >&2
    exit 1
fi

echo "Installing Keyfob LaunchAgent for $APP_PATH"
mkdir -p "$LAUNCH_AGENTS_DIR" "$LOG_DIR"

TMP_PLIST="$(mktemp "${TMPDIR:-/tmp}/keyfob.plist.XXXXXX")"
trap 'rm -f "$TMP_PLIST"' EXIT

cat > "$TMP_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/open</string>
        <string>-a</string>
        <string>$APP_PATH</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>StandardOutPath</key>
    <string>$LOG_DIR/launchagent.out.log</string>
    <key>StandardErrorPath</key>
    <string>$LOG_DIR/launchagent.err.log</string>
</dict>
</plist>
EOF

plutil -lint "$TMP_PLIST" >/dev/null
mv "$TMP_PLIST" "$DEST_PLIST"
trap - EXIT
chmod 644 "$DEST_PLIST"

launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$UID" "$DEST_PLIST"

echo "Installed. Keyfob will start automatically at login."
echo "  Logs:      $LOG_DIR"
echo "  Uninstall: $0 --uninstall"
