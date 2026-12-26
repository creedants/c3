import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import OtoniCore

/// Turns `InputEvent`s from the phone into real mouse/keyboard events with CGEvent.
/// Requires the Accessibility permission. All work happens on a private serial queue.
///
/// Note for Skydive: Skydive stops when the mouse moves. The iOS app suppresses
/// pointer events so you can talk to Skydive without accidentally interrupting it.
final class InputInjector {
    private let queue = DispatchQueue(label: "c3.input", qos: .userInteractive)
    private let source = CGEventSource(stateID: .hidSystemState)
    private let focusQueue = DispatchQueue(label: "c3.focus", qos: .utility)
    private var bounds: CGRect = CGDisplayBounds(CGMainDisplayID())
    private var buttonsDown = Set<MouseButton>()
    private var pendingEscape: DispatchWorkItem?
    private var lastClick: (time: TimeInterval, point: CGPoint, button: MouseButton, count: Int)?
    private var currentClickCount = 1
    var skydiveShortcut: () -> String = { UserDefaults.standard.string(forKey: "skydiveShortcut") ?? "" }
    var onNotice: ((String) -> Void)?
    var skydive: SkydiveBridge? {
        didSet {
            // Skydive's session ended (C3 pressed Stop after the reply): give the Mac its real mic back,
            // unless the phone has started talking again.
            skydive?.onVoiceSessionEnded = { [weak self] in
                self?.queue.async { self?.releaseMicIfIdle() }
            }
        }
    }
    var microphone: VirtualMicrophone?
    private var micRelease: DispatchWorkItem?
    /// "Speak to Skydive" is pressed once per voice session, on the first voice turn.
    private var pressedSpeak = false

    var captureBounds: CGRect { queue.sync { self.bounds } }

    func setTarget(bounds: CGRect) { queue.async { self.bounds = bounds } }

    private lazy var sequencer: InputSequencer = InputSequencer(schedule: { [weak self] ms, work in
        self?.queue.asyncAfter(deadline: .now() + .milliseconds(ms)) { work() }
    }, emit: { [weak self] output in
        guard let self else { return }
        switch output {
        case .event(let event): self.process(event)
        case .unicode(let units):
            guard AXIsProcessTrusted() else {
                self.sequencer.reset()
                self.onNotice?("C3 needs Accessibility permission on the Mac to type.")
                return
            }
            self.typeChunk(units)
        }
    })

    // Command is held locally between taps. Its release never depends on
    // receiving another message from the phone.
    private var switchRelease: DispatchWorkItem?
    private var switchFinished: (() -> Void)?

    func cycleApp(sameApp: Bool, scrub: Int? = nil, finished: @escaping () -> Void) {
        queue.async { [self] in
            guard AXIsProcessTrusted(), buttonsDown.isEmpty else {
                DispatchQueue.main.async { finished() }
                return
            }
            if sameApp {
                finishSwitch()
                press(.character("`"), [.command])
                DispatchQueue.main.async { finished() }
                return
            }
            if scrub == 0 {
                finishSwitch()
                return
            }
            if switchRelease == nil {
                commandKey(down: true)
            }
            switchRelease?.cancel()
            switchFinished = finished
            let steps = min(10, max(-10, scrub ?? 1))
            for _ in 0..<abs(steps) {
                press(.named(.tab), steps < 0 ? [.command, .shift] : [.command])
            }
            let release = DispatchWorkItem { [weak self] in self?.finishSwitch() }
            switchRelease = release
            queue.asyncAfter(deadline: .now() + .milliseconds(scrub == nil ? 550 : 2000), execute: release)
        }
    }

    private func commandKey(down: Bool) {
        let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Command), keyDown: down)
        event?.flags = down ? .maskCommand : []
        event?.post(tap: .cghidEventTap)
    }

    private func finishSwitch() {
        guard let release = switchRelease else { return }
        release.cancel()
        switchRelease = nil
        commandKey(down: false)
        if let finished = switchFinished { DispatchQueue.main.async { finished() } }
        switchFinished = nil
    }

    func handle(_ event: InputEvent) {
        let received = DispatchTime.now().uptimeNanoseconds
        queue.async {
            if Perf.enabled, case .action(.stopAgent) = event {
                let wait = DispatchTime.now().uptimeNanoseconds - received
                Perf.log("stop_queue_us=\(wait / 1000)")
            }
            switch event {
            case .ping, .voice: break
            default: self.finishSwitch()
            }
            self.sequencer.submit(event)
        }
    }

    /// Releases any held buttons, e.g. when the client disconnects mid-drag.
    func reset() {
        queue.async {
            self.finishSwitch()
            self.sequencer.reset()
            self.pendingEscape?.cancel()
            for b in self.buttonsDown { self.postMouse(b, down: false, at: self.currentLocation()) }
            self.buttonsDown.removeAll()
        }
    }

    // MARK: - Dispatch

    /// Called when the phone disconnects: give the Mac its real mic back and end the Skydive voice
    /// session C3 started (gracefully, if Skydive is mid-task), so it doesn't burn usage.
    func endVoiceSession(reason: String = "phone disconnected") {
        queue.async {
            self.pressedSpeak = false
            self.voiceLive = false
            self.preroll.cancel()
            self.pausedForIdle = false
            self.microphone?.deactivate()
            if UserDefaults.standard.object(forKey: "endSkydiveOnDisconnect") as? Bool ?? true {
                self.skydive?.endVoiceSessionGracefully(reason: reason)
            }
        }
    }

    /// Runs on `queue`.
    private func releaseMicIfIdle() {
        micRelease?.cancel()
        micRelease = nil
        guard !voiceLive else { return }
        microphone?.deactivate()
    }

    /// Synchronous, for app quit.
    func shutdownNow() {
        queue.sync {
            finishSwitch()
            voiceLive = false
            sequencer.reset()
            preroll.cancel()
            micRelease?.cancel()
            guardTimer?.cancel()
            guardTimer = nil
        }
    }

    // MARK: Voice usage guard

    /// Phone audio stopped arriving this long ago → treat the phone as gone (backgrounded, locked, lost signal).
    static let noAudioTimeout: TimeInterval = 45
    /// Nobody has spoken for this long and Skydive isn't working → pause to save usage (Settings › Voice; 0 = never).
    static var silenceTimeout: TimeInterval {
        let v = UserDefaults.standard.object(forKey: "voicePauseAfter") as? Double ?? 0 // off by default
        return v <= 0 ? .infinity : v
    }

    private var voiceLive = false
    private var pausedForIdle = false
    /// Skydive takes ~8 s to (re)open its voice session. Audio that arrives meanwhile is held here and
    /// played into C3 Microphone as soon as Skydive is listening, so the user's first words aren't lost.
    private var preroll = VoicePreroll()
    private var holdStarted = Date.distantPast
    private var lastAudioAt = Date.distantPast
    private var lastSpeechAt = Date.distantPast
    private var guardTimer: DispatchSourceTimer?
    var onVoicePaused: ((String) -> Void)?

    private func startGuard() {
        guard guardTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in self?.checkGuard() }
        t.resume()
        guardTimer = t
    }

    private func checkGuard() {
        guard voiceLive else { return }
        let now = Date()
        let working = skydive?.currentState.isWorking ?? false
        if now.timeIntervalSince(lastAudioAt) > Self.noAudioTimeout {
            NSLog("C3: no audio from phone for \(Int(Self.noAudioTimeout)) s, ending voice session")
            voiceLive = false
            preroll.cancel()
            microphone?.deactivate()
            skydive?.endVoiceSessionGracefully(reason: "no audio from phone")
        } else if !working, now.timeIntervalSince(lastSpeechAt) > Self.silenceTimeout {
            NSLog("C3: long silence, pausing voice session to save usage")
            voiceLive = false
            preroll.cancel()
            microphone?.discardAudio()
            pausedForIdle = true
            skydive?.endVoiceSessionGracefully(reason: "silence")
            onVoicePaused?("Paused to save usage — tap to resume.")
        }
    }

    /// Plays held audio once Skydive reports it's listening (or after 15 s, whichever comes first).
    private func pollUntilListening(_ turn: UUID) {
        queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.preroll.isHolding(turn) else { return }
            let s = self.skydive?.currentState
            if (s?.isListening ?? true) || (s?.isWorking ?? false) || Date().timeIntervalSince(self.holdStarted) > 15 {
                // Small settle so Skydive's mic is really open.
                self.queue.asyncAfter(deadline: .now() + 0.3) {
                    for pcm in self.preroll.drain(turn) { self.microphone?.play(pcm16: pcm) }
                }
            } else {
                self.pollUntilListening(turn)
            }
        }
    }

    /// Rough speech detection: RMS above ~-45 dBFS.
    private static func hasSpeech(_ pcm: Data) -> Bool {
        pcm.withUnsafeBytes { raw -> Bool in
            let s = raw.bindMemory(to: Int16.self)
            guard !s.isEmpty else { return false }
            var sum: Double = 0
            for v in s { let f = Double(Int16(littleEndian: v)) / 32768; sum += f * f }
            return sqrt(sum / Double(s.count)) > 0.0056
        }
    }

    private func process(_ event: InputEvent) {
        // Voice doesn't need Accessibility.
        if case .voice(let v) = event {
            switch v {
            case .begin:
                // C3 Microphone first, so Skydive opens *our* mic; then make sure Skydive is listening.
                preroll.cancel()
                microphone?.discardAudio()
                voiceLive = true
                pausedForIdle = false
                lastAudioAt = Date()
                lastSpeechAt = Date()
                startGuard()
                micRelease?.cancel()
                micRelease = nil
                microphone?.activate()
                skydive?.cancelPendingEnd()
                if let skydive, SkydiveBridge.isInstalled {
                    let listening = skydive.currentState.isListening || skydive.currentState.isWorking
                    if !listening {
                        holdStarted = Date()
                        pollUntilListening(preroll.begin())
                    }
                    skydive.perform(.speak)
                }
            case .chunk(_, let pcm):
                // After an idle pause, wait for an explicit .begin (the user starting to talk again).
                guard voiceLive, !pausedForIdle else { return }
                lastAudioAt = Date()
                if Self.hasSpeech(pcm) { lastSpeechAt = Date() }
                if !preroll.hold(pcm) {
                    microphone?.play(pcm16: pcm)
                }
            case .end:
                // The phone collapsed its voice bar after the user stopped talking: end Skydive's voice
                // session now so it doesn't keep billing (gracefully, if Skydive is still working).
                voiceLive = false
                preroll.cancel()
                microphone?.discardAudio()
                // Stop talking on the phone = stop Skydive: immediately if it's idle/listening; if it's mid-request,
                // mute its mic now (no more listening time) and press Stop as soon as it finishes (≤2 min).
                skydive?.endVoiceSessionGracefully(reason: "phone stopped talking")
                // Keep C3 Microphone in place while Skydive finishes: rebuilding it mid-session gives it a new
                // device ID and Skydive would keep listening to the old one. The real mic comes back once
                // Skydive's session ends (onVoiceSessionEnded), or after 2.5 min at the latest (say, the
                // session wasn't C3's to end), or when the phone disconnects.
                micRelease?.cancel()
                let release = DispatchWorkItem { [weak self] in self?.releaseMicIfIdle() }
                micRelease = release
                queue.asyncAfter(deadline: .now() + 150, execute: release)
            }
            return
        }
        guard AXIsProcessTrusted() else {
            onNotice?("C3 needs Accessibility permission on the Mac to control it.")
            return
        }
        switch event {
        case .pointerMove(let x, let y):
            let p = point(x, y)
            let type: CGEventType = buttonsDown.contains(.left) ? .leftMouseDragged
                : buttonsDown.contains(.right) ? .rightMouseDragged
                : buttonsDown.contains(.middle) ? .otherMouseDragged : .mouseMoved
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: cgButton(buttonsDown.first ?? .left))?
                .post(tap: .cghidEventTap)

        case .pointerButton(let button, let down, let x, let y):
            let p = point(x, y)
            if down {
                let now = ProcessInfo.processInfo.systemUptime
                if let last = lastClick, last.button == button, now - last.time < NSEvent.doubleClickInterval,
                   hypot(last.point.x - p.x, last.point.y - p.y) < 8 {
                    currentClickCount = last.count + 1
                } else {
                    currentClickCount = 1
                }
                lastClick = (now, p, button, currentClickCount)
                buttonsDown.insert(button)
            } else {
                buttonsDown.remove(button)
            }
            postMouse(button, down: down, at: p, clickCount: currentClickCount)

        case .scroll(let dx, let dy):
            CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                    wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0)?
                .post(tap: .cghidEventTap)

        case .key(let key, let modifiers):
            press(key, modifiers)

        case .text(let text, .paste, _):
            pasteText(text)
        case .text:
            break // .type is emitted as paced Unicode chunks by InputSequencer.

        case .action(let action):
            perform(action)

        case .ping:
            break // answered by the peer connection directly

        case .skydive(let command):
            if case .stop = command { pressedSpeak = false }
            skydive?.perform(command)

        case .voice:
            break // handled above
        }
    }

    // MARK: - Mouse

    private func point(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(x: bounds.minX + bounds.width * min(max(x, 0), 1),
                y: bounds.minY + bounds.height * min(max(y, 0), 1))
    }

    private func currentLocation() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    private func cgButton(_ b: MouseButton) -> CGMouseButton {
        switch b {
        case .left: .left
        case .right: .right
        case .middle: .center
        }
    }

    private func postMouse(_ button: MouseButton, down: Bool, at p: CGPoint, clickCount: Int = 1) {
        let type: CGEventType
        switch (button, down) {
        case (.left, true): type = .leftMouseDown
        case (.left, false): type = .leftMouseUp
        case (.right, true): type = .rightMouseDown
        case (.right, false): type = .rightMouseUp
        case (.middle, true): type = .otherMouseDown
        case (.middle, false): type = .otherMouseUp
        }
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: cgButton(button))
        e?.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        e?.post(tap: .cghidEventTap)
    }

    // MARK: - Keyboard

    private func press(_ key: KeyName, _ modifiers: [Modifier]) {
        guard let code = Self.keyCode(for: key) else {
            if case .character(let s) = key, modifiers.isEmpty { sequencer.submit(.text(s, method: .type, submit: false)) }
            return
        }
        let flags = Self.flags(modifiers)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        }
    }

    private func typeChunk(_ units: [UInt16]) {
        var chunk = units
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
            e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            e?.post(tap: .cghidEventTap)
        }
    }

    /// Faster for long text and works in apps that ignore synthesized Unicode key events.
    private func pasteText(_ text: String) {
        let pb = NSPasteboard.general
        let saved: [[NSPasteboard.PasteboardType: Data]] = (pb.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { t in item.data(forType: t).map { (t, $0) } })
        }
        pb.setConcealedString(text)
        let change = pb.changeCount
        press(.character("v"), [.command])
        // Restore the user's clipboard once the paste has been consumed.
        queue.asyncAfter(deadline: .now() + 0.6) {
            guard pb.changeCount == change else { return }
            pb.clearContents()
            let items = saved.map { dict -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (t, d) in dict { item.setData(d, forType: t) }
                return item
            }
            if !items.isEmpty { pb.writeObjects(items) }
        }
    }

    // MARK: - Actions

    private func perform(_ action: HostAction) {
        switch action {
        case .focusChatGPT:
            DispatchQueue.main.async {
                guard let url = OtoniConstants.chatGPTBundleIDs.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first else {
                    self.onNotice?("ChatGPT isn't installed on this Mac.")
                    return
                }
                NSWorkspace.shared.openApplication(at: url, configuration: .init())
            }
        case .skydiveShortcut:
            guard let (key, mods) = Self.parseShortcut(skydiveShortcut()) else {
                onNotice?("Set the Skydive shortcut in C3's settings on your Mac.")
                return
            }
            press(key, mods)
        case .stopAgent:
            if let skydive, SkydiveBridge.isInstalled {
                pressedSpeak = false
                skydive.perform(.stop)
                return
            }
            // Skydive's documented stop gesture.
            press(.named(.escape), [])
            pendingEscape?.cancel()
            let second = DispatchWorkItem { [weak self] in self?.press(.named(.escape), []) }
            pendingEscape = second
            queue.asyncAfter(deadline: .now() + .milliseconds(90), execute: second)
        }
    }

    /// Parses shortcuts like "cmd+shift+space" or "ctrl+option+k".
    static func parseShortcut(_ s: String) -> (KeyName, [Modifier])? {
        let parts = s.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let last = parts.last, !last.isEmpty else { return nil }
        var mods: [Modifier] = []
        for p in parts.dropLast() {
            switch p {
            case "cmd", "command", "⌘": mods.append(.command)
            case "shift", "⇧": mods.append(.shift)
            case "opt", "option", "alt", "⌥": mods.append(.option)
            case "ctrl", "control", "⌃": mods.append(.control)
            case "fn": mods.append(.function)
            default: return nil
            }
        }
        let key: KeyName = KeyName.Named(rawValue: last).map { .named($0) } ?? (last == "esc" ? .named(.escape) : .character(last))
        return keyCode(for: key) == nil ? nil : (key, mods)
    }

    // MARK: - Key tables

    static func flags(_ mods: [Modifier]) -> CGEventFlags {
        var f = CGEventFlags()
        for m in mods {
            switch m {
            case .command: f.insert(.maskCommand)
            case .shift: f.insert(.maskShift)
            case .option: f.insert(.maskAlternate)
            case .control: f.insert(.maskControl)
            case .function: f.insert(.maskSecondaryFn)
            case .superKey: f.insert(.maskCommand)
            }
        }
        return f
    }

    static func keyCode(for key: KeyName) -> CGKeyCode? {
        switch key {
        case .named(let n): return named[n].map(CGKeyCode.init)
        case .character(let c): return ansi[c.lowercased()].map(CGKeyCode.init)
        }
    }

    private static let named: [KeyName.Named: Int] = [
        .escape: kVK_Escape, .return: kVK_Return, .tab: kVK_Tab, .space: kVK_Space,
        .delete: kVK_Delete, .forwardDelete: kVK_ForwardDelete,
        .up: kVK_UpArrow, .down: kVK_DownArrow, .left: kVK_LeftArrow, .right: kVK_RightArrow,
        .home: kVK_Home, .end: kVK_End, .pageUp: kVK_PageUp, .pageDown: kVK_PageDown,
        .f1: kVK_F1, .f2: kVK_F2, .f3: kVK_F3, .f4: kVK_F4, .f5: kVK_F5, .f6: kVK_F6,
        .f7: kVK_F7, .f8: kVK_F8, .f9: kVK_F9, .f10: kVK_F10, .f11: kVK_F11, .f12: kVK_F12,
    ]

    /// US-ANSI positions. Used for shortcuts (cmd+c etc.); text goes through `typeChunk`.
    /// TODO: translate through the active layout with UCKeyTranslate for non-US keyboards.
    private static let ansi: [String: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
        "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
        "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
        "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
        "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
        "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
        ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
        "/": kVK_ANSI_Slash, "\\": kVK_ANSI_Backslash, "`": kVK_ANSI_Grave, " ": kVK_Space,
    ]
}

extension NSPasteboard {
    /// Puts dictated or typed text on the pasteboard just for a synthesized ⌘V: kept off Universal Clipboard
    /// (`currentHostOnly`) and marked transient and concealed (nspasteboard.org) so clipboard managers and
    /// history tools skip it.
    func setConcealedString(_ text: String) {
        prepareForNewContents(with: .currentHostOnly)
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: PasteboardType("org.nspasteboard.TransientType"))
        item.setData(Data(), forType: PasteboardType("org.nspasteboard.ConcealedType"))
        writeObjects([item])
    }
}

extension InputInjector {
    /// Read geometry only. Never request the value or selected text.
    func focusedField(_ report: @escaping (CGPoint?) -> Void) {
        let display = queue.sync { self.bounds }
        focusQueue.async { [bounds = display] in
            var point: CGPoint?
            defer { let result = point; DispatchQueue.main.async { report(result) } }
            guard AXIsProcessTrusted() else { return }
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, 0.1)
            func read(_ element: AXUIElement, _ key: CFString) -> CFTypeRef? {
                var value: CFTypeRef?
                return AXUIElementCopyAttributeValue(element, key, &value) == .success ? value : nil
            }
            guard let raw = read(system, kAXFocusedUIElementAttribute as CFString),
                  CFGetTypeID(raw) == AXUIElementGetTypeID() else { return }
            let field = raw as! AXUIElement
            AXUIElementSetMessagingTimeout(field, 0.1)
            guard let role = read(field, kAXRoleAttribute as CFString) as? String,
                  ["AXTextField", "AXTextArea", "AXComboBox"].contains(role) else { return }
            var rect = CGRect.zero
            var caret: CFTypeRef?
            if let range = read(field, kAXSelectedTextRangeAttribute as CFString),
               AXUIElementCopyParameterizedAttributeValue(field, kAXBoundsForRangeParameterizedAttribute as CFString, range, &caret) == .success,
               let caret, CFGetTypeID(caret) == AXValueGetTypeID() {
                AXValueGetValue(caret as! AXValue, .cgRect, &rect)
            }
            if rect.height <= 0 {
                guard let origin = read(field, kAXPositionAttribute as CFString),
                      let size = read(field, kAXSizeAttribute as CFString),
                      CFGetTypeID(origin) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
                      AXValueGetValue(origin as! AXValue, .cgPoint, &rect.origin),
                      AXValueGetValue(size as! AXValue, .cgSize, &rect.size) else { return }
            }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            guard bounds.contains(center) else { return }
            point = CGPoint(x: (center.x - bounds.minX) / bounds.width, y: (center.y - bounds.minY) / bounds.height)
        }
    }
}
