# Trying and installing tatami

tatami has run live on one Mac for one session. Try it by hand before making it the
window manager that starts at login.

## If option keys type characters

Run `tatami check`. If it says Secure Input is on, macOS is withholding every character key
bound with only option or option-shift (option-f, option-1, option-shift-1) from every
application, tatami and AeroSpace alike, and the key types its character instead. Keys
bound with cmd or ctrl, and arrow keys, are not affected.

When the holder is loginwindow, it is a macOS bug, seen on 26.3.1: at every lock screen
loginwindow takes Secure Input eight to ten times and gives it back once, so it stays on
for as long as loginwindow lives. Locking and unlocking again adds to it. Only logging out
and in again, or restarting, clears it, and the next lock screen brings it back. The log
shows it:

```sh
/usr/bin/log show --last 1h --predicate \
  'process == "loginwindow" AND eventMessage CONTAINS "CGSSetSecureEventInput"'
```

When the holder is another application, leave its password field or quit it.

## Try it

```sh
./zig/zig build -Doptimize=ReleaseSafe
./zig-out/bin/tatami check     # permission granted? displays listed?
./zig-out/bin/tatami probe     # what Accessibility reports, and how fast (titles hidden)

# Stop AeroSpace: two window managers would fight over every window.
launchctl bootout gui/$(id -u)/org.nix-community.home.aerospace

./zig-out/bin/tatami start --verbose
```

Go back:

```sh
./zig-out/bin/tatami quit      # or ctrl-c; parked windows return to the screen
./zig-out/bin/tatami rescue    # if anything is still off screen
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/org.nix-community.home.aerospace.plist
```

The terminal that starts tatami needs the permission to control other apps: see "The
permission" below for where it is on each version of macOS.

## Run at login

```sh
make install              # or ./scripts/install.sh: build, sign, install, start at login
make uninstall            # stop it, bring parked windows back, remove it
```

No sudo: tatami runs as you, from `~/.local/bin/tatami`, started by a launchd agent. The
install builds and signs the new binary before it stops the running tatami, so a build
that fails leaves the old one running. The log is `~/Library/Logs/tatami.log`.

### The permission

tatami moves other applications' windows, which macOS allows only to a program that has
been given the permission for it:

- macOS 27.3 and later: System Settings > Privacy & Security > **System & App Protection
  Override**. The list called Accessibility there is only for assistive technologies such
  as screen readers, and has no + button.
- Earlier versions: System Settings > Privacy & Security > **Accessibility**.

When tatami waits for it, `make install` says so, opens System Settings and shows the
binary in Finder: drag it into the list, or click + and press cmd-shift-g, then give
`~/.local/bin/tatami`. macOS 27.3 may ask whether tatami can control every app or only
some, and whether to ask each time: choose every app, at any time. tatami moves every
window, and a question on each move would stop it working.

From macOS 26.1 on, the list does not show a program that is not an app bundle, even
once it has the permission. tatami is such a program. Do not wait for it to appear: the
log says `tatami: Accessibility granted` a few seconds later, and tatami starts by itself.
If it does not, `launchctl kickstart -k gui/$(id -u)/xyz.gakonst.tatami` starts it over.

### Keeping the permission across builds

macOS gives the permission to a signature, and an unsigned build is a new one every time.
So `make install` signs tatami. It uses, in order, `TATAMI_SIGN_IDENTITY`, the identity
named in `~/.config/tatami/sign-identity`, or one it makes the first time: a self-signed
certificate called "tatami local signing" in the login keychain, good only for signing
code on this Mac ([scripts/signing.sh](../scripts/signing.sh)). The first signed build
needs the permission once more; every build after it keeps it. macOS may ask once whether
codesign can use the key: choose Always Allow.

### Afterwards

- After a crash launchd starts it again, once parked windows are back on screen. After
  `tatami quit` it stays stopped until
  `launchctl kickstart gui/$(id -u)/xyz.gakonst.tatami`.
- If windows are left off screen with nothing running, `~/.local/bin/tatami rescue`
  brings them back.
- `tatami check` lists bindings that macOS keeps for shortcuts of its own, such as
  ctrl-left and ctrl-right while Mission Control's "Move left/right a space" are on.
  Turn those off in System Settings > Keyboard > Keyboard Shortcuts, or bind other keys.

## Run at login (home-manager)

The same agent as a home-manager module. Not applied anywhere. Install the binary at a
path that does not change on every rebuild, for the reason above.

```nix
{ config, ... }:
{
  launchd.agents.tatami = {
    enable = true;
    config = {
      ProgramArguments = [ "${config.home.homeDirectory}/.local/bin/tatami" "start" ];
      RunAtLoad = true;
      KeepAlive = { SuccessfulExit = false; };
      ProcessType = "Interactive";
      StandardOutPath = "/tmp/tatami.log";
      StandardErrorPath = "/tmp/tatami.log";
    };
  };
  # Remove programs.aerospace (or its launchd agent) in the same change.
}
```

`KeepAlive.SuccessfulExit = false` restarts tatami after a crash but not after
`tatami quit`.
