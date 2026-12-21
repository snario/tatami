#!/bin/sh
# Installs tatami as the window manager that starts at login: builds it, copies it to
# ~/.local/bin and loads a launchd agent. No sudo: everything is the user's own.
#
# Everything that can fail is done before the running tatami is stopped, so a failed
# install leaves the old one running.
#
# macOS gives the Accessibility permission to a signature. scripts/signing.sh finds or
# makes a signing identity, so that every build is the same program to macOS and keeps
# the permission. The first signed install needs the permission once; when tatami waits
# for it, this script opens System Settings and shows the binary in Finder, to be dragged
# into the list.
set -eu
cd "$(dirname "$0")/.."

label="xyz.gakonst.tatami"
bin="$HOME/.local/bin/tatami"
plist="$HOME/Library/LaunchAgents/$label.plist"
log="$HOME/Library/Logs/tatami.log"
domain="gui/$(id -u)"

if [ "$(id -u)" -eq 0 ]; then
    echo "run this without sudo: tatami runs as you, from your home folder" >&2
    exit 1
fi

./zig/zig build -Doptimize=ReleaseSafe

mkdir -p "$(dirname "$bin")" "$(dirname "$plist")" "$(dirname "$log")"
cp zig-out/bin/tatami "$bin.new"
if identity="$(sh ./scripts/signing.sh)" &&
    codesign --force --sign "$identity" --identifier "$label" "$bin.new"; then
    echo "signed with: $identity"
else
    echo "not signed: the next build will need the Accessibility permission again"
fi
# A bare binary has no bundle to carry an icon, so macOS shows a blank one wherever it
# lists tatami (Control Center's privacy indicator, the permission lists). Attach
# tatami's icon to the file itself. This goes after signing: the icon lives in the file's
# extended attributes, which codesign would refuse to sign over.
osascript -l JavaScript - "$PWD/assets/tatami.icns" "$bin.new" >/dev/null 2>&1 <<'JXA' \
    || echo "could not set the icon; tatami works without it"
function run(argv) {
    ObjC.import("AppKit");
    const image = $.NSImage.alloc.initWithContentsOfFile(argv[0]);
    if (!$.NSWorkspace.sharedWorkspace.setIconForFileOptions(image, argv[1], 0)) throw "setIcon";
}
JXA

# A plist that already starts this binary is left as it is: something else, such as a
# Nix configuration, may own it, and would only put its own back.
if [ ! -f "$plist" ] || ! grep -q "<string>$bin</string>" "$plist"; then
    cat > "$plist.new" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array><string>$bin</string><string>start</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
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

# From here on the old tatami is replaced.
launchctl bootout "$domain/$label" 2>/dev/null || true
# bootout returns before the old process is gone, and bootstrap fails with "Input/output
# error" while it is still there: wait for it, for at most ten seconds.
tries=0
while launchctl print "$domain/$label" >/dev/null 2>&1 && [ "$tries" -lt 100 ]; do
    sleep 0.1
    tries=$((tries + 1))
done
mv -f "$bin.new" "$bin"
log_before=$(wc -c <"$log" 2>/dev/null || echo 0)
# One more try after a pause, should launchd still be letting go of the old one.
launchctl bootstrap "$domain" "$plist" 2>/dev/null || {
    sleep 2
    launchctl bootstrap "$domain" "$plist"
}
echo "installed $bin; log: $log"

# The first start of a new signature waits for the permission. Say where it is.
sleep 2
if tail -c +$((log_before + 1)) "$log" 2>/dev/null | grep -q "waiting for the Accessibility"; then
    cat <<HELP

tatami needs the Accessibility permission for this build. In the System Settings window
that opens, go to Privacy & Security, then:
  macOS 27.3 and later: System & App Protection Override
  earlier:              Accessibility
and drag the tatami in the Finder window that opens into the list (or click + and press
cmd-shift-g, then give ~/.local/bin/tatami). On macOS 26.1 and later tatami does not show
in the list once it is there; it starts by itself a few seconds later.
HELP
    open -R "$bin"
    open "x-apple.systempreferences:com.apple.preference.security"
fi
