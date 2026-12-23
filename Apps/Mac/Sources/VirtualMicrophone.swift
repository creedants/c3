#if C3_BLOOD
import C3Blood
#endif
import AVFoundation
import CoreAudio
import Foundation
import OtoniCore

/// "C3 Microphone": a system-wide virtual input device with no driver install.
///
/// How it works (macOS 14.2+ Core Audio taps):
/// 1. C3 plays the phone's voice through its own AVAudioEngine.
/// 2. A public, *muted* process tap captures C3's own audio output (so nothing comes out of the speakers).
/// 3. A public aggregate device that contains only that tap shows up to every app as an input device,
///    "C3 Microphone".
/// 4. While your phone is talking to the Mac, it's made the default input, so Skydive (which records
///    from the default microphone) hears your phone. The previous input is restored afterwards, and
///    on next launch if C3 crashed.
final class VirtualMicrophone {
    static let deviceUID = (Bundle.main.bundleIdentifier ?? "c3") + ".microphone"
    static let deviceName = "C3 Microphone"
    static let sampleRate = 16_000.0

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private let queue = DispatchQueue(label: "c3.vmic")
    /// Only touched on `queue`.
    private var isActive = false
    private var lastError: String?
    private let statusLock = NSLock()
    private var _status = VoiceStatus(available: VirtualMicrophone.isSupported, active: false)
    private var configObserver: NSObjectProtocol?

    var onStatus: ((VoiceStatus) -> Void)?

    static var isSupported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    /// Thread-safe copy of the latest status.
    var status: VoiceStatus { statusLock.withLock { _status } }

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        // The engine stops itself when the output device changes (AirPods connect, a display with speakers
        // is plugged in…). Restart it, or the phone's voice silently stops reaching Skydive.
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                guard self.isActive, !self.engine.isRunning else { return }
                NSLog("C3: audio configuration changed; restarting the voice engine")
                do { try self.startEngine() } catch {
                    self.lastError = "Voice stopped after an audio device change: \(error.localizedDescription)"
                    self.report()
                }
            }
        }
    }

    /// Synchronous cleanup for app quit: put the real mic back and remove C3 Microphone.
    func shutdownNow() {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            if isActive || aggregateID != kAudioObjectUnknown {
                restoreDefaultInput()
                teardownDevice()
                player.stop()
                engine.stop()
                isActive = false
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
    }

    // MARK: Lifecycle

    /// Creates the device and makes it the default input. Safe to call repeatedly.
    func activate() {
        queue.async { [self] in
            guard !isActive else { return }
            do {
                try startEngine()
                try createDevice()
                try makeDefaultInput()
                isActive = true
                lastError = nil
            } catch {
                lastError = error.localizedDescription
                NSLog("C3: virtual mic failed: \(error)")
                teardownDevice()
            }
            report()
        }
    }

    /// Restores the previous input and removes the device.
    func deactivate() {
        queue.async { [self] in
            guard isActive else { return }
            restoreDefaultInput()
            teardownDevice()
            player.stop()
            engine.stop()
            isActive = false
            report()
        }
    }

    /// Drop queued speech without changing the virtual device ID.
    func discardAudio() {
        queue.async { [self] in if isActive { player.stop() } }
    }

    /// Mono 16-bit little-endian PCM at `sampleRate`.
    func play(pcm16 data: Data) {
        queue.async { [self] in
            guard isActive else { return }
            let frames = data.count / 2
            guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
            buf.frameLength = AVAudioFrameCount(frames)
            let out = buf.floatChannelData![0]
#if C3_BLOOD
            let decoded = data.withUnsafeBytes { raw in
                c3_decode(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, out, frames)
            }
            guard decoded == frames else { return }
#else
            data.withUnsafeBytes { raw in
                let samples = raw.bindMemory(to: Int16.self)
                for i in 0..<frames { out[i] = Float(Int16(littleEndian: samples[i])) / 32768 }
            }
#endif
            player.scheduleBuffer(buf)
            if !player.isPlaying { player.play() }
        }
    }

    // MARK: Text to speech

    private let synth = AVSpeechSynthesizer()

    /// Speaks `text` into C3 Microphone with on-device text-to-speech (typed text from the phone
    /// reaches Skydive as voice). Activates the microphone if needed.
    func speak(_ text: String) {
        activate()
        let u = AVSpeechUtterance(string: text)
        u.rate = AVSpeechUtteranceDefaultSpeechRate
        let target = format
        DispatchQueue.main.async { [self] in
            synth.write(u) { [weak self] buffer in
                guard let self, let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0,
                      let converter = AVAudioConverter(from: pcm.format, to: target) else { return }
                let capacity = AVAudioFrameCount(Double(pcm.frameLength) * target.sampleRate / pcm.format.sampleRate) + 64
                guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
                var fed = false
                converter.convert(to: out, error: nil) { _, status in
                    if fed { status.pointee = .noDataNow; return nil }
                    fed = true
                    status.pointee = .haveData
                    return pcm
                }
                self.queue.async {
                    guard self.isActive, out.frameLength > 0 else { return }
                    self.player.scheduleBuffer(out)
                    if !self.player.isPlaying { self.player.play() }
                }
            }
        }
    }

    /// Call at launch: if C3 quit while the virtual mic was the default input, put the real one back.
    static func restoreAfterCrash() {
        guard let saved = UserDefaults.standard.string(forKey: "previousDefaultInputUID") else { return }
        let current = CoreAudio.defaultInputDevice().flatMap { CoreAudio.uid(of: $0) }
        if current == nil || current == deviceUID {
            if let id = CoreAudio.device(withUID: saved) { CoreAudio.setDefaultInputDevice(id) }
        }
        UserDefaults.standard.removeObject(forKey: "previousDefaultInputUID")
    }

    // MARK: Private

    private func startEngine() throws {
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        player.play()
    }

    private func createDevice() throws {
        guard #available(macOS 14.2, *) else { throw MicError("Needs macOS 14.2 or later.") }
        if aggregateID != kAudioObjectUnknown { return }
        // Remove a leftover device from a previous run.
        if let old = CoreAudio.device(withUID: Self.deviceUID) { AudioHardwareDestroyAggregateDevice(old) }

        // Our own process must already be producing audio to have a process object.
        var process = AudioObjectID(kAudioObjectUnknown)
        for _ in 0..<20 {
            process = CoreAudio.processObject(for: getpid())
            if process != kAudioObjectUnknown { break }
            usleep(50_000)
        }
        guard process != kAudioObjectUnknown else { throw MicError("Couldn't find C3's audio process.") }

        let tap = CATapDescription(monoMixdownOfProcesses: [process])
        tap.name = "C3 Voice"
        tap.isPrivate = false
        tap.muteBehavior = .muted
        var newTap = AudioObjectID(kAudioObjectUnknown)
        var st = AudioHardwareCreateProcessTap(tap, &newTap)
        guard st == noErr else { throw MicError("Couldn't create audio tap (\(st)). Allow System Audio Recording for C3.") }
        tapID = newTap

        // macOS only lets an aggregate be the *default* input if it contains a real input device, so the
        // current microphone rides along as channel 0 and the phone's voice is channel 1.
        var desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: Self.deviceName,
            kAudioAggregateDeviceUIDKey: Self.deviceUID,
            kAudioAggregateDeviceIsPrivateKey: false,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [] as [Any],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: tap.uuid.uuidString]],
        ]
        if let mic = CoreAudio.defaultInputDevice(), let micUID = CoreAudio.uid(of: mic), micUID != Self.deviceUID {
            desc[kAudioAggregateDeviceMainSubDeviceKey] = micUID
            desc[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: micUID]]
        }
        var agg = AudioObjectID(kAudioObjectUnknown)
        st = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg)
        guard st == noErr else { throw MicError("Couldn't create C3 Microphone (\(st)).") }
        aggregateID = agg
    }

    private func makeDefaultInput() throws {
        guard aggregateID != kAudioObjectUnknown else { return }
        if let current = CoreAudio.defaultInputDevice(), let uid = CoreAudio.uid(of: current), uid != Self.deviceUID {
            UserDefaults.standard.set(uid, forKey: "previousDefaultInputUID")
        }
        // Use the system-wide ID (the creator's local ID can differ). It can take a moment to appear.
        for _ in 0..<20 {
            if let id = CoreAudio.device(withUID: Self.deviceUID), CoreAudio.setDefaultInputDevice(id) { return }
            usleep(50_000)
        }
        throw MicError("Couldn't make C3 Microphone the default input.")
    }

    /// Puts the previous input back, but only if C3 Microphone is still the default: if the user picked
    /// another mic meanwhile (say, for a FaceTime call), leave their choice alone.
    private func restoreDefaultInput() {
        let current = CoreAudio.defaultInputDevice().flatMap { CoreAudio.uid(of: $0) }
        guard current == nil || current == Self.deviceUID else {
            UserDefaults.standard.removeObject(forKey: "previousDefaultInputUID")
            return
        }
        if let saved = UserDefaults.standard.string(forKey: "previousDefaultInputUID"), let id = CoreAudio.device(withUID: saved) {
            CoreAudio.setDefaultInputDevice(id)
        }
        UserDefaults.standard.removeObject(forKey: "previousDefaultInputUID")
    }

    private func teardownDevice() {
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tapID) }
            tapID = kAudioObjectUnknown
        }
    }

    /// Runs on `queue`.
    private func report() {
        let s = VoiceStatus(available: Self.isSupported && lastError == nil, active: isActive, message: lastError)
        statusLock.withLock { _status = s }
        DispatchQueue.main.async { self.onStatus?(s) }
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        restoreDefaultInput()
        teardownDevice()
    }
}

private struct MicError: LocalizedError {
    var errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

/// Small Core Audio helpers.
enum CoreAudio {
    static func get<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ def: T) -> T? {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v = def
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &v) == noErr ? v : nil
    }

    static func defaultInputDevice() -> AudioObjectID? {
        get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(0)).flatMap { $0 == 0 ? nil : $0 }
    }

    @discardableResult
    static func setDefaultInputDevice(_ id: AudioObjectID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v = id
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &v) == noErr
            && defaultInputDevice() == id
    }

    static func uid(of id: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String // the property returns a +1 reference
    }

    static func device(withUID uid: String) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cfUID = uid as CFString
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = withUnsafeMutablePointer(to: &cfUID) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
        }
        return st == noErr && id != 0 ? id : nil
    }

    static func processObject(for pid: pid_t) -> AudioObjectID {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var p = pid
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<pid_t>.size), &p, &size, &obj)
        return obj
    }
}
