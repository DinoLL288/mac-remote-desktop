import Foundation

/// PIN auth for v1. The PIN is generated in memory at launch, shown in
/// the host window, and never written to disk or hardcoded anywhere.
/// A client must send it as its very first message; anything else —
/// including a video frame request — is refused until it does.
struct Auth {
    /// Fresh 6-digit PIN, e.g. "482910". Leading zeros are kept
    /// (String format, not an Int) so "042810" stays six digits.
    let pin: String

    init() {
        pin = String(format: "%06d", Int.random(in: 0...999_999))
    }

    /// Constant-time-ish comparison: avoid leaking the PIN length or
    /// prefix through timing. (LAN-only v1, but cheap to do right.)
    func verify(_ candidate: String) -> Bool {
        guard candidate.count == pin.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(candidate.utf8, pin.utf8) { diff |= a ^ b }
        return diff == 0
    }
}
