# Claude review — mac-remote-desktop v1

Claude reviewed the v1 scaffold on 2026-12-26
(chat https://claude.ai/chat/92da3bd7-35ed-3a25-9777-030b6ad56393).
Verdict: **NOT ready to run.** Every finding below was checked
against the actual code before fixing — one was a false alarm.

## Fixed (must-fix)

**Compile errors**
1. `HostController` `clientURL` was missing its opening quote — fixed,
   and the URL is now `https://…:8766`.
3. `WebSocketServer.handleFrame` parameter `frame` hid the method
   `frame(opcode:payload:)` — the close/ping echoes could not compile.
   Renamed the parameter to `incoming`.
4. `InputInjector.scroll` now passes `wheel2: 0, wheel3: 0`.
5. `keyboardSetUnicodeString` now uses
   `keyboardSetUnicodeString(stringLength:unicodeString:)` with
   `Array(text.utf16)`.

**No video / video stops**
6. WebCodecs needs a secure context and `http://192.168.x.x` is not
   one (verified against MDN / Chrome docs: only `https://` and
   `localhost` count). Fixed properly: new `TLSCertificate.swift`
   makes a self-signed cert on first launch (openssl, SAN = LAN IP /
   127.0.0.1 / localhost) and both servers now run HTTPS (8766) +
   WSS (8765). If cert generation fails the host says so in its
   window instead of silently serving a page that cannot decode.
   Client picks `wss://` on `https://` and warns plainly when the
   page is not a secure context. Fallbacks are documented in the
   README (localhost, Chrome flag).
7. Client no longer passes `description` (avcC) to `VideoDecoder` —
   the host sends Annex-B, and a description means length-prefixed.
8. The avcC builder is deleted with it (it also wrote one SPS/PPS
   while reporting total counts).
9. Codec string is built from the SPS (`avc1.%02x%02x%02x`) instead
   of the hardcoded `avc1.640028`.
10. Config and frames now leave through one serial output queue in
    `ScreenCapture`, in order — the old main-actor hop for config
    let a keyframe overtake it.
11. The compression session is created *before* capture starts, so
    an early frame cannot stall the encoder on a nil session.
12. `isEncoding` is now cleared on every callback path, including a
    failed VT callback and a nil session mid-flight.
13. `stop()` resets `configSent`, so a reconnect gets a config.
14. Client sets `needKey` after dropping a delta and discards later
    deltas until the next keyframe (and asks the host for one via
    a new `{"t":"kf"}` message, which forces a keyframe).

**Security**
15. PIN brute-force: 5 wrong guesses rotates the PIN (new one shown
    in the host window) and the client is told why; the WebSocket
    also checks the `Origin` header.
16. Video is gated per connection: `WebSocketServer` only sends
    binary frames to a connection the host marked authenticated,
    so a stream cannot leak to the next, unauthenticated browser.
17. Client frames are capped at 64 KB and the handshake at 16 KB,
    so a huge 64-bit length cannot overflow `offset + length`.

**Connection handling**
18. A clean TCP close (`isComplete`) now closes the connection
    instead of looping `receive()` forever.
19. Every receive/state callback checks `connection === conn` first,
    so an old connection's late callback cannot close its replacement.
20. Wrong PIN / auth timeout now call `disconnectClient()` (drop one
    client, keep listening) instead of stop + restart the listener.
21. All WebSocket state access is dispatched onto the server's queue;
    sends are enqueued there in call order.

**Input**
22. **Y-flip removed — Claude was right.** Verified against Apple's
    Quartz docs: the global Quartz coordinate system has its origin
    at the top-left, while `NSScreen` is Cocoa (bottom-left). The
    old flip sent top-of-screen clicks to the bottom.
23. Input now maps against `CGDisplayBounds` of the captured display
    (`ScreenCapture.displayBounds`), not `NSScreen.main`.
24. Client normalises against the drawn video rectangle
    (`object-fit: contain` letterboxing), not the whole canvas.
25. Dragging sends `.leftMouseDragged` / `.rightMouseDragged`, and
    mouse down/up set `mouseEventClickState` (double-click works).
26. Cmd/Ctrl/Alt + key sends a keycode with modifier flags
    (`{"t":"kc",…}`); plain typing is unchanged.
27. RTT now uses the echoed ping `ms` — a pong is only measured if
    it matches the ping actually sent.

## Fixed (should-fix, clear ones)

- WS backpressure: binary frames are dropped (not queued) past 4 MB
  pending unless they are keyframes; the client asks for a keyframe
  after dropping one.
- `queueDepth` is now 3 (the minimum ScreenCaptureKit allows).
- Annex-B conversion now uses `CMBlockBufferCopyDataBytes` instead
  of `GetDataPointer` (fails on non-contiguous buffers).
- `MaxKeyFrameIntervalDuration` set to 2.0 s alongside the frame
  interval.
- Encoder state (`isEncoding`, `compressionSession`, `configSent`,
  `framesDropped`, force-keyframe) is guarded by one `NSLock`.
- Repeat `auth` after a good one is ignored; startup failure cleans
  up the server that did start; `AdaptiveController` resets per
  session; wheel delta and keycodes are clamped; the handshake has
  a 10 s timeout; the client recovers a dead decoder from the last
  config and releases held buttons on mouseup outside the canvas
  / window blur.
- Retina: no change needed — coordinates are normalised, so the
  capture's pixel size and the input's point size never mix.

## Fixed (minor)

- `Auth.verify` compares UTF-8 byte counts, not character counts.
- `lanAddress` guards against a nil `ifa_addr`.
- `try?` dropped from the non-throwing `capture.stop()`.
- `import Combine` added to `HostController`.
- Unused `totalLength` removed.
- `RealTime` / `AllowFrameReordering` now use `kCFBooleanTrue` /
  `kCFBooleanFalse` (VideoToolbox expects CFBoolean).
- Wrong-PIN message is shown in the client (and a lockout message
  when the PIN was rotated).

## Refuted (false alarm)

- **#2 — `while let (frame, consumed) = parseFrame(buffer)`.**
  Claude suggested this might be invalid Swift. It is valid:
  a tuple pattern in an optional binding unwraps an optional
  tuple — `let (a, b) = optionalTuple` is standard Swift pattern
  matching (Swift Language Guide, Patterns). Left unchanged.

## Known unverified items (do not treat as reviewed or tested)

- Nothing here has compiled: Xcode / ScreenCaptureKit / VideoToolbox
  cannot run on the Linux VM where this was written. A clean Xcode
  build on a real Mac is the first test — in particular the TLS
  code (`sec_protocol_options_set_local_identity`,
  `NWParameters(tls:)`, `SecPKCS12Import`) and the
  `keyboardSetUnicodeString` / `mouseEventClickState` calls.
- No live test: no screen has been streamed, no RTT measured, no
  CPU % observed. The "<5% on M2/M5" target is a target, not a result.
- The self-signed cert flow has not been exercised in a real browser
  (cert warning → proceed → WSS connects).
- WebCodecs `VideoDecoder` behaviour (keyframe handling,
  `decodeQueueSize` back-pressure) has not been exercised in a real
  browser.
