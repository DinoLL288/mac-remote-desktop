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

---

# Claude review — v2 relay (chat 293a65f0-7688-3a5e-a93e-878be61c9073, 2026-12-26)

Verdict: **NOT ready to expose publicly.** 13 must-fix, 11 should-fix,
5 minor. All 13 must-fix were fixed locally afterwards (branch
`feature/remote-relay`, NOT pushed, NOT deployed). Nothing below has
compiled (Xcode cannot run on Linux) and the Worker has never run on
Cloudflare — the local relay test is the only live verification.

## Must-fix — all fixed

1. **Guessing effectively unlimited (room-relay.js, local-relay.js).**
   Verified: `failedJoins` was keyed by tried code, each new guess
   started at zero. Fixed: failed joins counted per IP
   (`CF-Connecting-IP` in the Worker, `socket.remoteAddress` locally)
   and globally (200 / 60 s). 5 failed joins from one IP in 60 s
   blocks that IP for 60 s and closes the socket that hit the limit.
   Test: 5 wrong joins → too-many-attempts + close, correct code from
   the blocked IP refused (test-relay.mjs, relay B).
2. **Room code WAS the PIN (HostController.startRelay).** Verified:
   `relay.connect(url: relayURL, code: auth.pin)` and remote.html
   sent the same value as `auth`. Fixed: separate values — room code
   is 8 random chars (alphabet A–H, J–N, P–Z, 2–9, shown XXXX-XXXX,
   `HostController.makeRoomCode()`), PIN stays 6 digits, checked by
   the Mac after pairing. Protocol updated everywhere (RelayClient,
   HostController, remote.html two inputs, both relays, README,
   test). Charlotte now types room code, then PIN.
3. **?relay= phishing route (remote.html).** Verified:
   `params.get("relay") || RELAY_URL` let any crafted link point the
   page at an attacker's relay. Fixed: ?relay= honoured only on
   localhost / 127.0.0.1, ignored everywhere else.
4. **One socket could fill the relay (room-relay.js register).**
   Verified: repeat register overwrote `peer.code` and orphaned the
   old room; 50 registers = room-full. Fixed: register/join rejected
   with `already-registered` (+ close) when `peer.role` is already
   set; expired unpaired rooms swept on register; registrations
   capped at 3 per IP per 60 s (`rate-limited`).
5. **Stale sockets could act on a new room (onClose/forward).**
   Verified: after host-left the viewer kept `paired=true` + code,
   and a stale host close deleted the new host's room. Fixed:
   forward() and onClose() require `room.host === peer ||
   room.viewer === peer`; on host-left the relay now also closes the
   viewer socket (after a 100 ms flush delay).
6. **stop() left authenticated=true (HostController).** Verified:
   stop() never reset `authenticated`. Fixed: stop() calls
   clientDisconnected() (resets authenticated, clientConnected,
   draggingButton, RTT); "paired" also resets authenticated +
   failedAuthAttempts, so a second viewer cannot reuse the first's auth.
7. **LAN regression — viewer-left before auth (handleText).**
   Verified: the first switch ran in both modes, so an unauthenticated
   LAN client sending "viewer-left" cancelled the 10 s auth deadline.
   Fixed: relay control messages handled only when `relayMode` is true.
8. **Old task's failure killed the new one (RelayClient.receiveLoop).**
   Verified: `fail(error, task: self.task)` passed the *current*
   task, not the one that failed. Fixed: `receiveLoop(_ task:)`
   captures its task, ignores callbacks where `task !== self.task`,
   and passes the captured task to fail().
9. **RelayClient data race (task/pendingBytes/didDisconnect).**
   Verified: accessed from caller (MainActor), `queue`, and the
   URLSession callback queue. Fixed: all access confined to `queue`
   (connect/disconnect/isConnected via queue.sync, sends via
   queue.async, identity checks via queue.sync in receiveLoop).
10. **Waiting hosts silently died at 10 min (join + expired).**
    Verified: join on an expired room deleted it with no host
    notification. Fixed: rooms only expire while unpaired
    (`expired()` returns false with a viewer); on an expired join
    the host gets `{"t":"code-expired"}` and re-registers under a
    fresh room code (PIN untouched), and the viewer gets
    `code-expired` without it counting as a failed guess.
11. **No relay error / recovery handling (HostController).**
    Verified: relay `error` messages were ignored and
    onDisconnected left isRunning true with a dead socket. Fixed:
    `handleRelayError` (room-busy/room-full → fresh room code after
    1 s; rate limits shown); `relayDisconnected()` reconnects with
    backoff 2/4/8/16/30 s, up to 5 attempts, then stops with an error.
12. **Cmd shortcuts broken (remote.html + index.html).** Verified:
    `(mods & 7)` excluded Meta (bit 8), so Cmd+C fell through to
    `kd` and typed "c". Fixed: `(mods & 14)` in both keydown and
    keyup handlers, both files.
13. **release.yml build step (xcodebuild -derivedDataPath).**
    Verified: -derivedDataPath with -target and no shared scheme
    fails. Fixed: `SYMROOT="$PWD/build"`, app at
    `build/Release/MacRemoteDesktop.app`, zip + release asset paths
    updated to match.

## Should-fix (1–11) — all fixed

1. Auth deadline in relay mode: "paired" now arms a 10 s deadline;
   on expiry the host sends `{"t":"kick"}`, which the relay consumes
   (closes the viewer, clears the room slot, tells the host
   `viewer-left`). Room stays live for a fresh join.
2. authfail never delivered on locked re-register: PIN rotation no
   longer re-registers (room code is separate), so authfail goes out
   on the same connection; the viewer closes on authfail (see 3).
3. remote.html authfail stuck socket: authfail now closes the socket,
   clears the PIN field, and the overlay returns for a fresh Connect.
4. Enter duplicate sockets: `connecting` guard in both clients
   (button + Enter / double Enter cannot open two sockets).
5. Decoder endless rebuild cap: rebuilds capped at 3 in both clients,
   then an error is shown and the socket is closed; the budget resets
   on a fresh `config`.
6. RelayClient dropped delta frames: `onDroppedFrame` callback —
   HostController forces a keyframe (`capture.requestKeyFrame()`,
   idempotent flag) when the relay drops a delta.
7. Idle host keepalive: host sends `{"t":"keepalive"}` every 25 s in
   relay mode; both relays consume it (paired and unpaired) and never
   forward it.
8. bindCaptureCallbacks actor isolation: checked, no code change —
   the closures are created inside the @MainActor class, so they are
   MainActor-isolated and calls from ScreenCapture's outputQueue hop
   onto the main actor; the hop is serial, so config-before-frame
   ordering holds, and sendText/sendBinary then enqueue onto the
   transport queues. Comment added in code, including the caveat
   that this is NOT compile-verified — the first Xcode build must
   confirm the @MainActor closures store cleanly in ScreenCapture's
   plain function-type properties.
9. Worker forward size cap: paired forwarding now caps text at 64 KB
   and binary at 4 MB (close on oversize), matching the local relay.
10. Inaccurate claims about the Worker seeing PIN/video: corrected
    everywhere (ContentView footer, README Security + architecture,
    remote.html hint) — the relay sees the bytes in transit (TLS
    terminates at Cloudflare), there is no end-to-end encryption.
11. local-relay isMain path comparison: now
    `pathToFileURL(process.argv[1]).href === import.meta.url`.

## Minor (5) — all fixed

- closePeer close code: local-relay now sends a 2-byte big-endian
  status code (RFC 6455), not `Buffer.from(String(code))`.
- Graceful shutdown: local-relay closes the http server on SIGTERM /
  SIGINT before exiting (test harness kills the child with SIGTERM).
- chunkEnqueueTime cleared in makeDecoder (both clients) — stale
  timestamps from a dead decoder no longer skew decode timing.
- PIN sent on 'paired' is the one captured in connect() (pinAtConnect),
  not the current input box contents (remote.html).
- softprops/action-gh-release pinned to commit SHA
  3bb12739c298aeb8a4eeaf626c5b8d85266b0e65 (v2.6.2, verified against
  the GitHub API) instead of the floating @v2 tag.

## Test results (local, 2026-12-26)

`node relay/test-relay.mjs`: **17/17 passed** — register, wrong code,
correct join/pairing, text + binary forwarding both ways, room-busy,
viewer-left + room reuse, double-register (already-registered),
original room still forwards after that attempt, host-left + viewer
socket closed, 3 registrations per IP allowed, 4th rate-limited,
5th wrong join → too-many-attempts + socket close, blocked IP cannot
join even with the correct code.
`node --check` passes for worker.js, room-relay.js, local-relay.js,
test-relay.mjs and both clients' extracted scripts; release.yml
parses as YAML; all 12 Swift files brace/paren/bracket balanced;
pbxproj braces 60/60.

## Still NOT verified — do not claim otherwise

- Nothing Swift has compiled. First test is a clean Xcode build on a
  real Mac — especially RelayClient queue.sync usage, the
  `receiveLoop(_ task:)` identity check, HostController's kick /
  reconnect / keepalive paths, and the ContentView room-code binding.
- No live Cloudflare test. The Worker + Durable Object have never run
  on Cloudflare; the 17/17 local test covers the protocol, not the
  Cloudflare runtime (especially the DO WebSocketPair / accept()
  pattern, setTimeout in the DO, and CF-Connecting-IP).
- No live stream over the relay, no relay RTT or CPU % measured.
- No GitHub Actions run has happened; the release workflow (now
  SYMROOT-based) is untested and no release exists.
- Rate limiting was verified against the local relay only; the
  Worker's per-IP counting depends on CF-Connecting-IP being present.
