#!/bin/sh
# Builds tatami-bar, copies it to ~/.local/bin and loads a launchd agent that starts it at
# login. Optional: tatami works without it. Needs the Swift compiler from the Xcode command
# line tools (xcode-select --install); tatami itself still needs only Zig. No sudo.
#
# Everything that can fail is done before the running bar is stopped. Clicking a
# menu-bar app in the bar uses the Accessibility permission; as for tatami, the binary is
# signed with the identity from scripts/signing.sh so that it keeps it across builds.
set -eu
cd "$(dirname "$0")/.."

label="xyz.gakonst.tatami-bar"
bin="$HOME/.local/bin/tatami-bar"
plist="$HOME/Library/LaunchAgents/$label.plist"
log="$HOME/Library/Logs/tatami-bar.log"
domain="gui/$(id -u)"

if [ "$(id -u)" -eq 0 ]; then
    echo "run this without sudo: the bar runs as you, from your home folder" >&2
    exit 1
fi

mkdir -p zig-out/bin "$(dirname "$bin")" "$(dirname "$plist")" "$(dirname "$log")"
swiftc -O -o zig-out/bin/tatami-bar bar/tatami-bar.swift

cp zig-out/bin/tatami-bar "$bin.new"
if identity="$(sh ./scripts/signing.sh)" &&
    codesign --force --sign "$identity" --identifier "$label" "$bin.new"; then
    echo "signed with: $identity"
else
    echo "not signed: the next build will need the Accessibility permission again"
fi
"$bin.new" check || true

if [ ! -f "$plist" ] || ! grep -q "<string>$bin</string>" "$plist"; then
    cat > "$plist.new" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array><string>$bin</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>$log</string>
  <key>StandardErrorPath</key><string>$log</string>
</dict>
</plist>
PLIST
    mv -f "$plist.new" "$plist"
fi

# From here on the old bar is replaced.
launchctl bootout "$domain/$label" 2>/dev/null || true
# bootout returns before the old process is gone, and bootstrap fails with "Input/output
# error" while it is still there: wait for it, for at most ten seconds.
tries=0
while launchctl print "$domain/$label" >/dev/null 2>&1 && [ "$tries" -lt 100 ]; do
    sleep 0.1
    tries=$((tries + 1))
done
mv -f "$bin.new" "$bin"
launchctl bootstrap "$domain" "$plist" 2>/dev/null || {
    sleep 2
    launchctl bootstrap "$domain" "$plist"
}
echo "installed $bin; log: $log"
