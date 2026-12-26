import Foundation
import Network

/// Tiny HTTP(S) server that serves exactly one file: the browser client.
///
/// The host serves `web/index.html` on port 8766 so the user just opens
/// `https://<mac-ip>:8766` in a browser — no separate web server, no
/// file to copy by hand, no build step. It serves nothing else: any
/// other path gets a 404, and there is no directory listing.
///
/// Keep-alive is off and each response closes the connection — this
/// server handles a handful of requests at launch, not sustained load.
///
/// HTTPS (Claude review fix): the page must be a secure context for
/// WebCodecs `VideoDecoder` to exist at all on a LAN IP, so this
/// listener uses the same self-signed identity as the WebSocket
/// server when `tlsParameters` is set. Plain HTTP is only a
/// fallback when no cert could be made (localhost still works then).
final class HttpServer {
    static let port: NWEndpoint.Port = 8766

    /// TLS parameters from TLSCertificate, if the host made a cert.
    var tlsParameters: NWParameters?

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "dev.macremote.http", qos: .utility)

    func start() throws {
        let params = tlsParameters ?? NWParameters.tcp
        let listener = try NWListener(using: params, on: Self.port)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] conn in
            conn.start(queue: self?.queue ?? .main)
            self?.serve(conn)
        }
        listener.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func serve(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, _ in
            guard let self else { conn.cancel(); return }
            let request = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
            // Only the root path (and /index.html) is served.
            let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            if path == "/" || path == "/index.html" {
                if let html = self.clientHTML() {
                    self.respond(conn, status: "200 OK", contentType: "text/html; charset=utf-8", body: html)
                } else {
                    self.respond(conn, status: "500 Internal Server Error", contentType: "text/plain", body: Data("Client file missing from app bundle.".utf8))
                }
            } else {
                self.respond(conn, status: "404 Not Found", contentType: "text/plain", body: Data("Not found.".utf8))
            }
        }
    }

    private func respond(_ conn: NWConnection, status: String, contentType: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\n" +
            "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var response = header.data(using: .utf8) ?? Data()
        response.append(body)
        conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
    }

    /// `web/index.html` is copied into the app bundle as a resource by
    /// the Xcode project. No network fetch, no embedded copy in Swift.
    private func clientHTML() -> Data? {
        guard let url = Bundle.main.url(forResource: "index", withExtension: "html") else { return nil }
        return try? Data(contentsOf: url)
    }
}
