#!/bin/bash
# Generates and loads the two launchd jobs that drive run.sh on a schedule:
#   - entry: once at 6:35am Pacific, Mon-Fri (5 min after regular open)
#   - exit:  every 15 minutes; run.sh itself no-ops outside ~6:30am-1:00pm PT
#
# Run this once, from this repo, on the Mac that will stay on:
#   bash bot/install-launchd.sh
#
# To remove later: bash bot/uninstall-launchd.sh
set -euo pipefail

BOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
LABEL_PREFIX="com.$(whoami).robinhood-trading"
PLIST_DIR="$HOME/Library/LaunchAgents"
mkdir -p "$PLIST_DIR"

ENTRY_LABEL="$LABEL_PREFIX.entry"
EXIT_LABEL="$LABEL_PREFIX.exit"
ENTRY_PLIST="$PLIST_DIR/$ENTRY_LABEL.plist"
EXIT_PLIST="$PLIST_DIR/$EXIT_LABEL.plist"

cat > "$ENTRY_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$ENTRY_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$BOT_DIR/run.sh</string>
    <string>entry</string>
  </array>
  <key>StartCalendarInterval</key>
  <array>
    <dict><key>Weekday</key><integer>1</integer><key>Hour</key><integer>6</integer><key>Minute</key><integer>35</integer></dict>
    <dict><key>Weekday</key><integer>2</integer><key>Hour</key><integer>6</integer><key>Minute</key><integer>35</integer></dict>
    <dict><key>Weekday</key><integer>3</integer><key>Hour</key><integer>6</integer><key>Minute</key><integer>35</integer></dict>
    <dict><key>Weekday</key><integer>4</integer><key>Hour</key><integer>6</integer><key>Minute</key><integer>35</integer></dict>
    <dict><key>Weekday</key><integer>5</integer><key>Hour</key><integer>6</integer><key>Minute</key><integer>35</integer></dict>
  </array>
  <key>StandardOutPath</key><string>$BOT_DIR/logs/launchd-entry.out</string>
  <key>StandardErrorPath</key><string>$BOT_DIR/logs/launchd-entry.err</string>
</dict>
</plist>
PLIST

cat > "$EXIT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$EXIT_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$BOT_DIR/run.sh</string>
    <string>exit</string>
  </array>
  <key>StartInterval</key><integer>900</integer>
  <key>StandardOutPath</key><string>$BOT_DIR/logs/launchd-exit.out</string>
  <key>StandardErrorPath</key><string>$BOT_DIR/logs/launchd-exit.err</string>
</dict>
</plist>
PLIST

mkdir -p "$BOT_DIR/logs"

launchctl unload "$ENTRY_PLIST" 2>/dev/null || true
launchctl unload "$EXIT_PLIST" 2>/dev/null || true
launchctl load "$ENTRY_PLIST"
launchctl load "$EXIT_PLIST"

echo "Installed and loaded:"
echo "  $ENTRY_PLIST  (entry: 6:35am PT Mon-Fri)"
echo "  $EXIT_PLIST   (exit: every 15 min; run.sh self-limits to market hours)"
echo
echo "Check status:   launchctl list | grep robinhood-trading"
echo "Watch logs:     tail -f $BOT_DIR/logs/$(date '+%Y-%m-%d').log"
echo "Remove later:   bash $BOT_DIR/uninstall-launchd.sh"
