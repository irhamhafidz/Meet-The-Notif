# PeekDown

A Dynamic Island–style panel for macOS, pinned to the top-center of the display you are
working on. It shows notifications, now-playing info, Mac stats (CPU, memory, battery,
keyboard backlight) and the status of AI coding tools (Claude Code, Codex, T3 Code).

## Requirements

- macOS 14 (Sonoma) or newer
- Xcode Command Line Tools (provides `swiftc`): `xcode-select --install`
- Full Xcode is **not** required. `swift build` does not work with Command Line Tools alone, so use the `swiftc` command below.

## Build and install

Run these from the project folder:

```sh
mkdir -p build/PeekDown.app/Contents/MacOS
swiftc -swift-version 5 -O -target arm64-apple-macosx14.0 \
  Sources/DynamicPop/*.swift -o build/PeekDown.app/Contents/MacOS/PeekDown
cp Resources/Info.plist build/PeekDown.app/Contents/Info.plist
codesign --force --sign - build/PeekDown.app

rm -rf /Applications/PeekDown.app
ditto build/PeekDown.app /Applications/PeekDown.app
open /Applications/PeekDown.app
```

Notes:

- The target is `arm64` (Apple Silicon). On an Intel Mac, change it to `-target x86_64-apple-macosx14.0`.
- `codesign --sign -` is an ad-hoc signature. Because macOS ties permissions to the signature, **you may need to grant the permissions again after every rebuild** (see below). A self-signed certificate in your Keychain keeps the permissions across rebuilds. Use its name or SHA-1 instead of `-`.
- The app is not notarized. On first launch, right-click the app and choose **Open**, or run `xattr -dr com.apple.quarantine /Applications/PeekDown.app`.

Check that it is running:

```sh
curl -s http://127.0.0.1:47831/health   # prints: ok
```

## Permissions

Open **System Settings → Privacy & Security** and enable PeekDown in:

- **Accessibility**: finds the focused window, so the panel follows your active display. Without it, the panel follows the mouse cursor.
- **Full Disk Access**: reads new notifications from the Notification Center database. Without it, notifications from apps such as WhatsApp will not appear. You can still push them through the local API below.

Restart PeekDown after granting a permission.

## Using it

| State | What you see |
| --- | --- |
| Idle | Small pill with unread count and an AI activity dot. Hover to open. Nothing pops up on its own |
| Expanded | Hover or click: notifications, player row, optional Mac monitor and AI column |

- **Grouping:** messages from the same app and conversation collapse into one card. Click to expand.
- **Clear / Clear all:** fades out and removes cards.
- **Show all:** toggles read history.
- **Mac monitor:** CPU, memory, battery and keyboard backlight rings. Toggle it with the `cpu` button in the header.
- **Keyboard backlight:** the button next to the battery ring turns the backlight on or off. It only works on Macs that have a keyboard backlight.
- **AI column:** the **AI** button at the right edge of the player row opens the column. Swipe right to open, swipe left to close.
- **Empty player layout** (menu bar → Empty player layout) controls where AI activity appears when nothing is playing.
- **Scale:** the panel scales with the width of its display, so it looks the same size on a MacBook and on an external monitor.

Menu bar → **Simulate …** items show sample data without any setup.

## Feeding it events

PeekDown listens on `127.0.0.1:47831` (loopback only). Any script or hook can send events with `curl`:

```sh
# Notification
curl -s "http://127.0.0.1:47831/notify?app=WhatsApp&bundle=net.whatsapp.WhatsApp&group=Project%20Team&sender=Rina&text=Bisa%20cek%20draft%20ini%3F"

# AI tool status
# tool = codex | claude | t3
# state = idle | thinking | running | needs_action | done | error
curl -s "http://127.0.0.1:47831/ai?tool=claude&state=thinking&detail=Refactoring%20auth&room=My%20Project&session=abc123"
curl -s "http://127.0.0.1:47831/ai?tool=claude&state=done&detail=Tests%20passed&room=My%20Project&session=abc123"

# Now playing (add clear=1 to empty the player)
curl -s "http://127.0.0.1:47831/media?title=Song&artist=Artist&app=YouTube&playing=1&elapsed=1720&duration=3146"
```

Parameters for `/ai`:

- `session` lets several sessions of the same tool run at once. The card shows the most urgent one and counts the busy ones.
- `room` is the name shown in the notification title, for example `Claude · My Project`.
- `detail` is the task name. It is shown when the task finishes.

For Claude Code, use hooks in `~/.claude/settings.json`: `UserPromptSubmit` sends `thinking`, `PreToolUse` sends `running`, `PermissionRequest` sends `needs_action`, and `Stop` sends `done`. Codex uses the same idea in `~/.codex/hooks.json`. Codex asks you to review new hooks in its app before they run. The hook scripts are not part of this repository. Write your own small script that reads the hook's JSON from stdin and calls the URLs above.

## Limits

- Notifications from other apps are read from the Notification Center database. macOS has no public API for this, so an update to macOS may break it.
- **Mark as read** only changes the card inside the panel. It does not mark the message read in the original app.
- **Media** only shows what is sent to `/media`. Browser video cannot be read by macOS apps without a private API. Play/pause and seek only change the panel, not the actual player.
- The keyboard backlight uses a private macOS framework (CoreBrightness). This is why the app cannot be distributed through the Mac App Store.
- The local API has no authentication. Any process on your Mac can send events to it.

## Layout

```
Sources/DynamicPop/
  main.swift                 entry point (accessory app, no Dock icon)
  AppDelegate.swift          menu bar item, local API routing
  AppModel.swift             state: notifications, grouping, AI sessions, media, sizes
  Models.swift               data types and colours
  IslandView.swift           SwiftUI: pill, expanded panel, cards, AI column, monitor
  IslandController.swift     non-activating NSPanel, screen following, animated frame
  ActiveScreen.swift         focused-window screen lookup (Accessibility, falls back to mouse)
  SystemStats.swift          CPU / memory / battery sampling
  KeyboardBacklight.swift    keyboard backlight control (private CoreBrightness API)
  NotificationCenterReader.swift  reads new notifications from the Notification Center database
  BannerWatcher.swift        reads banners through Accessibility
  LocalAPI.swift             loopback HTTP server for /notify, /ai, /media, /state
Resources/
  Info.plist                 bundle metadata (version, LSUIElement)
```
