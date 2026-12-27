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
/// 2. **Drop, don't queue.** `SCStreamConfiguration.queueDepth = 3`
///    (the minimum ScreenCaptureKit allows) and the encoder drops a
///    frame while the previous one is still in flight (`isEncoding`
///    flag). A queued frame is a late frame.
/// 3. **30 fps cap.** Remote desktop does not need 60 fps, and
///    halving the frame rate roughly halves the encode + network load.
///
/// Ordering guarantee (Claude review fix): the encoder callback
/// marshals config + frames onto one serial `outputQueue`, in order,
/// so the browser always gets the `config` message before the first
/// frame that needs it. The old code hopped `onConfig` to the main
/// actor while frames went straight out, so a keyframe could arrive
/// before its config.
///
/// The stream is Annex-B, with SPS/PPS prepended to every keyframe,
/// so the browser's WebCodecs decoder needs no out-of-band avcC
/// record at all (the old avcC was also wrong: it wrote one SPS and
/// one PPS while the counts it reported were totals). `onConfig`
/// now carries only the codec string, built from the SPS.
final class ScreenCapture: NSObject, SCStreamDelegate, SCStreamOutput {
    static let maxFPS = 30

    /// Called on `outputQueue` with one complete Annex-B H.264 access
    /// unit. `isKeyFrame` is true for IDR frames.
    var onEncodedFrame: ((Data, Bool) -> Void)?
    /// Called once per session, on `outputQueue`, before the first
    /// frame, with the codec string (e.g. "avc1.640028") and the
    /// frame size in pixels.
    var onConfig: ((String, Int, Int) -> Void)?
    var onError: ((Error) -> Void)?

    private var stream: SCStream?
    private var capturedDisplayID: CGDirectDisplayID = CGMainDisplayID()

    /// Bounds of the captured display, in Quartz coordinates
    /// (origin top-left). This is what mouse input is mapped against —
    /// never `NSScreen.main?.frame`, which is Cocoa coordinates
    /// (origin bottom-left) and may not be the captured display.
    var displayBounds: CGRect { CGDisplayBounds(capturedDisplayID) }

    // All mutable encoder state is guarded by one lock: it is touched
    // from the capture queue, the encode queue, the VideoToolbox
    // callback queue and the main actor.
    private let stateLock = NSLock()
    private var _compressionSession: VTCompressionSession?
    private var _isEncoding = false
    private var _configSent = false
    private var _framesDropped = 0
    private var _forceKeyFrame = false

    private func locked<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private var compressionSession: VTCompressionSession? {
        get { locked { _compressionSession } }
        set { locked { _compressionSession = newValue } }
    }
    var isEncoding: Bool {
        get { locked { _isEncoding } }
        set { locked { _isEncoding = newValue } }
    }
    private var configSent: Bool {
        get { locked { _configSent } }
        set { locked { _configSent = newValue } }
    }
    var framesDropped: Int {
        get { locked { _framesDropped } }
        set { locked { _framesDropped = newValue } }
    }
    private var forceKeyFrame: Bool {
        get { locked { _forceKeyFrame } }
        set { locked { _forceKeyFrame = newValue } }
    }

    private let captureQueue = DispatchQueue(label: "dev.macremote.capture", qos: .userInteractive)
    private let encodeQueue = DispatchQueue(label: "dev.macremote.encode", qos: .userInteractive)
    private let outputQueue = DispatchQueue(label: "dev.macremote.output", qos: .userInteractive)

    /// Ask the encoder to make the next frame a keyframe (the browser
    /// asks for this after it drops a frame and can no longer decode
    /// deltas).
    func requestKeyFrame() { forceKeyFrame = true }

    /// Starts capture of the main display. Throws if ScreenCaptureKit
    /// or the hardware encoder cannot be set up.
    ///
    /// The compression session is created *before* capture starts:
    /// starting capture first let an early frame set `isEncoding`
    /// while the session was still nil, stalling the encoder forever.
    func start() async throws {
        let content = try await SCShareableContent.current
        guard let display = content.displays.first else {
            throw CaptureError.noDisplay
        }
        capturedDisplayID = display.displayID
        let width = display.width, height = display.height

        // Encoder first, capture second (see above).
        try makeCompressionSession(width: width, height: height)
        configSent = false
        framesDropped = 0
        isEncoding = false

        let filter = SCContentFilter(display: display, excludingWindows: [])
        var config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(Self.maxFPS))
        config.queueDepth = 3                 // minimum allowed; drop, don't queue
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.scalesToFit = false

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await stream.startCapture()
    }

    func stop() async {
        if let stream { try? await stream.stopCapture() }
        stream = nil
        if let session = compressionSession { VTCompressionSessionInvalidate(session) }
        compressionSession = nil
        isEncoding = false
        configSent = false
        forceKeyFrame = false
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }
        // Drop instead of queue: if the encoder is still busy with the
        // previous frame, this frame is already stale — skip it.
        guard !isEncoding else { framesDropped += 1; return }
        isEncoding = true
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let session = compressionSession
        // Capture the force-keyframe flag now, on this queue, so a
        // request cannot be applied to the wrong frame.
        let force = forceKeyFrame
        if force { forceKeyFrame = false }
        encodeQueue.async { [weak self] in
            guard let self else { return }
            guard let session else {
                // Session went away mid-flight: clear the flag, or
                // every later frame is dropped forever.
                self.isEncoding = false
                return
            }
            var frameProperties: CFDictionary?
            if force {
                frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame as String: kCFBooleanTrue] as CFDictionary
            }
            let status = VTCompressionSessionEncodeFrame(
                session, imageBuffer: pixelBuffer,
                presentationTimeStamp: pts, duration: .invalid,
                frameProperties: frameProperties, sourceFrameRefcon: nil,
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
                guard let refcon else { return }
                let capture = Unmanaged<ScreenCapture>.fromOpaque(refcon).takeUnretainedValue()
                if status != noErr || sampleBuffer == nil {
                    // The callback returns without a frame: clear the
                    // in-flight flag here, or the encoder stalls.
                    capture.isEncoding = false
                    if status != noErr { capture.onError?(CaptureError.encodeFailed(status)) }
                    return
                }
                capture.handleEncoded(sampleBuffer: sampleBuffer!)
            },
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &session)
        guard status == noErr, let session else { throw CaptureError.encoderUnavailable(status) }

        // Real-time mode: the encoder optimises for latency, not for
        // squeezing the last byte out of each frame. (kCFBooleanTrue,
        // not a Swift Bool: VideoToolbox expects a CFBoolean here.)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: AdaptiveController.ladder[0]))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: NSNumber(value: Self.maxFPS * 2))   // keyframe every ~2 s
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
                             value: NSNumber(value: 2.0))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering,
                             value: kCFBooleanFalse)    // B-frames add latency
        VTCompressionSessionPrepareToEncodeFrames(session)
        compressionSession = session
    }

    /// Live bitrate change from the adaptive controller. Takes effect
    /// without restarting the session.
    func setBitrate(_ bitsPerSecond: Int) {
        guard let session = compressionSession else { return }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: bitsPerSecond))
    }

    /// VideoToolbox callback → serial output queue, so config and
    /// frames leave in the order they were produced.
    private func handleEncoded(sampleBuffer: CMSampleBuffer) {
        outputQueue.async { [weak self] in
            guard let self else { return }
            defer { self.isEncoding = false }
            guard let dataBuffer = sampleBuffer.dataBuffer else { return }
            let isKeyFrame: Bool = {
                guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
                      let first = attachments.first else { return false }
                return first[kCMSampleAttachmentKey_NotSync] as? Bool != true
            }()

            let format = CMSampleBufferGetFormatDescription(sampleBuffer)
            // Send the config once, before the first frame, so the
            // browser can configure WebCodecs before decoding anything.
            if !configSent, let format, let codec = Self.codecString(from: format) {
                configSent = true
                onConfig?(codec, Int(format.dimensions.width), Int(format.dimensions.height))
            }

            // VideoToolbox emits length-prefixed NALs (4-byte
            // big-endian length, then the NAL). Browsers / WebCodecs
            // want Annex-B (00 00 00 01 start code). Convert in place.
            guard let annexB = Self.annexB(from: dataBuffer, isKeyFrame: isKeyFrame, format: format) else { return }
            onEncodedFrame?(annexB, isKeyFrame)
        }
    }

    /// "avc1.640028" etc., built from the SPS profile / compatibility /
    /// level bytes — never a hardcoded level the encoder may not use.
    private static func codecString(from format: CMVideoFormatDescription) -> String? {
        var sps: UnsafePointer<UInt8>?, spsSize = 0, spsCount = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0,
            parameterSetPointerOut: &sps, parameterSetSizeOut: &spsSize,
            parameterSetCountOut: &spsCount, nalUnitHeaderLengthOut: nil) == noErr,
              let sps, spsSize >= 4 else { return nil }
        return String(format: "avc1.%02x%02x%02x", sps[1], sps[2], sps[3])
    }

    /// Length-prefixed NALs → Annex-B. On keyframes the SPS/PPS are
    /// prepended so the decoder can resync after a dropped frame.
    ///
    /// Uses CMBlockBufferCopyDataBytes: GetDataPointer can fail on a
    /// non-contiguous block buffer, and the copy is the one Data we
    /// hand to the socket anyway.
    private static func annexB(from dataBuffer: CMBlockBuffer, isKeyFrame: Bool,
                               format: CMVideoFormatDescription?) -> Data? {
        let length = CMBlockBufferGetDataLength(dataBuffer)
        guard length > 0 else { return nil }
        var bytes = Data(count: length)
        let copyStatus = bytes.withUnsafeMutableBytes { ptr in
            CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length,
                                       destination: ptr.baseAddress!)
        }
        guard copyStatus == noErr else { return nil }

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
            let nalLength = (Int(bytes[offset]) << 24)
                | (Int(bytes[offset + 1]) << 16)
                | (Int(bytes[offset + 2]) << 8)
                | Int(bytes[offset + 3])
            offset += 4
            guard nalLength > 0, offset + nalLength <= length else { break }
            out.append(contentsOf: [0, 0, 0, 1])
            out.append(bytes[offset ..< offset + nalLength])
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
