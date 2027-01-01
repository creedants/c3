import AppKit
import ImageIO
import OtoniCore
@preconcurrency import WebRTC

/// One connected phone: handshake, then encrypted signaling for the media session.
/// Media is either live WebRTC video (`HostPeer`) or glance frames (`GlanceStreamer`).
/// Lives on the main queue.
final class ClientSession: Identifiable {
    enum Media: Equatable { case none, live, glance }

    let id = UUID()
    let channel: SignalingChannel
    private let handshake: HostHandshake
    private var secure: SecureChannel?
    private var sound: DesktopSound?
    private var windowChoices: [UUID: (NSRunningApplication, AXUIElement)] = [:]
    private var appURLs: [UUID: URL] = [:]
    private var openingApp: Task<Void, Never>?
    private var displayRevision = UUID()
    private var extraScreen: DuoScreen?
    private var macSelection: (token: UUID, id: CGWindowID)?
    private var pendingAppFocus: UUID?
    private var windowWatch: Task<Void, Never>?
    private var readingFocus = false
    private var peer: HostPeer?
    private var glance: GlanceStreamer?
    private var glanceRequest: GlanceRequest?
    private var cameraPanel: NSPanel?
    private var cameraExpiry: DispatchWorkItem?
    private var startup: Task<Void, Never>?
    /// "Allow?" prompt for a new device that just used a pairing code.
    private var approval: PairingApproval?
    private let injector: InputInjector
    private let hostInfo: () -> HostInfo

    private(set) var deviceId: String?
    private(set) var deviceName: String?
    private(set) var media: Media = .none

    var onAuthenticated: ((ClientSession) -> Void)?
    var onHandshakeFailed: ((ClientSession) -> Void)?
    var onChange: ((ClientSession) -> Void)?
    var onClosed: ((ClientSession) -> Void)?

    init(channel: SignalingChannel, identity: HostIdentity, injector: InputInjector, hostInfo: @escaping () -> HostInfo) {
        self.channel = channel
        self.injector = injector
        self.hostInfo = hostInfo
        handshake = HostHandshake(hostId: identity.hostId, hostName: identity.hostName, privateKey: identity.privateKey, store: identity)
    }

    func start() {
        channel.onMessage = { [weak self] in self?.receive($0) }
        channel.onState = { [weak self] state in
            guard let self, case .closed = state else { return }
            MainActor.assumeIsolated { self.hideCamera() }
            self.cancelApproval()
            self.stopDesktop()
            self.stopMedia()
            self.onClosed?(self)
        }
        channel.start()
        dropIfUnauthenticated()
    }

    /// Drop connections that never finish the handshake (the "Allow?" prompt has its own timeout).
    private func dropIfUnauthenticated() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            if let self, self.secure == nil, self.approval == nil { self.channel.close() }
        }
    }

    func disconnect(reason: String) {
        MainActor.assumeIsolated { hideCamera() }
        channel.onMessage = nil
        stopDesktop()
        stopMedia()
        send(.bye(reason: reason))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.channel.close() }
    }

    private func receive(_ message: WireMessage) {
        guard secure != nil else { return runHandshake(message) }
        guard case .sealed(let s) = message, let msg = try? secure?.open(s) else {
            channel.close()
            return
        }
        handle(msg)
    }

    private func runHandshake(_ message: WireMessage) {
        apply(handshake.handle(message))
        if let name = handshake.awaitingApproval, approval == nil { askApproval(name) }
    }

    private func askApproval(_ deviceName: String) {
        MainActor.assumeIsolated {
            approval = PairingApproval(deviceName: deviceName) { [weak self] allowed in
                guard let self else { return }
                self.approval = nil
                self.apply(self.handshake.approve(allowed))
                if allowed { self.dropIfUnauthenticated() }
            }
        }
    }

    private func cancelApproval() {
        guard let a = approval else { return }
        approval = nil
        MainActor.assumeIsolated { a.cancel() }
    }

    private func apply(_ steps: [HandshakeStep]) {
        for step in steps {
            switch step {
            case .send(let m):
                channel.send(m)
            case .fail(let r):
                channel.send(.rejected(r))
                onHandshakeFailed?(self)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.channel.close() }
            case .established(let peerId, let peerName, let ch):
                secure = ch
                deviceId = peerId
                deviceName = peerName
                send(.hostInfo(hostInfo())) // first, so the phone knows the Mac before any events
                onAuthenticated?(self)
            }
        }
    }

    private func handle(_ message: SessionMessage) {
        switch message {
        case .desktop(let message): handleDesktop(message)
        case .camera(let jpeg):
            MainActor.assumeIsolated {
                if let jpeg { showCamera(jpeg) } else { hideCamera() }
            }
            if jpeg != nil { send(.cameraAck) }
        case .cameraAck:
            break
        case .displaySelected:
            break
        case .selectDisplay(let id):
            // A geometry change reselects the same display. Its app panel may
            // already be visible and still owns the current selection tokens.
            if id != extraScreen?.id {
                openingApp?.cancel()
                windowChoices.removeAll()
                appURLs.removeAll()
            }
            guard hostInfo().displays.contains(where: { $0.id == id }) else {
                send(.bye(reason: "Display disconnected. Reconnect to refresh displays."))
                return
            }
            if let peer, media == .live {
                startup?.cancel()
                startup = Task { @MainActor in
                    do {
                        try await peer.selectDisplay(id)
                        guard self.peer === peer, !Task.isCancelled else { return }
                        self.send(.displaySelected(id: id))
                    } catch {
                        guard self.peer === peer, !Task.isCancelled else { return }
                        self.send(.bye(reason: "Could not switch displays. Reconnect to try again."))
                    }
                }
            } else if media == .glance, var request = glanceRequest {
                request.displayId = id
                startGlance(request, switchingTo: id)
            } else {
                send(.bye(reason: "Screen stream unavailable. Reconnect to retry."))
            }
        case .startStream(let req):
            if ProcessInfo.processInfo.environment["OTONI_FORCE_GLANCE"] != nil {
                // Debug: behave as if no direct path exists so glance mode can be tested on one machine.
                return
            }
            startLive(req)
        case .startGlance(let req):
            startGlance(req)
        case .frameAck:
            glance?.ack()
        case .requestKeyframe:
            glance?.requestKeyframe()
        case .input(let e):
            if case .ping(let t) = e { send(.hostEvent(.pong(sentAt: t))) } else { injector.handle(e) }
        case .answer, .ice:
            peer?.handle(message)
        case .bye:
            channel.close()
        case .offer, .hostInfo, .frame, .video, .hostEvent, .relayAccess:
            break
        }
    }

    @MainActor private func hideCamera() {
        cameraExpiry?.cancel()
        cameraExpiry = nil
        cameraPanel?.orderOut(nil)
        cameraPanel = nil
    }

    // Camera data stays in memory. Bound both encoded bytes and decoded dimensions.
    @MainActor private func showCamera(_ data: Data) {
        guard data.count <= 128 * 1024, data.starts(with: [0xff, 0xd8, 0xff]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              (1...1024).contains(width), (1...1024).contains(height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
        let panel = cameraPanel ?? NSPanel(contentRect: NSRect(x: 80, y: 100, width: 400, height: 320),
                                           styleMask: [.titled, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        if cameraPanel == nil {
            panel.title = "C3 · Phone camera"
            panel.level = .floating
            panel.hidesOnDeactivate = false
            let view = NSImageView()
            view.imageScaling = .scaleProportionallyUpOrDown
            panel.contentView = view
            cameraPanel = panel
            panel.orderFrontRegardless()
        }
        (panel.contentView as? NSImageView)?.image = NSImage(cgImage: image, size: .zero)
        cameraExpiry?.cancel()
        let expire = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.hideCamera() } }
        cameraExpiry = expire
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: expire)
    }

    // MARK: Media

    private func startLive(_ req: StreamRequest) {
        stopMedia()
        guard Permissions.screenRecording else {
            send(.bye(reason: "Screen Recording permission is not granted on the Mac."))
            return
        }
        guard let p = HostPeer(request: req, injector: injector) else {
            send(.bye(reason: "Could not create a WebRTC session."))
            return
        }
        peer = p
        p.onSignal = { [weak self, weak p] signal in
            guard let self, let p, self.peer === p else { return }
            self.send(signal)
        }
        p.onConnectionState = { [weak self, weak p] state in
            guard let self, let p, self.peer === p else { return }
            if state == .connected { self.media = .live }
            self.onChange?(self)
        }
        injector.onNotice = { [weak p] text in p?.sendNotice(text) }
        startup = Task { @MainActor in
            guard self.peer === p, !Task.isCancelled else { return }
            do { try await p.start() } catch {
                guard self.peer === p, !(error is CancellationError) else { return }
                self.send(.bye(reason: "Could not start screen capture: \(error.localizedDescription)"))
            }
        }
    }

    private func startGlance(_ req: GlanceRequest, switchingTo: UInt32? = nil) {
        glanceRequest = req
        stopMedia()
        guard Permissions.screenRecording else {
            send(.bye(reason: "Screen Recording permission is not granted on the Mac."))
            return
        }
        let g = GlanceStreamer(request: req)
        glance = g
        media = .glance
        onChange?(self)
        g.onFrame = { [weak self, weak g] frame in
            guard let self, let g, self.glance === g else { return }
            self.send(.frame(frame))
        }
        g.onVideo = { [weak self, weak g] chunk in
            guard let self, let g, self.glance === g else { return }
            self.send(.video(chunk))
        }
        injector.onNotice = { [weak self] text in DispatchQueue.main.async { self?.send(.hostEvent(.notice(text))) } }
        startup = Task { @MainActor in
            guard self.glance === g, !Task.isCancelled else { return }
            do {
                try await g.start(injector: injector)
                if let switchingTo, self.glance === g, !Task.isCancelled { self.send(.displaySelected(id: switchingTo)) }
            } catch {
                guard self.glance === g, !(error is CancellationError) else { return }
                self.send(.bye(reason: "Could not start screen capture: \(error.localizedDescription)"))
            }
        }
    }

    func sendMessage(_ m: SessionMessage) { send(m) }

    /// Sends over the WebRTC data channel when it's up, otherwise over the encrypted signaling channel.
    func sendHostEvent(_ e: HostEvent) {
        if let peer, peer.sendHostEvent(e) { return }
        send(.hostEvent(e))
    }

    private func stopMedia() {
        startup?.cancel()
        startup = nil
        peer?.close()
        peer = nil
        if let g = glance {
            g.stop()
            injector.reset() // release a button held mid-drag (HostPeer.close does this for live video)
        }
        glance = nil
        media = .none
    }

    private func send(_ message: SessionMessage) {
        guard var s = secure, let wire = try? s.seal(message) else { return }
        secure = s
        channel.send(wire)
    }
}

@_silgen_name("C3CreateDisplay")
private func createScreen(_ width: UInt32, _ height: UInt32, _ id: UnsafeMutablePointer<UInt32>) -> UnsafeMutableRawPointer?
@_silgen_name("C3ReleaseDisplay")
private func releaseScreen(_ screen: UnsafeMutableRawPointer)

@_silgen_name("C3ResizeDisplay")
private func resizeScreen(_ screen: UnsafeMutableRawPointer, _ width: UInt32, _ height: UInt32) -> Bool

private final class DuoScreen {
    let object: UnsafeMutableRawPointer
    let id: UInt32
    init?(_ width: Int, _ height: Int) {
        var number: UInt32 = 0
        guard let handle = createScreen(UInt32(width), UInt32(height), &number) else { return nil }
        object = handle
        id = number
    }
    deinit { releaseScreen(object) }
}

private extension ClientSession {
    func stopDesktop() {
        openingApp?.cancel()
        windowChoices.removeAll()
        appURLs.removeAll()
        pendingAppFocus = nil
        windowWatch?.cancel()
        windowWatch = nil
        sound?.stop()
        sound = nil
        extraScreen = nil
    }

    func handleDesktop(_ message: DesktopMessage) {
        guard media != .none else { return }
        switch message {
        case .speakers(let enabled):
            sound?.stop()
            sound = nil
            guard enabled else { return }
            let source = DesktopSound()
            sound = source
            source.packet = { [weak self] data in self?.send(.desktop(.samples(data))) }
            source.failed = { [weak self, weak source] in
                guard let self, let source, sound === source else { return }
                source.stop()
                sound = nil
                send(.desktop(.speakers(false)))
                send(.desktop(.unavailable("Mac audio capture failed. Check Screen & System Audio Recording.")))
            }
            Task { @MainActor in await source.start() }
        case .played:
            if let sound { sound.outstanding = max(0, sound.outstanding - 1) }
        case .scrubApps(let steps, let token):
            if steps != 0 {
                windowWatch?.cancel()
                pendingAppFocus = token
            }
            injector.cycleApp(sameApp: false, scrub: steps) { [weak self] in
                guard let self, let token, self.pendingAppFocus == token else { return }
                self.pendingAppFocus = nil
                self.watchWindow(token: token, at: nil)
            }
        case .cycleApp(let token, let sameApp):
            windowWatch?.cancel()
            pendingAppFocus = token
            injector.cycleApp(sameApp: sameApp) { [weak self] in
                guard let self, let token, self.pendingAppFocus == token else { return }
                self.pendingAppFocus = nil
                self.watchWindow(token: token, at: nil)
            }
        case .windowAction(let id, let close, let token):
            MainActor.assumeIsolated { performWindowAction(id, close: close, token: token) }
        case .launcher:
            MainActor.assumeIsolated { duoCommand(nil, icons: true) }
        case .bringFront:
            MainActor.assumeIsolated {
                guard let screen = extraScreen, injector.captureBounds == CGDisplayBounds(screen.id),
                      let front = NSWorkspace.shared.frontmostApplication,
                      Self.moveWindow(front.processIdentifier, to: CGDisplayBounds(screen.id).insetBy(dx: 10, dy: 36))
                else {
                    send(.desktop(.unavailable("No movable window. Use Apps to open one or return to the Mac desktop.")))
                    return
                }
            }
        case .duoApps:
            MainActor.assumeIsolated { duoCommand(nil) }
        case .openOnDuo(let key):
            MainActor.assumeIsolated { duoCommand(key) }
        case .frontWindow(let token):
            pendingAppFocus = nil
            let selected = macSelection
            macSelection = nil
            watchWindow(token: token, at: nil, initialID: selected?.token == token ? selected?.id : nil)
        case .stopWindow:
            pendingAppFocus = nil
            windowWatch?.cancel()
            windowWatch = nil
        case .windowAt(let token, let x, let y):
            guard (0...1).contains(x), (0...1).contains(y) else { return }
            pendingAppFocus = nil
            watchWindow(token: token, at: CGPoint(x: x, y: y))
        case .windowBounds: break
        case .focusRequest:
            guard !readingFocus else { return }
            readingFocus = true
            injector.focusedField { [weak self] point in
                self?.readingFocus = false
                if let point { self?.send(.desktop(.focus(x: point.x, y: point.y))) }
            }
        case .extend(let width, let height):
            guard (480...1440).contains(width), (480...1440).contains(height) else { return }
            let revision = UUID()
            displayRevision = revision
            let creating = extraScreen == nil
            if let existing = extraScreen {
                if !resizeScreen(existing.object, UInt32(width), UInt32(height)) {
                    send(.desktop(.unavailable("Duo resize failed. Your current display is still selected.")))
                    return
                }
            } else { extraScreen = DuoScreen(width, height) }
            guard let screen = extraScreen else {
                send(.desktop(.unavailable("This Mac could not create a Duo display.")))
                return
            }
            Task { @MainActor [weak self, weak screen] in
                for _ in 0..<25 {
                    try? await Task.sleep(for: .milliseconds(120))
                    guard let self, let screen, extraScreen === screen, displayRevision == revision else { return }
                    let info = hostInfo()
                    if info.displays.contains(where: { $0.id == screen.id && $0.widthPoints == width && $0.heightPoints == height }) {
                        send(.hostInfo(info))
                        send(.desktop(.ready(screen.id)))
                        return
                    }
                }
                if creating { self?.extraScreen = nil }
                self?.send(.desktop(.unavailable("Duo display did not become available.")))
            }
        default: break
        }
    }
}


private extension ClientSession {
    /// A nil point means that the switcher just committed a selection.
    /// Wait for activation and allow a Space transition to finish.
    func watchWindow(token: UUID, at location: CGPoint?, initialID: CGWindowID? = nil) {
        let display = injector.captureBounds
        let point = location.map { CGPoint(x: display.minX + $0.x * display.width, y: display.minY + $0.y * display.height) }
        windowWatch?.cancel()
        windowWatch = Task { @MainActor [weak self] in
            var id: CGWindowID? = initialID
            var previous: CGRect?
            var retries = point == nil ? 7 : 0
            if point == nil { try? await Task.sleep(for: .milliseconds(200)) }
            while !Task.isCancelled, self != nil {
                guard let hit = Self.window(at: point, tracking: id, display: display) else {
                    if retries > 0 {
                        retries -= 1
                        try? await Task.sleep(for: .milliseconds(100))
                        continue
                    }
                    self?.send(.desktop(.windowBounds(token: token, rect: nil)))
                    return
                }
                retries = 0
                id = hit.id
                if previous != hit.rect {
                    self?.send(.desktop(.windowBounds(token: token, rect: WindowRegion(hit.rect))))
                    previous = hit.rect
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    /// WindowServer returns front to back. Keep the identifier local and only
    /// transmit the intersection with the display already being streamed.
    @MainActor static func window(at point: CGPoint?, tracking id: CGWindowID?, display: CGRect, expected: CGRect? = nil) -> (id: CGWindowID, rect: CGRect)? {
        let options: CGWindowListOption = id == nil ? [.optionOnScreenOnly, .excludeDesktopElements] : [.optionIncludingWindow]
        guard let list = CGWindowListCopyWindowInfo(options, id ?? kCGNullWindowID) as? [[String: Any]] else { return nil }
        let owner = point == nil && id == nil ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil
        for item in list {
            guard let number = item[kCGWindowNumber as String] as? UInt32,
                  id == nil || number == id,
                  item[kCGWindowLayer as String] as? Int == 0,
                  item[kCGWindowIsOnscreen as String] as? Bool != false,
                  (item[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let b = item[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"] else { continue }
            let frame = CGRect(x: x, y: y, width: w, height: h)
            if let expected, !WindowFocus.matches(frame, expected: expected) { continue }
            if id == nil {
                if let point {
                    guard frame.contains(point) else { continue }
                } else {
                    guard let owner, item[kCGWindowOwnerPID as String] as? pid_t == owner else { continue }
                }
            }
            guard let rect = WindowFocus.normalized(frame, on: display) else { continue }
            return (number, rect)
        }
        return nil
    }
}

// A phone can choose only an application from the current session's list.
// No file path or launch arguments are accepted over the wire.
private extension ClientSession {
    @MainActor func performWindowAction(_ id: UUID, close: Bool, token: UUID) {
        func reply(_ error: String?) { send(.desktop(.windowReply(token: token, error: error))) }
        macSelection = nil
        let selection = windowChoices[id]
        let url = appURLs[id]
        guard selection != nil || (!close && url != nil) else {
            reply("Selection expired. Refresh Apps and try again.")
            return
        }
        openingApp?.cancel()
        let target = extraScreen.flatMap { injector.captureBounds == CGDisplayBounds($0.id) ? $0 : nil }
        openingApp = Task { @MainActor [weak self, weak target] in
            guard let self, !Task.isCancelled else { return }
            let app: NSRunningApplication
            if let (running, window) = selection, !running.isTerminated {
                app = running
                AXUIElementSetMessagingTimeout(window, 0.2)
                var pid: pid_t = 0
                guard AXUIElementGetPid(window, &pid) == .success, pid == running.processIdentifier else {
                    reply("Window no longer available. Refresh Apps.")
                    return
                }
                running.unhide()
                running.activate(options: [])
                if close {
                    var button: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &button) == .success,
                          let button, CFGetTypeID(button) == AXUIElementGetTypeID(),
                          AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) == .success else {
                        reply("macOS could not close this window.")
                        return
                    }
                    for _ in 0..<10 {
                        try? await Task.sleep(for: .milliseconds(150))
                        guard !Task.isCancelled else { return }
                        var role: CFTypeRef?
                        if running.isTerminated || AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &role) == .invalidUIElement {
                            windowChoices.removeValue(forKey: id)
                            reply(nil)
                            return
                        }
                    }
                    reply("Window still open. Check for a save prompt on the Mac.")
                    return
                }
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            } else if !close, let url, let opened = try? await NSWorkspace.shared.openApplication(at: url, configuration: .init()) {
                app = opened
            } else {
                reply("App or window unavailable. Refresh Apps.")
                return
            }
            guard !Task.isCancelled else { return }
            guard let target else {
                if let (_, window) = selection {
                    try? await Task.sleep(for: .milliseconds(220))
                    guard !Task.isCancelled else { return }
                    if Self.mainWindow(app, selected: window) == nil {
                        reply("Window isn’t visible here. Select the Duo display or refresh Apps.")
                        return
                    }
                }
                reply(nil)
                return
            }
            var matchedDisplay = false
            for step in 0..<10 {
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, target === extraScreen else { return }
                let bounds = CGDisplayBounds(target.id)
                guard injector.captureBounds == bounds else { continue }
                matchedDisplay = true
                if !app.isActive {
                    if step == 0 || step == 5 {
                        app.unhide()
                        app.activate(options: [])
                        if let window = selection?.1 {
                            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                        }
                    }
                    continue
                }
                if Self.moveWindow(app.processIdentifier, to: bounds.insetBy(dx: 10, dy: 36), selected: selection?.1) {
                    reply(nil)
                    return
                }
            }
            if !matchedDisplay { reply("Duo changed size. Refit the display and try again.") }
            else if !app.isActive { reply("macOS didn’t activate the selected app.") }
            else if let hit = Self.mainWindow(app, selected: selection?.1) {
                // Bind the return trip to the selected WindowServer ID. A new
                // frontmost app or a same-origin toolbar must not steal focus.
                macSelection = (token, hit)
                send(.desktop(.windowReply(token: token, error: "Window stayed on the Mac.", focusOnMac: true)))
            } else { reply("Mac didn’t expose the selected window. Refresh Apps or view the Mac.") }
        }
    }

    @MainActor func duoCommand(_ choice: UUID?, icons: Bool = false) {
        let screen = extraScreen.flatMap { injector.captureBounds == CGDisplayBounds($0.id) ? $0 : nil }
        guard let choice else {
            let fm = FileManager.default
            let roots = ["/Applications", "/Applications/Utilities", "/System/Applications",
                         "/System/Applications/Utilities", fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
            var choices: [UUID: String] = [:]
            windowChoices.removeAll()
            appURLs.removeAll()
            for root in roots {
                let urls = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles])
                for url in urls ?? [] where url.pathExtension == "app" && appURLs.count < 512 {
                    guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                          let bundle = Bundle(url: url), bundle.bundleIdentifier != Bundle.main.bundleIdentifier,
                          bundle.executableURL != nil else { continue }
                    let key = UUID()
                    appURLs[key] = url
                    choices[key] = String(url.deletingPathExtension().lastPathComponent.prefix(100))
                }
            }
            for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
                guard let url = app.bundleURL, let name = app.localizedName, url.pathExtension == "app",
                      app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                      !appURLs.values.contains(url), appURLs.count < 512 else { continue }
                let key = UUID()
                appURLs[key] = url
                choices[key] = String(name.prefix(100))
            }
            if icons, extraScreen != nil {
                for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
                    guard let name = app.localizedName, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { continue }
                    let ax = AXUIElementCreateApplication(app.processIdentifier)
                    AXUIElementSetMessagingTimeout(ax, 0.06)
                    var raw: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &raw) == .success,
                          let windows = raw as? [AXUIElement] else { continue }
                    for (index, window) in windows.prefix(12).enumerated() where windowChoices.count < 128 {
                        guard let frame = Self.windowFrame(window), frame.width >= 32, frame.height > 32,
                              screen != nil || frame.intersects(CGDisplayBounds(CGMainDisplayID())) else { continue }
                        let key = UUID()
                        windowChoices[key] = (app, window)
                        choices[key] = "▣ " + name + " · " + String(index + 1)
                    }
                }
            }
            send(.desktop(.appChoices(choices)))
            if icons {
                let urls = appURLs
                Task { @MainActor [weak self] in
                    var batch: [UUID: Data] = [:]
                    for (id, url) in urls.prefix(160) {
                        guard let self, self.appURLs[id] == url else { return }
                        if let png = Self.thumbnail(url) { batch[id] = png }
                        if batch.count == 8 {
                            self.send(.desktop(.appIcons(batch)))
                            batch.removeAll()
                        }
                        await Task.yield()
                    }
                    if !batch.isEmpty { self?.send(.desktop(.appIcons(batch))) }
                }
            }
            return
        }
        if let (app, window) = windowChoices[choice], let screen, !app.isTerminated {
            openingApp?.cancel()
            app.activate(options: [])
            if !Self.moveWindow(app.processIdentifier, to: CGDisplayBounds(screen.id).insetBy(dx: 10, dy: 36), selected: window) {
                send(.desktop(.unavailable("This window cannot move. Try a different window or return to Mac.")))
            }
            return
        }
        guard let url = appURLs[choice] else {
            send(.desktop(.unavailable("This selection expired. Reopen Apps to refresh.")))
            return
        }
        windowChoices.removeAll()
        appURLs.removeAll()
        openingApp?.cancel()
        openingApp = Task { @MainActor [weak self, weak screen] in
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            guard let app = try? await NSWorkspace.shared.openApplication(at: url, configuration: config) else {
                self?.send(.desktop(.unavailable("macOS could not open this app.")))
                return
            }
            guard screen != nil else { return }
            for _ in 0..<24 {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, let screen, screen === self.extraScreen,
                      !app.isTerminated, self.injector.captureBounds == CGDisplayBounds(screen.id) else { return }
                guard app.isActive else { continue }
                let target = CGDisplayBounds(screen.id).insetBy(dx: 10, dy: 36)
                if Self.moveWindow(app.processIdentifier, to: target) { return }
            }
            self?.send(.desktop(.unavailable("No movable window. Choose Back to Mac desktop to see the app.")))
        }
    }

    @MainActor static func thumbnail(_ url: URL) -> Data? {
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 48, pixelsHigh: 48,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        icon.draw(in: NSRect(x: 0, y: 0, width: 48, height: 48))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    @MainActor static func mainWindow(_ app: NSRunningApplication, selected: AXUIElement?) -> CGWindowID? {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        var raw: CFTypeRef?
        let window: AXUIElement
        if let selected { window = selected }
        else {
            guard AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &raw) == .success,
                  let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
            window = raw as! AXUIElement
        }
        guard let frame = windowFrame(window) else { return nil }
        return Self.window(at: nil, tracking: nil, display: CGDisplayBounds(CGMainDisplayID()), expected: frame)?.id
    }

    static func windowFrame(_ window: AXUIElement) -> CGRect? {
        var point = CGPoint.zero, size = CGSize.zero
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &p) == .success,
              let p, CFGetTypeID(p) == AXValueGetTypeID(), AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &s) == .success,
              let s, CFGetTypeID(s) == AXValueGetTypeID(), AXValueGetValue(s as! AXValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: point, size: size)
    }

    static func moveWindow(_ pid: pid_t, to frame: CGRect, selected: AXUIElement? = nil) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        func read(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success ? value : nil
        }
        var windows = read(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        if let focused = read(app, kAXFocusedWindowAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID() {
            windows.insert(focused as! AXUIElement, at: 0)
        }
        if let selected { windows = [selected] }
        guard let window = windows.first(where: {
            read($0, kAXRoleAttribute) as? String == "AXWindow" &&
                (read($0, kAXModalAttribute) as? Bool) != true &&
                (read($0, kAXSubroleAttribute) as? String != "AXDialog") &&
                (read($0, "AXFullScreen") as? Bool) != true
        }) else { return false }
        AXUIElementSetMessagingTimeout(window, 0.15)
        if read(window, kAXMinimizedAttribute) as? Bool == true {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        var point = frame.origin
        var size = frame.size
        guard let origin = AXValueCreate(.cgPoint, &point), let dimensions = AXValueCreate(.cgSize, &size) else { return false }
        let position = kAXPositionAttribute as CFString
        // Shrink a maximized window on its source display before crossing
        // the seam. Moving first can leave the title bar on the source.
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, dimensions)
        AXUIElementSetAttributeValue(window, position, origin)
        guard read(window, kAXMinimizedAttribute) as? Bool != true,
              let actual = windowFrame(window) else { return false }
        size = actual.size
        point = actual.origin
        let display = frame.insetBy(dx: -10, dy: -36)
        let overlap = display.intersection(CGRect(origin: point, size: size))
        return !overlap.isNull && overlap.width >= min(display.width, size.width) * 0.6 &&
            overlap.height >= min(display.height, size.height) * 0.6
    }
}
