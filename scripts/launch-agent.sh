#!/bin/bash
# Keeps Headroom running under launchd: the LaunchAgent starts it at login and starts it again within 10 seconds
# whenever it quits or crashes, so the record has no gaps that nobody chose.
#
#   scripts/launch-agent.sh install     write ~/Library/LaunchAgents/com.kevinliu.headroom.plist and load it
#   scripts/launch-agent.sh uninstall   unload it and delete the plist; Headroom then stays quit when quit
#   scripts/launch-agent.sh plist       print the plist without installing anything
#
# HEADROOM_AGENT_LABEL and HEADROOM_APP change the label and the app it runs, and HEADROOM_HOME, when set, is passed
# to the app, so a test agent can run a build against a scratch folder.
set -euo pipefail

LABEL="${HEADROOM_AGENT_LABEL:-com.kevinliu.headroom}"
APP="${HEADROOM_APP:-$HOME/Applications/Headroom.app}"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

plist() {
  local env=""
  if [ -n "${HEADROOM_HOME:-}" ]; then
    env="  <key>EnvironmentVariables</key><dict><key>HEADROOM_HOME</key><string>${HEADROOM_HOME}</string></dict>"
  fi
  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${APP}/Contents/MacOS/Headroom</string>
    <string>--agent</string>
  </array>
${env}
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST
}

case "${1:-}" in
  plist)
    plist
    ;;
  install)
    [ -x "$APP/Contents/MacOS/Headroom" ] || { echo "no app at $APP; run scripts/build-app.sh first" >&2; exit 1; }
    mkdir -p "$HOME/Library/LaunchAgents"
    plist > "$PLIST.new"
    plutil -lint "$PLIST.new" >/dev/null
    mv -f "$PLIST.new" "$PLIST"
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    launchctl bootstrap "$DOMAIN" "$PLIST"
    echo "installed $PLIST and started $LABEL"
    ;;
  uninstall)
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    rm -f "$PLIST"
    echo "removed $LABEL"
    ;;
  *)
    echo "usage: $0 install | uninstall | plist" >&2
    exit 2
    ;;
esac
