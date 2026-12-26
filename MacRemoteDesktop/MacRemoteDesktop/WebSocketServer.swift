import CryptoKit
import Foundation
import Network

/// Minimal WebSocket server (RFC 6455) on Apple's Network framework.
///
/// Deliberately no dependency: a full server framework would idle a
/// thread pool and add latency for a job that is one connection, one
/// screen, one input stream.
///
/// Supported, and nothing more, in v1:
/// - HTTP Upgrade handshake (`Sec-WebSocket-Accept` = base64(SHA-1(key + GUID)))
/// - Client → server text frames (masked, as the spec requires)
/// - Server → client text + binary frames (unmasked)
/// - Ping / pong, close
/// - 7-bit, 16-bit and 64-bit payload lengths
///
/// NOT supported in v1: fragmented messages, extensions, subprotocols.
/// A fragmented frame closes the connection — the browser client never
/// fragments, and failing loudly beats silently misassembling input.
///
/// Threading: every access to `connection`, `buffer` and
/// `handshakeDone` happens on `queue`. Public send methods enqueue
/// onto it, so callers on any thread (encoder queue, main actor)
/// cannot race the receive callbacks. The `while let (frame,
/// consumed) = parseFrame(buffer)` loop is valid Swift: it binds an
/// optional tuple — Claude flagged it, we verified it, it stays.
///
/// Auth gating (Claude review fix): video frames are only sent to a
/// connection the host has marked authenticated
/// (`setAuthenticated`). A client that leaves while capture is still
/// running cannot hand its stream to the next, unauthenticated,
/// browser — binary sends are dropped until the new client sends
/// the PIN.
final class WebSocketServer {
    static let port: NWEndpoint.Port = 8765
    /// Client frames larger than this are a protocol abuse, not input:
    /// the client only ever sends short JSON. Capping the length also
    /// stops `offset + length` overflowing on a huge 64-bit length.
    static let maxClientFrameBytes = 64 * 1024
    /// Handshake request larger than this is not a browser handshake.
    static let maxHandshakeBytes = 16 * 1024

    var onText: ((String) -> Void)?
    var onBinary: ((Data) -> Void)?          // unused in v1 (client sends text only)
    var onConnect: (() -> Void)?
    var onDisconnect: (() -> Void)?

    /// TLS parameters from TLSCertificate, if the host managed to
    /// make a self-signed cert. Nil = plain TCP (localhost only is
    /// really usable then — see README).
    var tlsParameters: NWParameters?
    /// Origins allowed to open a WebSocket. Empty = allow any origin
    /// (only used before the host sets the list at startup).
    var allowedOrigins: Set<String> = []

    private var listener: NWListener?
    private var connection: NWConnection?
    private var buffer = Data()
    private let queue = DispatchQueue(label: "dev.macremote.ws", qos: .userInteractive)
    private var handshakeDone = false
    private var authenticatedConnection = false
    /// Bytes handed to NWConnection whose send has not completed yet.
    /// Binary (video) frames are dropped, not queued, past this cap.
    private var pendingBytes = 0
    static let maxPendingBytes = 4 * 1024 * 1024

    /// Starts listening on 0.0.0.0:8765 (LAN). Throws if the port is taken.
    func start() throws {
        let params = tlsParameters ?? NWParameters.tcp
        let listener = try NWListener(using: params, on: Self.port)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state { print("WebSocket listener failed: \(error)") }
        }
        listener.start(queue: queue)
    }

    /// Full shutdown: drop the client and stop listening.
    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.disconnectLocked()
            self.listener?.cancel()
            self.listener = nil
        }
    }

    /// Drop just the current client, keep listening for the next one.
    /// Use this for a wrong PIN or an auth timeout: restarting the
    /// whole listener there could fail (port still being released)
    /// and leave no server at all.
    func disconnectClient() {
        queue.async { [weak self] in self?.disconnectLocked() }
    }

    /// Mark the current connection authenticated (or not). Called by
    /// the host after the PIN check, on any thread.
    func setAuthenticated(_ value: Bool) {
        queue.async { [weak self] in self?.authenticatedConnection = value }
    }

    /// One client at a time in v1: a second connection is refused
    /// while one is active, so two browsers cannot fight over the mouse.
    var isConnected: Bool {
        queue.sync { connection != nil && handshakeDone }
    }

    // MARK: - Sending (all enqueued onto `queue`, in call order)

    func sendText(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        queue.async { [weak self] in self?.sendLocked(frame: self?.frame(opcode: 0x1, payload: data)) }
    }

    func sendBinary(_ data: Data, isKeyFrame: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            // Never stream video to an unauthenticated connection.
            guard self.authenticatedConnection, let conn = self.connection else { return }
            // Backpressure: if the socket is already holding >4 MB,
            // drop non-keyframes instead of queueing them — a queued
            // frame is a late frame. Keyframes always go, so the
            // client can resync.
            if !isKeyFrame, self.pendingBytes > Self.maxPendingBytes { return }
            self.pendingBytes += data.count
            let frameData = self.frame(opcode: 0x2, payload: data)
            conn.send(content: frameData, completion: .contentProcessed { [weak self] _ in
                self?.queue.async { self?.pendingBytes = max(0, (self?.pendingBytes ?? 0) - data.count) }
            })
        }
    }

    func sendPing(_ payload: Data = Data()) {
        queue.async { [weak self] in self?.sendLocked(frame: self?.frame(opcode: 0x9, payload: payload)) }
    }

    private func sendLocked(frame: Data?) {
        guard let frame, let conn = connection else { return }
        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    /// Server frames are never masked. Header: FIN + opcode, then the
    /// length in 7 / 16 / 64-bit form. No payload copy beyond the one
    /// Data that goes to the socket.
    private func frame(opcode: UInt8, payload: Data) -> Data {
        var header = Data()
        header.append(0x80 | opcode)
        if payload.count < 126 {
            header.append(UInt8(payload.count))
        } else if payload.count <= UInt16.max {
            header.append(126)
            header.append(contentsOf: withUnsafeBytes(of: UInt16(payload.count).bigEndian, Array.init))
        } else {
            header.append(127)
            header.append(contentsOf: withUnsafeBytes(of: UInt64(payload.count).bigEndian, Array.init))
        }
        return header + payload
    }

    // MARK: - Accept / handshake

    private func accept(_ conn: NWConnection) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.connection == nil else { conn.cancel(); return }  // one client only
            self.connection = conn
            self.buffer.removeAll()
            self.handshakeDone = false
            self.authenticatedConnection = false
            self.pendingBytes = 0
            conn.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.closeConnection(conn) }
                if case .cancelled = state { self?.closeConnection(conn) }
            }
            conn.start(queue: self.queue)
            self.receive(conn)
            // Handshake timeout: a client that connects and never
            // upgrades must not hold the one client slot forever.
            self.queue.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.connection === conn, !self.handshakeDone else { return }
                self.closeConnection(conn)
            }
        }
    }

    /// Close `conn`, but only if it is still the current connection.
    /// An old connection's late callback must never close its
    /// replacement. Calls onDisconnect at most once per connection.
    private func closeConnection(_ conn: NWConnection) {
        guard connection === conn else { return }
        disconnectLocked()
    }

    /// Close whichever connection is current (used by parseFrame,
    /// which does not carry the connection in).
    private func closeCurrent() {
        if let conn = connection { closeConnection(conn) }
    }

    private func disconnectLocked() {
        guard let conn = connection else { return }
        connection = nil
        buffer.removeAll()
        handshakeDone = false
        authenticatedConnection = false
        pendingBytes = 0
        conn.cancel()
        onDisconnect?()
    }

    private func receive(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            // Only act on callbacks for the current connection.
            guard self.connection === conn else { return }
            if isComplete {
                // Clean TCP close: stop receiving, or this loops
                // forever re-arming receive on a dead connection.
                self.closeConnection(conn)
                return
            }
            if let error {
                print("WebSocket receive error: \(error)")
                self.closeConnection(conn)
                return
            }
            if let data, !data.isEmpty {
                buffer.append(data)
                processBuffer(conn)
                guard self.connection === conn else { return }
            }
            if self.connection === conn { self.receive(conn) }
        }
    }

    private func processBuffer(_ conn: NWConnection) {
        if !handshakeDone {
            // The handshake is plain HTTP until the blank line.
            if buffer.count > Self.maxHandshakeBytes { closeConnection(conn); return }
            guard let range = buffer.range(of: Data("\r\n\r\n".utf8)) else { return }
            let request = String(decoding: buffer[..<range.upperBound], as: UTF8.self)
            buffer.removeSubrange(..<range.upperBound)
            guard let key = websocketKey(from: request) else { closeConnection(conn); return }
            // Origin check: a page from anywhere else on the network
            // should not be able to drive this Mac. "null" is a
            // file:// client; an absent Origin is a non-browser client.
            if let origin = headerValue(from: request, name: "Origin"),
               origin != "null", !allowedOrigins.isEmpty, !allowedOrigins.contains(origin) {
                closeConnection(conn)
                return
            }
            let accept = Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
                .sha1Base64()
            let response = "HTTP/1.1 101 Switching Protocols\r\n" +
                "Upgrade: websocket\r\nConnection: Upgrade\r\n" +
                "Sec-WebSocket-Accept: \(accept)\r\n\r\n"
            connection?.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in })
            handshakeDone = true
            onConnect?()
            processBuffer(conn)
            return
        }

        // Frame loop: parse every complete frame already buffered.
        while let (frame, consumed) = parseFrame(buffer) {
            buffer.removeSubrange(..<consumed)
            handleFrame(frame)
            if connection == nil { return }  // closed inside handleFrame
        }
    }

    private func headerValue(from request: String, name: String) -> String? {
        for line in request.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == name.lowercased() {
                return parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private func websocketKey(from request: String) -> String? {
        headerValue(from: request, name: "Sec-WebSocket-Key")
    }

    /// Returns the parsed frame and how many bytes it consumed, or nil
    /// if the buffer does not hold a complete frame yet.
    private func parseFrame(_ data: Data) -> ((opcode: UInt8, payload: Data), Int)? {
        guard data.count >= 2 else { return nil }
        let fin = data[0] & 0x80 != 0
        let opcode = data[0] & 0x0F
        let masked = data[1] & 0x80 != 0
        var length = Int(data[1] & 0x7F)
        var offset = 2
        if length == 126 {
            guard data.count >= 4 else { return nil }
            length = (Int(data[2]) << 8) | Int(data[3])
            offset = 4
        } else if length == 127 {
            guard data.count >= 10 else { return nil }
            var raw: UInt64 = 0
            for byte in data[2..<10] { raw = (raw << 8) | UInt64(byte) }
            guard raw <= UInt64(Int.max) else { return nil }
            length = Int(raw)
            offset = 10
        }
        // Client frames are short JSON; anything bigger is abuse.
        // Capped here, `offset + length` can never overflow.
        guard length <= Self.maxClientFrameBytes else { closeCurrent(); return nil }
        // Client frames must be masked (RFC 6455 §5.1); unmasked client
        // frames are a protocol violation — close, don't guess.
        guard masked else { closeCurrent(); return nil }
        guard data.count >= offset + 4 else { return nil }
        let mask = [UInt8](data[offset..<offset + 4])
        offset += 4
        guard data.count >= offset + length else { return nil }
        var payload = [UInt8](data[offset..<offset + length])
        for i in payload.indices { payload[i] ^= mask[i % 4] }
        // v1 does not reassemble fragments.
        guard fin else { closeCurrent(); return nil }
        return ((opcode, Data(payload)), offset + length)
    }

    private func handleFrame(_ incoming: (opcode: UInt8, payload: Data)) {
        switch incoming.opcode {
        case 0x1:  // text
            if let text = String(data: incoming.payload, encoding: .utf8) { onText?(text) }
        case 0x2:  // binary
            onBinary?(incoming.payload)
        case 0x8:  // close — echo it back, then close
            sendLocked(frame: frame(opcode: 0x8, payload: incoming.payload))
            if let conn = connection { closeConnection(conn) }
        case 0x9:  // ping → pong with the same payload
            sendLocked(frame: frame(opcode: 0xA, payload: incoming.payload))
        case 0xA:  // pong — browsers answer WS pings themselves; the
            // RTT the UI shows comes from the application-level
            // text ping/pong in HostController, not from this.
            break
        default:
            if let conn = connection { closeConnection(conn) }
        }
    }
}

private extension Data {
    /// base64(SHA-1(data)) — the Sec-WebSocket-Accept value.
    func sha1Base64() -> String {
        Data(Insecure.SHA1.hash(data: self)).base64EncodedString()
    }
}
