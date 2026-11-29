#!/bin/bash
# Installs the widget for the current user and starts it as a LaunchAgent.
set -euo pipefail
cd "$(dirname "$0")"

LABEL="com.winson.serverhealth"
DEST="$HOME/Applications/ServerHealth.app"
AGENTS="$HOME/Library/LaunchAgents"
PLIST="$AGENTS/$LABEL.plist"
LOG="$HOME/Library/Logs/ServerHealth.log"

./build.sh

mkdir -p "$HOME/Applications" "$AGENTS" "$HOME/Library/Logs"
rm -rf "$DEST"
cp -R dist/ServerHealth.app "$DEST"

cat > "$PLIST" <<PLIST_END
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$DEST/Contents/MacOS/ServerHealth</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>ThrottleInterval</key>
	<integer>10</integer>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>StandardOutPath</key>
	<string>$LOG</string>
	<key>StandardErrorPath</key>
	<string>$LOG</string>
</dict>
</plist>
PLIST_END

launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
# A bootout right after a running job exits can leave the domain busy for a moment.
for attempt in 1 2 3 4 5; do
	launchctl bootstrap "gui/$UID" "$PLIST" 2>/dev/null && break
	sleep 1
done
if ! launchctl print "gui/$UID/$LABEL" >/dev/null 2>&1; then
	echo "failed to load $LABEL; run: launchctl bootstrap gui/$UID $PLIST" >&2
	exit 1
fi

cat <<DONE
Installed $DEST and started it as $LABEL.

The card sits on the desktop, bottom-right. Drag it to move it; the position sticks.
Quit or restart it from the server.rack icon in the menu bar.

To uninstall:
  launchctl bootout gui/\$UID/$LABEL
  rm -f "$PLIST"
  rm -rf "$DEST"
DONE
