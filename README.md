# MenuClaude

Claude in a macOS menu bar panel that never steals focus. No Dock icon, no app switch.

Companion to [MenuGPT](https://github.com/kehindeBankole/perch). Both can run at once.

## Install

```sh
./build.sh --install
```

Needs macOS 26 and Xcode command line tools.

## Shortcuts

| | |
|---|---|
| ⌃⇧Space | Open / close the panel |
| ⌃⇧L | Start / stop listening (system audio + mic, transcribed on device) |
| ⌃⌥D | Start / stop watching the screen |
| ⌘N | New chat |
| Escape | Close |

Right-click the menu bar icon for more, including **Sign Out and Clear Data**.

Transcripts and screenshots land in the composer. Nothing is sent until you press Enter.

## Config

Change the URL, shortcuts and panel size in `Sources/MenuClaude/Config.swift`.
