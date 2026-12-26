import AppKit
import Combine
import Darwin
import Foundation

/// Orchestrates the whole host: capture → encode → WebSocket → browser,
/// and browser input → CGEventPost. All cross-object state funnels
/// through here so the capture, network and UI threads have one owner.
///
/// Message protocol (all client → host messages are compact JSON text):
///   {"t":"auth","pin":"482910"}          must be the FIRST message
///   (relay mode: the PIN is separate from the room code — the room
///   code only tells the relay which room to join, the PIN is the
///   secret the Mac checks before streaming)
///   {"t":"mm","x":0.5,"y":0.25}          mouse move (normalised)
///   {"t":"mm","x":0.5,"y":0.25,"d":1}    mouse move while dragging
///   {"t":"md","b":0,"x":0.5,"y":0.25}    mouse down (b: 0 left, 1 right, n: click count)
///   {"t":"mu","b":0,"x":0.5,"y":0.25}    mouse up
///   {"t":"wh","d":-1}                    scroll wheel (lines)
///   {"t":"kd","k":"a"}                   printable key down (typed)
///   {"t":"sk","c":36,"d":1}              special key (macOS keycode, d: 1 down / 0 up, f: modifier bits)
///   {"t":"kc","c":8,"d":1,"f":8}         key by keycode with modifiers (Cmd/Ctrl shortcuts)
///   {"t":"kf"}                           ask the encoder for a keyframe
///   {"t":"pong","ms":1712345678901}      reply to the host's ping
///
/// Host → client:
///   {"t":"config","codec":"avc1.640028","w":2560,"h":1440}
///   {"t":"authfail","locked":false}      wrong PIN (locked = PIN was rotated)
///   {"t":"ping","ms":1712345678901}      once a second; RTT from the pong
///   binary frames                         Annex-B H.264 access units
///
/// The config carries no avcC description any more: the stream is
/// Annex-B with SPS/PPS on every keyframe, and WebCodecs expects
/// length-prefixed AVC when a description is present — the old
/// combination could never decode. The codec string is built from
/// the SPS, never hardcoded.
@MainActor
final class HostController: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var clientConnected = false
    @Published private(set) var pin = ""
    @Published private(set) var clientURL = ""
    @Published private(set) var fps = 0
    @Published private(set) var bitrateText = ""
    @Published private(set) var rttText = "—"
    @Published private(set) var framesDropped = 0
    @Published private(set) var encoderQueueDepth = 0
    @Published private(set) var lastError: String?
    /// v2 relay mode: false = LAN (v1, this Mac serves the client),
    /// true = relay (this Mac connects out to the Cloudflare Worker,
    /// Charlotte opens the public client from any Wi-Fi).
    @Published var relayMode = false
    @Published private(set) var relayStatus = ""
    @Published private(set) var relayPaired = false
    /// Room code for relay mode: 8 random characters (XXXX-XXXX),
    /// generated fresh per relay start. It is NOT the PIN — it only
    /// tells the relay which room to join. The PIN (auth.pin) is a
    /// separate 6-digit secret, checked by the Mac after pairing.
    @Published private(set) var roomCode = ""
    private var relayReconnectAttempts = 0
    private var relayReconnectWorkItem: DispatchWorkItem?
    private var keepaliveTimer: Timer?

    private var auth = Auth()
    private let capture = ScreenCapture()
    private let wsServer = WebSocketServer()
    private let httpServer = HttpServer()
    private let relay = RelayClient()
    private let adaptive = AdaptiveController()
    private var pingTimer: Timer?
    private var fpsTimer: Timer?
    private var lastPingSentAt: Date?
    private var lastPingMs: Int?
    private var framesThisSecond = 0
    private var authenticated = false
    private var authDeadline: DispatchWorkItem?
    private var failedAuthAttempts = 0
    private var draggingButton: CGMouseButton?

    /// Bounds of the captured display, in Quartz coordinates
    /// (origin top-left) — the same system CGEvent uses.
    var screen: CGRect { capture.displayBounds }

    init() {
        pin = auth.pin
        bitrateText = adaptive.bitrateText
    }

    // MARK: - Lifecycle

    func start() {
        guard !isRunning else { return }
        if relayMode { startRelay(); return }
        let lan = lanAddress()
        clientURL = "https://\(lan):\(HttpServer.port)"

        // HTTPS first: without it WebCodecs does not exist on a LAN IP.
        // If no cert could be made, the servers still start plain and
        // the window says so — localhost still works, a LAN IP will not.
        let tls = TLSCertificate.parameters(for: lan)
        if tls == nil {
            lastError = "No HTTPS certificate: \(TLSCertificate.lastError ?? "unknown error") — video will only work from http://localhost:8766, not from a LAN address. See README."
        }
        wsServer.tlsParameters = tls
        httpServer.tlsParameters = tls
        wsServer.allowedOrigins = [
            "https://\(lan):8766",
            "https://localhost:8766", "https://127.0.0.1:8766",
            "http://localhost:8766", "http://127.0.0.1:8766",
        ]

        wsServer.onConnect = { [weak self] in
            // Auth must arrive within 10 s or the connection is closed.
            // This runs on the WS queue; hop to MainActor state.
            Task { @MainActor [weak self] in
                guard let self else { return }
                authenticated = false
                failedAuthAttempts = 0
                adaptive.reset()
                let item = DispatchWorkItem { [weak self] in
                    guard let self, !authenticated else { return }
                    // Drop just this client; the listener keeps running.
                    wsServer.disconnectClient()
                }
                authDeadline = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: item)
            }
        }
        wsServer.onDisconnect = { [weak self] in
            Task { @MainActor [weak self] in self?.clientDisconnected() }
        }
        wsServer.onText = { [weak self] text in
            Task { @MainActor [weak self] in self?.handleText(text) }
        }

        do {
            try wsServer.start()
            do {
                try httpServer.start()
            } catch {
                // Clean up the part that did start, or the next launch
                // finds the WebSocket port already taken.
                wsServer.stop()
                throw error
            }
        } catch {
            lastError = "Could not start servers: \(error.localizedDescription) — is another copy already running?"
            return
        }
        isRunning = true
        bindCaptureCallbacks()
        startTimers()
    }

    // MARK: - Relay mode (v2)

    /// Outbound-only mode: connect to the Cloudflare Worker relay
    /// and register under a fresh room code (NOT the PIN — the room
    /// code only names the room, the PIN stays a separate secret
    /// checked after pairing). No inbound ports, no LAN servers,
    /// no self-signed cert — the relay has a real public TLS cert,
    /// and the public client page is served by Cloudflare Pages.
    private func startRelay() {
        guard let relayURL = RelayConfig.relayURL else {
            lastError = "Relay not configured — paste your Worker URL into RelayConfig.swift (see README, v2)."
            return
        }
        roomCode = Self.makeRoomCode()
        relayStatus = "Connecting to relay…"
        relayPaired = false
        authenticated = false
        failedAuthAttempts = 0
        relayReconnectAttempts = 0
        relay.onText = { [weak self] text in
            Task { @MainActor [weak self] in self?.handleText(text) }
        }
        relay.onDisconnected = { [weak self] in
            Task { @MainActor [weak self] in self?.relayDisconnected() }
        }
        relay.onError = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.lastError = message
                self?.relayStatus = message
            }
        }
        relay.onDroppedFrame = { [weak self] in
            // A delta the relay never got cannot be decoded by the
            // viewer — force a keyframe so it resyncs instead of
            // waiting for the next scheduled one (~2 s away).
            // requestKeyFrame is lock-guarded in ScreenCapture, so
            // it is safe to call from the relay queue via this Task.
            Task { @MainActor [weak self] in self?.capture.requestKeyFrame() }
        }
        relay.connect(url: relayURL, code: roomCode)
        isRunning = true
        bindCaptureCallbacks()
        startTimers()
    }

    /// Make a fresh room code: 8 characters from a 32-char alphabet
    /// (no 0/O/1/I/L, so it cannot be misread), shown as XXXX-XXXX.
    /// ~2^40 possibilities — guessing it is not the security; the
    /// per-IP rate limit at the relay plus the separate PIN are.
    static func makeRoomCode() -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let chars = (0..<8).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] }
        return String(chars[0..<4]) + "-" + String(chars[4..<8])
    }

    /// The relay says our room code is gone (expired on a join
    /// attempt, or a collision): make a fresh code and register
    /// again. The PIN is untouched — only the room name changes.
    private func rotateRoomCodeAndRegister() {
        guard relayMode, isRunning, let relayURL = RelayConfig.relayURL else { return }
        roomCode = Self.makeRoomCode()
        relayPaired = false
        relayStatus = "Room code changed — re-registering with the relay…"
        relay.connect(url: relayURL, code: roomCode)
    }

    /// The relay dropped the connection (network blip, relay
    /// restart). Reconnect with backoff instead of leaving
    /// isRunning true with a dead socket and no way back.
    /// Re-registering under the same room code is fine: the relay
    /// deleted the old room when the socket closed.
    private func relayDisconnected() {
        clientDisconnected()
        guard relayMode, isRunning else { return }
        relayReconnectAttempts += 1
        if relayReconnectAttempts > 5 {
            lastError = "Relay connection lost — stopped after 5 reconnect attempts. Start the host again."
            relayStatus = "Connection lost"
            stop()
            return
        }
        let delay = min(2 * Int(pow(2.0, Double(relayReconnectAttempts - 1))), 30)
        relayStatus = "Connection lost — reconnecting in \(delay)s…"
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning, self.relayMode,
                  let relayURL = RelayConfig.relayURL else { return }
            self.relay.connect(url: relayURL, code: self.roomCode)
        }
        relayReconnectWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay), execute: item)
    }

    /// A relay error message (register/join failure). Room collisions
    /// get a fresh code; everything else is shown to the user.
    private func handleRelayError(_ reason: String) {
        switch reason {
        case "room-busy", "room-full":
            relayStatus = "Relay is busy — making a fresh room code…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.rotateRoomCodeAndRegister()
            }
        case "too-many-attempts", "rate-limited":
            lastError = "Relay rate limit hit — too many wrong codes or registrations. Wait a minute, then start the host again."
            relayStatus = "Rate limited by the relay"
        case "bad-code":
            lastError = "Relay refused the room code — this is a bug, the code should always be valid."
        default:
            relayStatus = "Relay error: \(reason)"
        }
    }

    /// Send a text message over whichever transport is active.
    /// The capture, ping and auth code below does not know or care
    /// whether it is talking to the LAN server or the relay.
    private func sendText(_ text: String) {
        if relayMode { relay.sendText(text) } else { wsServer.sendText(text) }
    }

    /// Send a binary video frame over whichever transport is active.
    /// Both transports drop non-keyframes past their pending cap
    /// and never send video to an unauthenticated connection.
    private func sendBinary(_ data: Data, isKeyFrame: Bool) {
        if relayMode { relay.sendBinary(data, isKeyFrame: isKeyFrame) }
        else { wsServer.sendBinary(data, isKeyFrame: isKeyFrame) }
    }

    /// Wire capture → transport. Used by both LAN and relay mode:
    /// config and frames leave in the order the encoder produced
    /// them, with no hop to the main actor (a keyframe must never
    /// overtake its config).
    ///
    /// Actor isolation, checked (Claude v2 should-fix #8): these
    /// closures are created inside this @MainActor class, so they
    /// are MainActor-isolated — when ScreenCapture calls them from
    /// its outputQueue, the call hops onto the main actor to run.
    /// That hop is serial (the main actor runs one task at a time)
    /// and outputQueue invokes the closures in order, so config
    /// still leaves before the frame that needs it, and no mutable
    /// state is ever touched from two threads at once. The hop
    /// costs a little latency per frame; the alternative (a
    /// nonisolated send path) would race the @Published state.
    /// NOT compile-verified: Xcode cannot run here, so the first
    /// Mac build must confirm the @MainActor closures store cleanly
    /// in ScreenCapture's plain function-type properties.
    private func bindCaptureCallbacks() {
        capture.onConfig = { [weak self] codec, width, height in
            self?.sendText(
                #"{"t":"config","codec":"\#(codec)","w":\#(width),"h":\#(height)}"#)
        }
        capture.onEncodedFrame = { [weak self] data, isKeyFrame in
            self?.sendBinary(data, isKeyFrame: isKeyFrame)
            Task { @MainActor [weak self] in self?.framesThisSecond += 1 }
        }
        capture.onError = { [weak self] error in
            Task { @MainActor [weak self] in
                self?.lastError = error.localizedDescription
                self?.stop()
            }
        }
    }

    private func startTimers() {
        pingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.sendPing() }
        }
        fpsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                fps = framesThisSecond
                framesThisSecond = 0
                framesDropped = capture.framesDropped
                // 0 or 1: the encoder holds at most one frame in flight
                // by design (see ScreenCapture) — anything above 1
                // here would mean the drop rule is not working.
                encoderQueueDepth = capture.isEncoding ? 1 : 0
            }
        }
        // Relay keepalive: an idle host (no viewer yet) sends a
        // tiny keepalive every 25 s so the relay / any middlebox
        // does not time the socket out while it waits.
        keepaliveTimer = Timer.scheduledTimer(withTimeInterval: 25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.relayMode else { return }
                self.sendText(#"{"t":"keepalive"}"#)
            }
        }
    }

    func stop() {
        pingTimer?.invalidate(); pingTimer = nil
        fpsTimer?.invalidate(); fpsTimer = nil
        keepaliveTimer?.invalidate(); keepaliveTimer = nil
        relayReconnectWorkItem?.cancel(); relayReconnectWorkItem = nil
        relayReconnectAttempts = 0
        authDeadline?.cancel()
        Task { await capture.stop() }
        wsServer.stop()
        httpServer.stop()
        relay.disconnect()
        relayPaired = false
        relayStatus = ""
        adaptive.reset()
        // clientDisconnected() resets authenticated, clientConnected,
        // draggingButton and RTT — stop() must not leave a stale
        // authenticated=true behind, or the next start in relay mode
        // would accept input without a PIN (must-fix #6).
        clientDisconnected()
        isRunning = false
    }

    // MARK: - Client messages

    private func handleText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["t"] as? String else { return }

        // Relay control messages arrive before auth (the viewer is
        // paired by the relay before it ever sends the PIN), so they
        // are handled before the auth gate below — they carry no
        // video and grant nothing by themselves.
        //
        // Relay-only (must-fix #7): in LAN mode these types must
        // NOT be honoured — an unauthenticated LAN client sending
        // "viewer-left" used to cancel the 10 s auth deadline and
        // hold the slot. In LAN mode they fall through to the auth
        // gate below and are ignored.
        if relayMode {
            switch type {
            case "registered":
                relayReconnectAttempts = 0
                relayStatus = "Room code registered — waiting for Charlotte…"
                return
            case "paired":
                // A new viewer: auth starts over. Resetting
                // authenticated here is what stops a second viewer
                // reusing the first viewer's auth (must-fix #6).
                authenticated = false
                failedAuthAttempts = 0
                relayPaired = true
                relayReconnectAttempts = 0
                relayStatus = "Charlotte connected — waiting for the PIN…"
                // Auth deadline, relay mode (should-fix #1): the
                // viewer has 10 s to send the PIN, then the host
                // kicks it — the relay closes the viewer socket and
                // the room stays live for a fresh join.
                authDeadline?.cancel()
                let item = DispatchWorkItem { [weak self] in
                    guard let self, self.relayMode, self.isRunning, !self.authenticated else { return }
                    self.sendText(#"{"t":"kick"}"#)
                }
                authDeadline = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: item)
                return
            case "viewer-left":
                // Viewer left: the relay room stays live, so she can
                // reconnect with the same code. Stop capture, stay
                // registered — do not disconnect the relay.
                relayPaired = false
                clientDisconnected()
                return
            case "host-left":
                return // the host never receives this; ignore it
            case "code-expired":
                // Our room died while a viewer tried to join it.
                // Make a fresh room code and re-register; the PIN
                // is untouched, only the room name changes.
                rotateRoomCodeAndRegister()
                return
            case "error":
                if let reason = json["reason"] as? String { handleRelayError(reason) }
                return
            case "keepalive":
                return
            default:
                break
            }
        }

        // Auth gate: nothing but "auth" is honoured before the PIN.
        // A second "auth" after a good one is ignored, not re-checked.
        guard authenticated || type == "auth" else { return }
        switch type {
        case "auth":
            if authenticated { return }
            if let candidate = json["pin"] as? String, auth.verify(candidate) {
                authenticated = true
                failedAuthAttempts = 0
                authDeadline?.cancel()
                clientConnected = true
                relayStatus = "Streaming"
                if !relayMode { wsServer.setAuthenticated(true) }
                Task {
                    do { try await capture.start() }
                    catch { lastError = error.localizedDescription }
                }
            } else {
                failedAuthAttempts += 1
                // 5 wrong guesses: the PIN is thrown away and a new
                // one is shown in the host window. A brute-force
                // attempt against a 6-digit PIN has to start over.
                var locked = false
                if failedAuthAttempts >= 5 {
                    auth.rotate()
                    pin = auth.pin
                    failedAuthAttempts = 0
                    locked = true
                }
                sendText(#"{"t":"authfail","locked":\#(locked)}"#)
                if relayMode {
                    // In relay mode there is no LAN client to drop,
                    // and no re-register: the room code is separate
                    // from the PIN, so a PIN rotation does not kill
                    // the room. The authfail message goes out on the
                    // same relay connection (the old code
                    // disconnected immediately, so it was never
                    // delivered — should-fix #2), the viewer closes
                    // itself on authfail, and the room stays live
                    // under the same code. The new PIN is shown in
                    // the host window; Charlotte just types it.
                    if locked {
                        relayStatus = "PIN changed — tell Charlotte the new PIN (same room code)"
                    }
                } else {
                    // Give the authfail message a moment to go out, then
                    // drop just this client — the listener keeps running.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                        self?.wsServer.disconnectClient()
                    }
                }
            }
        case "ping":
            // Client-side RTT probe: echo it straight back so the
            // browser can measure round-trip time itself.
            if let ms = json["ms"] as? Int {
                sendText(#"{"t":"pong","ms":\#(ms)}"#)
            }
        case "pong":
            // RTT is measured host-side from when the ping was sent.
            // The echoed ms must match the ping we actually sent —
            // without that check, a pong delayed past the next ping
            // would be read against the new send time and look fast.
            if let ms = json["ms"] as? Int, ms == lastPingMs, let sentAt = lastPingSentAt {
                let rtt = Date().timeIntervalSince(sentAt)
                rttText = String(format: "%.0f ms", rtt * 1000)
                if let newBitrate = adaptive.observe(rtt: rtt) {
                    capture.setBitrate(newBitrate)
                    bitrateText = adaptive.bitrateText
                }
            }
        case "kf":
            capture.requestKeyFrame()
        case "mm":
            if let x = json["x"] as? Double, let y = json["y"] as? Double {
                let dragging = (json["d"] as? Int) == 1
                InputInjector.mouseMove(x: x, y: y, screen: screen,
                                        dragging: dragging,
                                        button: draggingButton ?? .left)
            }
        case "md", "mu":
            if let b = json["b"] as? Int, let x = json["x"] as? Double, let y = json["y"] as? Double {
                let button: CGMouseButton = b == 1 ? .right : .left
                let clicks = max(1, min(3, (json["n"] as? Int) ?? 1))
                if type == "md" {
                    draggingButton = button
                    InputInjector.mouseDown(button: button, x: x, y: y, screen: screen, clickCount: clicks)
                } else {
                    draggingButton = nil
                    InputInjector.mouseUp(button: button, x: x, y: y, screen: screen, clickCount: clicks)
                }
            }
        case "wh":
            if let d = json["d"] as? Double {
                InputInjector.scroll(deltaY: max(-10, min(10, d)))
            }
        case "kd":
            if let key = json["k"] as? String, !key.isEmpty { InputInjector.typeText(key) }
        case "sk":
            if let code = json["c"] as? Int, let down = json["d"] as? Int {
                let clamped = max(0, min(255, code))
                let flags = InputInjector.flags(from: (json["f"] as? Int) ?? 0)
                InputInjector.specialKey(keyCode: CGKeyCode(clamped), keyDown: down == 1, flags: flags)
            }
        case "kc":
            if let code = json["c"] as? Int, let down = json["d"] as? Int {
                let clamped = max(0, min(255, code))
                let flags = InputInjector.flags(from: (json["f"] as? Int) ?? 0)
                InputInjector.keyEvent(keyCode: CGKeyCode(clamped), keyDown: down == 1, flags: flags)
            }
        default:
            break
        }
    }

    private func sendPing() {
        guard clientConnected else { return }
        lastPingSentAt = Date()
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        lastPingMs = ms
        sendText(#"{"t":"ping","ms":\#(ms)}"#)
    }

    private func clientDisconnected() {
        clientConnected = false
        authenticated = false
        relayPaired = false
        draggingButton = nil
        authDeadline?.cancel()
        rttText = "—"
        adaptive.reset()
        Task { await capture.stop() }
    }

    /// Best-effort LAN address for the "open this URL" line in the UI.
    /// Falls back to localhost if no interface is up.
    private func lanAddress() -> String {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return "localhost" }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let ifaAddr = ptr.pointee.ifa_addr else { continue }
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & Int32(IFF_UP)) != 0, (flags & Int32(IFF_LOOPBACK)) == 0,
                  ifaAddr.pointee.sa_family == UInt8(AF_INET),
                  String(cString: ptr.pointee.ifa_name) == "en0" || String(cString: ptr.pointee.ifa_name) == "en1"
            else { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(ifaAddr, socklen_t(ifaAddr.pointee.sa_len),
                        &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
            address = String(cString: hostname)
            break
        }
        return address ?? "localhost"
    }
}
