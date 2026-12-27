import Foundation

/// v2 relay configuration — paste your deployed URLs here after
/// deploying the relay (README v2, "Deploy the relay").
///
/// NOTHING is hardcoded here: both strings start empty, and relay
/// mode refuses to start until you fill them in. The example shapes
/// below are patterns, not real addresses — your Worker URL will
/// look like the first one, with your own account subdomain, and
/// your Pages URL like the second.
///
///   relayWebSocketURLString = "wss://mac-remote-relay.<account>.workers.dev/ws"
///   publicClientURLString   = "https://mac-remote.pages.dev/remote.html"
///
/// The public client page (web/remote.html) has the same two values
/// to fill in — it needs the same wss:// URL to connect to.
enum RelayConfig {
    /// WebSocket URL of the deployed Cloudflare Worker relay.
    static let relayWebSocketURLString = "wss://mac-remote-relay.luke48061.workers.dev/ws"

    /// Public URL of the hosted remote client (Cloudflare Pages).
    /// Shown in the host window so Luke can send it to Charlotte.
    static let publicClientURLString = "https://mac-remote-desktop.pages.dev/remote.html"

    static var relayURL: URL? {
        relayWebSocketURLString.isEmpty ? nil : URL(string: relayWebSocketURLString)
    }

    static var publicClientURL: URL? {
        publicClientURLString.isEmpty ? nil : URL(string: publicClientURLString)
    }
}
