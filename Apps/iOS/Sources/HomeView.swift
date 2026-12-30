import LocalAuthentication
import AVFoundation
import SwiftUI
import OtoniCore

/// Onboarding until a Mac is paired; then one screen: the Mac name, your Mac's screen in the middle,
/// Skydive's words below it, and the voice bar at the bottom.
struct HomeView: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("onboardingComplete") private var onboardingComplete = false
    @ObservedObject private var account = AccountStore.shared
    @StateObject private var audio = SessionAudio()
    @State private var previewConnection: HostConnection?
    /// A pairing link opened before the account was approved; used once it is.
    @State private var pendingLink: URL?

    /// Signed in and off the waitlist. Until then nothing runs: no connecting, no mic.
    private var approved: Bool { AccountPreview.isApproved(account) }

    private var showOnboarding: Bool {
        if PreviewState.onboardingStep != nil { return true }
        return !onboardingComplete && PreviewState.current == .off
    }

    var body: some View {
        ZStack {
            Backdrop()
            Group {
                if !approved {
                    AccountGate()
                } else if showOnboarding {
                    OnboardingView(startStep: PreviewState.onboardingStep ?? 0) { onboardingComplete = true }
                } else if PreviewState.current == .empty {
                    EmptyHome()
                } else if let c = previewConnection ?? model.connection {
                    SessionHome(connection: c, audio: audio)
                        .id(c.host.id)
                } else {
                    EmptyHome()
                }
            }
            .transition(.opacity)
        }
        .animation(.calm, value: approved)
        .animation(.calm, value: showOnboarding)
        .animation(.calm, value: model.connection?.host.id)
        .onChange(of: model.connection?.host.id) { _, id in
            if id == nil { audio.sync(nil, active: true) }
        }
        .onAppear {
            // People who paired before onboarding existed skip it.
            if !model.hosts.isEmpty { onboardingComplete = true }
        }
        .onChange(of: approved) { _, ok in
            if ok {
                if let url = pendingLink {
                    pendingLink = nil
                    model.handle(url: url, confirm: true)
                } else {
                    model.connection?.resumeAfterSignIn()
                    model.autoConnect()
                }
            } else {
                // Signed out (or back on the waitlist): stop everything.
                audio.sync(nil, active: false)
                model.connection?.disconnect()
            }
        }
        .onOpenURL { url in
            if url.absoluteString == "c3remote://alerts" { model.showInbox = true; return }
            if approved { model.handle(url: url, confirm: true) } else { pendingLink = url }
        }
        .task {
            #if DEBUG
            if PreviewState.current.fakesSession, let h = PreviewState.fakeHost() {
                previewConnection = HostConnection(host: h, identity: model.identity)
            }
            #endif
        }
    }
}

// MARK: - Connected

struct SessionHome: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var connection: HostConnection
    @ObservedObject var audio: SessionAudio
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private enum Mode { case voice, trackpad, keys }
    @State private var mode = Mode.voice
    @State private var pointer = RemotePointer()
    @AppStorage("pointerSpeed") private var pointerSpeed = 1.0
    @State private var precision = false
    @AppStorage("leftHanded") private var leftHanded = false
    @AppStorage("fullscreenTrackpad") private var fullscreenTrackpad = true
    @State private var fullscreen = false
    @State private var reviewing = false
    /// Full screen was entered by rotating to landscape, so rotating back exits it.
    @State private var byRotation = false
    @State private var horizontalFold = false
    @State private var flatKeyboard = false
    @State private var fitsKeyboard = false
    @AppStorage("preferLaptopKeyboard") private var preferLaptopKeyboard = true
    @State private var pasteLink = false
    @State private var scanning = false
    @State private var link = ""

    private var isPreview: Bool { connection.host.id == "preview" }
    private var canGoFullscreen: Bool { connection.phase == .streaming || isPreview }

    var body: some View {
        VStack(spacing: 0) {
            StatusPill(connection: connection, pasteLink: $pasteLink, scanning: $scanning, preview: isPreview)
                .padding(.horizontal, 20)
                .padding(.top, 6)
            AttentionBanner(connection: connection) {
                reviewing = true
                fullscreen = true
            }
            ZStack {
                screenCard
                    .frame(maxHeight: .infinity, alignment: .center)
                Captions(connection: connection, preview: isPreview)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            dock
        }
        .onGeometryChange(for: Bool.self) { $0.laptopDivision != nil } action: { folded in
            horizontalFold = folded
            if folded { enterByFold() }
        }
        .onGeometryChange(for: Bool.self) { FlatKeyboard.height(in: $0.size) != nil } action: { fits in
            fitsKeyboard = fits
        }
        .onChange(of: connection.hostInfo?.attention, initial: true) { _, events in
            if let events { model.recordAlerts(events, host: connection.host.id) }
        }
        .fullScreenCover(isPresented: $fullscreen, onDismiss: { reviewing = false; byRotation = false; flatKeyboard = false }) {
            FullscreenView(connection: connection, audio: audio, pointer: $pointer, trackpad: $fullscreenTrackpad, flatKeyboard: $flatKeyboard, exitOnPortrait: byRotation, reviewOnOpen: reviewing)
                .environmentObject(model)
        }
        .pairingLinkAlert(isPresented: $pasteLink, link: $link)
        .pairingScanner(isPresented: $scanning, model: model)
        .onAppear {
            sync()
            if verticalSizeClass == .compact { enterByRotation() }
            if PreviewState.current == .fullscreen { fullscreen = true }
        }
        .onChange(of: connection.phase) { _, phase in
            if phase != .streaming {
                releaseDrag()
                mode = .voice
                pointer = RemotePointer()
            }
            sync()
            if phase == .streaming {
                if connection.isOmarchy { mode = .trackpad }
                if horizontalFold { enterByFold() }
                else if verticalSizeClass == .compact { enterByRotation() }
            }
        }
        .onChange(of: connection.voice) { _, v in
            guard !isPreview else { return }
            audio.voiceStatusChanged(v)
            sync()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { releaseDrag() }
            sync()
        }
        .onChange(of: verticalSizeClass) { _, c in
            // iPhone landscape = compact height: go full screen like a video player.
            if c == .compact { enterByRotation() } else if fullscreen, byRotation, !horizontalFold, !connection.onDuo { fullscreen = false }
        }
    }

    private func enterByFold() {
        guard canGoFullscreen, !fullscreen, !scanning, !pasteLink else { return }
        fullscreen = true
    }

    private func enterByRotation() {
        guard canGoFullscreen, !fullscreen else { return }
        byRotation = true
        fullscreen = true
    }

    private func sync() {
        guard !isPreview else { return }
        // Background or inactive: stop at once so no Skydive usage is wasted; resume when active.
        audio.sync(connection, active: scenePhase == .active)
    }

    // MARK: Remote controls

    private var dock: some View {
        VStack(spacing: 10) {
            if canGoFullscreen && !audio.expanded && !PreviewState.current.expandedVoice {
                HStack(spacing: 10) {
                    Picker("Control mode", selection: $mode) {
                        if !connection.isOmarchy { Text("Voice").tag(Mode.voice) }
                        Text("Trackpad").tag(Mode.trackpad)
                        Text("Keys").tag(Mode.keys)
                    }
                    .pickerStyle(.segmented)
                    if mode != .voice && connection.skydive?.isWorking == true {
                        StopButton(connection: connection)
                    }
                }
                .padding(.horizontal, 18)
            }
            if mode == .voice || audio.expanded || !canGoFullscreen {
                ControlBar(connection: connection, audio: audio, preview: isPreview)
            } else if connection.skydive?.isWorking == true {
                Text("Stop Skydive to take control.")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Palette.ink)
                    .padding(.vertical, 12)
            } else if mode == .trackpad {
                trackpad
                    .overlay(alignment: leftHanded ? .topTrailing : .topLeading) {
                        Button(connection.isOmarchy ? "Next" : "⌘Tab") {
                            Haptics.tap(.light)
                            connection.cycleApp(focus: false)
                        }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                        .frame(width: 60, height: 44)
                        .background(Palette.surface, in: Capsule())
                        .accessibilityLabel(connection.isOmarchy ? "Next window" : "Command Tab, switch app")
                        .disabled(isPreview || pointer.dragging || connection.phase != .streaming)
                        .padding(6)
                    }
                    .overlay(alignment: leftHanded ? .topLeading : .topTrailing) {
                        Button {
                            precision.toggle()
                            Haptics.tap(.light)
                        } label: {
                            Image(systemName: "scope")
                                .foregroundStyle(precision ? .white : Palette.ink)
                                .frame(width: 44, height: 44)
                                .background(precision ? Palette.sageDeep : Palette.surface, in: Circle())
                        }
                        .accessibilityLabel("Precision mode")
                        .accessibilityValue(precision ? "On" : "Off")
                        .padding(6)
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 8)
            } else {
                RemoteKeyboard(omarchy: connection.isOmarchy, send: sendInput)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: 560)
        .onChange(of: mode) { old, selected in
            releaseDrag()
            if selected == .keys && fitsKeyboard && preferLaptopKeyboard && canGoFullscreen {
                mode = old
                flatKeyboard = true
                fullscreen = true
            }
            Haptics.tap(.light)
        }
        .onChange(of: fullscreen) { _, open in
            releaseDrag()
            if open && mode == .trackpad { fullscreenTrackpad = true }
        }
        .onChange(of: audio.expanded) { _, live in if live { mode = .voice } }
        .onChange(of: connection.skydive?.isWorking) { _, working in
            if working == true { releaseDrag() }
        }
        .onDisappear { releaseDrag() }
    }

    private var trackpad: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(pointer.dragging ? Palette.mint : Palette.surface)
            VStack(spacing: 8) {
                Image(systemName: pointer.dragging ? "hand.draw.fill" : "cursorarrow.motionlines")
                    .font(.title2)
                Text(pointer.dragging ? "Lift to drop" : "Tap to click · Hold to drag")
                    .font(.rounded(.subheadline))
                Text("Two fingers to scroll or right-click")
                    .font(.footnote)
            }
            .foregroundStyle(Palette.ink)
            .allowsHitTesting(false)
            TrackpadSurface(move: { delta, width in
                let scale = precision ? 0.25 : pointerSpeed
                sendInput(pointer.move(dx: Double(delta.x) * scale, dy: Double(delta.y) * scale,
                                       width: Double(width), aspect: Double(aspect)))
            }, scroll: { delta, began in
                if began { sendInput(pointer.position) }
                sendInput(.scroll(dx: Double(delta.x) * 2, dy: Double(delta.y) * 2))
            }, click: { button in
                pointer.click(button).forEach(sendInput)
                Haptics.tap(.light)
            }, drag: { down in
                pointer.setDragging(down).forEach(sendInput)
                Haptics.tap(.medium)
            })
        }
        .frame(height: 148)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Mac trackpad")
        .accessibilityAction(named: "Move left") { nudge(-1, 0) }
        .accessibilityAction(named: "Move right") { nudge(1, 0) }
        .accessibilityAction(named: "Move up") { nudge(0, -1) }
        .accessibilityAction(named: "Move down") { nudge(0, 1) }
        .accessibilityAction(named: "Click") { pointer.click(.left).forEach(sendInput) }
        .accessibilityAction(named: "Right click") { pointer.click(.right).forEach(sendInput) }
    }

    private func nudge(_ x: Double, _ y: Double) {
        sendInput(pointer.move(dx: x, dy: y, width: precision ? 100 : 20, aspect: Double(aspect)))
    }

    private func sendInput(_ event: InputEvent) {
        guard !isPreview, connection.phase == .streaming, scenePhase == .active, !fullscreen else { return }
        connection.send(event)
    }

    private func releaseDrag() {
        let events = pointer.setDragging(false)
        // A release must still reach the Mac when the scene becomes inactive.
        if !isPreview { events.forEach { connection.send($0) } }
    }

    // MARK: Screen

    /// The Mac screen's shape: the real stream's aspect when we know it, else 16:10.
    private var aspect: CGFloat {
        if let s = connection.relayedVideoSize, s.width > 0, s.height > 0 { return s.width / s.height }
        if let s = connection.glanceImage?.size, s.width > 0, s.height > 0 { return s.width / s.height }
        return 16.0 / 10.0
    }

    private var screenCard: some View {
        let outer = RoundedRectangle(cornerRadius: 24, style: .continuous)
        let inner = RoundedRectangle(cornerRadius: 17, style: .continuous)
        return ZStack {
            Group {
                if isPreview {
                    FakeDesktop()
                } else {
                    RemoteScreenView(track: connection.videoTrack, image: connection.glanceImage,
                                     sink: connection.media == .relayed ? connection.videoSink : nil,
                                     sinkSize: connection.relayedVideoSize, interactive: false,
                                     pointer: mode == .trackpad ? pointer : nil,
                                     directFrameReady: { [token = connection.attempt] in
                                         connection.directFrameReady(for: token)
                                     })
                        .id(connection.attempt)
                }
            }
            .background(Color(hex: 0x1E221D).opacity(connection.phase == .streaming || isPreview ? 1 : 0))
            .overlay {
                if mode == .trackpad && isPreview {
                    GeometryReader { frame in
                        Circle()
                            .fill(Palette.sageDeep.opacity(0.35))
                            .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                            .frame(width: 18, height: 18)
                            .shadow(radius: 2)
                            .position(x: CGFloat(pointer.x) * frame.size.width,
                                      y: CGFloat(pointer.y) * frame.size.height)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .clipShape(inner)
            screenOverlay
        }
        .aspectRatio(aspect, contentMode: .fit)
        .padding(7)
        .background(outer.fill(.white.opacity(0.75)))
        .overlay(outer.strokeBorder(.white, lineWidth: 1))
        .shadow(color: Palette.shadow.opacity(0.25), radius: 22, y: 12)
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) {
            if let notice = connection.statusNotice {
                Text(notice)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Palette.ink)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .creamGlass(in: Capsule())
                    .padding(22)
                    .onTapGesture { connection.dismissNotice() }
                    .transition(.opacity)
            }
        }
        .animation(.calm, value: connection.phase)
        .animation(.calm, value: connection.notice)
        .contentShape(outer)
        .onTapGesture {
            guard canGoFullscreen else { return }
            Haptics.tap(.soft)
            byRotation = false
            fullscreen = true
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mac screen")
        .accessibilityHint("Opens full screen")
    }

    @ViewBuilder private var screenOverlay: some View {
        if !isPreview {
            switch connection.phase {
            case .streaming:
                EmptyView()
            case .failed, .idle:
                Button {
                    Haptics.tap(.medium)
                    connection.connect()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Palette.sageDeep)
                        .frame(width: 52, height: 52)
                        .creamGlass(in: Circle(), interactive: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reconnect")
                .transition(.opacity)
            default:
                ProgressView()
                    .tint(Palette.sage)
                    .transition(.opacity)
            }
        }
    }
}

// MARK: - Status

extension HostConnection {
    var statusNotice: String? {
        if case .failed(let reason) = phase { return reason }
        return notice
    }

    /// One word: Live / Relay / Glance / Connecting / Offline.
    var shortState: String {
        switch phase {
        case .idle, .failed: "Offline"
        case .connecting, .authenticating, .negotiating: retryNumber > 0 ? "Reconnecting" : "Connecting"
        case .streaming:
            switch media {
            case .glance: "Glance"
            case .relayed: "Relay"
            default: "Live"
            }
        }
    }

    var latencyLabel: String? {
        guard let ms = roundTripMs else { return nil }
        let quality = ms < 80 ? "Fast" : (ms < 180 ? "Moderate" : "High latency")
        return "\(quality) · \(ms) ms"
    }

    /// State plus frame rate and latency (full screen and the pill's menu only).
    var statusText: String {
        guard phase == .streaming else { return shortState }
        return [shortState, route, fps.map { "\($0) fps" }, latencyLabel].compactMap { $0 }.joined(separator: " · ")
    }

    var statusColor: Color {
        switch phase {
        case .streaming: Palette.sage
        case .failed, .idle: Palette.terracotta
        default: Palette.blue
        }
    }
}

/// Small status light; fades slowly while connecting.
struct StatusDot: View {
    var color: Color
    var pulsing: Bool

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .phaseAnimator(pulsing ? [1.0, 0.35] : [1.0]) { dot, opacity in
                dot.opacity(opacity)
            } animation: { _ in .easeInOut(duration: 1.2) }
    }
}

/// The compact pill at the top: Mac name and one-word state. Its menu holds everything else.
struct StatusPill: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var connection: HostConnection
    @Binding var pasteLink: Bool
    @Binding var scanning: Bool
    var preview = false

    @State private var details = false
    @AppStorage("pinnedMac") private var pinnedMac = ""

    private var state: String { preview ? "Live" : connection.shortState }
    private var offline: Bool { !preview && !connection.isActive }

    var body: some View {
        Menu {
            if !connection.isOmarchy {
                Button {
                    Haptics.tap(.medium)
                    connection.send(.skydive(.open))
                } label: { Label("Open Skydive", systemImage: "sparkles") }
            }
            Section {
                ForEach(model.hosts.sorted { $0.id == pinnedMac && $1.id != pinnedMac }) { h in
                    Button { model.select(h) } label: {
                        Label(h.name, systemImage: h.id == connection.host.id ? "checkmark" : "desktopcomputer")
                    }
                }
                Button { scanning = true } label: { Label("Scan QR Code", systemImage: "qrcode.viewfinder") }
                Button { pasteLink = true } label: { Label("Pair with Link", systemImage: "link") }
            }
            Section {
                Button { model.showInbox = true } label: { Label("Recent alerts", systemImage: "bell") }
                Button { details = true } label: { Label("Connection & Controls", systemImage: "slider.horizontal.3") }
                Button { pinnedMac = pinnedMac == connection.host.id ? "" : connection.host.id } label: {
                    Label(pinnedMac == connection.host.id ? "Unpin Mac" : "Pin Mac", systemImage: "pin")
                }
                Button { connection.connect() } label: { Label("Reconnect", systemImage: "arrow.clockwise") }
                if connection.isActive {
                    Button { connection.disconnect() } label: { Label("Disconnect", systemImage: "power") }
                }
                Button(role: .destructive) { model.forget(connection.host) } label: { Label("Forget This Mac", systemImage: "trash") }
            } header: {
                Text(connection.statusText)
            }
            if AccountStore.isRequired {
                Section {
                    Button { Task { await AccountStore.shared.signOut() } } label: {
                        Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                } header: {
                    if let email = AccountStore.shared.email { Text(email) }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Text(connection.host.name)
                    .font(.rounded(.subheadline))
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
                Text(state)
                    .font(.subheadline)
                    .foregroundStyle(offline ? Palette.terracotta : Palette.secondary)
                    .contentTransition(.opacity)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Palette.secondary.opacity(0.7))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Capsule())
            .creamGlass(in: Capsule(), interactive: true)
            .animation(.calm, value: state)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(connection.host.name), \(state)")
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $model.showInbox) {
            NavigationStack {
                List(model.inbox) { item in
                    if let host = model.hosts.first(where: { $0.id == item.host }) {
                        Button {
                            model.showInbox = false
                            model.seenAlerts.insert(item.id)
                            if host.id != connection.host.id || !connection.isActive { model.select(host) }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(AppModel.alertTitle(item.id) ?? "Alert").bold()
                                HStack { Text(host.name); Text(item.date, style: .relative) }.font(.caption)
                            }
                        }
                    }
                }
                .overlay { if model.inbox.isEmpty { ContentUnavailableView("No recent alerts", systemImage: "bell") } }
                .navigationTitle("Recent alerts")
                .toolbar { Button("Done") { model.showInbox = false } }
            }
        }
        .sheet(isPresented: $details) { ConnectionDetails(connection: connection) }
    }
}

// MARK: - Captions

/// Transient captions: Skydive's latest words, calm, fading ~4 s after they stop changing.
struct Captions: View {
    @ObservedObject var connection: HostConnection
    var preview = false

    @State private var caption: String?

    /// Skydive status strings: never shown as captions.
    private static let statusLines: Set<String> = [
        "talk or type", "listening…", "listening...", "listening", "control computer", "speak to skydive", "stop skydive",
        "working", "working…", "connecting…", "starting voice…",
    ]

    private var latestCaption: String? {
        (preview ? PreviewState.captions : (connection.skydive?.lines ?? []))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { !$0.isEmpty && !Self.statusLines.contains($0.lowercased()) }
    }

    /// Skydive is working on the request (its status/buttons say so).
    private var thinking: Bool {
        preview ? PreviewState.current == .working : (connection.skydive?.isWorking == true)
    }

    var body: some View {
        VStack(spacing: 12) {
            if thinking {
                // Like Skydive's own shimmering progress text: what it's doing, or "Thinking…".
                ShimmerText(text: latestCaption ?? "Thinking…")
                    .id("thinking-\(latestCaption ?? "")")
                    .transition(.opacity)
                    .accessibilityLabel("Skydive is working: \(latestCaption ?? "thinking")")
            } else if let caption {
                Text(caption)
                    .font(.rounded(.title3, .medium))
                    .foregroundStyle(Palette.ink)
                    .id(caption)
                    .transition(.opacity)
                    .accessibilityLabel("Skydive: \(caption)")
            }
        }
        .multilineTextAlignment(.center)
        .lineLimit(3)
        .frame(maxWidth: .infinity)
        .animation(.calm, value: caption)
        .animation(.calm, value: thinking)
        .task(id: "\(latestCaption ?? "")|\(thinking)") {
            caption = latestCaption
            // Keep the answer up while Skydive is still working; fade it ~4 s after it settles.
            guard caption != nil, !preview, !thinking else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { caption = nil }
        }
    }
}

/// Gray text with a soft moving sheen, for "Skydive is thinking/working" (vs. solid text for its answer).
struct ShimmerText: View {
    var text: String
    @State private var phase: CGFloat = -1

    var body: some View {
        let label = Text(text).font(.rounded(.title3, .medium))
        label
            .foregroundStyle(Palette.secondary.opacity(0.75))
            .overlay {
                GeometryReader { g in
                    LinearGradient(colors: [.clear, Palette.ink.opacity(0.9), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: max(60, g.size.width * 0.45))
                        .offset(x: phase * g.size.width)
                }
                .mask(label)
                .allowsHitTesting(false)
            }
            .onAppear {
                phase = -0.5
                withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) { phase = 1.1 }
            }
    }
}

// MARK: - No Mac

/// Shown after onboarding if every Mac was forgotten.
struct EmptyHome: View {
    var body: some View {
        VStack(spacing: 0) {
            ConnectStep(showsBrand: true)
                .frame(maxHeight: .infinity)
            if AccountStore.isRequired {
                Button { Task { await AccountStore.shared.signOut() } } label: {
                    Text("Sign out")
                        .font(.subheadline)
                        .foregroundStyle(Palette.secondary)
                        .frame(minHeight: 44)
                }
                .padding(.top, 6)
            }
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 4)
    }
}

// MARK: - Shared bits

extension View {
    /// "Pairing link" alert that hands the URL to the model.
    func pairingLinkAlert(isPresented: Binding<Bool>, link: Binding<String>) -> some View {
        modifier(PairingLinkAlert(isPresented: isPresented, link: link))
    }
}

private struct PairingLinkAlert: ViewModifier {
    @EnvironmentObject var model: AppModel
    @Binding var isPresented: Bool
    @Binding var link: String

    func body(content: Content) -> some View {
        content.alert("Pairing link", isPresented: $isPresented) {
            TextField("c3remote://pair?…", text: $link)
            Button("Pair") {
                if let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)) { model.handle(url: url) }
                link = ""
            }
            Button("Cancel", role: .cancel) { link = "" }
        }
    }
}

enum Haptics {
    static func tap(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}

/// Stand-in for the Mac screen in DEBUG previews.
struct FakeDesktop: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0xC9D6C0), Color(hex: 0xDCE3E8), Color(hex: 0xEFDCCF)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.white.opacity(0.9))
                .padding(.horizontal, 40)
                .padding(.vertical, 26)
                .shadow(color: Palette.shadow.opacity(0.25), radius: 8, y: 3)
            Capsule().fill(Palette.ink.opacity(0.75)).frame(width: 150, height: 26).offset(y: 70)
        }
    }
}

private struct ConnectionDetails: View {
    @ObservedObject var connection: HostConnection
    @Environment(\.dismiss) private var dismiss
    @State private var sharingCamera = false
    @AppStorage("lowDataScreen") private var lowData = false
    @AppStorage("directOnly") private var directOnly = false
    @AppStorage("adaptiveRelay") private var adaptive = true
    @AppStorage("pointerSpeed") private var speed = 1.0
    @AppStorage("leftHanded") private var leftHanded = false
    @AppStorage("shortAudioPackets") private var shortAudio = false
    @AppStorage("laptopLayout") private var laptopLayout = LaptopLayout.right
    @AppStorage("preferLaptopKeyboard") private var preferLaptopKeyboard = true

    var body: some View {
        NavigationStack {
            Form {
                Section(connection.host.name) {
                    LabeledContent("Session", value: connection.shortState)
                    LabeledContent("Route", value: connection.route ?? "Unavailable")
                    if let latency = connection.latencyLabel { LabeledContent("Round trip", value: latency) }
                    if let ms = connection.authenticationMs { LabeledContent("Authenticated", value: "\(ms) ms") }
                    if let ms = connection.firstFrameMs { LabeledContent("First frame ready", value: "\(ms) ms") }
                    if let ms = connection.fallbackMs { LabeledContent("Socket video requested", value: "\(ms) ms") }
                    if let note = connection.statusNotice { Text(note).font(.footnote) }
                }
                if let info = connection.hostInfo {
                    if info.supportsCamera == true {
                        Button { sharingCamera = true } label: {
                            Label("Share camera with Mac", systemImage: "camera")
                        }
                        .disabled(connection.phase != .streaming)
                        .sheet(isPresented: $sharingCamera) { CameraShare(connection: connection) }
                    }
                    if info.isOmarchy {
                        Section("Omarchy") {
                            Label("Hyprland keyboard and trackpad", systemImage: "keyboard")
                            Text("Use Super + Space for the menu and Super + Enter for a terminal.")
                        }
                    } else {
                        Section("Permissions") {
                            check("Mac screen", info.permissions.screenRecording, "Allow Screen Recording in Mac System Settings.")
                            check("Mac control", info.permissions.accessibility, "Allow Accessibility in Mac System Settings.")
                            check("Mac microphone", connection.voice?.available == true, "Check C3 Microphone on the Mac.")
                            let mic = AVAudioApplication.shared.recordPermission
                            if mic == .undetermined {
                                Text("Tap Talk to request microphone access.")
                            } else {
                                check("This microphone", mic == .granted, "Allow the microphone in iOS Settings.")
                            }
                        }
                    }
                    if info.supportsDisplaySelection == true && info.displays.count > 1 {
                        Section(info.supportsLiveSwitch == true ? "Display" : "Display · reconnects when changed") {
                            ForEach(info.displays) { screen in
                                Button {
                                    dismiss()
                                    connection.selectDisplay(screen)
                                } label: {
                                    let selected = connection.selectedDisplay.map { $0 == screen.id } ?? screen.isMain
                                    Label("\(screen.name) · \(screen.widthPoints) × \(screen.heightPoints)",
                                          systemImage: selected ? "checkmark.circle.fill" : "display")
                                }
                            }
                        }
                    }
                }
                Section("Laptop keyboard") {
                    Toggle("Use when unfolded", isOn: $preferLaptopKeyboard)
                    Picker("Default keyboard", selection: $laptopLayout) {
                        ForEach(LaptopLayout.allCases, id: \.self) { layout in
                            Text(layout.rawValue).tag(layout)
                        }
                    }
                }
                Section("Trackpad speed") {
                    Slider(value: $speed, in: 0.5...2, step: 0.25) {
                        Text("Pointer speed")
                    } minimumValueLabel: { Image(systemName: "tortoise") }
                      maximumValueLabel: { Image(systemName: "hare") }
                    Toggle("Left-handed precision button", isOn: $leftHanded)
                    Text("Tap the scope on the trackpad for precise movement.").font(.footnote)
                }
                Section {
                    Toggle("Direct Only", isOn: $directOnly)
                    Toggle("20 ms voice packets", isOn: $shortAudio)
                    Toggle("Low Data snapshots", isOn: $lowData)
                    Toggle("Adaptive relay video", isOn: $adaptive).disabled(lowData)
                    Button("Reconnect with these settings") {
                        dismiss()
                        connection.connect()
                    }
                } header: {
                    Text("Next connection")
                } footer: {
                    Text("Direct Only uses Wi-Fi or Tailscale and skips the tunnel and relay. Reconnecting ends the current microphone session.")
                }
                Section("About C3") {
                    Text("C3 by Marcus Gibson")
                    Link("Based on Otoni by Ayush Goyal and the Otoni contributors", destination: URL(string: "https://github.com/ayush-goyal/otoni")!)
                    Link("MIT License", destination: URL(string: "https://github.com/creedants/c3/blob/main/LICENSE")!)
                }
            }
            .navigationTitle("Connection & Controls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private func check(_ name: String, _ ok: Bool, _ help: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(name, systemImage: ok ? "checkmark.circle.fill" : "exclamationmark.circle")
            if !ok { Text(help).font(.footnote).foregroundStyle(.secondary) }
        }
    }
}

/// Alerts never carry commands, window titles or a button to grant access.
struct AttentionBanner: View {
    @ObservedObject var connection: HostConnection
    @EnvironmentObject private var model: AppModel
    let review: () -> Void
    @State private var authorizing = false
    @State private var authFailed = false

    var body: some View {
        if connection.phase == .streaming,
           let event = connection.hostInfo?.attention?.first(where: { !model.seenAlerts.contains($0) }),
           let title = AppModel.alertTitle(event) {
            HStack {
                Button {
                    guard !authorizing else { return }
                    authorizing = true
                    let attempt = connection.attempt
                    Task { @MainActor in
                        defer { authorizing = false }
                        let allowed = try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication,
                            localizedReason: "Review the live desktop on " + connection.host.name)
                        guard allowed == true else { authFailed = true; return }
                        guard attempt == connection.attempt, connection.phase == .streaming,
                              connection.hostInfo?.attention?.contains(event) == true,
                              !model.seenAlerts.contains(event) else { return }
                        model.seenAlerts.insert(event)
                        review()
                    }
                } label: {
                    Label(title, systemImage: "bell.badge.fill")
                    Text("Review").bold()
                }
                Divider().frame(height: 18)
                Button { model.seenAlerts.insert(event) } label: {
                    Image(systemName: "xmark").frame(width: 36, height: 44)
                }.accessibilityLabel("Dismiss alert")
            }
            .font(.subheadline)
            .padding(.leading, 16).padding(.trailing, 4)
            .foregroundStyle(.white)
            .background(Color.black.opacity(0.88), in: Capsule())
            .alert("Review requires device authentication", isPresented: $authFailed) { Button("OK") {} }
            .padding(.horizontal, 8)
        }
    }
}
