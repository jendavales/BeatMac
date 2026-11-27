#!/bin/bash
# Installs / removes the SlapBack sensor helper as a launchd daemon (runs as root).
#   sudo helper.sh install /path/to/slapd
#   sudo helper.sh uninstall
set -euo pipefail

LABEL="local.slapback.slapd"
DEST="/Library/PrivilegedHelperTools/$LABEL"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
LOG="/var/log/$LABEL.log"

if [[ $EUID -ne 0 ]]; then echo "run with sudo" >&2; exit 1; fi

case "${1:-}" in
  install)
    SRC="${2:?path to slapd binary}"
    launchctl bootout "system/$LABEL" 2>/dev/null || true
    mkdir -p /Library/PrivilegedHelperTools
    install -o root -g wheel -m 755 "$SRC" "$DEST"
    cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$DEST</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>15</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
EOF
    chown root:wheel "$PLIST"
    chmod 644 "$PLIST"
    launchctl bootstrap system "$PLIST"
    echo "installed $LABEL"
    ;;
  uninstall)
    launchctl bootout "system/$LABEL" 2>/dev/null || true
    rm -f "$PLIST" "$DEST"
    echo "removed $LABEL"
    ;;
  *)
    echo "usage: $0 install <slapd> | uninstall" >&2; exit 64 ;;
esac
