# Claude review pack — mac-remote-desktop v1 scaffold

Prepared for Claude review (per standing rule: every feature gets a
Claude review before it is called done). **Claude has NOT reviewed
this yet** — this file is the pack to paste to Claude, code as text.

## What to paste to Claude

Paste each file below as text, in order, in a fresh Claude chat on
the bot account, with the short rules block first. Files:

1. `MacRemoteDesktop/MacRemoteDesktop/ScreenCapture.swift` — capture + encode
2. `MacRemoteDesktop/MacRemoteDesktop/WebSocketServer.swift` — WS server
3. `MacRemoteDesktop/MacRemoteDesktop/HttpServer.swift` — client file server
4. `MacRemoteDesktop/MacRemoteDesktop/HostController.swift` — orchestration
5. `MacRemoteDesktop/MacRemoteDesktop/InputInjector.swift` — CGEventPost input
6. `MacRemoteDesktop/MacRemoteDesktop/AdaptiveController.swift` — RTT policy
7. `MacRemoteDesktop/MacRemoteDesktop/Auth.swift` — PIN auth
8. `web/index.html` — browser client
9. `MacRemoteDesktop/MacRemoteDesktop.xcodeproj/project.pbxproj` — Xcode project

## Key low-overhead decisions to check

1. **No software encode anywhere.** VideoToolbox hardware H.264 only;
   host refuses to start if hardware encode is unavailable. Is the
   `VTCompressionSession` setup correct (real-time, H.264, hardware
   acceleration required), and is the Annex-B conversion from the
   length-prefixed NALs correct?
2. **Frame dropping, not queueing.** Capture queue depth is 2 and the
   encoder drops a frame when the previous one is still in flight.
   Does anything in the pipeline silently buffer frames and add lag?
3. **avcC for WebCodecs.** The host builds an avcC box from the SPS/PPS
   and sends it in the `config` message so the browser's `VideoDecoder`
   can be configured before the first frame. Is the avcC construction
   byte-correct, and does the codec string (`avc1.640028`) match it?
4. **WebSocket server correctness.** Hand-rolled RFC 6455 server on
   `Network` framework: handshake (`Sec-WebSocket-Accept` via SHA-1),
   masked client frames, unmasked server frames, ping/pong, close,
   64-bit lengths, no fragmentation support in v1. Any framing bug,
   especially around the 126 / 127 length cases or unmasking?
5. **Auth before any frame.** PIN must arrive as the first text message
   and match; otherwise the connection closes within 10 s. Any way to
   get frames without the PIN, or to brute-force it without limit?
   (v1 has no rate-limit — is that acceptable for LAN-only, or a
   must-fix?)
6. **Input injection safety.** `CGEventPost` mouse/keyboard from
   normalised coordinates and a small special-key map; printable keys
   via `keyboardSetUnicodeString`. Any coordinate or keycode error
   that would click/type in the wrong place?
7. **Adaptive policy.** RTT measured by 1 s ping/pong; bitrate steps
   8 → 4 → 2 → 1 Mbps; encoder bitrate actually updated live via
   `VTSessionSetProperty`. Does the bitrate change take effect without
   restarting the session?
8. **Threading / races.** Capture callback, encoder callback, network
   callbacks and the UI all touch `HostController` state. Any data
   race or main-thread block that would stall capture or input?
9. **Xcode project.** Does `project.pbxproj` open cleanly, include
   every Swift file, link ScreenCaptureKit / VideoToolbox / Network /
   CryptoKit, and copy `web/index.html` as a resource?

## Known unverified items (do not treat as reviewed)

- Nothing here has compiled: Xcode / ScreenCaptureKit / VideoToolbox
  cannot run on the Linux VM where this was written. A clean Xcode
  build on a real Mac is the first test.
- No live test: no screen has been streamed, no RTT measured, no
  CPU % observed. The "<5% on M2/M5" target is a target, not a result.
- WebCodecs `VideoDecoder` behaviour (keyframe handling, `decodeQueueSize`
  back-pressure) has not been exercised in a real browser.
