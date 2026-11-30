# shotkey

[Русский](README.ru.md)

Cmd+Shift+4 screenshots and silent Cmd+Shift+3 screen recordings on macOS without the system `screencapture` process.

| Keys | Action |
| --- | --- |
| Cmd+Shift+4 | selected area; Space — the window under the cursor, a click captures it; Esc or right click — cancel |
| + Ctrl | the other destination: a file if the default is the clipboard, and vice versa |
| Cmd+Shift+3 | video recording: an area, Space and click — a window, a click without dragging — the whole screen; Esc or right click — cancel |
| Cmd+Shift+3 again | stop the recording; so does a click on the red dot in the menu bar |

Where a screenshot goes is taken from the system screenshot settings (`defaults read com.apple.screencapture`):
`target-screenshot` / `target` = `clipboard` — the clipboard, otherwise a file in `location` (`~/Desktop` by default).
The shutter sound plays if user interface sound effects are on.

A recording is a `.mov`, H.264, 30 fps, at Retina resolution, with the cursor, without sound; the microphone is never requested.
The file goes to `~/Library/Caches/shotkey/recordings/`, and a link to it goes to the clipboard:
Cmd+V in Finder copies the file, in a chat it attaches the video. Recordings older than 7 days are deleted when a new one starts.
A 2 pt red frame surrounds the recorded area or window (at its position at the start): clicks pass through it, and it is not in the video.
While recording, a red dot is lit in the menu bar; if the menu bar is being recorded, the dot shows in the video too
(on macOS 27 the menu bar is a single WindowServer window and cannot be excluded from capture). Esc does not stop a recording.

## Why

The system Cmd+Shift+4 on macOS 27.0.1 is unreliable, and no setting fixes it.

**Crosshair delay.** The first screenshot after ~35 minutes of silence shows the crosshair with a ~2 s delay.
`/usr/sbin/screencapture` links AudioToolbox and calls `AudioComponentRegistrar` at launch.
By then that service has been unloaded, and on a cold start it launches `CarbonComponentScanner.x86-64` under Rosetta (~1.8 s).
Measured from logs over 3 days: 5 of 25 screenshots waited 1.9–2.2 s, the rest started in ~70 ms.

**Missed presses.** Until the crosshair appears, the hotkey seems not to have worked. It gets pressed again,
and the screenshot happens on the second or third try.

**It cannot be fixed from outside.** `screencapture` is a system process that the system launches on every press,
and the idle unloading of `AudioComponentRegistrar` cannot be turned off. So shotkey replaces the whole path
to the capture: the agent is already running, no process starts on a press, and AudioToolbox is not involved.

**Only what is needed.** The full-screen Cmd+Shift+3 screenshot is not used: shotkey gives those keys
to quick screen recording, and the system shortcut is turned off. Everything else follows the system behavior: the same keys,
the same save location from the `com.apple.screencapture` settings, the shutter sound, and focus stays
with the active app.

## How it works

1. The agent runs all the time and holds the hotkeys through Carbon `RegisterEventHotKey`: no Accessibility, no event tap.
2. ScreenCaptureKit (`SCScreenshotManager`) takes the screenshot right in this process: no process starts on a press.
3. For Cmd+Shift+4 — a transparent non-activating panel on each screen. The panel becomes key
   without activating shotkey: focus and the menu bar stay with the active app, and windows are captured as they look.
   The panel is excluded from capture (`sharingType = .none`) and removed before the capture.
4. For Cmd+Shift+3 — the same overlay, then an `SCStream` with an `SCRecordingOutput`: ScreenCaptureKit writes the file itself.

For each capture the log shows its size, where it went and how many milliseconds passed since the key press.

## Build and install

Requires Xcode Command Line Tools (Swift 6) and macOS 15+.

```sh
make                       # build/shotkey.app
make install               # ~/Applications/shotkey.app + LaunchAgent com.falaleev.shotkey
make system-shortcuts-off  # turn off the system Cmd+Shift+3/4, otherwise the system takes them
```

After `make install`, grant access: System Settings → Privacy & Security → Screen & System Audio Recording → shotkey.
The system prompt appears once; the agent waits for the permission and restarts itself when it is granted (or after "Quit & Reopen" in Settings).

Signing: if the login keychain has a `Local Code Signing` certificate, the build is signed with it,
and the permission survives rebuilds. Without it the signature is ad-hoc: macOS ties the permission to the exact
build, and it has to be granted again after every reinstall. To create a self-signed certificate
(it does not need to be trusted, `codesign` signs with it anyway):

```sh
cat > cs.cnf <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = Local Code Signing
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 3650 -config cs.cnf
/usr/bin/openssl pkcs12 -export -inkey key.pem -in cert.pem -out cs.p12 -passout pass:tmp -name "Local Code Signing"
security import cs.p12 -k ~/Library/Keychains/login.keychain-db -P tmp -T /usr/bin/codesign
rm key.pem cs.p12
```

Another certificate: `make install SIGN_IDENTITY="Apple Development: …"`.

## Maintenance

```sh
make status               # agent state in launchd
make log                  # ~/Library/Logs/shotkey.log
make run                  # run the build in the terminal (stop the agent first)
make uninstall            # remove the agent and the app
make system-shortcuts-on  # bring the system shortcuts back
```
