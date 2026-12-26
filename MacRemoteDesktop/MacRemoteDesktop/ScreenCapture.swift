import CoreMedia
import ScreenCaptureKit
import VideoToolbox

/// Screen capture + hardware H.264 encode.
///
/// Pipeline: ScreenCaptureKit → CVPixelBuffer → VideoToolbox
/// (hardware media engine) → Annex-B H.264 → WebSocket.
///
/// Low-lag rules enforced here:
/// 1. **No software encode.** The compression session requires
///    hardware acceleration; if it cannot be created, capture fails
///    loudly instead of silently burning CPU.
/// 2. **Drop, don't queue.** `SCStreamConfiguration.queueDepth = 2`
///    and the encoder drops a frame while the previous one is still
///    in flight (`isEncoding` flag). A queued frame is a late frame.
/// 3. **30 fps cap.** Remote desktop does not need 60 fps, and
///    halving the frame rate roughly halves the encode + network load.
final class ScreenCapture: NSObject, SCStreamDelegate, SCStreamOutput {
    static let maxFPS = 30

    /// Called on the encoder callback queue with one complete
    /// Annex-B H.264 access unit. `isKeyFrame` is true for IDR frames.
    var onEncodedFrame: ((Data, Bool) -> Void)?
    /// Called once, before the first frame, with the avcC box the
    /// browser needs to configure its WebCodecs VideoDecoder.
    var onConfig: ((Data, Int, Int) -> Void)?
    var onError: ((Error) -> Void)?

    private var stream: SCStream?
    private var compressionSession: VTCompressionSession?
    private(set) var isEncoding = false
    private var configSent = false
    private var frameCount = 0
    private(set) var framesDropped = 0

    private let captureQueue = DispatchQueue(label: "dev.macremote.capture", qos: .userInteractive)
    private let encodeQueue = DispatchQueue(label: "dev.macremote.encode", qos: .userInteractive)

    /// Starts capture of the main display. Throws if ScreenCaptureKit
    /// or the hardware encoder cannot be set up.
    func start() async throws {
        let content = try await SCShareableContent.current
        guard let display = content.displays.first else {
            throw CaptureError.noDisplay
        }
        let width = display.width, height = display.height

        let filter = SCContentFilter(display: display, excludingWindows: [])
        var config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(Self.maxFPS))
        config.queueDepth = 2                 // drop, don't queue
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.scalesToFit = false

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await stream.startCapture()

        try makeCompressionSession(width: width, height: height)
    }

    func stop() async {
        if let stream { try? await stream.stopCapture() }
        stream = nil
        if let session = compressionSession { VTCompressionSessionInvalidate(session) }
        compressionSession = nil
        isEncoding = false
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }
        // Drop instead of queue: if the encoder is still busy with the
        // previous frame, this frame is already stale — skip it.
        guard !isEncoding else { framesDropped += 1; return }
        isEncoding = true
        frameCount += 1
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let session = compressionSession
        encodeQueue.async { [weak self] in
            guard let self, let session else { return }
            let status = VTCompressionSessionEncodeFrame(
                session, imageBuffer: pixelBuffer,
                presentationTimeStamp: pts, duration: .invalid,
                frameProperties: nil, sourceFrameRefcon: nil,
                infoFlagsOut: nil)
            if status != noErr {
                self.isEncoding = false
                self.onError?(CaptureError.encodeFailed(status))
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?(error)
    }

    // MARK: - VideoToolbox

    private func makeCompressionSession(width: Int, height: Int) throws {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: [
                // Hardware only. If the media engine cannot do this,
                // creation fails and the host refuses to start — no
                // silent fall-back to a CPU encoder.
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
            ] as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: { refcon, _, status, _, sampleBuffer in
                guard let refcon, status == noErr, let sampleBuffer else { return }
                Unmanaged<ScreenCapture>.fromOpaque(refcon).takeUnretainedValue()
                    .handleEncoded(sampleBuffer: sampleBuffer)
            },
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &session)
        guard status == noErr, let session else { throw CaptureError.encoderUnavailable(status) }

        // Real-time mode: the encoder optimises for latency, not for
        // squeezing the last byte out of each frame.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: true)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: AdaptiveController.ladder[0])
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: Self.maxFPS * 2)   // keyframe every ~2 s
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering,
                             value: false)              // B-frames add latency
        VTCompressionSessionPrepareToEncodeFrames(session)
        compressionSession = session
    }

    /// Live bitrate change from the adaptive controller. Takes effect
    /// without restarting the session.
    func setBitrate(_ bitsPerSecond: Int) {
        guard let session = compressionSession else { return }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: bitsPerSecond)
    }

    private func handleEncoded(sampleBuffer: CMSampleBuffer) {
        defer { isEncoding = false }
        guard let dataBuffer = sampleBuffer.dataBuffer else { return }
        let isKeyFrame: Bool = {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
                  let first = attachments.first else { return false }
            return first[kCMSampleAttachmentKey_NotSync] as? Bool != true
        }()

        // Send the avcC config once, before the first frame, so the
        // browser can configure WebCodecs before decoding anything.
        if !configSent, let format = CMSampleBufferGetFormatDescription(sampleBuffer),
           let avcc = Self.avcc(from: format) {
            configSent = true
            onConfig?(avcc, Int(format.dimensions.width), Int(format.dimensions.height))
        }

        // VideoToolbox emits length-prefixed NALs (4-byte big-endian
        // length, then the NAL). Browsers / WebCodecs want Annex-B
        // (00 00 00 01 start code). Convert in place, no copies beyond
        // the one Data we hand to the socket.
        guard let annexB = Self.annexB(from: dataBuffer, isKeyFrame: isKeyFrame,
                                       format: CMSampleBufferGetFormatDescription(sampleBuffer)) else { return }
        onEncodedFrame?(annexB, isKeyFrame)
    }

    /// Builds an avcC box (ISO 14496-15 §5.2.4.1.1) from the SPS/PPS
    /// in the format description, for WebCodecs `VideoDecoder.configure`.
    private static func avcc(from format: CMVideoFormatDescription) -> Data? {
        var sps: UnsafePointer<UInt8>?, spsSize = 0, spsCount = 0
        var pps: UnsafePointer<UInt8>?, ppsSize = 0, ppsCount = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0,
            parameterSetPointerOut: &sps, parameterSetSizeOut: &spsSize,
            parameterSetCountOut: &spsCount, nalUnitHeaderLengthOut: nil) == noErr,
              let sps, spsSize >= 4,
              CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 1,
            parameterSetPointerOut: &pps, parameterSetSizeOut: &ppsSize,
            parameterSetCountOut: &ppsCount, nalUnitHeaderLengthOut: nil) == noErr,
              let pps else { return nil }

        var avcc = Data()
        avcc.append(0x01)                       // configurationVersion
        avcc.append(sps[1])                     // AVCProfileIndication
        avcc.append(sps[2])                     // profile_compatibility
        avcc.append(sps[3])                     // AVCLevelIndication
        avcc.append(0xFF)                       // 6 bits reserved + 2 bits lengthSizeMinusOne (4-byte lengths)
        avcc.append(0xE0 | UInt8(spsCount & 0x1F))
        avcc.append(contentsOf: withUnsafeBytes(of: UInt16(spsSize).bigEndian, Array.init))
        avcc.append(sps, count: spsSize)
        avcc.append(UInt8(ppsCount))
        avcc.append(contentsOf: withUnsafeBytes(of: UInt16(ppsSize).bigEndian, Array.init))
        avcc.append(pps, count: ppsSize)
        return avcc
    }

    /// Length-prefixed NALs → Annex-B. On keyframes the SPS/PPS are
    /// prepended so the decoder can resync after a dropped frame.
    private static func annexB(from dataBuffer: CMBlockBuffer, isKeyFrame: Bool,
                               format: CMVideoFormatDescription?) -> Data? {
        var totalLength = 0
        guard CMBlockBufferGetDataLength(dataBuffer) > 0 else { return nil }
        var dataPointer: UnsafeMutablePointer<Int8>?
        var length = 0
        guard CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &length, dataPointerOut: &dataPointer) == noErr,
              let base = dataPointer else { return nil }
        _ = totalLength

        var out = Data()
        if isKeyFrame, let format {
            // Prepend SPS + PPS as Annex-B NALs on every keyframe.
            for index in 0...1 {
                var ptr: UnsafePointer<UInt8>?, size = 0, count = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size, parameterSetCountOut: &count,
                    nalUnitHeaderLengthOut: nil) == noErr, let ptr else { continue }
                out.append(contentsOf: [0, 0, 0, 1])
                out.append(ptr, count: size)
            }
        }
        var offset = 0
        while offset + 4 <= length {
            // Read the 4-byte big-endian length by hand: the NALs are
            // not 4-byte aligned in general, so rebounding to UInt32
            // could trap on an unaligned load.
            // UInt8(bitPattern:) — a plain Int(Int8) would sign-extend
            // bytes above 0x7F and corrupt the length.
            let nalLength = (Int(UInt8(bitPattern: base[offset])) << 24)
                | (Int(UInt8(bitPattern: base[offset + 1])) << 16)
                | (Int(UInt8(bitPattern: base[offset + 2])) << 8)
                | Int(UInt8(bitPattern: base[offset + 3]))
            offset += 4
            guard nalLength > 0, offset + nalLength <= length else { break }
            out.append(contentsOf: [0, 0, 0, 1])
            out.append(UnsafeRawPointer(base.advanced(by: offset)).assumingMemoryBound(to: UInt8.self), count: nalLength)
            offset += nalLength
        }
        return out.isEmpty ? nil : out
    }

    enum CaptureError: Error, LocalizedError {
        case noDisplay
        case encoderUnavailable(OSStatus)
        case encodeFailed(OSStatus)
        var errorDescription: String? {
            switch self {
            case .noDisplay: return "No display found to capture."
            case .encoderUnavailable(let s): return "Hardware H.264 encoder unavailable (OSStatus \(s))."
            case .encodeFailed(let s): return "Video encode failed (OSStatus \(s))."
            }
        }
    }
}
