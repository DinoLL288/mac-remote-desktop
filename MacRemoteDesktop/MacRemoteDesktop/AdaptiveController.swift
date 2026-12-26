import Foundation

/// Adaptive bitrate from measured round-trip time.
///
/// The goal is to keep the stream *on time*, not pretty. When RTT
/// climbs, the picture gets coarser instead of later — a late frame
/// is useless for remote desktop, a coarse one is still usable.
/// Bitrate recovers in steps when RTT falls again, so one bad second
/// does not leave the stream blurry forever.
final class AdaptiveController {
    /// Bitrate ladder, bits per second, highest first.
    static let ladder: [Int] = [8_000_000, 4_000_000, 2_000_000, 1_000_000]

    private(set) var level = 0          // index into `ladder`
    private var goodSamples = 0

    var bitrate: Int { Self.ladder[level] }

    var bitrateText: String {
        String(format: "%.1f Mbps", Double(bitrate) / 1_000_000)
    }

    /// Back to the top of the ladder for a new session — a bad
    /// network last time must not leave the next stream blurry.
    func reset() {
        level = 0
        goodSamples = 0
    }

    /// Feed one RTT sample (seconds). Called once a second from the
    /// ping/pong loop in HostController.
    /// - Returns: the new bitrate, or nil if the ladder did not move.
    func observe(rtt: TimeInterval) -> Int? {
        if rtt > 0.150, level < Self.ladder.count - 1 {
            // Bad network: drop a rung immediately, reset the recovery count.
            level += 1
            goodSamples = 0
            return bitrate
        }
        if rtt < 0.060 {
            // Good network: need 3 consecutive good samples before
            // stepping back up, so the bitrate does not flap.
            goodSamples += 1
            if goodSamples >= 3, level > 0 {
                level -= 1
                goodSamples = 0
                return bitrate
            }
        } else {
            goodSamples = 0
        }
        return nil
    }
}
