import SwiftUI
import UIKit
import OtoniCore

/// Bottom controls (voice only): a Stop chip while Skydive works, a tiny status line, and the voice
/// bar. Collapsed it's a small "Talk" pill (nothing is sent); it expands into a wide live waveform
/// while you talk. Tap to expand / collapse. Macs without C3 Microphone get an update note.
struct ControlBar: View {
    @ObservedObject var connection: HostConnection
    @ObservedObject var audio: SessionAudio
    @Environment(\.openURL) private var openURL
    var preview = false
    var compact = false

    private var connected: Bool { preview || connection.phase == .streaming }
    private var canTalk: Bool { preview || (connected && connection.voice?.available == true) }
    /// Connected to a Mac whose C3 can't take live voice (too old).
    private var needsUpdate: Bool { !connection.isOmarchy && !preview && connection.phase == .streaming && connection.voice?.available != true }
    private var expanded: Bool { PreviewState.current.expandedVoice || audio.expanded }
    private var working: Bool { connection.skydive?.isWorking == true || PreviewState.current == .working }

    /// Skydive is actually hearing us (its voice session is up).
    private var skydiveReady: Bool {
        if preview { return PreviewState.current != .connecting }
        return connection.skydive?.isListening == true || working
    }
    /// Mic tapped on, but Skydive's voice is still starting (~8 s). Audio is held on the Mac meanwhile.
    private var preparing: Bool { expanded && !skydiveReady }

    @State private var slow = false
    @State private var justReady = false

    private var status: String? {
        guard expanded else { return nil }
        if preparing { return slow ? "Still connecting…" : "Getting Skydive ready…" }
        if justReady { return "Go ahead" }
        if working { return "Working…" }
        return nil // the live waveform shows it's listening
    }

    var body: some View {
        VStack(spacing: 10) {
            if working {
                StopButton(connection: connection, compact: compact)
            }

            if let status {
                Text(status)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(compact ? .white.opacity(0.8) : Palette.secondary)
                    .id(status)
                    .transition(.opacity)
            }

            if let error = audio.voiceError, !audio.permissionDenied, !preview, canTalk {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(compact ? .white : Palette.terracotta)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }

            if needsUpdate {
                Label("Update C3 on your Mac", systemImage: "arrow.down.circle")
                    .font(.rounded(.subheadline, .medium))
                    .foregroundStyle(Palette.secondary)
                    .padding(.horizontal, 18)
                    .frame(height: 46)
                    .creamGlass(in: Capsule(), strength: compact ? 0.85 : 0.6)
                    .transition(.opacity)
            } else if audio.permissionDenied && !preview && canTalk {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                } label: {
                    Label("Allow microphone in Settings", systemImage: "mic.slash.fill")
                        .font(.rounded(.subheadline, .medium))
                        .foregroundStyle(Palette.sageDeep)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 48)
                }
                .buttonStyle(.plain)
                .creamGlass(in: Capsule(), strength: 0.85, interactive: true)
            } else {
                VoiceBar(voice: audio.voice, expanded: expanded && !preparing, working: working,
                         preparing: preparing,
                         fakeLevels: PreviewState.current.expandedVoice, compact: compact)
                    .opacity(canTalk ? 1 : 0.5)
                    .onTapGesture {
                        guard canTalk else { return }
                        Haptics.tap(.medium)
                        audio.toggle()
                    }
                    .disabled(!canTalk)
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel(expanded ? "Stop talking to Skydive" : "Talk to Skydive")
                    .accessibilityValue(status ?? "")
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, compact ? 4 : 8)
        .animation(.calm, value: working)
        .animation(.calm, value: status)
        .animation(.calm, value: needsUpdate)
        .animation(.calm, value: connected)
        .animation(.easeInOut(duration: 0.35), value: expanded)
        .animation(.calm, value: preparing)
        .task(id: preparing) {
            // Let people know it hasn't frozen if Skydive takes unusually long.
            slow = false
            guard preparing else { return }
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled, preparing { slow = true }
        }
        .onChange(of: preparing) { was, now in
            guard was, !now, expanded else { return }
            // Skydive is listening: a light tap and a brief "Go ahead".
            Haptics.tap(.light)
            justReady = true
            Task {
                try? await Task.sleep(for: .seconds(1.6))
                justReady = false
            }
        }
    }
}

// MARK: - Voice bar

/// Whitish Liquid Glass with a soft static glow. Collapsed: a small centered "Talk" pill.
/// Expanded: a wide capsule, mic on the left and a live waveform filling the rest.
struct VoiceBar: View {
    let voice: VoiceStreamer
    var expanded: Bool
    var working: Bool
    /// Skydive's voice is still starting: a ring spins around the mic; the bar expands once it's listening.
    var preparing = false
    var fakeLevels = false
    var compact = false

    private var height: CGFloat { expanded ? (compact ? 60 : 76) : (compact ? 56 : 72) }

    var body: some View {
        HStack(spacing: expanded ? (compact ? 12 : 16) : 14) {
            Image(systemName: "mic.fill")
                .font(.system(size: expanded ? (compact ? 18 : 21) : (compact ? 18 : 22), weight: .semibold))
                .foregroundStyle(Palette.sageDeep)
                .frame(width: expanded ? (compact ? 36 : 44) : (compact ? 38 : 48), height: expanded ? (compact ? 36 : 44) : (compact ? 38 : 48))
                .background(Circle().fill(Palette.mint.opacity(0.55)))
                .overlay { if preparing { StartingRing().padding(-5).transition(.opacity) } }

            if expanded {
                Waveform(voice: voice, working: working, fakeLevels: fakeLevels, maxBar: height - (compact ? 26 : 32))
                    .transition(.opacity)
            }
        }
        .padding(.leading, expanded ? (compact ? 12 : 16) : 12)
        .padding(.trailing, expanded ? (compact ? 18 : 24) : 12)
        .frame(maxWidth: expanded ? .infinity : nil)
        .frame(height: height)
        .contentShape(Capsule())
        .background {
            // Soft white glow (static blur, never animated).
            Capsule()
                .fill(.white.opacity(compact ? 0.15 : 0.9))
                .padding(-6)
                .blur(radius: 16)
        }
        .glassEffect(.regular.tint(.white.opacity(compact ? 0.8 : 0.4)).interactive(), in: .capsule)
        .shadow(color: Palette.shadow.opacity(compact ? 0 : 0.18), radius: 18, y: 8)
        .frame(maxWidth: .infinity)
    }
}

/// Thin rounded bars following the last ~1.7 s of mic level, newest on the right.
/// While Skydive works, a mint shimmer drifts across.
private struct Waveform: View {
    @ObservedObject var voice: VoiceStreamer
    var working: Bool
    var fakeLevels: Bool
    var maxBar: CGFloat

    /// 15 bars mirrored around the middle: the center follows low voice frequencies (the strongest part of
    /// speech), the edges follow higher ones. Driven by VoiceMeter's FFT bands with auto-gain, so normal
    /// speech fills the bar and a quiet room is flat.
    private static let count = 15
    private static let emphasis: [CGFloat] = (0..<count).map { i in
        let d = abs(CGFloat(i) - CGFloat(count - 1) / 2) / (CGFloat(count - 1) / 2)
        return 1.0 - 0.35 * d
    }

    @State private var values = [CGFloat](repeating: 0, count: Waveform.count)
    @State private var shimmer = false
    @State private var tick = 0

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack {
                LinearGradient(colors: [Palette.sage, Palette.blue], startPoint: .leading, endPoint: .trailing)
                    .mask(bars)
                if working {
                    LinearGradient(colors: [Palette.mint.opacity(0), Color.white.opacity(0.95), Palette.mint.opacity(0)],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: w * 0.35)
                        .offset(x: shimmer ? w * 0.7 : -w * 0.7)
                        .mask(bars)
                        .onAppear {
                            shimmer = false
                            withAnimation(.linear(duration: 1.8).repeatForever(autoreverses: false)) { shimmer = true }
                        }
                        .transition(.opacity)
                }
            }
            .frame(width: w, height: geo.size.height)
        }
        .onChange(of: voice.bands) { _, b in update(b.map { CGFloat($0) }) }
        .task(id: fakeLevels) {
            // DEBUG previews only: fake a voice so screenshots show a living waveform.
            while fakeLevels, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(45))
                tick += 1
                let t = Double(tick) * 0.045
                let env = max(0, 0.55 + 0.45 * sin(t * 4.3) * sin(t * 1.1))
                update((0..<VoiceMeter.bandCount).map { i in CGFloat(env * max(0, 1 - Double(i) * 0.09 + Double.random(in: -0.25...0.2))) })
            }
        }
        .animation(.calm, value: working)
    }

    private var bars: some View {
        HStack(alignment: .center, spacing: 0) {
            ForEach(0..<Waveform.count, id: \.self) { i in
                Capsule()
                    .frame(width: 4, height: 4 + (maxBar - 4) * values[i])
                    .opacity(values[i] > 0.02 ? 1 : 0.4)
                    .frame(maxWidth: .infinity)
            }
        }
        .animation(.interactiveSpring(response: 0.12, dampingFraction: 0.82), value: values)
    }

    /// Mirror bands around the center; fast attack, smooth release.
    private func update(_ bands: [CGFloat]) {
        guard !bands.isEmpty else { return }
        let mid = (Waveform.count - 1) / 2
        var next = values
        for i in 0..<Waveform.count {
            let d = abs(i - mid)
            let b = min(bands.count - 1, d * bands.count / (mid + 1))
            let target = min(1, bands[b] * Waveform.emphasis[i])
            next[i] = target > values[i] ? target : max(target, values[i] * 0.78)
        }
        values = next
    }
}


/// A thin sage arc spinning around the mic while Skydive's voice starts up.
private struct StartingRing: View {
    @State private var spin = false

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.28)
            .stroke(Palette.sageDeep, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            .rotationEffect(.degrees(spin ? 360 : 0))
            .onAppear {
                withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { spin = true }
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Manual controls

struct RemoteKeyboard: View {
    let omarchy: Bool
    let send: (InputEvent) -> Void
    @AppStorage("keyProfile") private var profile = KeyProfile.standard
    @AppStorage("pinnedKeys") private var macPins = ""
    @AppStorage("omarchyPinnedKeys") private var homePins = ""
    private var pinned: String {
        get { omarchy ? homePins : macPins }
        nonmutating set { if omarchy { homePins = newValue } else { macPins = newValue } }
    }
    @State private var draft = ""
    @FocusState private var focused: Bool
    @FocusState private var forwarding: Bool
    @State private var keyboardEnabled = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 8) {
            if keyboardEnabled {
                Button {
                    keyboardEnabled = false
                    forwarding = false
                } label: {
                    Label("Keyboard live · Tap to stop", systemImage: "keyboard.fill")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Palette.mint, in: Capsule())
                }
            }
            HStack(spacing: 8) {
                Menu {
                    Button("Forward physical keyboard") {
                        keyboardEnabled = true
                        focused = false
                        DispatchQueue.main.async { forwarding = true }
                    }
                    Picker("Shortcut row", selection: $profile) {
                        ForEach(KeyProfile.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    if !pinned.isEmpty { Button("Unpin all keys") { pinned = "" } }
                    Text("Hold any key to pin it.")
                } label: {
                    Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Shortcut row, \(profile.rawValue)")
                MacTextEntry(draft: $draft, focused: $focused, send: send, omarchy: omarchy)
            }
            if draft.utf8.count > 4096 {
                Text("Send up to 4 KB at a time.").font(.footnote)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(profile.keys(pinned: pinned).filter { !omarchy || $0 != .skyfall }, id: \.self) { key in
                        Button {
                            Haptics.tap(.light)
                            send(key.event(omarchy: omarchy))
                        } label: {
                            Text(key.title(omarchy: omarchy))
                                .font(.rounded(.subheadline))
                                .padding(.horizontal, 10)
                                .frame(minWidth: 44, minHeight: 44)
                                .background(Palette.surface, in: RoundedRectangle(cornerRadius: 13))
                        }
                        .accessibilityLabel(key.accessibleTitle(omarchy: omarchy))
                        .contextMenu {
                            let values = pinned.split(separator: ",").map(String.init)
                            let isPinned = values.contains(key.rawValue)
                            Button(isPinned ? "Unpin" : "Pin to front") {
                                let updated = isPinned ? values.filter { $0 != key.rawValue } : [key.rawValue] + values
                                pinned = updated.joined(separator: ",")
                            }
                        }
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Palette.ink)
        .focusable(keyboardEnabled)
        .focused($forwarding)
        .onKeyPress(phases: [.down, .repeat]) { press in
            guard keyboardEnabled, forwarding, !focused, scenePhase == .active else { return .ignored }
            return forward(press)
        }
        .onChange(of: forwarding) { _, enabled in if !enabled { keyboardEnabled = false } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { keyboardEnabled = false } }
        .onDisappear { keyboardEnabled = false }
    }

    private func forward(_ press: KeyPress) -> KeyPress.Result {
        var mods: [OtoniCore.Modifier] = []
        if press.modifiers.contains(.command) { mods.append(omarchy ? .superKey : .command) }
        if press.modifiers.contains(.control) { mods.append(.control) }
        if press.modifiers.contains(.option) { mods.append(.option) }
        if press.modifiers.contains(.shift) { mods.append(.shift) }
        let key: KeyName
        switch press.key {
        case .escape: key = .named(.escape)
        case .return: key = .named(.return)
        case .tab: key = .named(.tab)
        case .space: key = .named(.space)
        case .delete: key = .named(.delete)
        case .deleteForward: key = .named(.forwardDelete)
        case .leftArrow: key = .named(.left)
        case .rightArrow: key = .named(.right)
        case .upArrow: key = .named(.up)
        case .downArrow: key = .named(.down)
        default:
            guard !press.characters.isEmpty else { return .ignored }
            if mods.isEmpty {
                send(.text(press.characters, method: .type, submit: false))
                return .handled
            }
            key = .character(String(press.key.character))
        }
        send(.key(key: key, modifiers: mods))
        return .handled
    }

}

/// A draft is local until Type or the iPhone Send key is pressed. Neither sends Return.
struct MacTextEntry: View {
    @Binding var draft: String
    var focused: FocusState<Bool>.Binding
    let send: (InputEvent) -> Void
    var omarchy = false
    var closeEntry: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            TextField(omarchy ? "Type on Home" : "Type on Mac", text: $draft)
                .focused(focused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.send)
                .onSubmit(typeDraft)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(Palette.surface, in: Capsule())
            Button("Type", action: typeDraft)
                .font(.rounded(.subheadline))
                .frame(minWidth: 64, minHeight: 44)
                .background(Palette.mint, in: Capsule())
                .disabled(!canType)
            if closeEntry != nil || focused.wrappedValue {
                Button { focused.wrappedValue = false; closeEntry?() } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Hide keyboard")
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Palette.ink)
    }

    private var canType: Bool { !draft.isEmpty && draft.utf8.count <= 4096 }

    private func typeDraft() {
        guard canType else { return }
        send(.text(draft, method: .type, submit: false))
        draft = ""
        if let closeEntry { focused.wrappedValue = false; closeEntry() }
        Haptics.tap(.light)
    }
}

/// Keep completion and submission separate so the user can review the suggestion.
struct FullscreenKeys: View {
    let active: Bool
    let openKeyboard: () -> Void
    let send: (InputEvent) -> Void
    @State private var keys = QuickKeyState()

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(arrows: true)
            row(arrows: false)
        }
        .padding(4)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
        .disabled(!active)
        .onChange(of: active) { _, value in if !value { keys = QuickKeyState() } }
    }

    private func row(arrows: Bool) -> some View {
        HStack(spacing: 4) {
            Button {
                keys = QuickKeyState()
                openKeyboard()
            } label: {
                Image(systemName: "keyboard")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 44, height: 44)
                    .foregroundStyle(Palette.ink)
                    .background(Palette.surface, in: RoundedRectangle(cornerRadius: 14))
            }
            .accessibilityLabel("Show keyboard")
            key(.escape)
            Button {
                keys.control.toggle()
                Haptics.tap(.light)
            } label: {
                cap("Ctrl", highlighted: keys.control)
            }
            .accessibilityLabel("Control")
            .accessibilityValue(keys.control ? "On for next key" : "Off")
            .accessibilityHint("Tap again to cancel.")
            key(.tab)
            key(.enter)
            if arrows {
                key(.left)
                key(.up)
                key(.down)
                key(.right)
            }
            Menu {
                if !arrows {
                    ForEach([RemoteKey.left, .up, .down, .right], id: \.self) { item in
                        Button(item.accessibleTitle) { press(item) }
                    }
                }
                Button("Delete") { press(.delete) }
                Button("Space") { press(.space) }
                if keys.control {
                    ForEach(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ"), id: \.self) { letter in
                        Button("Ctrl + " + String(letter)) {
                            commit(keys.take(.character(String(letter).lowercased())))
                        }
                    }
                } else {
                    Button("Shift + Tab") { commit(.key(key: .named(.tab), modifiers: [.shift])) }
                    Button("Shift + Enter") { commit(.key(key: .named(.return), modifiers: [.shift])) }
                    Button("Ctrl + C") { commit(RemoteKey.interrupt.event) }
                    Button("Ctrl + L") { commit(RemoteKey.clearScreen.event) }
                }
            } label: {
                cap("•••")
            }
            .accessibilityLabel("More keys")
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func key(_ item: RemoteKey) -> some View {
        Button { press(item) } label: {
            cap(item == .enter ? "Enter" : item.title, highlighted: item == .enter)
        }
        .accessibilityLabel(item == .enter ? "Enter" : item.accessibleTitle)
    }

    private func cap(_ title: String, highlighted: Bool = false) -> some View {
        Text(title)
            .font(.system(size: 15, weight: .semibold, design: .rounded))
            .padding(.horizontal, 8)
            .frame(minWidth: 44, minHeight: 44)
            .foregroundStyle(highlighted ? Color.white : Palette.ink)
            .background(highlighted ? Palette.sageDeep : Palette.surface, in: RoundedRectangle(cornerRadius: 14))
    }

    private func press(_ item: RemoteKey) {
        guard case .key(let name, _) = item.event else { return }
        commit(keys.take(name))
    }

    private func commit(_ event: InputEvent) {
        guard active else { return }
        send(event)
        Haptics.tap(.light)
    }
}

extension RemoteKey {
    func title(omarchy: Bool) -> String {
        guard omarchy else { return title }
        switch self {
        case .switchApp: return "Next"
        case .spotlight: return "Menu"
        default: return title.replacingOccurrences(of: "⌘", with: "Ctrl+")
        }
    }

    func accessibleTitle(omarchy: Bool) -> String {
        if omarchy && self == .spotlight { return "Omarchy menu" }
        if omarchy && self == .switchApp { return "Next window" }
        return accessibleTitle
    }

    var title: String {
        switch self {
        case .escape: "Esc"
        case .tab: "Tab"
        case .space: "Space"
        case .delete: "⌫"
        case .enter: "Return"
        case .left: "←"
        case .up: "↑"
        case .down: "↓"
        case .right: "→"
        case .undo: "⌘Z"
        case .redo: "⇧⌘Z"
        case .selectAll: "⌘A"
        case .cut: "⌘X"
        case .copy: "⌘C"
        case .paste: "⌘V"
        case .find: "⌘F"
        case .switchApp: "⌘Tab"
        case .spotlight: "⌘Space"
        case .skyfall: "Skyfall"
        case .interrupt: "⌃C"
        case .clearScreen: "⌃L"
        case .lineStart: "⌃A"
        case .lineEnd: "⌃E"
        case .address: "⌘L"
        case .newTab: "⌘T"
        case .reopenTab: "⇧⌘T"
        case .reload: "⌘R"
        case .save: "⌘S"
        case .palette: "⇧⌘P"
        case .quickOpen: "⌘P"
        }
    }

    var accessibleTitle: String {
        switch self {
        case .selectAll: "Select all"
        case .switchApp: "Switch app"
        case .skyfall: "Ask Skyfall (Control–Space)"
        case .enter: "Return"
        case .clearScreen: "Clear terminal screen"
        case .lineStart: "Start of line"
        case .lineEnd: "End of line"
        case .newTab: "New tab"
        case .reopenTab: "Reopen tab"
        case .quickOpen: "Quick open"
        case .palette: "Command palette"
        default: rawValue.capitalized
        }
    }
}


struct StopButton: View {
    let connection: HostConnection
    var compact = false

    var body: some View {
        Button {
            Haptics.tap(.heavy)
            connection.send(.action(.stopAgent))
        } label: {
            Label("Stop", systemImage: "stop.fill")
                .font(.rounded(.subheadline))
                .foregroundStyle(Palette.terracotta)
                .padding(.horizontal, 16)
                .frame(height: 36)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .creamGlass(in: Capsule(), strength: compact ? 0.85 : 0.6, interactive: true)
        .accessibilityLabel("Stop Skydive")
        .transition(.opacity)
    }
}

private struct LetterFrames: PreferenceKey {
    static let defaultValue: [Character: CGRect] = [:]
    static func reduce(value: inout [Character: CGRect], nextValue: () -> [Character: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private enum SwipeDictionary {
    static let loaded = Task.detached(priority: .userInitiated) { () -> SwipeLexicon in
        let data = NSDataAsset(name: "SwipeWords")?.data ?? Data()
        return SwipeLexicon(words: String(decoding: data, as: UTF8.self))
    }
}

/// Use touch tracking so lifting the finger never fires an extra button action.
private struct BackspaceKey: UIViewRepresentable {
    let active: Bool
    let initial: () -> Void
    let send: (InputEvent) -> Void

    func makeUIView(context: Context) -> Key {
        let key = Key(type: .custom)
        key.isAccessibilityElement = true
        key.accessibilityLabel = "Backspace"
        key.accessibilityHint = "Hold to delete characters, then words."
        key.addTarget(key, action: #selector(Key.beginHold), for: .touchDown)
        key.addTarget(key, action: #selector(Key.stopHold),
                      for: [.touchUpInside, .touchUpOutside, .touchDragExit, .touchCancel])
        return key
    }

    func updateUIView(_ key: Key, context: Context) {
        key.initial = initial
        key.send = send
        key.isEnabled = active && context.environment.isEnabled
        if !key.isEnabled { key.stopHold() }
    }

    static func dismantleUIView(_ key: Key, coordinator: ()) { key.stopHold() }

    final class Key: UIButton {
        var initial: (() -> Void)?
        var send: ((InputEvent) -> Void)?
        private var repeating: Task<Void, Never>?

        @objc func beginHold() {
            guard isEnabled, repeating == nil else { return }
            Haptics.tap(.light)
            initial?()
            backgroundColor = UIColor.white.withAlphaComponent(0.16)
            repeating = Task { @MainActor [weak self] in
                var cadence = BackspaceRepeat()
                while !Task.isCancelled {
                    let step = cadence.next()
                    do { try await Task.sleep(for: .milliseconds(step.delayMS)) }
                    catch { return }
                    guard !Task.isCancelled, let self else { return }
                    guard self.isEnabled, self.isTracking,
                          self.window?.windowScene?.activationState == .foregroundActive else {
                        self.stopHold()
                        return
                    }
                    self.send?(step.event)
                }
            }
        }

        @objc func stopHold() {
            repeating?.cancel()
            repeating = nil
            backgroundColor = .clear
        }

        override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            guard bounds.contains(touch.location(in: self)) else { stopHold(); return false }
            return super.continueTracking(touch, with: event)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { stopHold() }
        }

        override func accessibilityActivate() -> Bool {
            guard isEnabled else { return false }
            initial?()
            return true
        }
    }
}

private struct SwipeRibbon: View {
    let touches: [CGPoint]

    var body: some View {
        Canvas { context, _ in
            let points = SwipeTrail.points(touches)
            guard let tail = points.first, points.count >= 2 else { return }
            context.withCGContext { canvas in
                // Replace the overlapping round caps so the tail fades evenly.
                canvas.setBlendMode(.copy)
                canvas.setLineCap(.round)
                var start = tail
                for i in points.indices.dropFirst() {
                    let control = points[i]
                    let next = points[min(i + 1, points.count - 1)]
                    let end = CGPoint(x: (control.x + next.x) / 2, y: (control.y + next.y) / 2)
                    let progress = CGFloat(i) / CGFloat(points.count - 1)
                    canvas.setLineWidth(2 + 11 * progress)
                    canvas.setStrokeColor(UIColor.white.withAlphaComponent(0.12 + 0.72 * progress).cgColor)
                    canvas.move(to: start)
                    canvas.addQuadCurve(to: end, control: control)
                    canvas.strokePath()
                    start = end
                }
            }
        }
    }
}

/// The lower panel of a horizontally folded Duo. Each tap goes straight to
/// the focused Mac app without summoning a second software keyboard.
struct LaptopKeyboard: View {
    let omarchy: Bool
    let layout: LaptopLayout
    let active: Bool
    let send: (InputEvent) -> Void
    @State private var keys = LaptopKeys()

    @State private var symbols = false
    var pointer: RemotePointer
    @AppStorage("swipeTyping") private var swipeTyping = true
    @State private var dictionary: SwipeLexicon?
    @State private var frames: [Character: CGRect] = [:]
    @State private var trail: [CGPoint] = []
    @State private var previousSwipe = false
    @GestureState private var tracing = false
    @Namespace private var keyboardSpace

    var body: some View {
        Group {
            if layout.hasPad {
                wideKeys
            } else {
                standardKeys
            }
        }
        .disabled(!active)
        .opacity(active ? 1 : 0.45)
        .coordinateSpace(name: keyboardSpace)
        .onPreferenceChange(LetterFrames.self) { frames = $0 }
        .overlay {
            if tracing {
                SwipeRibbon(touches: trail)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .task(id: swipeTyping) {
            if swipeTyping { dictionary = await SwipeDictionary.loaded.value }
        }
        .onChange(of: tracing) { _, moving in if !moving { trail = [] } }
        .onChange(of: pointer) { _, _ in previousSwipe = false }
        .onChange(of: active) { _, value in
            if !value { keys = LaptopKeys(); previousSwipe = false; trail = [] }
        }
    }

    // Reserve the same width for the pad. Move punctuation off the letter rows
    // and give the visual gutters to the neighboring buttons for easier typing.
    private var wideKeys: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                characters(symbols ? "1234567890" : "qwertyuiop")
            }
            HStack(spacing: 0) {
                characters(symbols ? "-=[]\\;'/`" : "asdfghjkl")
                special("⌫", .delete)
            }
            HStack(spacing: 0) {
                modifierKey("Shift", .shift)
                if symbols {
                    characters(",.")
                    modifierKey(omarchy ? "Alt" : "Opt", .option)
                    special("Del", .forwardDelete)
                    special("Home", .home)
                    special("↑", .up)
                    special("↓", .down)
                    special("End", .end)
                } else {
                    characters("zxcvbnm.")
                }
                special("Enter", .return, accent: true)
            }
            HStack(spacing: 0) {
                cap(symbols ? "ABC" : "123", function: true, accent: symbols) {
                    symbols.toggle()
                }
                .accessibilityLabel(symbols ? "Show letters" : "Show numbers and symbols")
                special("Esc", .escape)
                modifierKey("Ctrl", .control)
                modifierKey(omarchy ? "Super" : "⌘", omarchy ? .superKey : .command)
                special("Space", .space)
                    .containerRelativeFrame(.horizontal) { length, _ in length * 0.21 }
                special("←", .left)
                special("→", .right)
                special("Tab", .tab)
            }
        }
    }

    private var standardKeys: some View {
        VStack(spacing: 5) {
            if layout == .code {
                HStack(spacing: 4) {
                    ForEach([RemoteKey.tab, .enter, .undo, .copy, .paste, .save, .find, .palette, .interrupt], id: \.self) { shortcut in
                        cap(shortcut == .enter ? "Enter" : shortcut.title(omarchy: omarchy), function: true) {
                            keys = LaptopKeys()
                            previousSwipe = false
                            send(shortcut.event(omarchy: omarchy))
                        }
                        .accessibilityLabel(shortcut.accessibleTitle)
                    }
                }
            }
            HStack(spacing: 4) {
                special("Esc", .escape)
                characters("1234567890-=")
                special("⌫", .delete)
            }
            HStack(spacing: 4) {
                special("Tab", .tab)
                characters("qwertyuiop[]\\")
            }
            HStack(spacing: 4) {
                modifierKey("Ctrl", .control)
                characters("asdfghjkl;'")
                special("Enter", .return, accent: true)
            }
            HStack(spacing: 4) {
                modifierKey("Shift", .shift)
                characters("zxcvbnm,./")
                special("↑", .up)
                special("Del", .forwardDelete)
            }
            HStack(spacing: 4) {
                characters("`")
                modifierKey(omarchy ? "Alt" : "Opt", .option)
                modifierKey(omarchy ? "Super" : "⌘", omarchy ? .superKey : .command)
                special("Space", .space)
                    .containerRelativeFrame(.horizontal) { length, _ in length * 0.33 }
                special("←", .left)
                special("↓", .down)
                special("→", .right)
            }
        }
    }

    private func characters(_ text: String) -> some View {
        ForEach(Array(text), id: \.self) { character in
            let button = cap(keys.label(character)) { press(.character(String(character))) }
            if character.isLetter && swipeTyping {
                button.background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: LetterFrames.self,
                            value: [character: proxy.frame(in: .named(keyboardSpace))])
                    }
                }
                .highPriorityGesture(swipe(from: character))
            } else {
                button
            }
        }
    }

    private func swipe(from letter: Character) -> some Gesture {
        DragGesture(minimumDistance: 14, coordinateSpace: .named(keyboardSpace))
            .updating($tracing) { _, moving, _ in moving = true }
            .onChanged { value in
                if trail.isEmpty { trail = [value.startLocation] }
                if trail.count < 512 { trail.append(value.location) }
            }
            .onEnded { value in
                defer { trail = [] }
                guard active, !symbols, keys.modifiers.allSatisfy({ $0 == .shift }),
                      let unit = frames[letter]?.width, let dictionary else { return }
                let centers = frames.mapValues { CGPoint(x: $0.midX, y: $0.midY) }
                guard let word = dictionary.match(trail + [value.location], centers: centers, unit: unit) else {
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                    return
                }
                let text = keys.modifiers.contains(.shift) ? word.capitalized : word
                keys = LaptopKeys()
                send(.text((previousSwipe ? " " : "") + text, method: .type, submit: false))
                previousSwipe = true
                Haptics.tap(.light)
            }
    }

    @ViewBuilder private func special(_ title: String, _ name: KeyName.Named, accent: Bool = false) -> some View {
        if name == .delete {
            keyFace(title, function: true, accent: false)
                .accessibilityHidden(true)
                .overlay {
                    BackspaceKey(active: active, initial: { press(.named(.delete)) }, send: send)
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                }
        } else {
            cap(title, function: true, accent: accent) { press(.named(name)) }
                .accessibilityLabel(name == .return ? "Enter" : name.rawValue.capitalized)
        }
    }

    private func modifierKey(_ title: String, _ modifier: OtoniCore.Modifier) -> some View {
        let selected = keys.modifiers.contains(modifier)
        return cap(title, function: true, accent: selected) {
            keys.toggle(modifier)
        }
        .accessibilityLabel(omarchy && (modifier == .superKey || modifier == .option) ? title : modifier.rawValue.capitalized)
        .accessibilityValue(selected ? "On for next key" : "Off")
    }

    private func press(_ name: KeyName) {
        guard active else { return }
        previousSwipe = false
        send(keys.press(name))
    }

    private func cap(_ title: String, function: Bool = false, accent: Bool = false,
                     action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap(.light)
            action()
        } label: {
            keyFace(title, function: function, accent: accent)
        }
        .buttonStyle(.plain)
    }

    private func keyFace(_ title: String, function: Bool, accent: Bool) -> some View {
        Text(title)
            .font(.system(size: title.count > 1 ? 14 : (layout.hasPad ? 25 : 22), weight: .medium, design: .rounded))
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            .padding(.horizontal, 2)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(accent ? Color.black : Color.white)
            .background(accent ? Palette.mint : Color.white.opacity(function ? 0.12 : 0.21),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .padding(layout.hasPad ? 2 : 0)
            .contentShape(Rectangle())
    }
}
