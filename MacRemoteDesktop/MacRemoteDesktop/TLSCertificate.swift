import Foundation
import Network
import Security

/// Self-signed TLS certificate for the host's HTTPS / WSS servers.
///
/// Why this exists (Claude review fix): WebCodecs `VideoDecoder`
/// is `[SecureContext]` — it is simply *undefined* on a page served
/// over plain `http://192.168.x.x`. `http://localhost` is the only
/// HTTP exception, so a LAN client opening `http://<mac-ip>:8766`
/// would get no video at all, with no useful error. The host must
/// serve HTTPS, and the WebSocket must be WSS.
///
/// There is no public CA for a LAN IP, so v1 makes its own cert:
/// on first launch it runs the macOS `openssl` tool to create a
/// 2048-bit RSA self-signed certificate (SAN: the Mac's LAN IP,
/// 127.0.0.1, localhost), stores it in Application Support, and
/// loads it as a `SecIdentity` for the Network framework listeners.
/// The browser will warn about the self-signed cert on first visit —
/// the user clicks through once ("Advanced → Proceed"), after which
/// the same cert is trusted for the page *and* the WSS connection.
/// See README for the exact first-run steps and the localhost /
/// Chrome-flag fallbacks.
///
/// If cert generation fails, `parameters(for:)` returns nil and
/// `lastError` explains why; the host then starts plain HTTP and
/// says so in its window instead of silently serving a page that
/// cannot decode video.
enum TLSCertificate {
    static var lastError: String?

    /// TLS `NWParameters` for the given LAN address, or nil if no
    /// usable identity could be made / loaded.
    static func parameters(for lanAddress: String) -> NWParameters? {
        guard let identity = loadIdentity(lanAddress: lanAddress) else { return nil }
        guard let secIdentity = sec_identity_create(identity) else {
            lastError = "Could not create a TLS identity from the certificate."
            return nil
        }
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(
            tlsOptions.securityProtocolOptions,
            secIdentity)
        return NWParameters(tls: tlsOptions)
    }

    private static func loadIdentity(lanAddress: String) -> SecIdentity? {
        guard let dir = certificateDirectory() else {
            lastError = "Could not find Application Support."
            return nil
        }
        let certURL = dir.appendingPathComponent("cert.pem")
        let keyURL = dir.appendingPathComponent("key.pem")
        let p12URL = dir.appendingPathComponent("identity.p12")

        if !FileManager.default.fileExists(atPath: p12URL.path) {
            guard generateCertificate(lanAddress: lanAddress, dir: dir, certURL: certURL, keyURL: keyURL, p12URL: p12URL) else {
                return nil
            }
        }
        guard let p12Data = try? Data(contentsOf: p12URL) else {
            lastError = "Could not read the TLS identity file."
            return nil
        }
        var items: CFArray?
        let status = SecPKCS12Import(p12Data as CFData,
                                     [kSecImportExportPassphrase as String: ""] as CFDictionary,
                                     &items)
        guard status == errSecSuccess,
              let array = items as? [[String: Any]],
              let first = array.first,
              let identity = first[kSecImportItemIdentity as String] as! SecIdentity? else {
            lastError = "Could not load the TLS identity (OSStatus \(status)). Delete the MacRemoteDesktop folder in Application Support and relaunch to regenerate it."
            return nil
        }
        return identity
    }

    private static func certificateDirectory() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = base.appendingPathComponent("MacRemoteDesktop", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            lastError = "Could not create the certificate folder: \(error.localizedDescription)"
            return nil
        }
        return dir
    }

    /// Runs /usr/bin/openssl (LibreSSL, ships with macOS) to make
    /// a self-signed cert + PKCS#12 identity. No network, no CA.
    private static func generateCertificate(lanAddress: String, dir: URL, certURL: URL, keyURL: URL, p12URL: URL) -> Bool {
        let openssl = "/usr/bin/openssl"
        guard FileManager.default.fileExists(atPath: openssl) else {
            lastError = "openssl was not found at /usr/bin/openssl, so no HTTPS certificate could be made."
            return false
        }
        // OpenSSL config with the SANs the browser checks: the LAN IP
        // the user actually opens, plus localhost / loopback.
        let configURL = dir.appendingPathComponent("openssl.cnf")
        let config = """
        [req]
        distinguished_name = dn
        req_extensions = v3_req
        prompt = no
        [dn]
        CN = MacRemoteDesktop
        [v3_req]
        subjectAltName = IP:\(lanAddress),IP:127.0.0.1,DNS:localhost
        """
        do { try config.write(to: configURL, atomically: true, encoding: .utf8) } catch {
            lastError = "Could not write the openssl config: \(error.localizedDescription)"
            return false
        }
        let req = run(openssl, args: ["req", "-x509", "-newkey", "rsa:2048",
                                      "-keyout", keyURL.path, "-out", certURL.path,
                                      "-days", "3650", "-nodes",
                                      "-subj", "/CN=MacRemoteDesktop",
                                      "-config", configURL.path, "-extensions", "v3_req"])
        guard req == 0,
              FileManager.default.fileExists(atPath: certURL.path),
              FileManager.default.fileExists(atPath: keyURL.path) else {
            lastError = "openssl could not create a self-signed certificate (exit \(req))."
            return false
        }
        let p12 = run(openssl, args: ["pkcs12", "-export", "-out", p12URL.path,
                                      "-inkey", keyURL.path, "-in", certURL.path,
                                      "-passout", "pass:"])
        guard p12 == 0, FileManager.default.fileExists(atPath: p12URL.path) else {
            lastError = "openssl could not package the TLS identity (exit \(p12))."
            return false
        }
        return true
    }

    @discardableResult
    private static func run(_ launchPath: String, args: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            lastError = "Could not run openssl: \(error.localizedDescription)"
            return -1
        }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
