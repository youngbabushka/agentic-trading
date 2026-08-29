#!/bin/bash
# Unloads and removes the launchd jobs installed by install-launchd.sh.
set -euo pipefail

LABEL_PREFIX="com.$(whoami).robinhood-trading"
PLIST_DIR="$HOME/Library/LaunchAgents"
ENTRY_PLIST="$PLIST_DIR/$LABEL_PREFIX.entry.plist"
EXIT_PLIST="$PLIST_DIR/$LABEL_PREFIX.exit.plist"

launchctl unload "$ENTRY_PLIST" 2>/dev/null || true
launchctl unload "$EXIT_PLIST" 2>/dev/null || true
rm -f "$ENTRY_PLIST" "$EXIT_PLIST"

echo "Unloaded and removed the robinhood-trading launchd jobs."
