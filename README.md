# DynamicPop

Dynamic Island–style notification pill for macOS, pinned to the top-center of whichever
display you are working on (the screen holding the focused window).

## Build & run

Requires macOS 14+ and a Swift toolchain.

```sh
cd "Dynamic pop up"
swiftc -swift-version 5 -O Sources/DynamicPop/*.swift -o build/DynamicPop
./build/DynamicPop
```

(`swift build` also works if you have full Xcode installed.)

On first launch macOS asks for **Accessibility** permission. It is used only to read the
position of the focused window so the island follows your active monitor. Without it the
island follows the mouse cursor instead.

## Behaviour

| State | What you see |
| --- | --- |
| Idle | Small pill with unread count and AI activity dot. Hover to open. Nothing pops up on its own |
| Expanded | Hover or click to open: notifications, player row, optional Mac monitor and AI column |

- **Grouping:** messages from the same app and conversation collapse into one card. Click to expand.
- **Clear / Clear all:** fade out and remove.
- **Mark as read** (WhatsApp only): shows "Read" for 2 s, fades out, and is kept as read history when "Show all" is on.
- **Show all:** toggles read history on or off.
- **Height:** the list scrolls once the island reaches 50% of the active display height. Player row stays visible.
- **Mac monitor:** CPU, memory and battery rings. Toggle with the `cpu` button in the header.
- **AI column:** the square **AI** button at the right edge of the player row opens a side column. Swipe right to open, swipe left to close.
- **Empty player layout** (menu bar → Empty player layout):
  - *AI in main panel*: AI activity shows inline in the list when nothing is playing.
  - *Notifications only*: no AI section while nothing is playing.
  - *AI stays on the right*: AI column stays available even when nothing is playing.

## Feeding it events

The app listens on `127.0.0.1:47831` (loopback only). Any script or hook can push events:

```sh
# Notification (WhatsApp example)
curl -s "http://127.0.0.1:47831/notify?app=WhatsApp&bundle=net.whatsapp.WhatsApp&group=Project%20Team&sender=Rina&text=Bisa%20cek%20draft%20ini%3F"

# AI tool status: tool = codex | claude | t3 ; state = idle | thinking | running | done | error
curl -s "http://127.0.0.1:47831/ai?tool=claude&state=thinking&detail=Refactoring%20auth"
curl -s "http://127.0.0.1:47831/ai?tool=claude&state=done&detail=Tests%20passed"

# Now playing (use clear=1 to empty the player)
curl -s "http://127.0.0.1:47831/media?title=Song&artist=Artist&app=YouTube&playing=1&elapsed=1720&duration=3146&artwork=/path/to/frame.jpg"
```

For Claude Code, the usual approach is hooks in `~/.claude/settings.json`: a `UserPromptSubmit`
hook sends `state=thinking`, and a `Stop` hook sends `state=done`. Codex and T3 Code need their
own notify/hook setup. Pointing it at the URLs above is enough.

## Limits (current build)

- **System notifications from other apps are not intercepted.** macOS has no public API for this.
  Push them in with `/notify` instead. The built-in "Simulate" menu items show sample data.
- **Mark as read** only changes the card inside the island. It does not mark the message read in WhatsApp.
- **Media** comes only from what gets pushed to `/media`. Browser video is not readable by macOS apps without a private API, so a browser extension or script has to send it. Play/pause and ±10 s seek only change the island state, not the actual player.
  to Music or Spotify (AppleScript) or to a system Now Playing source is still to do.
- Sample notifications and AI statuses are seeded on launch so the layout is visible straight away.

## Layout

```
Sources/DynamicPop/
  main.swift            entry point (accessory app, no Dock icon)
  AppDelegate.swift     menu bar item, local API routing
  AppModel.swift        state: notifications, grouping, AI, media, modes, sizes
  Models.swift          data types and colours
  IslandView.swift      SwiftUI: pill, expanded, cards, AI column, monitor
  IslandController.swift  non-activating NSPanel, screen following, animated frame
  ActiveScreen.swift    focused-window screen lookup (Accessibility, falls back to mouse)
  SystemStats.swift     CPU / memory / battery sampling
  LocalAPI.swift        loopback HTTP server for /notify, /ai, /media
```
