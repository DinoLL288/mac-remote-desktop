import SwiftUI

/// Host window: address + PIN + live stats. Everything a user needs to
/// connect, and nothing else. The PIN is generated fresh on every
/// launch (see Auth.swift) — never reuse a PIN from an old screenshot.
struct ContentView: View {
    @ObservedObject var host: HostController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Mac Remote Desktop")
                .font(.title2).bold()

            Toggle("From anywhere (relay) — Charlotte on her own Wi-Fi", isOn: $host.relayMode)
                .disabled(host.isRunning)
                .font(.caption)

            if host.isRunning {
                if host.relayMode {
                    Group {
                        labeled("Charlotte opens this link", RelayConfig.publicClientURLString.isEmpty ? "Not set — paste the Pages URL into RelayConfig.swift" : RelayConfig.publicClientURLString)
                        labeled("Room code she types", host.roomCode.isEmpty ? "—" : host.roomCode)
                            .font(.system(.title, design: .monospaced))
                        labeled("PIN she types after connecting (changes every launch)", host.pin)
                            .font(.system(.title, design: .monospaced))
                        labeled("Status", host.clientConnected ? "Connected — streaming" : (host.relayStatus.isEmpty ? "Waiting for Charlotte…" : host.relayStatus))
                        Text("No install for her, no cert warning — the page and the relay both use real public HTTPS. The Mac only connects out; nothing listens on it.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Group {
                        labeled("Open in your browser", host.clientURL)
                        Text("First visit: the browser will warn about the self-signed certificate — click Advanced → Proceed. The PIN is on this window.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        labeled("PIN (changes every launch)", host.pin)
                            .font(.system(.title, design: .monospaced))
                        labeled("Status", host.clientConnected ? "Connected — streaming" : "Waiting for a browser…")
                    }
                }

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                    GridRow { Text("FPS").bold(); Text("\(host.fps)") }
                    GridRow { Text("Bitrate").bold(); Text(host.bitrateText) }
                    GridRow { Text("Round-trip").bold(); Text(host.rttText) }
                    GridRow { Text("Frames dropped").bold(); Text("\(host.framesDropped)") }
                    GridRow { Text("Encoder queue").bold(); Text("\(host.encoderQueueDepth)") }
                }
                .font(.body.monospacedDigit())

                Button("Stop") { host.stop() }
            } else {
                Text("Grant Screen Recording and Accessibility in System Settings → Privacy & Security, then start the host.")
                    .foregroundStyle(.secondary)
                if let error = host.lastError {
                    Text(error).foregroundStyle(.red)
                }
                Button("Start host") { host.start() }
                    .buttonStyle(.borderedProminent)
            }

            Spacer()
            if let error = host.lastError {
                Text(error).foregroundStyle(.red).font(.caption)
            }
            Text("LAN mode: same Wi-Fi only, never port-forward it. Relay mode (v2): the Mac connects out to a Cloudflare Worker — still no port forwarding. The relay forwards your screen and PIN, so Cloudflare can see the bytes in transit: there is no end-to-end encryption. Only use relay mode with someone you trust.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .onAppear { host.start() }
    }

    private func labeled(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.body).textSelection(.enabled)
        }
    }
}
