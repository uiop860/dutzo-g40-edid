#!/usr/bin/env bash
set -euo pipefail

LABEL="com.oliverstaehr.dutzo-g40-edid"
INSTALL_DIR="$HOME/.local/share/dutzo-g40-edid"
AGENT_PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG_FILE="$HOME/Library/Logs/dutzo-g40-edid.log"
OVERRIDE_SRC="build/DisplayProductID-120"
OVERRIDE_DEST="/Library/Displays/Contents/Resources/Overrides/DisplayVendorID-e66/DisplayProductID-120"
GUI_DOMAIN="gui/$(id -u)"

mkdir -p "$INSTALL_DIR" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"

install -m 755 build/g40-edid "$INSTALL_DIR/g40-edid"
install -m 644 build/patched_edid.bin "$INSTALL_DIR/patched_edid.bin"

cat > "$AGENT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$INSTALL_DIR/g40-edid</string>
		<string>watch</string>
		<string>$INSTALL_DIR/patched_edid.bin</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>StandardOutPath</key>
	<string>$LOG_FILE</string>
	<key>StandardErrorPath</key>
	<string>$LOG_FILE</string>
</dict>
</plist>
EOF

plutil -lint "$AGENT_PLIST" >/dev/null

if launchctl bootout "$GUI_DOMAIN/$LABEL" 2>/dev/null; then
  sleep 0.5
fi
launchctl bootstrap "$GUI_DOMAIN" "$AGENT_PLIST"

echo "Installed and started LaunchAgent: $LABEL"
echo "  Binary: $INSTALL_DIR/g40-edid"
echo "  EDID:   $INSTALL_DIR/patched_edid.bin"
echo "  Log:    $LOG_FILE"

if [ -f "$OVERRIDE_DEST" ] && cmp -s "$OVERRIDE_SRC" "$OVERRIDE_DEST"; then
  echo "System display override plist is already up to date."
elif sudo -n true 2>/dev/null; then
  echo "Updating system display override plist at $OVERRIDE_DEST..."
  sudo mkdir -p "$(dirname "$OVERRIDE_DEST")"
  sudo install -o root -g wheel -m 644 "$OVERRIDE_SRC" "$OVERRIDE_DEST"
  plutil -lint "$OVERRIDE_DEST" >/dev/null
  echo "Updated $OVERRIDE_DEST (reboot or replug monitor if you changed scale-resolutions)."
else
  echo "Note: $OVERRIDE_DEST differs from $OVERRIDE_SRC (run 'mise run install-override' if you changed scale-resolutions)."
fi
