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

---

# Claude review pack — v2 relay (feature/remote-relay, NOT reviewed yet)

Claude reviewed v1 on 2026-12-26. v2 has NOT been reviewed — this is
the pack for the next review. Paste each file below as text, in order,
in a fresh Claude chat on the bot account, with the short rules block
first. Files:

1. `relay/worker.js` + `relay/room-relay.js` — Worker entry + Durable
   Object pairing/forwarding
2. `MacRemoteDesktop/MacRemoteDesktop/RelayClient.swift` — outbound
   WSS client (URLSessionWebSocketTask)
3. `MacRemoteDesktop/MacRemoteDesktop/HostController.swift` — LAN/relay
   routing, relay control messages, PIN rotation re-register
4. `MacRemoteDesktop/MacRemoteDesktop/RelayConfig.swift` — URLs (empty
   placeholders, no real URL invented)
5. `web/remote.html` — public relay client (diff vs web/index.html:
   relay connect, join/auth flow, error reasons, no host field)
6. `relay/local-relay.js` + `relay/test-relay.mjs` — local test relay
   (already passing 8/8: register, wrong code, pairing, text+binary
   forwarding both ways, room-busy, host-left)
7. `.github/workflows/release.yml` — GitHub Actions build + release
8. `MacRemoteDesktop/MacRemoteDesktop.xcodeproj/project.pbxproj` —
   RelayClient/RelayConfig added; AppIcon/AccentColor settings removed

## Things to check in particular

1. **Durable Object WebSocket API**: is the classic `accept()` +
   `addEventListener("message"/"close"/"error")` pattern correct for
   a Durable Object, and does the room table survive for a whole
   session (no hibernation)? Is `new WebSocketPair()` used right
   (pair[0] = client, pair[1] = server)?
2. **Pairing / auth**: can a viewer get video without the code, or
   without the host PIN check? Can a second viewer hijack a room, or
   a host register over an existing live room? Does a viewer leaving
   really leave the room reusable, and a host leaving really delete it?
3. **Brute force**: 5 wrong joins burn a code — but failedJoins is
   keyed by code, so can an attacker burn *Luke's* code by guessing
   wrong codes? (They would have to guess the code to burn it — check
   the logic: failedJoin only increments for the code that was tried.
   A wrong code increments its own counter, not the real room's.
   Is that a hole, or is it fine because the real code is only
   burned when someone guesses it wrong 5 times — which is the same
   as guessing it right eventually?)
4. **RelayClient races**: connect() calls disconnect() then creates
   a new task — is the synchronous cancel enough? Does fail() only
   tear down the task that actually failed? Does receiveLoop stop
   after a failure, or can it loop on a cancelled task?
5. **HostController routing**: do config/frames/ping/authfail go over
   the right transport in both modes? Does `viewer-left` stop capture
   without dropping the relay registration? Does PIN rotation in
   relay mode re-register under the new PIN, and does the old room
   actually die? Is there an auth deadline in relay mode, and does
   its absence matter?
6. **remote.html**: is the relay join → paired → auth sequence right?
   Does the `?code=` prefill run before `$` is defined (it uses
   getElementById — check)? Does the client close itself on
   authfail / host-left / error? Is the codec/config handling
   identical to the LAN client?
7. **Security / privacy**: does the relay log or store anything?
   Does it forward binary before pairing? Are text frames capped
   (64 KB) and binary capped in the local relay (4 MB) — and is
   there a binary cap in the Worker relay at all?
8. **Release workflow**: does the xcodebuild invocation work without
   a shared scheme (uses -target)? Is ad-hoc signing right
   (CODE_SIGN_IDENTITY="-" + CODE_SIGNING_REQUIRED=YES)? Does
   softprops/action-gh-release get the right tag for both triggers
   (push tag vs workflow_dispatch input)? Does removing the
   AppIcon/AccentColor settings break anything else in the project?
9. **LAN regression**: is v1 LAN mode untouched in behaviour — same
   ports, same cert flow, same PIN handling — now that its send
   paths go through HostController.sendText/sendBinary helpers?

## Known unverified items (do not treat as reviewed or tested)

- Nothing Swift has compiled: Xcode cannot run on this Linux VM.
  First test is a clean Xcode build on a real Mac — in particular
  URLSessionWebSocketTask, the RelayClient fail() identity check,
  and the ContentView Toggle binding ($host.relayMode).
- No live relay test: the Worker + Durable Object have never run on
  Cloudflare. First test is `npx wrangler deploy` + the phone-hotspot
  test in the README. The local relay test (8/8) covers the protocol,
  not the Cloudflare runtime.
- No live stream over the relay, no relay RTT or CPU % measured.
  "Relay is slower than LAN" is a design statement, not a measurement.
- No GitHub Actions run has happened: the release workflow is
  untested, and no release exists.
