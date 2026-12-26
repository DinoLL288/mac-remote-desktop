import Foundation

/// Outbound WebSocket client for relay mode (v2).
///
/// The Mac host connects OUT to the Cloudflare Worker relay — no
/// inbound ports, no firewall changes, works from any Wi-Fi. The
/// relay pairs this connection with a browser by the room code
/// (an 8-character code, separate from the 6-digit PIN — see
/// HostController.makeRoomCode; the PIN is checked by the Mac
/// itself after pairing).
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
/// server. A queued frame is a late frame. A dropped delta is
/// reported via onDroppedFrame so the host can force a keyframe —
/// otherwise the viewer would wait for the next scheduled keyframe
/// while its decoder discards every delta.
///
/// Threading (Claude v2 review, must-fix #8/#9): ALL mutable state
/// (task, pendingBytes, didDisconnect) lives on `queue` and is only
/// ever touched there. connect()/disconnect()/isConnected use
/// queue.sync from the caller (MainActor); sendText/sendBinary use
/// queue.async; the URLSession receive callback checks identity on
/// the queue and never touches state directly. receiveLoop captures
/// the task it was started with and ignores callbacks from any
/// other task — an old task's failure can no longer kill its
/// replacement.
final class RelayClient {
    static let maxPendingBytes = 4 * 1024 * 1024

    var onText: ((String) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onDisconnected: (() -> Void)?
    var onError: ((String) -> Void)?
    /// Called on `queue` when a non-keyframe was dropped for
    /// backpressure. The host should force a keyframe in response.
    var onDroppedFrame: (() -> Void)?

    private var task: URLSessionWebSocketTask?
    private let queue = DispatchQueue(label: "dev.macremote.relay", qos: .userInteractive)
    private var pendingBytes = 0
    private var didDisconnect = false

    var isConnected: Bool { queue.sync { task != nil } }

    /// Connect to the relay and register this host under `code`
    /// (the room code, not the PIN). The relay replies
    /// {"t":"registered"}, then {"t":"paired"} when a viewer joins
    /// with the same code.
    func connect(url: URL, code: String) {
        queue.sync {
            cancelLocked()
            didDisconnect = false
            let task = URLSession.shared.webSocketTask(with: url)
            self.task = task
            task.resume()
            task.send(.string(#"{"t":"register","role":"host","code":"\#(code)"}"#)) { _ in }
            receiveLoop(task)
        }
    }

    /// Cancel synchronously on the queue: connect() calls this first
    /// and then creates the new task immediately, so an async cancel
    /// could run after the new task exists and kill it (this bit the
    /// PIN-rotation re-register path in v2). URLSessionWebSocketTask
    /// .cancel is thread-safe, and queue.sync from the caller is
    /// safe because no queue work ever calls disconnect() back.
    func disconnect() {
        queue.sync { cancelLocked() }
    }

    /// Queue-only helper: assumes the caller already holds the queue
    /// (via queue.sync / queue.async).
    private func cancelLocked() {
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
            if !isKeyFrame, self.pendingBytes > Self.maxPendingBytes {
                self.onDroppedFrame?()
                return
            }
            self.pendingBytes += data.count
            task.send(.data(data)) { [weak self] _ in
                self?.queue.async {
                    self?.pendingBytes = max(0, (self?.pendingBytes ?? 0) - data.count)
                }
            }
        }
    }

    /// Receive on the captured task only. A callback that arrives
    /// after a reconnect (self.task is now a different task) is
    /// ignored outright — it must not report a failure, and it must
    /// not restart the loop for the dead task.
    private func receiveLoop(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            let isCurrent = self.queue.sync { self.task === task }
            guard isCurrent else { return }
            switch result {
            case .success(.string(let text)):
                self.onText?(text)
            case .success(.data(let data)):
                self.onBinary?(data)
            case .failure(let error):
                self.fail(error, task: task)
                return
            case .success:
                break
            @unknown default:
                break
            }
            self.receiveLoop(task)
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
