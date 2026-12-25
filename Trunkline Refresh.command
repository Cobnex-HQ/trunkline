#!/bin/zsh
set -eu
cd "${0:A:h}"
tool=(/usr/bin/python3 Scripts/refresh_ios.py)
"${tool[@]}" status
choice=$(/usr/bin/osascript <<'APPLESCRIPT'
set selection to choose from list {"Enable for iPad", "Enable for iPhone", "Enable for both", "Check due devices now", "Disable background refresh"} with title "Trunkline Refresh" with prompt "Enable saves a local project snapshot and starts hourly checks. It updates the selected development apps in place when due. Keep your Mac signed in and your devices nearby." OK button name "Continue" cancel button name "Close"
if selection is false then return "Close"
return item 1 of selection
APPLESCRIPT
)
case "$choice" in
  'Enable for iPad') "${tool[@]}" enable --devices iPad ;;
  'Enable for iPhone') "${tool[@]}" enable --devices iPhone ;;
  'Enable for both') "${tool[@]}" enable --devices iPad iPhone ;;
  'Check due devices now') "${tool[@]}" run ;;
  'Disable background refresh') "${tool[@]}" disable ;;
esac
