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
final class WebSocketServer {
    static let port: NWEndpoint.Port = 8765

    var onText: ((String) -> Void)?
    var onBinary: ((Data) -> Void)?          // unused in v1 (client sends text only)
    var onConnect: (() -> Void)?
    var onDisconnect: (() -> Void)?

    private var listener: NWListener?
    private var connection: NWConnection?
    private var buffer = Data()
    private let queue = DispatchQueue(label: "dev.macremote.ws", qos: .userInteractive)
    private var handshakeDone = false

    /// Starts listening on 0.0.0.0:8765 (LAN). Throws if the port is taken.
    func start() throws {
        let listener = try NWListener(using: .tcp, on: Self.port)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state { print("WebSocket listener failed: \(error)") }
        }
        listener.start(queue: queue)
    }

    func stop() {
        connection?.cancel()
        connection = nil
        listener?.cancel()
        listener = nil
        buffer.removeAll()
        handshakeDone = false
    }

    /// One client at a time in v1: a second connection is refused
    /// while one is active, so two browsers cannot fight over the mouse.
    var isConnected: Bool { connection != nil && handshakeDone }

    // MARK: - Sending

    func sendText(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        send(frame: frame(opcode: 0x1, payload: data))
    }

    func sendBinary(_ data: Data) {
        send(frame: frame(opcode: 0x2, payload: data))
    }

    func sendPing(_ payload: Data = Data()) {
        send(frame: frame(opcode: 0x9, payload: payload))
    }

    private func send(frame: Data) {
        connection?.send(content: frame, completion: .contentProcessed { _ in })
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
        guard connection == nil else { conn.cancel(); return }  // one client only
        connection = conn
        buffer.removeAll()
        handshakeDone = false
        conn.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.closeConnection() }
            if case .cancelled = state { self?.closeConnection() }
        }
        conn.start(queue: queue)
        receive()
    }

    private func closeConnection() {
        connection?.cancel()
        connection = nil
        buffer.removeAll()
        handshakeDone = false
        onDisconnect?()
    }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                buffer.append(data)
                processBuffer()
            }
            if error == nil, connection != nil { receive() }
        }
    }

    private func processBuffer() {
        if !handshakeDone {
            // The handshake is plain HTTP until the blank line.
            guard let range = buffer.range(of: Data("\r\n\r\n".utf8)) else { return }
            let request = String(decoding: buffer[..<range.upperBound], as: UTF8.self)
            buffer.removeSubrange(..<range.upperBound)
            guard let key = websocketKey(from: request) else { closeConnection(); return }
            let accept = Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
                .sha1Base64()
            let response = "HTTP/1.1 101 Switching Protocols\r\n" +
                "Upgrade: websocket\r\nConnection: Upgrade\r\n" +
                "Sec-WebSocket-Accept: \(accept)\r\n\r\n"
            connection?.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in })
            handshakeDone = true
            onConnect?()
            processBuffer()
            return
        }

        // Frame loop: parse every complete frame already buffered.
        while let (frame, consumed) = parseFrame(buffer) {
            buffer.removeSubrange(..<consumed)
            handleFrame(frame)
            if connection == nil { return }  // closed inside handleFrame
        }
    }

    private func websocketKey(from request: String) -> String? {
        for line in request.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "sec-websocket-key" {
                return parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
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
        // Client frames must be masked (RFC 6455 §5.1); unmasked client
        // frames are a protocol violation — close, don't guess.
        guard masked else { closeConnection(); return nil }
        guard data.count >= offset + 4 else { return nil }
        let mask = [UInt8](data[offset..<offset + 4])
        offset += 4
        guard data.count >= offset + length else { return nil }
        var payload = [UInt8](data[offset..<offset + length])
        for i in payload.indices { payload[i] ^= mask[i % 4] }
        // v1 does not reassemble fragments.
        guard fin else { closeConnection(); return nil }
        return ((opcode, Data(payload)), offset + length)
    }

    private func handleFrame(_ frame: (opcode: UInt8, payload: Data)) {
        switch frame.opcode {
        case 0x1:  // text
            if let text = String(data: frame.payload, encoding: .utf8) { onText?(text) }
        case 0x2:  // binary
            onBinary?(frame.payload)
        case 0x8:  // close — echo it back, then close
            send(frame: frame(opcode: 0x8, payload: frame.payload))
            closeConnection()
        case 0x9:  // ping → pong with the same payload
            send(frame: frame(opcode: 0xA, payload: frame.payload))
        case 0xA:  // pong — browsers answer WS pings themselves; the
            // RTT the UI shows comes from the application-level
            // text ping/pong in HostController, not from this.
            break
        default:
            closeConnection()
        }
    }
}

private extension Data {
    /// base64(SHA-1(data)) — the Sec-WebSocket-Accept value.
    func sha1Base64() -> String {
        Data(Insecure.SHA1.hash(data: self)).base64EncodedString()
    }
}
