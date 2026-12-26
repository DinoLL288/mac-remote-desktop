import Foundation

/// PIN auth for v1. The PIN is generated in memory at launch, shown in
/// the host window, and never written to disk or hardcoded anywhere.
/// A client must send it as its very first message; anything else —
/// including a video frame request — is refused until it does.
struct Auth {
    /// Fresh 6-digit PIN, e.g. "482910". Leading zeros are kept
    /// (String format, not an Int) so "042810" stays six digits.
    private(set) var pin: String

    init() {
        pin = Self.makePIN()
    }

    private static func makePIN() -> String {
        String(format: "%06d", Int.random(in: 0...999_999))
    }

    /// Throw the current PIN away and make a new one — used after
    /// too many wrong guesses, so a brute-force attempt has to start
    /// over against a PIN it has never seen.
    mutating func rotate() {
        pin = Self.makePIN()
    }

    /// Constant-time-ish comparison: avoid leaking the PIN length or
    /// prefix through timing. (LAN-only v1, but cheap to do right.)
    /// Length is compared in UTF-8 bytes, not characters: a
    /// multi-byte character must not count as one digit.
    func verify(_ candidate: String) -> Bool {
        guard candidate.utf8.count == pin.utf8.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(candidate.utf8, pin.utf8) { diff |= a ^ b }
        return diff == 0
    }
}
