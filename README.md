# Mac Remote Desktop — v2 (relay) + v1 (LAN)

Low-overhead macOS remote desktop: a native Mac host + a browser client.
Full screen + mouse/keyboard, from any modern browser.

Two ways to connect — same Mac app, same screen, same PIN:

| Mode | Who can connect | Setup for the viewer |
|---|---|---|
| **LAN (v1)** | Same Wi-Fi only | Open `https://<mac-ip>:8766`, accept the self-signed cert warning once, enter the PIN |
| **Relay (v2)** | Any Wi-Fi, anywhere | Open the public link, enter the room code, then the PIN. No install, no cert warning, nothing else |

**No audio, no file transfer.** Screen + input only, on purpose —
every extra feature is extra CPU, extra buffering, and extra lag.

> Zero lag is impossible — light still takes time to travel, and so do
> packets. LAN is near-instant (typically well under 100 ms
> glass-to-glass on good Wi-Fi). Relay adds a round trip through
> Cloudflare (Mac → relay → browser, and back for input), so expect
> noticeably more lag than LAN — roughly the relay round-trip on top
> of LAN. The target host CPU on an M2 / M5 Mac is still **under 5%**
> while streaming; the relay adds no CPU to either device, it only
> forwards.

## Charlotte: the steps (relay mode)

1. Open the link Luke sends you (a normal `https://` page — it looks
   like any other website, no download, no warning to click through).
2. Type the **room code** shown on Luke's Mac app window
   (8 letters/digits, like `ABCD-EFGH` — it only finds the Mac).
3. Type the **PIN** shown under it (6 digits — that is what unlocks
   the screen; it changes every launch, and after 5 wrong guesses).
4. The Mac screen appears. Move the mouse, click, drag, type —
   including Cmd/Ctrl shortcuts. Close the tab to end the session.

That is all. No install on her laptop, any modern browser
(Chrome / Edge / Safari 17+ — WebCodecs is required). If the room
code does not work, it has probably expired (unpaired rooms live
10 minutes — the Mac makes a fresh one automatically) or you typed
it wrong; 5 wrong codes from one place blocks that place for a
minute. If the PIN does not work, ask Luke for the fresh one on his
Mac window — the room code stays the same.

## How v2 works (relay architecture)

```
Luke's Mac (host app)                Cloudflare                 Charlotte's laptop
┌─────────────────────┐   wss://    ┌──────────────────────┐   wss://   ┌──────────────────┐
│ ScreenCaptureKit    │ ───────────► │ Worker + Durable     │ ◄───────── │ Pages site       │
│ VideoToolbox H.264  │  register   │ Object relay         │  join      │ remote.html      │
│ (hardware encode)   │  room code  │ pairs by room code,  │  room code │ WebCodecs decode │
│ RelayClient (out)   │ ◄────────── │ code, forwards only  │ ─────────► │ (hardware)       │
└─────────────────────┘  video+input └──────────────────────┘  video+input └──────────────────┘
```

- **Both sides connect OUT.** The Mac opens a `wss://` connection to
  the relay; Charlotte's browser opens one too. Neither side listens
  on the internet, no inbound ports, no firewall changes, no port
  forwarding — ever. Either side works from any Wi-Fi, including
  school / public Wi-Fi that blocks inbound connections.
- **The relay only forwards.** It pairs one host + one viewer by the
  room code, then passes messages through verbatim and keeps nothing.
  It never decodes, stores or logs video or input — there is no
  logging of message contents or codes anywhere in the relay code.
  It does see the bytes in transit (TLS terminates at Cloudflare),
  so there is no end-to-end encryption — see "Security" below.
- **Two gates, not one, and they are different values.** The relay
  checks the room code before pairing (5 failed joins from one IP
  in a minute blocks that IP for a minute), and the Mac *still*
  checks the separate 6-digit PIN before it starts streaming
  (`{"t":"auth"}`). Knowing the room code alone gets you nothing.
  Video is only ever sent to a connection that passed the PIN.
  If the connection drops, the host reconnects with backoff (up to
  5 tries); if a viewer joins and never sends the PIN within 10 s,
  the host kicks it. An idle host sends a keepalive every 25 s.
- **Same message protocol.** Relay traffic is the exact v1 protocol
  (`config` / `auth` / `ping` / `pong` / `mm` / `md` / `mu` / `wh` /
  `kd` / `sk` / `kc` / `kf` + binary Annex-B H.264 frames), plus
  relay control messages (`register` / `join` / `registered` /
  `paired` / `error` / `host-left` / `viewer-left`) that the relay
  consumes and never forwards. The capture, input and adaptive-
  bitrate code does not know which transport it is on.
- **Low lag is kept.** Hardware H.264 on the Mac, WebCodecs hardware
  decode in the browser, 30 fps cap, frames dropped instead of
  queued (on the Mac, in the relay's pending cap, and in the
  browser), adaptive bitrate 8 → 4 → 2 → 1 Mbps from measured RTT.
  The relay is the one extra hop — that is the honest cost of
  reaching another Wi-Fi, and it is why LAN is still the fallback
  when you are on the same Wi-Fi.

## How it stays fast (the low-lag design)

| Choice | Why it matters |
|---|---|
| Native Swift app, no Electron | No Chromium renderer running on the host just to stream a screen |
| ScreenCaptureKit | Apple's zero-copy screen capture; no polling screenshots |
| VideoToolbox hardware H.264 | Encode runs on the media engine, not the CPU cores |
| 30 fps cap, queue depth 3 (minimum) | A queued frame is a late frame — v2 **drops** frames instead of queueing them |
| Adaptive bitrate from measured RTT | Ping/pong every second; bitrate steps 8 → 4 → 2 → 1 Mbps as RTT rises, and recovers when it falls |
| One WebSocket per side, no extra hops | Screen frames (binary) + input (compact JSON) + ping/pong share one connection each way; the relay is the only hop |
| WebCodecs `VideoDecoder` in the browser | Hardware decode straight to canvas — no MSE / `<video>` buffering lag |
| No framework, no build step (client) | `web/remote.html` is one plain HTML/JS file; nothing to bundle, nothing to wait for |

## Deploy the relay + public client (Luke — one-time, ~15 minutes)

Nothing below is deployed yet — **there is no live relay URL and
no live public client link until you do these steps.** Do not send
Charlotte a link until step 3 is done and step 4 is tested.

You need: your Cloudflare account (the one you already use for the
other sites), and `wrangler` (Cloudflare's command line tool).

### 1. Deploy the Worker relay

```sh
cd relay
npx wrangler login          # first time only, in your Cloudflare account
npx wrangler deploy         # deploys mac-remote-relay
```

Wrangler prints a URL like
`https://mac-remote-relay.<your-account>.workers.dev`.
Check it is alive: open `https://…workers.dev/` in a browser —
you should see `{"ok":true,"service":"mac-remote-relay","version":"v2"}`.

### 2. Paste the relay URL into the Mac app and the client

- In `MacRemoteDesktop/MacRemoteDesktop/RelayConfig.swift`, set
  `relayWebSocketURLString` to that URL **plus `/ws`**:
  `wss://mac-remote-relay.<your-account>.workers.dev/ws`
- In `web/remote.html`, set `RELAY_URL` (near the top of the
  `<script>`) to the same `wss://…/ws` URL.
- Also in `RelayConfig.swift`, set `publicClientURLString` to the
  Pages URL from step 3 (below) once you have it, so the Mac window
  shows Charlotte the right link.

### 3. Publish the public client on Cloudflare Pages

1. Cloudflare dashboard → Workers & Pages → Create → Pages →
   Connect to Git → pick `DinoLL288/mac-remote-desktop` →
   branch `feature/remote-relay` (or `main` after it is merged).
2. Framework preset: **None**. Build command: *(leave empty)*.
   Output directory: **`web`**. (The client is a plain static
   file; there is nothing to build.)
3. Deploy. Pages gives you a URL like
   `https://mac-remote.pages.dev` — the client is at
   `https://mac-remote.pages.dev/remote.html`. That is the link
   Charlotte opens. It has a real public HTTPS cert, so her
   browser trusts it with no warning.

### 4. Test it (before sending Charlotte anything)

1. On your Mac, build the app from the `feature/remote-relay`
   branch, flip the **"From anywhere (relay)"** switch in the host
   window, and start it. It should say "Room code registered —
   waiting for Charlotte…" and show the room code + PIN + the
   public link.
2. On another Wi-Fi (phone hotspot is the honest test — same
   Wi-Fi proves nothing), open the public link, enter the room
   code, then the PIN. The screen should appear. Move the mouse,
   type, try a shortcut (Cmd+C must copy, not type "c").
3. Also test the wrong-code path once: a wrong code should say
   "No Mac is waiting with that room code", and 5 wrong guesses
   from one place should block that place for a minute.

### 5. Test the relay without Cloudflare (optional, dev only)

```sh
node relay/test-relay.mjs   # spawns relay/local-relay.js, 17 checks
```

`relay/local-relay.js` is the same room/code protocol in plain
Node (no dependencies) for testing. It is **not** the deployed
relay: it is plain `ws://` on localhost, so a browser page served
over `https://` cannot connect to it, and it must never be exposed
to the internet.

## Security — read this

- **No inbound ports, ever.** Both modes: LAN listens only on your
  local network; relay mode listens on nothing at all.
- **Room code + PIN auth, twice, separate values.** The relay pairs
  only on the exact 8-character room code, and the Mac still
  verifies the separate 6-digit PIN before streaming. 5 failed
  joins from one IP in a minute blocks that IP for a minute; 5
  wrong PINs at the Mac rotates the PIN (the room code stays the
  same — Charlotte just types the new PIN). Unpaired rooms expire
  after 10 minutes; an active session never expires mid-stream.
- **The relay can see the bytes, so there is no end-to-end
  encryption.** It forwards bytes and keeps nothing — no video, no
  input, no logs of either — but TLS terminates at Cloudflare, so
  the relay (and Cloudflare) can see the screen and PIN bytes in
  transit. It does not decode them into a picture, and it does not
  store them, but do not treat the relay as private: only use it
  with someone you trust.
- **TLS everywhere in relay mode.** Public client is `https://`
  (Pages cert), relay socket is `wss://` (Workers cert). No
  self-signed cert on Charlotte's side at all.
- **One viewer at a time.** A second browser joining the same code
  gets `room-busy`. If the viewer leaves, the room stays live for
  the same code until it expires or the host leaves, so she can
  reconnect. If the host leaves, the room is deleted.
- Grant only the two macOS permissions below, and only to this app.

## What you need

- A Mac with Apple silicon (M2 / M5), macOS 14 or later
- Xcode 15+ (free from the App Store)
- LAN mode: both devices on the same Wi-Fi
- Relay mode: both devices on any internet connection, plus the
  deployed relay + Pages site from above

## Build on your Mac

1. Clone this repo, check out the `feature/remote-relay` branch,
   and open `MacRemoteDesktop/MacRemoteDesktop.xcodeproj` in Xcode.
2. Select the `MacRemoteDesktop` target → **Signing & Capabilities** →
   pick your team (any free Apple ID works for running on your own Mac).
   The app is **not sandboxed** — sandboxing breaks `CGEventPost`
   input injection, so it is deliberately off.
3. Product → Run (⌘R).

On first run macOS asks for two permissions — grant both:

- **System Settings → Privacy & Security → Screen Recording** →
  turn on `MacRemoteDesktop`
- **System Settings → Privacy & Security → Accessibility** →
  turn on `MacRemoteDesktop` (this is what lets the browser's mouse
  and keyboard actually move / type on your Mac)

Quit and relaunch the app after granting them.

## Run it — relay mode

1. Launch the app, flip **"From anywhere (relay)"** on, and start it.
   It shows the public link, the room code and the PIN.
2. Send Charlotte the link + the room code + the PIN (separately is
   safer — the link alone is useless without the code, the code
   alone is useless without the PIN, and the PIN alone is useless
   without the code).
3. She opens the link, types the room code, then the PIN, and your
   screen appears.

## Run it — LAN mode (v1, still works)

1. Launch the app with the relay switch **off**. It shows:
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

LAN ports: **8766** serves the web client (HTTPS), **8765** is the
WebSocket (WSS, screen + input). Nothing else listens. Relay mode
uses neither port — it only connects out to the Worker.

## HTTPS — LAN mode only (read this first)

WebCodecs `VideoDecoder` only exists in a **secure context**. Plain
`http://192.168.x.x` is *not* secure — the decoder would simply be
missing and the page would show nothing. So the LAN host serves
**HTTPS** on port 8766 and **WSS** on port 8765, with a self-signed
certificate it makes itself on first launch (2048-bit RSA, SAN = your
Mac's LAN IP, 127.0.0.1, localhost; stored in
`~/Library/Application Support/MacRemoteDesktop/`).

**First visit from a new browser (LAN only):**
1. Open the `https://<mac-ip>:8766` address the Mac app shows.
2. The browser warns the certificate is not trusted — click
   **Advanced → Proceed** (Chrome) / **Show Details → visit this
   website** (Safari). This is expected: the cert is yours, not a
   public CA's. It is the same cert for the page and the video
   socket, so you only do this once per browser.
3. Enter the PIN. If the browser still says video is unavailable,
   check the address bar starts with `https://`, not `http://`.

Relay mode has none of this: Pages and Workers both use real
public certs, so Charlotte never sees a warning.

**Fallbacks if HTTPS cannot be made** (the host window will say so):
- Open the client **on the Mac itself** at `http://localhost:8766` —
  localhost counts as secure, so video works over plain HTTP there.
- Chrome only, test devices: `chrome://flags/#unsafely-treat-insecure-origin-as-secure`,
  add `http://<mac-ip>:8766`, restart Chrome. Not recommended as a
  daily setup.

## Releases — download the Mac app

Tagged releases are built by GitHub Actions (`.github/workflows/release.yml`):
push a tag like `v1.0.0` (or run the workflow manually and type a tag)
and the workflow builds the app on `macos-latest` with `xcodebuild`
(Release, ad-hoc signing — no certificates, no provisioning, no
notarization) and publishes `MacRemoteDesktop-macOS.zip` on the
release page.

> **No release exists yet.** Do not claim one does until a workflow
> run goes green. The workflow file itself cannot be pushed by the
> bot account (its token lacks workflow scope) — Luke pushes
> `.github/workflows/release.yml` as DinoLL288 (via OpenCode / git
> on his Mac). The build also needed a fix first: the project
> referenced an `AppIcon` / `AccentColor` asset catalog that did not
> exist, so those two build settings were removed (the app uses the
> default icon) rather than shipping a fake icon.

First time you open the downloaded app, Gatekeeper will complain
because it is not notarized — right-click the app → **Open**, or
remove the quarantine flag:
`xattr -d com.apple.quarantine MacRemoteDesktop.app`
That is expected for a personal, unsigned build.

## Project layout

```
.github/workflows/release.yml  GitHub Actions: build + release on v* tags
MacRemoteDesktop/
  MacRemoteDesktop.xcodeproj/   Xcode project (Swift 5.9+, macOS 14+)
  MacRemoteDesktop/
    MacRemoteDesktopApp.swift   @main entry point
    ContentView.swift           Host UI: address, PIN, LAN/relay switch, live stats
    HostController.swift        Orchestrates capture → encode → send (LAN or relay)
    ScreenCapture.swift         ScreenCaptureKit + VideoToolbox H.264
    WebSocketServer.swift       Minimal WebSocket server (Network framework, LAN)
    HttpServer.swift            Serves web/index.html on :8766 (HTTPS, LAN)
    TLSCertificate.swift        Self-signed cert (openssl) for LAN HTTPS/WSS
    RelayClient.swift           Outbound WSS client for relay mode (v2)
    RelayConfig.swift           Relay + public client URLs (paste after deploy)
    InputInjector.swift         CGEventPost mouse / keyboard
    Auth.swift                  Per-launch 6-digit PIN (+ rotate on lockout)
    AdaptiveController.swift    RTT → bitrate + frame-drop policy
relay/
  worker.js                     Cloudflare Worker entry (routes /ws to the DO)
  room-relay.js                 Durable Object: rooms, pairing, forwarding
  wrangler.toml                 Worker config (deploy with `npx wrangler deploy`)
  local-relay.js                Same protocol in plain Node, for local tests only
  test-relay.mjs                End-to-end relay test (node relay/test-relay.mjs)
web/
  index.html                    LAN browser client (no framework, no build step)
  remote.html                   Public relay client (same decoder/input, relay connect)
```

## What v2 does NOT do (deliberately)

- No audio, no clipboard sync, no file transfer
- No multi-client sessions — one browser at a time; a second
  connection is refused while one is active
- No software video encode anywhere — if VideoToolbox hardware
  encode is unavailable, the host refuses to start rather than
  falling back to a slow CPU encoder
- The relay stores nothing and logs no traffic — if the relay
  restarts mid-session, the session ends and both sides reconnect
  with a fresh code

## Troubleshooting

| Symptom | Fix |
|---|---|
| Black screen in the browser | Screen Recording permission — grant it, quit, relaunch |
| Mouse moves in the browser but not on the Mac | Accessibility permission — grant it, quit, relaunch |
| `VideoDecoder is not defined` / "Not a secure page" (LAN) | You opened `http://<ip>` — use the `https://` address from the Mac app and accept the cert warning once |
| Relay: "No Mac is waiting with that room code" | Code wrong, expired (10 min unpaired), or the Mac is not in relay mode / not running. Check the code on the Mac window |
| Relay: "Too many wrong codes" | 5 wrong guesses from your IP blocked it for a minute — wait, then try again |
| Relay: "Could not reach the relay" | Internet down, or the Worker URL in `remote.html` / `RelayConfig.swift` is wrong or the Worker is not deployed yet |
| Relay: page loads but video never starts | The Mac must be in relay mode *and* the viewer must send the PIN after pairing — check the Mac window says "Streaming" |
| Certificate warning every visit (LAN) | Expected for a self-signed cert until it is trusted; in Keychain Access you can set it to "Always Trust" |
| Mouse clicks land mirrored vertically | Fixed in v1 (Quartz is top-left, not bottom-left) — make sure you are on the latest build |
| Choppy / high RTT | Move closer to the Wi-Fi router; the host drops bitrate automatically, but it can't fix a bad network. Relay mode is always slower than LAN — that is the relay round-trip, not a bug |
| PIN rejected | The PIN changes every launch — and after 5 wrong guesses. Read it from the Mac app window, not an old screenshot |

## Status

v2 (relay) is built on branch `feature/remote-relay` — **not merged,
not deployed, not verified on a real Mac.** The relay protocol was
verified end-to-end locally (`node relay/test-relay.mjs`, 17/17
checks: register, wrong code, pairing, text + binary forwarding
both ways, room-busy, viewer-left + room reuse, double-register,
host-left + viewer socket closed, registration rate limit,
failed-join rate limit + IP block). Claude reviewed v2 on 2026-12-26
(chat 293a65f0, verdict: NOT ready to expose publicly — 13 must-fix,
11 should-fix, 5 minor) and all 13 must-fix items were fixed locally
afterwards (see `CLAUDE_REVIEW.md`, "v2 fixes" section). The Swift
code is written against the real ScreenCaptureKit / VideoToolbox /
Network / URLSessionWebSocketTask APIs, but it was assembled on
Linux, where Xcode cannot run. First real test is: deploy the Worker
+ Pages site, build in Xcode on the M2/M5, grant the two permissions,
flip relay mode on, and connect from another Wi-Fi with the room
code + PIN.
