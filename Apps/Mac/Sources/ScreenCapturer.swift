#if C3_BLOOD
import C3Blood
#endif
import AudioToolbox
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Captures one display with ScreenCaptureKit and hands frames to `onFrame`
/// (WebRTC video source for live mode, JPEG encoder for glance mode).
///
/// ScreenCaptureKit only delivers frames when something on screen changes. For live WebRTC video
/// the last frame is re-sent about once a second so a new viewer never sees a black screen.
final class ScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Target {
        var displayID: CGDirectDisplayID
        /// Display bounds in global points (top-left origin). Used to map normalized input.
        var boundsInPoints: CGRect
        var pixelSize: CGSize
    }

    private let repeatIdleFrames: Bool
    #if DEBUG
    private let synthetic = Synthetic()
    private var syntheticFPS = 30
    #endif
    /// Called on the capture queue with each new frame and its timestamp in nanoseconds.
    var onFrame: ((CVPixelBuffer, Int64) -> Void)?
    private let queue = DispatchQueue(label: "c3.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var lastBuffer: CVPixelBuffer?
    private var lastFrameAt: UInt64 = 0
    private var repeatTimer: DispatchSourceTimer?
    /// Bumped by stop(), so a start() that's still awaiting ScreenCaptureKit knows it was cancelled.
    private var generation = 0
    private let genLock = NSLock()
    var onStop: ((Error?) -> Void)?

    init(repeatIdleFrames: Bool) {
        self.repeatIdleFrames = repeatIdleFrames
    }

    /// Starts capturing. Returns what is being captured so input can be mapped back onto it.
    func start(displayID requested: CGDirectDisplayID?, maxLongEdge: Int, maxFramerate: Int) async throws -> Target {
        let gen = genLock.withLock { generation }
        try Task.checkCancellation()
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        catch {
            if !Task.isCancelled { Permissions.captureFailed() }
            throw error
        }
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == (requested ?? mainID) }) ?? (requested == nil ? content.displays.first : nil) else {
            throw NSError(domain: "C3", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display available to capture"])
        }

        let mode = CGDisplayCopyDisplayMode(display.displayID)
        let nativeW = CGFloat(mode?.pixelWidth ?? display.width * 2)
        let nativeH = CGFloat(mode?.pixelHeight ?? display.height * 2)
        let scale = min(1, CGFloat(maxLongEdge) / max(nativeW, nativeH))
        // Even dimensions keep the H.264 encoder happy.
        let w = Int(nativeW * scale) & ~1
        let h = Int(nativeH * scale) & ~1

        let config = SCStreamConfiguration()
        config.width = w
        config.height = h
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, maxFramerate)))
        #if DEBUG
        syntheticFPS = maxFramerate
        #endif
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = true
        config.queueDepth = 5
        config.capturesAudio = false

        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        // The initial frame can arrive before startCapture returns on a static desktop.
        try genLock.withLock {
            guard generation == gen, !Task.isCancelled else { throw CancellationError() }
            self.stream = stream
        }
        do { try await stream.startCapture() }
        catch {
            genLock.withLock {
                if self.stream === stream {
                    self.stream = nil
                    if !Task.isCancelled { Permissions.captureFailed() }
                }
            }
            throw error
        }
        // stop() ran while we were starting: don't leave a capture running that nobody will stop.
        guard genLock.withLock({
            guard generation == gen, !Task.isCancelled else { return false }
            self.stream = stream
            if repeatIdleFrames { startRepeatTimer() }
            return true
        }) else {
            try? await stream.stopCapture()
            throw CancellationError()
        }

        return Target(displayID: display.displayID,
                      boundsInPoints: CGDisplayBounds(display.displayID),
                      pixelSize: CGSize(width: w, height: h))
    }

    func stop() {
        let s = genLock.withLock {
            generation += 1
            repeatTimer?.cancel()
            repeatTimer = nil
            let active = stream
            stream = nil
            return active
        }
        #if DEBUG
        synthetic.stop()
        #endif
        queue.async { self.lastBuffer = nil }
        Task { try? await s?.stopCapture() }
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard genLock.withLock({ self.stream === stream }), type == .screen, sampleBuffer.isValid, let pixelBuffer = sampleBuffer.imageBuffer else { return }
        #if DEBUG
        if Synthetic.enabled { return synthetic.feed(pixelBuffer, fps: syntheticFPS) { [weak self] in self?.emit($0) } }
        #endif
        lastBuffer = pixelBuffer
        emit(pixelBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        if genLock.withLock({ self.stream === stream }) {
            Permissions.captureFailed()
            onStop?(error)
        }
    }

    // MARK: Private

    private func emit(_ pixelBuffer: CVPixelBuffer) {
        let now = DispatchTime.now().uptimeNanoseconds
        lastFrameAt = now
        onFrame?(pixelBuffer, Int64(now))
    }

    private func startRepeatTimer() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(300), repeating: .milliseconds(500))
        t.setEventHandler { [weak self] in
            guard let self, let buf = self.lastBuffer else { return }
            if DispatchTime.now().uptimeNanoseconds - self.lastFrameAt > 900_000_000 { self.emit(buf) }
        }
        t.resume()
        repeatTimer = t
    }
}


#if DEBUG
/// Benchmark helper (OTONI_DEBUG_SYNTHETIC=1): takes the first real frame and scrolls it continuously at the
/// requested frame rate, like scrolling a long page, so streaming can be measured without touching the screen.
final class Synthetic {
    static let enabled = ProcessInfo.processInfo.environment["OTONI_DEBUG_SYNTHETIC"] != nil
    private var base: CIImage?
    private var timer: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private let context = CIContext()
    private var offset: CGFloat = 0
    private let queue = DispatchQueue(label: "c3.synthetic")

    func feed(_ first: CVPixelBuffer, fps: Int, emit: @escaping (CVPixelBuffer) -> Void) {
        guard base == nil else { return }
        let w = CVPixelBufferGetWidth(first), h = CVPixelBufferGetHeight(first)
        base = CIImage(cvPixelBuffer: first)
        let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: w,
                                      kCVPixelBufferHeightKey: h, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / max(1, fps)))
        t.setEventHandler { [weak self] in
            guard let self, let base = self.base, let pool = self.pool else { return }
            var out: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
            guard let out else { return }
            self.offset = (self.offset + 6).truncatingRemainder(dividingBy: CGFloat(h))
            let a = base.transformed(by: CGAffineTransform(translationX: 0, y: self.offset))
            let b = base.transformed(by: CGAffineTransform(translationX: 0, y: self.offset - CGFloat(h)))
            self.context.render(a.composited(over: b).cropped(to: base.extent), to: out)
            emit(out)
        }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
        base = nil
    }
}
#endif

/// Audio is subscribed independently. No output is attached until the paired
/// client opts in, and no screen frames are delivered by this stream.
final class DesktopSound: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private var stopped = false
    private let queue = DispatchQueue(label: "c3.system-audio")
    private var pending = Data()
    var packet: ((Data) -> Void)?
    var failed: (() -> Void)?
    var outstanding = 0

    @MainActor func start() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard !stopped, let screen = content.displays.first else { failed?(); return }
            let config = SCStreamConfiguration()
            config.width = 16
            config.height = 16
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48000
            config.channelCount = 1
            let capture = SCStream(filter: SCContentFilter(display: screen, excludingApplications: [], exceptingWindows: []),
                                   configuration: config, delegate: self)
            try capture.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            stream = capture
            try await capture.startCapture()
            if stopped { try? await capture.stopCapture() }
        } catch { if !stopped { failed?() } }
    }

    func stop() {
        stopped = true
        packet = nil
        failed = nil
        if let stream { Task { try? await stream.stopCapture() } }
        stream = nil
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in self?.failed?() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, let format = buffer.formatDescription?.audioStreamBasicDescription,
              format.mSampleRate == 48000, format.mChannelsPerFrame == 1,
              format.mBitsPerChannel == 32, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              let block = buffer.dataBuffer else { return }
        let count = CMBlockBufferGetDataLength(block) / 4
        guard count > 0, count <= 48000 else { return }
        var frames = [Float](repeating: 0, count: count)
        let status = frames.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 4, destination: $0.baseAddress!)
        }
        guard status == noErr else { return }
#if C3_BLOOD
        var encoded = Data(count: count * 2)
        let written = encoded.withUnsafeMutableBytes { raw in
            c3_encode(frames, count, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
        guard written == encoded.count else { return }
        pending.append(encoded)
#else
        for sample in frames {
            var value = Int16(clamping: Int(max(-1, min(1, sample.isFinite ? sample : 0)) * 32767)).littleEndian
            withUnsafeBytes(of: &value) { pending.append(contentsOf: $0) }
        }
#endif
        // 20 ms mono PCM. Limit the in-flight window even on slow relays.
        while pending.count >= 1920 {
            let chunk = Data(pending.prefix(1920))
            pending.removeFirst(1920)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.outstanding < 10, let packet = self.packet else { return }
                self.outstanding += 1
                packet(chunk)
            }
        }
    }
}
