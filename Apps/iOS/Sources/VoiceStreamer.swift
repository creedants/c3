#if C3_BLOOD
import C3Blood
#endif
import AVFoundation
import Combine
import Foundation

/// Streams the iPhone microphone as 16 kHz mono 16-bit PCM in 20 or 40 ms chunks (~256 kbps).
/// The Mac plays it into "C3 Microphone", which Skydive listens to.
@MainActor
final class VoiceStreamer: ObservableObject {
    static let sampleRate = 16_000

    @Published private(set) var level: Float = 0
    /// Voice bands 0…1 for the waveform (see VoiceMeter).
    @Published private(set) var bands: [Float] = Array(repeating: 0, count: VoiceMeter.bandCount)

    private let engine = AVAudioEngine()
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(VoiceStreamer.sampleRate), channels: 1, interleaved: true)!

    private var interruptionObserver: NSObjectProtocol?
    private var tapInstalled = false
    private var streamID: UUID?

    func start(id: UUID, onChunk: @escaping (Data) -> Void, interrupted: @escaping @MainActor () -> Void) throws {
        streamID = id
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: .main
        ) { note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            Task { @MainActor in interrupted() }
        }
        do {
            let session = AVAudioSession.sharedInstance()
            // voiceChat turns on Apple's echo cancellation, noise suppression and gain control.
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)

            let input = engine.inputNode
            let inFormat = input.outputFormat(forBus: 0)
            guard inFormat.sampleRate > 0, inFormat.channelCount > 0,
                  let converter = AVAudioConverter(from: inFormat, to: target) else { throw StreamError("Unsupported microphone format") }
            let target = self.target
            let shortPackets = UserDefaults.standard.bool(forKey: "shortAudioPackets")
            let chunkBytes = VoiceStreamer.sampleRate / (shortPackets ? 50 : 25) * 2
            var pending = Data()
            let meter = VoiceMeter()

            input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, _ in
                let (lvl, bands) = meter.process(buffer)
                let ratio = target.sampleRate / inFormat.sampleRate
                let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
                guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
                var fed = false
                var err: NSError?
                converter.convert(to: out, error: &err) { _, status in
                    if fed { status.pointee = .noDataNow; return nil }
                    fed = true
                    status.pointee = .haveData
                    return buffer
                }
                guard err == nil, out.frameLength > 0, let ch = out.int16ChannelData else { return }
                let n = Int(out.frameLength)
                pending.append(Data(bytes: ch[0], count: n * 2))
                var chunks: [Data] = []
                while pending.count >= chunkBytes {
                    chunks.append(pending.prefix(chunkBytes))
                    pending.removeFirst(chunkBytes)
                }
                DispatchQueue.main.async {
                    guard let self, self.streamID == id else { return }
                    self.level = lvl
                    if !bands.isEmpty { self.bands = bands }
                    chunks.forEach(onChunk)
                }
            }
            tapInstalled = true
            engine.prepare()
            try engine.start()
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        streamID = nil
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        if engine.isRunning { engine.stop() }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        level = 0
        bands = Array(repeating: 0, count: VoiceMeter.bandCount)
        if !DesktopPlayer.shared.active { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }
}

private struct StreamError: LocalizedError {
    var errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

/// Shares the voice audio session. Keep the playback queue short on a slow link.
@MainActor
final class DesktopPlayer {
    static let shared = DesktopPlayer()
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
    private var generation = 0
    private var queued = 0
    private(set) var active = false

    private init() {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
    }

    func play(_ data: Data) throws {
        if !engine.isRunning {
            let session = AVAudioSession.sharedInstance()
            if session.category != .playAndRecord {
                try session.setCategory(.playback)
            }
            try session.setActive(true)
            try engine.start()
            active = true
        }
        if !node.isPlaying { node.play() }
        let count = data.count / 2
        guard queued < 6, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = buffer.frameCapacity
#if C3_BLOOD
        let decoded = data.withUnsafeBytes { raw in
            c3_decode(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, channel, count)
        }
        guard decoded == count else { return }
#else
        data.withUnsafeBytes { bytes in
            for i in 0..<count {
                channel[i] = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
            }
        }
#endif
        queued += 1
        let token = generation
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                if let self, self.generation == token { self.queued -= 1 }
            }
        }
    }

    func stop(keepingVoice: Bool) {
        generation += 1
        queued = 0
        node.stop()
        engine.stop()
        if active && !keepingVoice {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        active = false
    }
}
