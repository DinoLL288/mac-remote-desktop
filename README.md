# Mac Remote Desktop — v1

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
| 30 fps cap, queue depth 3 (minimum) | A queued frame is a late frame — v1 **drops** frames instead of queueing them |
| Adaptive bitrate from measured RTT | Ping/pong every second; bitrate steps 8 → 4 → 2 → 1 Mbps as RTT rises, and recovers when it falls |
| One WebSocket, no extra hops | Screen frames (binary) + input (compact JSON) + ping/pong share one connection; no relay server in v1 |
| WebCodecs `VideoDecoder` in the browser | Hardware decode straight to canvas — no MSE / `<video>` buffering lag |
| No framework, no build step (client) | `web/index.html` is one plain HTML/JS file; nothing to bundle, nothing to wait for |

## HTTPS — read this first

WebCodecs `VideoDecoder` only exists in a **secure context**. Plain
`http://192.168.x.x` is *not* secure — the decoder would simply be
missing and the page would show nothing. So the host serves **HTTPS**
on port 8766 and **WSS** on port 8765, with a self-signed certificate
it makes itself on first launch (2048-bit RSA, SAN = your Mac's LAN
IP, 127.0.0.1, localhost; stored in
`~/Library/Application Support/MacRemoteDesktop/`).

**First visit from a new browser:**
1. Open the `https://<mac-ip>:8766` address the Mac app shows.
2. The browser warns the certificate is not trusted — click
   **Advanced → Proceed** (Chrome) / **Show Details → visit this
   website** (Safari). This is expected: the cert is yours, not a
   public CA's. It is the same cert for the page and the video
   socket, so you only do this once per browser.
3. Enter the PIN. If the browser still says video is unavailable,
   check the address bar starts with `https://`, not `http://`.

**Fallbacks if HTTPS cannot be made** (the host window will say so):
- Open the client **on the Mac itself** at `http://localhost:8766` —
  localhost counts as secure, so video works over plain HTTP there.
- Chrome only, test devices: `chrome://flags/#unsafely-treat-insecure-origin-as-secure`,
  add `http://<mac-ip>:8766`, restart Chrome. Not recommended as a
  daily setup.

## Security — read this too

- **LAN-first.** v1 listens on your local network only. It is **not**
  exposed to the open internet.
- **PIN auth.** The host shows a fresh 6-digit PIN on launch. The browser
  must send it as the first message or the connection is closed. No PIN
  or password is hardcoded anywhere in this repo — the PIN is generated
  in memory at launch (`Auth.swift`). **5 wrong guesses** and the PIN
  is thrown away and a new one shown in the host window, so guessing
  has to start over. The WebSocket also checks the page's `Origin`
  header, and video is only ever sent to a connection that has
  passed the PIN — an unauthenticated browser gets no frames, even
  if it connects while capture is running.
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
   - its LAN address, e.g. `https://192.168.1.23:8766`
   - the 6-digit PIN for this session
   - live stats: fps, bitrate, RTT, encoder queue
2. On the other device, open that address in a browser
   (Chrome / Edge / Safari 17+ — WebCodecs is required) and accept
   the self-signed certificate warning once.
3. Type the PIN when asked. Your Mac's screen appears.
4. Move the mouse, click, drag, type — input goes back over the same
   WebSocket, including Cmd/Ctrl shortcuts (e.g. Cmd+C). Close the tab
   (or press Disconnect) to end the session.

Ports: **8766** serves the web client (HTTPS), **8765** is the
WebSocket (WSS, screen + input). Nothing else listens.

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
    HttpServer.swift            Serves web/index.html on :8766 (HTTPS)
    TLSCertificate.swift        Self-signed cert (openssl) for HTTPS/WSS
    InputInjector.swift         CGEventPost mouse / keyboard
    Auth.swift                  Per-launch 6-digit PIN (+ rotate on lockout)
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
| `VideoDecoder is not defined` / "Not a secure page" | You opened `http://<ip>` — use the `https://` address from the Mac app and accept the cert warning once |
| Certificate warning every visit | Expected for a self-signed cert until it is trusted; in Keychain Access you can set it to "Always Trust" |
| Mouse clicks land mirrored vertically | Fixed in this version (Quartz is top-left, not bottom-left) — make sure you are on the latest build |
| Choppy / high RTT | Move closer to the Wi-Fi router; the host drops bitrate automatically, but it can't fix a bad network |
| PIN rejected | The PIN changes every launch — and after 5 wrong guesses. Read it from the Mac app window, not an old screenshot |

## Status

v1 — Claude-reviewed (see `CLAUDE_REVIEW.md` for the findings and
what was fixed). **Not yet verified on a real Mac.** The Swift code
is written against the real ScreenCaptureKit / VideoToolbox / Network
APIs, but it was assembled on Linux, where Xcode cannot run. First
real test is: build in Xcode on the M2/M5, grant the two permissions,
accept the self-signed cert in a browser on the same Wi-Fi, enter
the PIN, and check the screen, mouse, drag, shortcuts and stats.
