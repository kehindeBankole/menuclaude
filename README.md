# MenuClaude

Claude in a menu bar panel that doesn't pull you out of whatever app you're in.

No Dock icon, no Cmd-Tab entry, no app switch. Press ⌃⇧Space (or click the menu
bar icon), type, press Escape. Your editor stays frontmost the whole time and
your cursor is exactly where you left it.

## Build

```sh
./build.sh --install     # build, copy to /Applications, launch
./build.sh               # build to ./dist only
./build.sh --universal   # universal binary (arm64 + x86_64)
```

Requires Xcode command line tools. No third-party dependencies.

## Use

| | |
|---|---|
| ⌃⇧Space | Toggle the panel |
| Click menu bar icon | Toggle the panel |
| Escape, ⌘W | Dismiss |
| Click anywhere outside | Dismiss |
| **⌃⇧L** | **Start / stop listening** |
| **⌃⌥D** | **Start / stop watching the screen** |
| ⌘N | New chat |
| ⌘R | Reload |
| ⌘⇧B | Open current page in your browser |
| Right-click the icon | Menu, including **Sign Out and Clear Data** |

Drag the top strip to move the panel; drag its edges to resize. The size is
remembered.

**Launch at login:** System Settings → General → Login Items → add MenuClaude.

## Listening

Press ⌃⇧L (or the waveform button in the panel). The menu bar icon turns red and
starts counting. Press it again and the transcript lands in the composer, ready
for you to edit and send.

It captures **system audio and your microphone, mixed** — both sides of a call,
not just yours. Recording keeps running while the panel is dismissed, so you can
put it away and carry on.

Everything happens on device. Audio is transcribed locally by `SpeechAnalyzer`
and never leaves the Mac; only the finished text is sent, and only when you
press Enter.

Nothing is submitted automatically. Transcription makes mistakes and a message
sent to a chat can't be unsent, so the last keystroke is yours. Set
`Config.autoSend = true` if you'd rather it fired straight away.

### Two clocks, one stream

System output and the microphone are separate hardware clocks that drift apart
over the length of a call — enough to smear a long transcript if you interleave
them naively.

Rather than resample and align by hand, `AudioCapture` hands the problem to Core
Audio: a **private aggregate device** containing both a process tap (system audio)
and the default input (mic), with drift compensation on, and the mic as the
clock master. Core Audio keeps them locked and we read one already-synchronised
stream out the other side.

The tap is built with `monoGlobalTapButExcludeProcesses`, excluding MenuClaude's own
process — so it can never record its own audio back into the transcript.

### Why there's no AVAudioEngine

An aggregate device presents the mic and the tap as **separate streams**, and
`AVAudioEngine.inputNode` only ever exposes the first one. Built on the engine,
this captured a single source and silently dropped the other — the self-test
showed `1 ch` reaching the engine while Core Audio reported the device had `2 ch`.
Silently capturing half the audio is worse than failing outright, so capture uses
`AudioDeviceCreateIOProcIDWithBlock` instead. The IOProc receives every stream in
one `AudioBufferList`, and all of them get summed.

Verified: with a phrase spoken through system audio and ambient room noise on the
mic, the transcript contained both.

### First run downloads a model

The on-device speech model is a few hundred megabytes and downloads the first
time you listen. The menu bar shows *Downloading speech model…* while it works.
Later runs start instantly.

### If system audio isn't available

System audio and screen capture share one permission on macOS 15+: **Screen &
System Audio Recording**. Without it the aggregate device starts cleanly and
then delivers nothing at all — taking the microphone down with it.

Rather than fail, capture detects the dead stream within 1.5 seconds and retries
microphone-only. You lose the other side of the conversation, which is much
better than losing the recording.

### Permissions

Two prompts, once each: **Microphone**, and **Screen & System Audio Recording**
(the latter covers both system audio and screen watching). The wording is in
`Resources/Info.plist`.

macOS ties permissions to the app's **code signature**, so an ad-hoc signature —
which changes on every single build — silently revokes them every time you
rebuild. `build.sh` signs with an Apple Development certificate when one is
available, which keeps the identity stable. It deliberately does *not* use
`--options runtime`: the hardened runtime refuses microphone access outright,
with no prompt, unless the bundle carries `com.apple.security.device.audio-input`.

### A word on recording other people

Mixed capture records everyone on the call, not just you. Consent rules for that
vary by jurisdiction and it's worth knowing your own. It's also why the recording
indicator is a red icon with a running timer rather than something subtle — if
this thing is listening, it should be obvious from across the room.

### Diagnostics

```sh
dist/MenuClaude.app/Contents/MacOS/MenuClaude --self-test 8
```

Runs the whole pipeline once and prints each stage: tap creation, aggregate
device, channel count, frames captured, **per-channel** peak amplitude, and the
transcript. Worth running if listening misbehaves — a tap that returns silence
looks exactly like a quiet room, and this tells the two apart. Per-channel levels
separate "the mic is dead" from "the tap is dead" from "the room was quiet".

For the live app, `tail -f /tmp/menuclaude.log` traces every stage:

```
state → recording(since: …)
recorder: stop() — capture stopping
transcriber: finish() — closing input
transcriber: analyzer finalized
transcriber: results stream ended after 1 result(s)
delivery: sent
```

That log records state names and character counts only — never transcript text.
`NSLog` from this app doesn't reliably reach the unified log, which is precisely
when you need it, so `Diag` writes to a file instead.

### Toggling from scripts

Posting a distributed notification toggles listening, so you can bind it in
Shortcuts, Raycast, or a Stream Deck:

```swift
DistributedNotificationCenter.default().postNotificationName(
    Notification.Name("com.kehinde.menuclaude.toggleRecording"),
    object: nil, userInfo: nil, deliverImmediately: true)
```

## Watching the screen

Press ⌃⌥D (or the dashed-rectangle button in the panel). Screenshots are taken
every two seconds; press it again and four evenly-spaced frames are attached to
the composer with a prompt, again without sending.

Screenshots rather than video, because images are what a chat model can read —
`SCScreenshotManager` gives one clean frame per call with no stream lifecycle to
manage. MenuClaude excludes **its own windows** from the capture, so frames never
contain the panel that is about to ask about them.

Near-identical frames are dropped, so a static screen costs nothing. Retained
frames are capped and halved when the cap is hit, which keeps coverage even
across a long session instead of losing the tail.

Frames reach the composer through the pasteboard and the `paste:` responder
action — the same path as ⌘V-ing a screenshot into a browser. A synthetic
JavaScript `DataTransfer` would be more direct and far more likely to break on a
site update.

**It captures whatever is on your main display**, including anyone on a video
call. Worth knowing before using it mid-meeting.

## How the no-app-switch part works

Three things, all required. Remove any one and you get an app switch:

1. **`LSUIElement`** in `Resources/Info.plist` — no Dock tile and no Cmd-Tab
   entry, so there's no app to switch *to*.
2. **`.nonactivatingPanel`** in `PanelController` — the panel takes keyboard
   focus without activating the app, so your previous app stays frontmost and
   keeps its active window appearance.
3. **`.fullScreenAuxiliary`** collection behavior — the panel appears *over* a
   full-screen app instead of bouncing you out to the desktop.

This is why the app is AppKit rather than Tauri or Electron: item 2 is a
first-party `NSPanel` style mask here, and a third-party native shim in both of
those (`tauri-nspanel`, `electron-panel-window`).

One thing no framework can change: typing into Claude *does* take keyboard focus
from your editor, because only one thing can own the keyboard. What you get is
that nothing else moves, and focus returns cleanly on dismiss.

## Things worth knowing

- **`MainMenu.swift` looks pointless but isn't.** The menu bar is never drawn for
  an `LSUIElement` app, but `NSApplication` resolves key equivalents by walking
  the main menu. Without an Edit menu, ⌘C/⌘V/⌘A do nothing inside the web view.
- **OAuth needs real popup windows.** "Continue with Google" opens a popup that
  sends the credential back to the opener via `postMessage`. Returning `nil` from
  `createWebViewWith` — or loading the auth URL in the main web view instead —
  severs `window.opener`, and sign-in ends on a blank page. `PopupWindow` builds
  the new web view from the `WKWebViewConfiguration` WebKit passes in, which is
  what carries the opener link; building a fresh configuration breaks it just as
  badly. The panel also suppresses its own click-away dismissal while a popup is
  open, or it would vanish mid-login.
- **Sign-in otherwise.** If SSO refuses with "this browser may not be secure,"
  that's the embedded-web-view check — `Config.userAgent` presents a complete
  Safari UA specifically to avoid it. If you get wedged, right-click the icon →
  **Sign Out and Clear Data**.
- **Debugging.** The web view is inspectable: right-click → Inspect Element, or
  reach it from Safari's Develop menu.
- **A status-item `NSMenu` must be retained.** `popUp` returns as soon as the menu
  is dismissed, but AppKit delivers the chosen item's action *after* that. Hold
  the menu in a local and it is deallocated first, taking its items with it — the
  action is silently never sent, and every item in the menu becomes a no-op with
  no error anywhere. `AppDelegate.contextMenu` exists solely to prevent that.
- **`Task {}` inside an actor inherits that actor's isolation.** The transcript
  collector loop has to be `Task.detached`, or it needs the `Transcriber` actor to
  make progress while `finish()` is sitting on the same actor waiting for the loop
  to end — a deadlock that leaves the menu bar stuck on "transcribing" forever.
- **Session persistence.** Cookies live in `WKWebsiteDataStore.default()`, keyed
  to the bundle ID, so you sign in once. Changing `CFBundleIdentifier` signs you
  out.
- **The hotkey uses Carbon** (`RegisterEventHotKey`). It is deliberately not
  `CGEvent.tapCreate`, which would require the user to grant Input Monitoring in
  System Settings — a lot of friction, and a permission prompt that makes a small
  app look like a keylogger. Carbon needs no permissions at all.
- **The shortcut is first-come-first-served system wide.** If another app already
  owns ⌃⇧Space, registration fails, the icon still works, and the right-click
  menu says so. Change it in `Config.swift`.

## Tweaking

Everything you're likely to change is in `Sources/MenuClaude/Config.swift`:
the URL, the shortcut, the panel size, the user agent, and which hosts stay in
the panel vs. open in your browser.

To point it at something else entirely — a self-hosted UI, your company's
internal tool, any chat front end — change `Config.homeURL` and
`Config.internalHostSuffixes`. Nothing else is Claude-specific.

## Layout

```
Sources/MenuClaude/
  main.swift              Entry point
  AppDelegate.swift       Status item, context menu, hotkey wiring
  PanelController.swift   The non-activating panel: show/hide/position/dismiss
  WebViewController.swift Web view, control strip, link routing, transcript delivery
  PopupWindow.swift       window.open() windows — required for OAuth
  KeyablePanel.swift      NSPanel subclass that accepts key status
  AudioCapture.swift      System audio + mic via a Core Audio aggregate device
  Transcriber.swift       On-device speech-to-text (SpeechAnalyzer)
  RecordingController.swift  Record → transcribe → deliver state machine
  ScreenCapture.swift     Periodic screenshots, dedup, frame selection
  ScreenWatchController.swift  Watch → select frames → deliver state machine
  Diag.swift              Timestamped tracing to /tmp/menuclaude.log
  SelfTest.swift          --self-test diagnostic mode
  GlobalHotKey.swift      Carbon hotkey wrapper
  MainMenu.swift          Key equivalents (see note above)
  Config.swift            All the knobs
Resources/Info.plist      LSUIElement lives here
build.sh                  SwiftPM output -> .app bundle
```

## Not done yet

- Zoom controls (⌘+/⌘−) for the narrow panel
- Configurable shortcuts in a UI rather than `Config.swift`
- Launch-at-login via `SMAppService` instead of System Settings
- **Speaker separation.** Mic and system audio are mixed into one stream, so the
  transcript can't say who said what. Running two transcribers — one per source —
  would label them ("you" vs "them") at roughly double the compute. This is the
  single biggest quality win available for meeting capture.
- **Live transcript.** The `.progressiveTranscription` preset with
  `volatileResults` would let text appear as you speak instead of only at stop.
- A cap on recording length; right now a forgotten recording runs until you stop
  it.

## Requirements

macOS 26. The listening feature needs it — `SpeechAnalyzer` ships in 26, and Core
Audio process taps need 14.2. The panel alone would run on macOS 14, so if you
ever want to support older systems, gate `AudioCapture`, `Transcriber` and
`RecordingController` behind `@available(macOS 26, *)` rather than just lowering
the target in `Package.swift`.
