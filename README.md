# Mac Remote Desktop — v1 scaffold

Low-overhead macOS remote desktop: a native Mac host + a browser client.
Full screen + mouse/keyboard from any modern browser on the same Wi-Fi.

**No audio, no file transfer in v1.** Screen + input only, on purpose —
every extra feature is extra CPU, extra buffering, and extra lag.

> Zero lag is impossible — light still takes time to travel, and so do
> packets. The target is *near-instant on LAN* (typically well under
> 100 ms glass-to-glass on good Wi-Fi) and low latency remotely.
> Target host CPU on an M2 / M5 Mac: **under 5%** while streaming.

## How it stays fast (the low-lag design)

| Choice | Why it matters |
|---|---|
| Native Swift app, no Electron | No Chromium renderer running on the host just to stream a screen |
| ScreenCaptureKit | Apple's zero-copy screen capture; no polling screenshots |
| VideoToolbox hardware H.264 | Encode runs on the media engine, not the CPU cores |
| 30 fps cap, queue depth 2 | A queued frame is a late frame — v1 **drops** frames instead of queueing them |
| Adaptive bitrate from measured RTT | Ping/pong every second; bitrate steps 8 → 4 → 2 → 1 Mbps as RTT rises, and recovers when it falls |
| One WebSocket, no extra hops | Screen frames (binary) + input (compact JSON) + ping/pong share one connection; no relay server in v1 |
| WebCodecs `VideoDecoder` in the browser | Hardware decode straight to canvas — no MSE / `<video>` buffering lag |
| No framework, no build step (client) | `web/index.html` is one plain HTML/JS file; nothing to bundle, nothing to wait for |

## Security — read this first

- **LAN-first.** v1 listens on your local network only. It is **not**
  exposed to the open internet.
- **PIN auth.** The host shows a fresh 6-digit PIN on launch. The browser
  must send it as the first message or the connection is closed. No PIN
  or password is hardcoded anywhere in this repo — the PIN is generated
  in memory at launch (`Auth.swift`).
- **Remote over the internet is a later version.** When that lands it will
  go through Tailscale or an SSH tunnel — never by port-forwarding the
  host straight to the internet.
- Grant only the two permissions below, and only to this app.

## What you need

- A Mac with Apple silicon (M2 / M5), macOS 14 or later
- Xcode 15+ (free from the App Store)
- Both devices on the same Wi-Fi (for v1)

## Build on your Mac

1. Clone this repo and open `MacRemoteDesktop/MacRemoteDesktop.xcodeproj` in Xcode.
2. Select the `MacRemoteDesktop` target → **Signing & Capabilities** →
   pick your team (any free Apple ID works for running on your own Mac).
   The app is **not sandboxed** in v1 — sandboxing breaks `CGEventPost`
   input injection, so it is deliberately off.
3. Product → Run (⌘R).

On first run macOS asks for two permissions — grant both:

- **System Settings → Privacy & Security → Screen Recording** →
  turn on `MacRemoteDesktop`
- **System Settings → Privacy & Security → Accessibility** →
  turn on `MacRemoteDesktop` (this is what lets the browser's mouse
  and keyboard actually move / type on your Mac)

Quit and relaunch the app after granting them.

## Run it

1. Launch the app on your Mac. It shows:
   - its LAN address, e.g. `http://192.168.1.23:8766`
   - the 6-digit PIN for this session
   - live stats: fps, bitrate, RTT, encoder queue
2. On the other device, open that address in a browser
   (Chrome / Edge / Safari 17+ — WebCodecs is required).
3. Type the PIN when asked. Your Mac's screen appears.
4. Move the mouse, click, type — input goes back over the same
   WebSocket. Close the tab (or press Disconnect) to end the session.

Ports: **8766** serves the web client (HTTP), **8765** is the
WebSocket (screen + input). Nothing else listens.

## Project layout

```
MacRemoteDesktop/
  MacRemoteDesktop.xcodeproj/   Xcode project (Swift 5.9+, macOS 14+)
  MacRemoteDesktop/
    MacRemoteDesktopApp.swift   @main entry point
    ContentView.swift           Host UI: address, PIN, live stats
    HostController.swift        Orchestrates capture → encode → send
    ScreenCapture.swift         ScreenCaptureKit + VideoToolbox H.264
    WebSocketServer.swift       Minimal WebSocket server (Network framework)
    HttpServer.swift            Serves web/index.html on :8766
    InputInjector.swift         CGEventPost mouse / keyboard
    Auth.swift                  Per-launch 6-digit PIN
    AdaptiveController.swift    RTT → bitrate + frame-drop policy
web/
  index.html                    Browser client (no framework, no build step)
```

## What v1 does NOT do (deliberately)

- No audio, no clipboard sync, no file transfer
- No relay / internet access — LAN only
- No multi-client sessions — one browser at a time; a second
  connection is refused while one is active
- No software video encode anywhere — if VideoToolbox hardware
  encode is unavailable, the host refuses to start rather than
  falling back to a slow CPU encoder

## Troubleshooting

| Symptom | Fix |
|---|---|
| Black screen in the browser | Screen Recording permission — grant it, quit, relaunch |
| Mouse moves in the browser but not on the Mac | Accessibility permission — grant it, quit, relaunch |
| `VideoDecoder is not defined` | Use Chrome / Edge, or Safari 17+; very old browsers can't do WebCodecs |
| Choppy / high RTT | Move closer to the Wi-Fi router; the host drops bitrate automatically, but it can't fix a bad network |
| PIN rejected | The PIN changes every launch — read it from the Mac app window, not an old screenshot |

## Status

v1 scaffold — **not yet verified on a real Mac.** The Swift code is
written against the real ScreenCaptureKit / VideoToolbox / Network
APIs, but it was assembled on Linux, where Xcode cannot run. First
real test is: build in Xcode on the M2/M5, grant the two permissions,
connect from a browser on the same Wi-Fi. See `CLAUDE_REVIEW.md`
for the review pack.
