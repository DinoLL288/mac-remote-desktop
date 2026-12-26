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

            if host.isRunning {
                Group {
                    labeled("Open in your browser", host.clientURL)
                    Text("First visit: the browser will warn about the self-signed certificate — click Advanced → Proceed. The PIN is on this window.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    labeled("PIN (changes every launch)", host.pin)
                        .font(.system(.title, design: .monospaced))
                    labeled("Status", host.clientConnected ? "Connected — streaming" : "Waiting for a browser…")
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
            Text("LAN only in v1. Never port-forward this to the internet — remote access comes later via Tailscale or a tunnel.")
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
