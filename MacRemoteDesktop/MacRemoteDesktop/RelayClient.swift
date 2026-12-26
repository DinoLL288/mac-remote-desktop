import Foundation

/// Outbound WebSocket client for relay mode (v2).
///
/// The Mac host connects OUT to the Cloudflare Worker relay — no
/// inbound ports, no firewall changes, works from any Wi-Fi. The
/// relay pairs this connection with a browser by the 6-digit code
/// (the same PIN the host shows in its window).
///
/// Transport only: it sends and receives the exact same v1 messages
/// as the LAN WebSocket server (config, auth, ping/pong, mm/md/mu,
/// wh/kd/sk/kc/kf, binary H.264 frames). HostController routes its
/// traffic through the same handleText / send helpers, so the
/// capture, input and adaptive-bitrate code does not know or care
/// which transport is in use.
///
/// Backpressure: binary frames are dropped, not queued, past 4 MB
/// pending (unless they are keyframes) — same rule as the LAN
/// server. A queued frame is a late frame.
final class RelayClient {
    static let maxPendingBytes = 4 * 1024 * 1024

    var onText: ((String) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onDisconnected: (() -> Void)?
    var onError: ((String) -> Void)?

    private var task: URLSessionWebSocketTask?
    private let queue = DispatchQueue(label: "dev.macremote.relay", qos: .userInteractive)
    private var pendingBytes = 0
    private var didDisconnect = false

    var isConnected: Bool { task != nil }

    /// Connect to the relay and register this host under `code`.
    /// The relay replies {"t":"registered"}, then {"t":"paired"}
    /// when a viewer joins with the same code.
    func connect(url: URL, code: String) {
        disconnect()
        didDisconnect = false
        let task = URLSession.shared.webSocketTask(with: url)
        self.task = task
        task.resume()
        sendText(#"{"t":"register","role":"host","code":"\#(code)"}"#)
        receiveLoop()
    }

    /// Cancel synchronously, not via queue.async: connect() calls
    /// disconnect() first and then creates the new task immediately,
    /// so an async cancel could run after the new task exists and
    /// kill it (this bit the PIN-rotation re-register path).
    /// URLSessionWebSocketTask.cancel is thread-safe.
    func disconnect() {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        pendingBytes = 0
    }

    func sendText(_ text: String) {
        queue.async { [weak self] in
            self?.task?.send(.string(text)) { _ in }
        }
    }

    func sendBinary(_ data: Data, isKeyFrame: Bool = false) {
        queue.async { [weak self] in
            guard let self, let task = self.task else { return }
            // Drop, don't queue (see class comment).
            if !isKeyFrame, self.pendingBytes > Self.maxPendingBytes { return }
            self.pendingBytes += data.count
            task.send(.data(data)) { [weak self] _ in
                self?.queue.async {
                    self?.pendingBytes = max(0, (self?.pendingBytes ?? 0) - data.count)
                }
            }
        }
    }

    private func receiveLoop() {
        task?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(.string(let text)):
                self.onText?(text)
            case .success(.data(let data)):
                self.onBinary?(data)
            case .failure(let error):
                // Only report this failure if it came from the
                // current task — a reconnect may already have
                // replaced it, and must not be torn down by a
                // stale callback.
                if self.task != nil { self.fail(error, task: self.task) }
                return
            case .success:
                break
            @unknown default:
                break
            }
            self.receiveLoop()
        }
    }

    private func fail(_ error: Error, task failedTask: URLSessionWebSocketTask?) {
        // Report disconnect once, even if several callbacks fire,
        // and only if the failed task is still the current one.
        queue.async { [weak self] in
            guard let self, !self.didDisconnect, self.task === failedTask else { return }
            self.didDisconnect = true
            self.task = nil
            self.pendingBytes = 0
            self.onError?("Relay connection lost: \(error.localizedDescription)")
            self.onDisconnected?()
        }
    }
}
