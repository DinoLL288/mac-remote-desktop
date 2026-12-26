import AppKit
import Darwin
import Foundation

/// Orchestrates the whole host: capture → encode → WebSocket → browser,
/// and browser input → CGEventPost. All cross-object state funnels
/// through here so the capture, network and UI threads have one owner.
///
/// Message protocol (all client → host messages are compact JSON text):
///   {"t":"auth","pin":"482910"}          must be the FIRST message
///   {"t":"mm","x":0.5,"y":0.25}          mouse move (normalised)
///   {"t":"md","b":0,"x":0.5,"y":0.25}    mouse down (b: 0 left, 1 right)
///   {"t":"mu","b":0,"x":0.5,"y":0.25}    mouse up
///   {"t":"wh","d":-1}                    scroll wheel (lines)
///   {"t":"kd","k":"a"}                   printable key down (typed)
///   {"t":"sk","c":36,"d":1}              special key (macOS keycode, d: 1 down / 0 up)
///   {"t":"pong","ms":1712345678901}      reply to the host's ping
///
/// Host → client:
///   {"t":"config","codec":"avc1.640028","avcc":"<base64>","w":2560,"h":1440}
///   {"t":"ping","ms":1712345678901}      once a second; RTT from the pong
///   binary frames                         Annex-B H.264 access units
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

    private let auth = Auth()
    private let capture = ScreenCapture()
    private let wsServer = WebSocketServer()
    private let httpServer = HttpServer()
    private let adaptive = AdaptiveController()
    private var pingTimer: Timer?
    private var fpsTimer: Timer?
    private var lastPingSentAt: Date?
    private var framesThisSecond = 0
    private var authenticated = false
    private var authDeadline: DispatchWorkItem?

    var screen: CGRect { NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1920, height: 1080) }

    init() {
        pin = auth.pin
        bitrateText = adaptive.bitrateText
    }

    // MARK: - Lifecycle

    func start() {
        guard !isRunning else { return }
        wsServer.onConnect = { [weak self] in
            // Auth must arrive within 10 s or the connection is closed.
            // This runs on the WS queue; hop to MainActor state.
            Task { @MainActor [weak self] in
                guard let self else { return }
                authenticated = false
                let item = DispatchWorkItem { [weak self] in
                    guard let self, !authenticated else { return }
                    wsServer.stop()
                    // Restart listening so the next browser can try.
                    try? wsServer.start()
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
            try httpServer.start()
        } catch {
            lastError = "Could not start servers: \(error.localizedDescription) — is another copy already running?"
            return
        }
        clientURL = http://\(lanAddress()):\(HttpServer.port)"
        isRunning = true

        capture.onConfig = { [weak self] avcc, width, height in
            Task { @MainActor [weak self] in
                self?.wsServer.sendText(
                    #"{"t":"config","codec":"avc1.640028","avcc":"\#(avcc.base64EncodedString())","w":\#(width),"h":\#(height)}"#)
            }
        }
        capture.onEncodedFrame = { [weak self] data, _ in
            // Send straight from the encoder callback queue — no hop
            // through the main thread, no queueing on the way out.
            self?.wsServer.sendBinary(data)
            Task { @MainActor [weak self] in self?.framesThisSecond += 1 }
        }
        capture.onError = { [weak self] error in
            Task { @MainActor [weak self] in
                self?.lastError = error.localizedDescription
                self?.stop()
            }
        }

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
    }

    func stop() {
        pingTimer?.invalidate(); pingTimer = nil
        fpsTimer?.invalidate(); fpsTimer = nil
        authDeadline?.cancel()
        Task { try? await capture.stop() }
        wsServer.stop()
        httpServer.stop()
        clientConnected = false
        isRunning = false
    }

    // MARK: - Client messages

    private func handleText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["t"] as? String else { return }

        // Auth gate: nothing but "auth" is honoured before the PIN.
        guard authenticated || type == "auth" else { return }
        switch type {
        case "auth":
            if let candidate = json["pin"] as? String, auth.verify(candidate) {
                authenticated = true
                authDeadline?.cancel()
                clientConnected = true
                Task {
                    do { try await capture.start() }
                    catch { lastError = error.localizedDescription }
                }
            } else {
                wsServer.stop()
                try? wsServer.start()
            }
        case "ping":
            // Client-side RTT probe: echo it straight back so the
            // browser can measure round-trip time itself.
            if let ms = json["ms"] as? Int {
                wsServer.sendText(#"{"t":"pong","ms":\#(ms)}"#)
            }
        case "pong":
            // RTT is measured host-side from when the ping was sent,
            // not from the echoed timestamp — the echo is only there
            // so a delayed pong cannot be mistaken for a fresh one.
            if let sentAt = lastPingSentAt {
                let rtt = Date().timeIntervalSince(sentAt)
                rttText = String(format: "%.0f ms", rtt * 1000)
                if let newBitrate = adaptive.observe(rtt: rtt) {
                    capture.setBitrate(newBitrate)
                    bitrateText = adaptive.bitrateText
                }
            }
        case "mm":
            if let x = json["x"] as? Double, let y = json["y"] as? Double {
                InputInjector.mouseMove(x: x, y: y, screen: screen)
            }
        case "md", "mu":
            if let b = json["b"] as? Int, let x = json["x"] as? Double, let y = json["y"] as? Double {
                let button: CGMouseButton = b == 1 ? .right : .left
                if type == "md" { InputInjector.mouseDown(button: button, x: x, y: y, screen: screen) }
                else { InputInjector.mouseUp(button: button, x: x, y: y, screen: screen) }
            }
        case "wh":
            if let d = json["d"] as? Double { InputInjector.scroll(deltaY: d) }
        case "kd":
            if let key = json["k"] as? String, !key.isEmpty { InputInjector.typeText(key) }
        case "sk":
            if let code = json["c"] as? Int, let down = json["d"] as? Int {
                InputInjector.specialKey(keyCode: CGKeyCode(code), keyDown: down == 1)
            }
        default:
            break
        }
    }

    private func sendPing() {
        guard clientConnected else { return }
        lastPingSentAt = Date()
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        wsServer.sendText(#"{"t":"ping","ms":\#(ms)}"#)
    }

    private func clientDisconnected() {
        clientConnected = false
        authenticated = false
        authDeadline?.cancel()
        rttText = "—"
        Task { try? await capture.stop() }
    }

    /// Best-effort LAN address for the "open this URL" line in the UI.
    /// Falls back to localhost if no interface is up.
    private func lanAddress() -> String {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return "localhost" }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & Int32(IFF_UP)) != 0, (flags & Int32(IFF_LOOPBACK)) == 0,
                  ptr.pointee.ifa_addr.pointee.sa_family == UInt8(AF_INET),
                  String(cString: ptr.pointee.ifa_name) == "en0" || String(cString: ptr.pointee.ifa_name) == "en1"
            else { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(ptr.pointee.ifa_addr, socklen_t(ptr.pointee.ifa_addr.pointee.sa_len),
                        &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
            address = String(cString: hostname)
            break
        }
        return address ?? "localhost"
    }
}
