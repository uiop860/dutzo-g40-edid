#!/usr/bin/env bash
set -euo pipefail

LABEL="com.oliverstaehr.dutzo-g40-edid"
INSTALL_DIR="$HOME/.local/share/dutzo-g40-edid"
AGENT_PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
GUI_DOMAIN="gui/$(id -u)"

launchctl bootout "$GUI_DOMAIN/$LABEL" 2>/dev/null || true

if [ -x "$INSTALL_DIR/g40-edid" ]; then
  "$INSTALL_DIR/g40-edid" reset || true
fi

rm -f "$AGENT_PLIST"
rm -rf "$INSTALL_DIR"

echo "Removed LaunchAgent ($LABEL) and $INSTALL_DIR."
echo "If you also want to remove the custom scale-resolutions override, run:"
echo "  sudo rm -f /Library/Displays/Contents/Resources/Overrides/DisplayVendorID-e66/DisplayProductID-120"
