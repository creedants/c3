import SwiftUI
import OtoniCore

/// A single video surface with mutually exclusive direct and indirect input.
struct FullscreenView: View {
    @ObservedObject var connection: HostConnection
    @ObservedObject var audio: SessionAudio
    @Binding var pointer: RemotePointer
    @Binding var trackpad: Bool
    @Binding var flatKeyboard: Bool
    var exitOnPortrait = false
    var reviewOnOpen = false
    @AppStorage("preferLaptopKeyboard") private var preferLaptopKeyboard = true
    @AppStorage("duoAutoFit") private var autoFit = true
    @AppStorage("duoReadable") private var readable = false
    @State private var requestedSize: CGSize?
    @State private var showingApps = false
    private var onDuo: Bool { connection.onDuo }
    @State private var viewport = CGSize.zero
    private var targetSize: CGSize? {
        DesktopMessage.displaySize(viewport, readable: readable)
    }
    private var adaptiveSize: CGSize? {
        guard onDuo, connection.hostInfo?.supportsAdaptiveDisplay == true,
              autoFit, enabled, !typing, !pointer.dragging, !connection.switchingDisplay else { return nil }
        return targetSize
    }
    private func extend(_ size: CGSize) {
        requestedSize = size
        gestureBridge.screen?.fitDesktop()
        fill = false
        windowMode = false
        connection.clearWindow()
        connection.desktop(.extend(width: Int(size.width), height: Int(size.height)))
    }
    @State private var availableSize = CGSize.zero
    private var flatHeight: CGFloat? { FlatKeyboard.height(in: availableSize) }
    private var split: CGRect? {
        if let division { return division }
        guard flatKeyboard, !typing, let flatHeight else { return nil }
        return CGRect(x: 0, y: availableSize.height - flatHeight, width: availableSize.width, height: 0)
    }
    @State private var division: CGRect?
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("pointerSpeed") private var pointerSpeed = 1.0
    @AppStorage("laptopLayout") private var layout = LaptopLayout.right
    @State private var gestureBridge = DesktopGestureBridge()
    @State private var zoomRequest = 0
    @State private var zoomed = false
    @State private var windowMode = false
    private var omarchy: Bool { connection.isOmarchy }
    private var canFocusWindow: Bool { connection.hostInfo?.supportsWindowFocus == true }
    private var windowRect: CGRect? { windowMode ? connection.focusedWindow : nil }
    private var canZoomOut: Bool { zoomed || windowRect != nil }
    @State private var padOnly = false
    @AppStorage("swipeTyping") private var swipeTyping = true
    private var deckPad: Bool { split != nil && (padOnly || layout.hasPad) }
    private var padEnabled: Bool { canType && (trackpad || deckPad) && !typing }
    @State private var precision = false
    @AppStorage("followMacField") private var followField = false
    @State private var playbackError: String?
    private var toolsAvailable: Bool { connection.hostInfo?.supportsDesktopTools == true }
    private var wide: Bool { availableSize.width >= 575 }
    private var dockHeight: CGFloat { collapsed || split != nil || typing ? 0 : 66 }
    private var watchingField: Bool {
        windowRect == nil && toolsAvailable && canType && followField && (zoomed || typing || (split != nil && !padOnly))
    }
    @State private var collapsed = false
    @State private var typing = false
    @State private var draft = ""
    @FocusState private var keyboardFocused: Bool

    private var canType: Bool {
        enabled && !connection.switchingDisplay && connection.hostInfo?.permissions.accessibility != false
    }

    private var preview: Bool { connection.host.id == "preview" }
    private var working: Bool { connection.skydive?.isWorking == true }
    private var enabled: Bool {
        scenePhase == .active && !working && (preview || connection.phase == .streaming)
    }

    private var aspect: Double {
        if let size = connection.relayedVideoSize ?? connection.glanceImage?.size,
           size.width > 0, size.height > 0 { return Double(size.width / size.height) }
        if let display = connection.hostInfo?.displays.first(where: { display in
            connection.selectedDisplay.map { $0 == display.id } ?? display.isMain
        }), display.heightPoints > 0 {
            return Double(display.widthPoints) / Double(display.heightPoints)
        }
        return 1.6
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            ZStack {
                RemoteScreenView(track: connection.videoTrack, image: connection.glanceImage,
                                 sink: connection.media == .relayed ? connection.videoSink : nil,
                                 sinkSize: connection.relayedVideoSize, interactive: enabled && (!trackpad || deckPad) && !typing && !pointer.dragging,
                                 pointer: trackpad || deckPad ? pointer : nil,
                                 fill: fill && split == nil && !windowMode, focusedWindow: windowRect, gestures: gestureBridge, onDesktopGesture: desktopGesture,
                                 zoomRequest: zoomRequest, zoomTarget: pointer,
                                 zoomChanged: { zoomed = $0 }, send: directInput)
                if preview {
                    FakeDesktop().aspectRatio(1.6, contentMode: .fit).allowsHitTesting(false)
                }
                if trackpad && !deckPad && padEnabled { pad }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { viewport = $0 }
            .padding(.bottom, dockHeight)
            .ignoresSafeArea(split == nil ? .container : [], edges: [.top, .horizontal])
            .frame(height: split.map { max(0, $0.minY - 4) })

            VStack(spacing: 0) {
                if let division = split {
                    laptopDeck
                        .padding(.top, division.maxY + 4)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    Spacer(minLength: 0)
                    if typing {
                        VStack(spacing: 4) {
                            if draft.utf8.count > 4096 {
                                Text("Send up to 4 KB at a time.").font(.footnote)
                            }
                            HStack(spacing: 4) {
                                if audio.expanded {
                                    tool("mic.fill", "Stop talking", active: true) { audio.toggle() }
                                }
                                MacTextEntry(draft: $draft, focused: $keyboardFocused, send: sendKey, omarchy: omarchy,
                                             closeEntry: { typing = false })
                                    .task {
                                        await Task.yield()
                                        if !Task.isCancelled && canType { keyboardFocused = true }
                                    }
                            }
                        }
                        .padding(6)
                        .frame(maxWidth: 620)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                        .padding(6)
                    } else {
                        dock
                    }
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: flatKeyboard)
        .onChange(of: canType) { _, allowed in if !allowed { dockControl = false } }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            availableSize = size
        }
        .task(id: adaptiveSize) {
            guard let size = adaptiveSize, requestedSize != size else { return }
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, adaptiveSize == size else { return }
            extend(size)
        }
        .onChange(of: connection.selectedDisplay) { _, _ in
            if !onDuo { requestedSize = nil }
            fill = false
            gestureBridge.screen?.fitDesktop()
        }
        .onChange(of: split != nil) { _, _ in releaseDrag() }
        .onGeometryChange(for: CGRect?.self) { $0.laptopDivision } action: { fold in
            let wasFolded = division != nil
            division = fold
            guard wasFolded != (fold != nil) else { return }
            releaseDrag()
            typing = false
            keyboardFocused = false
            if wasFolded { flatKeyboard = preferLaptopKeyboard }
        }
        .sheet(isPresented: $showingOptions, onDismiss: {
            let action = afterOptions
            afterOptions = nil
            action?()
        }) {
            optionsSheet
        }
        .sheet(isPresented: $showingApps) { DuoAppPicker(connection: connection) }
        .sheet(isPresented: $showingMap) {
            WorkspaceBrowser(connection: connection)
        }
        .sheet(isPresented: $showingPassword) {
            RemotePasswordSheet(connection: connection)
        }
        .overlay(alignment: .top) {
            AttentionBanner(connection: connection) { reviewFront() }.padding(.top, 8)
        }
        .onAppear { if reviewOnOpen { reviewFront() } }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onChange(of: keyboardFocused) { _, focused in
            if !focused { typing = false }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: flatKeyboard)
        .onChange(of: canType) { _, allowed in
            if !allowed { keyboardFocused = false; typing = false }
        }
        .onChange(of: layout) { _, _ in releaseDrag() }
        .onChange(of: padOnly) { _, _ in
            releaseDrag()
            Haptics.tap(.light)
        }
        .onChange(of: padEnabled) { _, active in if !active { releaseDrag() } }
        .onChange(of: trackpad) { _, _ in
            releaseDrag()
            Haptics.tap(.light)
        }
        .onChange(of: enabled) { _, active in if !active { releaseDrag() } }
        .task(id: watchingField) {
            guard watchingField else { return }
            while !Task.isCancelled {
                connection.desktop(.focusRequest)
                try? await Task.sleep(for: .milliseconds(450))
            }
        }
        .onChange(of: connection.focusedWindow) { _, rect in
            guard let rect, windowMode, !pointer.dragging,
                  !rect.contains(CGPoint(x: pointer.x, y: pointer.y)) else { return }
            pointer.place(x: rect.midX, y: rect.midY)
        }
        .onChange(of: connection.focusPoint) { _, point in
            if let point, watchingField, !pointer.dragging { gestureBridge.screen?.follow(point) }
        }
        .onChange(of: connection.speakers) { _, active in
            if !active { stopPlayback() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { muteDesktop() }
        }
        .onDisappear { releaseDrag(); muteDesktop(); connection.clearWindow() }
        .onChange(of: verticalSizeClass) { _, c in
            releaseDrag()
            if !onDuo, c == .regular, split == nil, exitOnPortrait { dismiss() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            if !onDuo, exitOnPortrait, split == nil, UIDevice.current.orientation == .portrait { dismiss() }
        }
        .onChange(of: connection.phase) { _, p in if p != .streaming && !preview { dismiss() } }
    }

    private var laptopDeck: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                tool("xmark", "Exit full screen") { dismiss() }
                if division == nil {
                    tool("chevron.down", "Hide lower panel") {
                        releaseDrag()
                        flatKeyboard = false
                    }
                }
                ViewThatFits(in: .horizontal) {
                    Picker("Lower panel", selection: $padOnly) {
                        Text("Keyboard").tag(false)
                        Text("Trackpad").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 194)
                    tool(padOnly ? "keyboard" : "cursorarrow.motionlines",
                         padOnly ? (omarchy ? "Show Omarchy keyboard" : "Show Mac keyboard") : "Show large trackpad") { padOnly.toggle() }
                }
                Menu {
                    desktopOptions
                    Button("Password…", systemImage: "key") {
                        releaseDrag()
                        showingPassword = true
                    }.disabled(!canType || preview)
                    Toggle("Swipe typing", isOn: $swipeTyping)
                    Picker("Keyboard layout", selection: $layout) {
                        ForEach(LaptopLayout.allCases, id: \.self) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    if !deckPad {
                        Picker("Upper screen", selection: $trackpad) {
                            Text("Tap to click").tag(false)
                            Text("Trackpad").tag(true)
                        }
                    }
                    if division == nil {
                        Button {
                            releaseDrag()
                            typing = true
                        } label: {
                            Label("Use iPhone keyboard", systemImage: "iphone")
                        }
                        .disabled(!canType)
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .frame(width: 44, height: 44)
                        .background(.thinMaterial, in: Circle())
                }
                .accessibilityLabel("Keyboard layout and controls")
                .accessibilityValue(layout.rawValue)
                .tint(.white)
                switchAppButton
                    .background(.thinMaterial, in: Capsule())
                zoomTool
                if trackpad || deckPad {
                    tool("scope", "Precision mode", active: precision) { precision.toggle() }
                }
                deckShortcuts
                if working { StopButton(connection: connection, compact: true) }
                if connection.voice?.available == true {
                    tool(audio.expanded ? "mic.fill" : "mic", audio.expanded ? "Mute" : "Talk",
                         active: audio.expanded) { audio.toggle() }
                }
            }
            if padOnly {
                deckTrackpad(large: true)
                FullscreenKeys(active: canType, openKeyboard: { padOnly = false }, send: sendKey)
            } else {
                GeometryReader { proxy in
                    HStack(spacing: 8) {
                        if layout == .left { deckTrackpad(large: false).frame(width: proxy.size.width * 0.23) }
                        LaptopKeyboard(omarchy: omarchy, layout: layout, active: canType, send: sendKey, pointer: pointer)
                            .id(layout)
                        if layout == .right { deckTrackpad(large: false).frame(width: proxy.size.width * 0.23) }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }
            }
        }
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(white: 0.075))
    }

    private func selectSpace(_ slot: Int) {
        guard omarchy, canType, !pointer.dragging, let event = SessionControls.workspace(slot) else { return }
        connection.clearWindow()
        dockControl = false
        if connection.hostInfo?.supportsWorkspaceMap == true {
            connection.desktop(.workspaceAction(slot: slot, window: nil, move: false))
        } else { sendKey(event) }
        Haptics.tap(.light)
    }

    private var deckShortcuts: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                if omarchy {
                    ForEach(1...10, id: \.self) { slot in
                        spaceButton(slot)
                    }
                }
                ForEach([RemoteKey.copy, .paste, .undo, .spotlight], id: \.self) { key in
                    Button { sendShortcut(key) } label: {
                        Text(key.title(omarchy: omarchy)).font(.system(size: 13, weight: .medium))
                            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(key.accessibleTitle(omarchy: omarchy))
                }
            }
        }
        .frame(height: 44)
        .buttonStyle(.plain)
        .disabled(!canType || pointer.dragging)
    }

    private func spaceButton(_ slot: Int) -> some View {
        let selected = connection.hostInfo?.activeSlot == slot
        let counts = connection.hostInfo?.slotWindows ?? []
        let count = counts.count == 10 ? counts[slot - 1] : 0
        return Button { selectSpace(slot) } label: {
            Text(String(slot)).font(.system(size: 15, weight: .semibold)).monospacedDigit()
                .foregroundStyle(selected ? Color.black : Color.white)
                .frame(width: 40, height: 36)
                .background(selected ? Palette.mint : Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 11))
                .overlay(alignment: .bottom) {
                    if count > 0 { Circle().fill(selected ? Color.black : Palette.mint).frame(width: 4, height: 4).padding(.bottom, 3) }
                }
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Workspace \(slot)")
        .accessibilityValue(counts.count == 10 ? "\(count) windows" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func deckTrackpad(large: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(pointer.dragging ? Palette.sageDeep : Color.white.opacity(0.10))
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.22)))
            VStack(spacing: 6) {
                Image(systemName: "cursorarrow.motionlines").font(.title2)
                if large {
                    Text(pointer.dragging ? "Lift to drop" : "Tap to click · Hold to drag")
                        .font(.subheadline.weight(.medium))
                    Text("Two fingers to scroll or right-click").font(.footnote)
                }
            }
            .foregroundStyle(.white.opacity(0.65))
            .allowsHitTesting(false)
            if padEnabled { pad }
        }
    }

    private func reviewFront() {
        releaseDrag()
        fill = false
        windowMode = true
        connection.fitFrontWindow()
    }

    private func toggleWindowMode() {
        windowMode.toggle()
        if windowMode {
            if zoomed && !fill { zoomRequest &+= 1 }
            connection.focusWindow(x: pointer.x, y: pointer.y)
        } else {
            connection.clearWindow()
        }
    }

    private func zoomAction() {
        if windowRect != nil { connection.clearWindow() }
        else if fill && zoomed && split == nil && !windowMode { fill = false }
        else { zoomRequest &+= 1 }
    }

    private var zoomTool: some View {
        tool(canZoomOut ? "minus.magnifyingglass" : "plus.magnifyingglass",
             canZoomOut ? "Fit desktop" : "Zoom at pointer", active: canZoomOut, action: zoomAction)
    }

    private func sendKey(_ event: InputEvent) {
        guard canType, !preview else { return }
        connection.send(event)
    }

    @AppStorage("fullscreenDockKeys") private var macDock = "escape,tab,enter"
    @AppStorage("omarchyDockKeys") private var homeDock = "escape,tab,enter"
    private var dockKeys: String {
        get { omarchy ? homeDock : macDock }
        nonmutating set { if omarchy { homeDock = newValue } else { macDock = newValue } }
    }
    @AppStorage("fullscreenFill") private var fill = false
    @State private var showingMap = false
    @State private var showingPassword = false
    @State private var showingOptions = false
    @State private var optionsStatus = ""
    @State private var afterOptions: (() -> Void)?
    @State private var dockControl = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func desktopOnly() {
        guard division == nil else { return }
        releaseDrag()
        keyboardFocused = false
        typing = false
        flatKeyboard = false
        dockControl = false
        collapsed = true
    }

    private func openKeyboard() {
        guard canType else { return }
        releaseDrag()
        dockControl = false
        if division != nil { padOnly = false }
        else if preferLaptopKeyboard && flatHeight != nil {
            padOnly = false
            flatKeyboard = true
        } else { typing = true }
    }

    private func desktopGesture(_ gesture: DesktopGesture) {
        guard canType, !pointer.dragging else { return }
        if let shortcut = gesture.shortcut { connection.clearWindow(); sendKey(shortcut) }
        else { openKeyboard() }
        Haptics.tap(.light)
    }

    private func stopPlayback() {
        connection.playSamples = nil
        DesktopPlayer.shared.stop(keepingVoice: audio.expanded)
    }

    private func muteDesktop() {
        if connection.speakers { connection.desktop(.speakers(false)) }
        stopPlayback()
    }

    private func toggleSound() {
        if connection.speakers { muteDesktop(); return }
        playbackError = nil
        connection.playSamples = { [weak connection] samples in
            do { try DesktopPlayer.shared.play(samples) }
            catch {
                connection?.desktop(.speakers(false))
                playbackError = omarchy ? "Could not play Home audio." : "Could not play Mac audio."
            }
        }
        connection.desktop(.speakers(true))
    }

    @ViewBuilder private var desktopOptions: some View {
        Button(omarchy ? "Next window in app" : "Next Window in App (⌘`)", systemImage: "macwindow.on.rectangle") {
            if showingOptions { closeOptions { switchApp(sameApp: true) } }
            else { switchApp(sameApp: true) }
        }.disabled(!canType || pointer.dragging)
        if connection.hostInfo?.supportsFrontWindow == true {
            Button("Fit active window", systemImage: "macwindow.on.rectangle") {
                showingOptions = false
                reviewFront()
            }.disabled(!canType)
        }
        if canFocusWindow {
            Toggle("Focus Window", systemImage: "macwindow", isOn: Binding(
                get: { windowMode }, set: { if $0 != windowMode { toggleWindowMode() } }
            ))
        }
        if connection.hostInfo?.supportsWorkspaceMap == true {
            Button("Workspaces and windows", systemImage: "square.grid.2x2") {
                releaseDrag()
                if showingOptions { closeOptions { showingMap = true } } else { showingMap = true }
            }.disabled(!canType)
        }
        if division == nil {
            Button("Desktop Only", systemImage: "rectangle.expand.vertical") {
                if showingOptions { closeOptions { desktopOnly() } } else { desktopOnly() }
            }
        }
        if toolsAvailable {
            Button(connection.speakers ? "Mute desktop audio" : "Play desktop audio", systemImage: "speaker.wave.2", action: toggleSound)
            if !omarchy { Toggle("Follow text field", isOn: $followField) }
            if onDuo {
                if let main = connection.hostInfo?.displays.first(where: { $0.isMain }) {
                    Button("Back to Mac desktop", systemImage: "laptopcomputer") {
                        showingOptions = false
                        connection.selectDisplay(main)
                    }.disabled(connection.switchingDisplay)
                }
                if connection.hostInfo?.supportsDuoApps == true {
                    Button("Open app on Duo…", systemImage: "square.grid.2x2") {
                        if showingOptions { closeOptions { showingApps = true } }
                        else { showingApps = true }
                    }.disabled(!canType)
                }
            }
            if !omarchy, let size = targetSize, connection.hostInfo?.supportsAdaptiveDisplay == true || !onDuo {
                Button(onDuo ? "Refit Duo display" : "Extend to Duo", systemImage: "display.2") {
                    showingOptions = false
                    extend(size)
                }.disabled(connection.switchingDisplay)
                if connection.hostInfo?.supportsAdaptiveDisplay == true {
                    Toggle("Fit Duo on fold and rotation", isOn: $autoFit)
                    Toggle("Larger text on Duo", isOn: $readable)
                }
            }
        }
    }

    private func island<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 0, content: content)
            .padding(3)
            .glassEffect(.regular.tint(.black.opacity(0.32)), in: .capsule)
            .shadow(color: .black.opacity(0.18), radius: 7, y: 3)
    }

    @ViewBuilder private var soundControls: some View {
        if working {
            dockButton("stop.fill", "Stop task", active: true) { connection.send(.action(.stopAgent)) }
        }
        if audio.expanded || (!collapsed && connection.voice?.available == true) {
            dockButton(audio.expanded ? "mic.fill" : "mic", audio.expanded ? "Mute" : "Talk", active: audio.expanded) {
                if audio.permissionDenied && !audio.expanded, let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                } else { audio.toggle() }
            }
        }
        if toolsAvailable && (connection.speakers || (wide && !collapsed)) {
            dockButton(connection.speakers ? "speaker.wave.2.fill" : "speaker.slash",
                       connection.speakers ? "Mute desktop" : "Play desktop audio", active: connection.speakers, action: toggleSound)
        }
    }

    private func switchApp(sameApp: Bool = false) {
        guard canType, !pointer.dragging, !preview else { return }
        dockControl = false
        Haptics.tap(.light)
        connection.cycleApp(focus: windowMode, sameApp: sameApp)
    }

    @State private var sliderStep = 0
    @State private var initialSpace: Int?
    @State private var sliding = false
    @GestureState private var touchingSwitcher = false

    private var previewSpace: Int? {
        initialSpace.map { min(10, max(1, $0 + sliderStep)) }
    }

    private func finishSlide(commit: Bool) {
        guard sliding else { return }
        if let slot = previewSpace {
            if commit && slot != initialSpace { selectSpace(slot) }
        } else {
            connection.scrubApps(steps: 0, focus: windowMode)
        }
        initialSpace = nil
        sliderStep = 0
        sliding = false
    }

    private var switchAppButton: some View {
        let label = previewSpace.map { "WS " + String($0) } ?? (omarchy ? "Next" : "⌘Tab")
        return Text(label).font(.system(size: 13, weight: .semibold))
            .foregroundStyle(sliding ? Palette.mint : Color.white)
            .frame(width: 48, height: 44).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .updating($touchingSwitcher) { _, state, _ in state = true }
                .onChanged { value in
                    guard canType, !pointer.dragging, !preview else { return }
                    let dx = value.translation.width
                    guard sliding || (abs(dx) >= 16 && abs(dx) > abs(value.translation.height)) else { return }
                    if !sliding {
                        if omarchy {
                            guard let slot = connection.hostInfo?.activeSlot else { return }
                            initialSpace = slot
                        } else if connection.hostInfo?.supportsAppScrub != true { return }
                        sliding = true
                        dockControl = false
                    }
                    let step = Int((dx / 32).rounded())
                    guard step != sliderStep else { return }
                    if !omarchy { connection.scrubApps(steps: step - sliderStep, focus: windowMode) }
                    sliderStep = step
                    Haptics.tap(.light)
                }
                .onEnded { value in
                    if sliding { finishSlide(commit: true) }
                    else if abs(value.translation.width) < 16 && abs(value.translation.height) < 16 { switchApp() }
                })
            .onChange(of: touchingSwitcher) { _, down in if !down { finishSlide(commit: false) } }
            .onDisappear { finishSlide(commit: false) }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { switchApp() }
            .accessibilityLabel(omarchy ? "Next window" : "Command Tab, switch app")
            .accessibilityHint(omarchy ? "Slide horizontally to choose a workspace." : "Slide horizontally to choose an app.")
    }

    private var shortcutStrip: some View {
        let keys = DockShortcuts.keys(dockKeys).filter { $0 != .switchApp && (!omarchy || $0 != .skyfall) }
        let left = (wide ? 1 : 0) + (connection.voice?.available == true || audio.expanded ? 1 : 0)
            + (toolsAvailable && (wide || connection.speakers) ? 1 : 0)
        let fixed = left + (wide && canFocusWindow ? 1 : 0) + (wide ? 1 : 0) + (flatHeight != nil ? 1 : 0) + 4
        let room = max(0, availableSize.width - CGFloat(fixed * 44) - 40 - 48)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(keys, id: \.self) { item in
                    Button { sendShortcut(item) } label: {
                        Text(item == .enter ? "↵" : item.title(omarchy: omarchy))
                            .font(.system(size: item == .enter ? 22 : 13, weight: .semibold))
                            .lineLimit(1).minimumScaleFactor(0.65)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.accessibilityLabel(item.accessibleTitle(omarchy: omarchy))
                }
            }
        }.frame(width: min(room, CGFloat(keys.count) * 44), height: 44).disabled(!canType)
    }

    private var dock: some View {
        VStack(spacing: 5) {
            if let error = playbackError ?? connection.desktopError ?? audio.voiceError {
                Text(error).font(.caption).multilineTextAlignment(.center)
                    .padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
            HStack(spacing: 7) {
                if collapsed {
                    island {
                        soundControls
                        dockButton("keyboard", "Show keyboard", action: openKeyboard).disabled(!canType)
                        dockButton("chevron.up", "Show dock") { collapsed = false }
                    }
                } else {
                    if wide || working || audio.expanded || connection.voice?.available == true || connection.speakers {
                        island {
                            if wide { dockButton("xmark", "Exit full screen") { dismiss() } }
                            soundControls
                        }
                    }
                    island {
                        if !working {
                            if wide {
                                Button("Ctrl") { dockControl.toggle() }
                                    .font(.system(size: 13, weight: .semibold))
                                    .frame(width: 44, height: 44)
                                    .background(dockControl ? Palette.mint : Color.clear, in: Circle())
                                    .foregroundStyle(dockControl ? Color.black : .white)
                                    .disabled(!canType)
                            }
                            switchAppButton
                            shortcutStrip
                        }
                        if wide && canFocusWindow {
                            dockButton("macwindow", windowMode ? "Turn off Focus Window" : "Focus Window",
                                       active: windowMode, action: toggleWindowMode)
                        }
                        dockButton(canZoomOut ? "minus.magnifyingglass" : "plus.magnifyingglass",
                                   canZoomOut ? "Fit desktop" : "Zoom at pointer", active: canZoomOut, action: zoomAction)
                    }
                    island {
                        dockButton(trackpad ? "cursorarrow.motionlines" : "hand.tap", trackpad ? "Switch to direct taps" : "Use trackpad", active: trackpad) {
                            trackpad.toggle()
                        }
                        if !working {
                            if flatHeight != nil {
                                dockButton("rectangle.and.hand.point.up.left", "Large trackpad") {
                                    releaseDrag()
                                    padOnly = true
                                    flatKeyboard = true
                                }
                            }
                            dockButton("keyboard", "Show keyboard", action: openKeyboard).disabled(!canType)
                        }
                        dockButton("ellipsis", "Remote options") {
                            releaseDrag()
                            optionsStatus = connection.statusText
                            showingOptions = true
                        }
                    }
                }
            }
            .font(.system(size: 16, weight: .medium))
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { value in
                guard !showingOptions else { return }
                let d = value.translation
                guard abs(d.height) > abs(d.width) * 1.5 else { return }
                if d.height < -32 {
                    if collapsed { collapsed = false } else { openKeyboard() }
                } else if d.height > 30 { collapsed = true }
            })
        }
        .padding(.bottom, 10)
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: collapsed)
    }

    private var shortcutSettings: some View {
        List {
            Section("Tap to pin or remove") {
                ForEach(RemoteKey.allCases.filter { $0 != .switchApp && (!omarchy || $0 != .skyfall) }, id: \.self) { key in
                    Button {
                        dockKeys = DockShortcuts.toggle(key, in: dockKeys)
                    } label: {
                        HStack {
                            Text(key.title(omarchy: omarchy)).monospaced().frame(width: 68)
                            Text(key.accessibleTitle(omarchy: omarchy))
                            Spacer()
                            if DockShortcuts.keys(dockKeys).contains(key) { Image(systemName: "checkmark") }
                        }
                    }
                }
            }
            Button("Restore default shortcuts") { dockKeys = "escape,tab,enter" }
        }
        .navigationTitle("Dock shortcuts")
    }

    private func dockButton(_ icon: String, _ label: String, active: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap(.light)
            action()
        } label: {
            Image(systemName: icon)
                .foregroundStyle(active ? Color.black : .white)
                .frame(width: 44, height: 44)
                .background(active ? Palette.mint : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .accessibilityLabel(Text(label))
    }

    private func sendShortcut(_ item: RemoteKey) {
        guard canType else { return }
        if item == .switchApp { switchApp(); return }
        if item == .skyfall {
            guard !preview else { return }
            // The request bar sits above the Mac Dock, outside a focused window.
            connection.clearWindow()
            openKeyboard()
        }
        if dockControl, case .key(let key, let mods) = item.event, mods.isEmpty {
            sendKey(.key(key: key, modifiers: [.control]))
        } else { sendKey(item.event(omarchy: omarchy)) }
        dockControl = false
        Haptics.tap(.light)
    }

    // Present from the fullscreen root so the streaming view and dock can
    // update independently of the sheet. Defer keyboard and dismissal actions
    // until UIKit has completed the sheet transition.
    private func closeOptions(_ action: @escaping () -> Void) {
        afterOptions = action
        showingOptions = false
    }

    private var optionsSheet: some View {
        NavigationStack {
            List {
                Section("Window and display") {
                    desktopOptions
                    Toggle("Fill screen", isOn: $fill).disabled(windowMode)
                    if let info = connection.hostInfo, info.supportsDisplaySelection == true, info.displays.count > 1 {
                        NavigationLink {
                            List(info.displays) { display in
                                Button(display.name) { closeOptions { connection.selectDisplay(display) } }
                            }.navigationTitle("Display")
                        } label: { Label("Display", systemImage: "display") }
                    }
                }
                Section("Controls") {
                    Button("Password…", systemImage: "key") {
                        closeOptions { showingPassword = true }
                    }.disabled(!canType || preview)
                    if omarchy {
                        Button("Omarchy menu", systemImage: "square.grid.2x2") {
                            closeOptions { sendShortcut(.spotlight) }
                        }.disabled(!canType)
                        Button("Open terminal", systemImage: "terminal") {
                            closeOptions { sendKey(.key(key: .named(.return), modifiers: [.superKey])) }
                        }.disabled(!canType)
                    } else {
                        Button("Ask Skyfall (⌃Space)", systemImage: "sparkles") {
                            closeOptions { sendShortcut(.skyfall) }
                        }.disabled(!canType)
                    }
                    Toggle("Precision pointer", isOn: $precision)
                    if flatHeight != nil {
                        Button("iPhone keyboard", systemImage: "iphone") {
                            closeOptions { if canType { typing = true } }
                        }.disabled(!canType)
                    }
                    Toggle("Control for next key", isOn: $dockControl).disabled(!canType)
                    NavigationLink {
                        moreKeys
                    } label: { Label("More keys", systemImage: "keyboard") }
                    .disabled(!canType)
                    Button("Previous desktop", systemImage: "arrow.left") {
                        closeOptions { desktopGesture(.previous) }
                    }.disabled(!canType)
                    Button("Next desktop", systemImage: "arrow.right") {
                        closeOptions { desktopGesture(.next) }
                    }.disabled(!canType)
                }
                Section {
                    NavigationLink {
                        shortcutSettings
                    } label: { Label("Customize dock", systemImage: "slider.horizontal.3") }
                    Button("Hide dock", systemImage: "chevron.down") { closeOptions { collapsed = true } }
                    Button("Exit full screen", systemImage: "xmark") { closeOptions { dismiss() } }
                } footer: {
                    Text(optionsStatus).monospacedDigit()
                }
            }
            .navigationTitle("Remote options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingOptions = false }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(white: 0.075))
        .preferredColorScheme(.dark)
        .tint(Palette.mint)
    }

    private var moreKeys: some View {
        List {
            Button("Shift + Tab") { closeOptions { sendKey(.key(key: .named(.tab), modifiers: [.shift])) } }
            Button("Shift + Enter") { closeOptions { sendKey(.key(key: .named(.return), modifiers: [.shift])) } }
            ForEach(RemoteKey.allCases.filter { !omarchy || $0 != .skyfall }, id: \.self) { key in
                Button(key.accessibleTitle(omarchy: omarchy)) { closeOptions { sendShortcut(key) } }
            }
        }.navigationTitle("More keys")
    }

    private func tool(_ icon: String, _ label: String, active: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(active ? Color.white : Palette.sageDeep)
                .frame(width: 44, height: 44)
                .background(active ? Palette.sageDeep : Color.white.opacity(0.9), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
    }

    private var pad: some View {
        TrackpadSurface(move: { delta, width in
            guard padEnabled else { return }
            let speed = (precision ? 0.25 : pointerSpeed) * (windowRect?.width ?? 1)
            let movement = pointer.move(dx: Double(delta.x) * speed, dy: Double(delta.y) * speed,
                                        width: Double(min(width, 400)), aspect: aspect)
            if let rect = windowRect {
                pointer.place(x: min(rect.maxX - 0.0001, max(rect.minX, pointer.x)),
                              y: min(rect.maxY - 0.0001, max(rect.minY, pointer.y)))
                send(pointer.position)
            } else { send(movement) }
        }, scroll: { delta, began in
            if began { send(pointer.position) }
            send(.scroll(dx: Double(delta.x) * 2, dy: Double(delta.y) * 2))
        }, click: { button in
            pointer.click(button).forEach(send)
            if windowMode && button == .left && !pointer.dragging {
                connection.focusWindow(x: pointer.x, y: pointer.y)
            }
            Haptics.tap(.light)
        }, drag: { down in
            guard down else { releaseDrag(); return }
            guard padEnabled else { return }
            pointer.setDragging(true).forEach(send)
            Haptics.tap(.medium)
        }, desktopGesture: desktopGesture, pinch: { factor in
            gestureBridge.screen?.pinch(factor)
        })
        .accessibilityLabel(omarchy ? "Home trackpad" : "Mac trackpad")
        .accessibilityHint("Slide to move, tap to click, hold to drag. Use two fingers to scroll or right-click.")
    }

    private func directInput(_ event: InputEvent) {
        // UIKit may cancel a press while SwiftUI is changing modes.
        if case .pointerButton(_, false, _, _) = event {
            if !preview { connection.send(event) }
            if windowMode, enabled, case .pointerButton(.left, false, let x, let y) = event {
                connection.focusWindow(x: x, y: y)
            }
            return
        }
        guard enabled, !trackpad || deckPad else { return }
        if case .pointerMove(let x, let y) = event { pointer.place(x: x, y: y) }
        if !preview { connection.send(event) }
    }

    private func send(_ event: InputEvent) {
        if padEnabled && !preview { connection.send(event) }
    }

    private func releaseDrag() {
        let events = pointer.setDragging(false)
        if !preview { events.forEach { connection.send($0) } }
    }
}

// Active horizontal divisions are supplied only while the inner display is folded.
// Use the local frame so safe-area insets and an off-center hinge are respected.
extension GeometryProxy {
    var laptopDivision: CGRect? {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            return reservedRegions(kind: .division).first { region in
                let rect = region.frame
                return region.isActive && rect.width > rect.height &&
                    rect.width >= size.width * 0.5 && rect.minY > 0 && rect.maxY < size.height
            }?.frame
        }
        #endif
        return nil
    }
}

private struct RemotePasswordSheet: View {
    @ObservedObject var connection: HostConnection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var secret = ""
    @State private var attempt: Int?
    @State private var hostID: String?
    @FocusState private var focused: Bool

    private var ready: Bool {
        phase == .active && connection.phase == .streaming && !connection.switchingDisplay &&
        connection.attempt == attempt && connection.host.id == hostID &&
        connection.skydive?.isWorking != true && connection.hostInfo?.permissions.accessibility == true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Password", text: $secret)
                        .textContentType(.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused)
                    PasteButton(payloadType: String.self) { strings in
                        if ready, let value = strings.first { secret = value }
                    }
                } header: {
                    Text("Destination · " + connection.host.name)
                } footer: {
                    Text("Check the remote password field first. C3 cannot verify the app or site. It types into the focused field without pressing Return.")
                }
                Button("Type password on " + connection.host.name) {
                    guard ready, let event = SessionControls.passwordEvent(secret) else { return }
                    secret = ""
                    connection.send(event)
                    dismiss()
                }
                .disabled(!ready || SessionControls.passwordEvent(secret) == nil)
            }
            .navigationTitle("Password")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { secret = ""; dismiss() }
                }
            }
        }
        .onAppear {
            attempt = connection.attempt
            hostID = connection.host.id
            focused = true
        }
        .onChange(of: connection.phase) { _, value in
            if value != .streaming { secret = ""; dismiss() }
        }
        .onChange(of: phase) { _, value in
            if value == .background { secret = ""; dismiss() }
        }
        .onDisappear { secret = "" }
    }
}

private struct WorkspaceBrowser: View {
    @ObservedObject var connection: HostConnection
    @Environment(\.dismiss) private var dismiss

    private func go(_ slot: Int, window: String? = nil, move: Bool = false) {
        guard connection.phase == .streaming, connection.hostInfo?.supportsWorkspaceMap == true else { return }
        connection.clearWindow()
        connection.desktop(.workspaceAction(slot: slot, window: window, move: move))
        if !move { dismiss() }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 205), spacing: 12)], spacing: 12) {
                    ForEach(1...10, id: \.self) { slot in
                        tile(slot)
                    }
                }.padding()
            }
            .navigationTitle("Workspaces")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Palette.mint)
        .onAppear { connection.desktop(.workspaceMap(true)) }
        .onDisappear { connection.desktop(.workspaceMap(false)) }
    }

    private func tile(_ slot: Int) -> some View {
        let selected = connection.hostInfo?.activeSlot == slot
        let windows = connection.hostInfo?.workspaceWindows?.filter { $0.slot == slot }
        return VStack(alignment: .leading, spacing: 0) {
            Button { go(slot) } label: {
                HStack {
                    Text("Workspace \(slot)").font(.headline)
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "arrow.up.right")
                }.frame(minHeight: 44).contentShape(Rectangle())
            }.foregroundStyle(selected ? Palette.mint : Color.white)
            if let windows {
                if windows.isEmpty { Text("Empty").foregroundStyle(.secondary).frame(height: 44) }
                ForEach(windows) { window in
                    HStack {
                        Button { go(slot, window: window.id) } label: {
                            Text(window.app).lineLimit(1).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }.foregroundStyle(.white)
                        Menu {
                            ForEach((1...10).filter { $0 != slot }, id: \.self) { target in
                                Button("Move to \(target)") { go(target, window: window.id, move: true) }
                            }
                        } label: {
                            Image(systemName: "arrow.right.square").frame(width: 44, height: 44)
                        }.accessibilityLabel("Move " + window.app)
                    }
                }
            } else {
                ProgressView().frame(height: 44)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(selected ? Palette.mint.opacity(0.12) : Color.white.opacity(0.07),
                    in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(selected ? Palette.mint : .clear))
    }
}

private struct DuoAppPicker: View {
    @ObservedObject var connection: HostConnection
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var expired = false

    var body: some View {
        NavigationStack {
            Group {
                if let choices = connection.appChoices {
                    let matches = choices.filter { search.isEmpty || $0.value.localizedCaseInsensitiveContains(search) }
                        .sorted { $0.value.localizedStandardCompare($1.value) == .orderedAscending }
                    List {
                        Section {
                            ForEach(matches, id: \.key) { item in
                                Button(item.value) {
                                    connection.desktop(.openOnDuo(item.key))
                                    dismiss()
                                }.disabled(!connection.onDuo || connection.switchingDisplay)
                            }
                        } header: {
                            Text("Opens the app and moves its front window to the Duo display.")
                        }
                    }
                    .searchable(text: $search, prompt: "Find Mac apps")
                } else if expired || connection.desktopError != nil {
                    Text(connection.desktopError ?? "Couldn’t load apps. Return to the Mac display and try again.")
                } else { ProgressView("Loading Mac apps…") }
            }
            .navigationTitle("Open on Duo")
            .toolbar { Button("Cancel") { dismiss() } }
        }
        .task {
            connection.desktop(.duoApps)
            try? await Task.sleep(for: .seconds(6))
            expired = true
        }
    }
}
