import Foundation
import OtoniCore
import UIKit
@preconcurrency import WebRTC

/// Connects to one Mac: races every known route (Wi-Fi, Tailscale, Bonjour, Cloudflare tunnel),
/// authenticates, then shows the screen as live WebRTC video, or as glance frames when no direct
/// path exists. Voice/keys always get through either way.
@MainActor
final class HostConnection: ObservableObject {
    enum Phase: Equatable {
        case idle
        case connecting
        case authenticating
        case negotiating
        case streaming
        case failed(String)
    }

    enum Media: Equatable { case none, live, glance, relayed }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var media: Media = .none
    @Published private(set) var videoTrack: RTCVideoTrack?
    @Published private(set) var glanceImage: UIImage?
    @Published private(set) var hostInfo: HostInfo?
    @Published private(set) var roundTripMs: Int?
    @Published private(set) var notice: String?
    @Published private(set) var route: String?
    /// What Skydive is showing on the Mac (nil until the Mac reports it).
    @Published private(set) var skydive: SkydiveState?
    /// Whether the Mac's "C3 Microphone" can take live voice.
    var isOmarchy: Bool { hostInfo?.isOmarchy == true }
    @Published private(set) var voice: VoiceStatus?
    private var voiceSeq = 0
    private var voiceLive = false
    /// H.264 frames that arrive over the socket (tunnel/relay path).
    let videoSink = VideoSink()
    @Published private(set) var relayedVideoSize: CGSize?
    private var framesThisSecond = 0
    private var fpsWindowStart = Date()
    @Published private(set) var fps: Int?

    private(set) var host: PairedHost
    private let identity: ClientIdentity
    private var channel: WebSocketChannel?
    private var candidates: [WebSocketChannel] = []
    private var handshake: ClientHandshake?
    private var secure: SecureChannel?
    private var peer: ClientPeer?
    private var pingTimer: Timer?
    private var lastPong = DispatchTime.now()
    private var deadline: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var probe: Task<Void, Never>?
    private var probeStamp: Double?
    private var policy = SessionPolicy()
    private var recovering = false
    private var hasStreamed = false
    private var startedAt = DispatchTime.now()
    private var authenticatedAt = DispatchTime.now()
    @Published private(set) var firstFrameMs: Int?
    @Published private(set) var selectedDisplay: UInt32?
    @Published private(set) var authenticationMs: Int?
    @Published private(set) var fallbackMs: Int?
    private var activeLowData = false

    @Published private(set) var retryNumber = 0
    private var motion = MotionBatch()
    private var motionTask: Task<Void, Never>?
    private var receivedOffer = false
    private var directConnected = false
    private var jpegBusy = false
    private var latestJPEG: Data?
    private(set) var allowAutomaticConnect = true
    private(set) var attempt = 0
    private var displayProbe: Task<Void, Never>?

    init(host: PairedHost, identity: ClientIdentity) {
        self.host = host
        self.identity = identity
        #if DEBUG && targetEnvironment(simulator)
        if host.id == "preview", ProcessInfo.processInfo.arguments.contains("-DuoFixture") {
            var info = HostInfo(hostName: "Test Mac", displays: [.init(id: 7, name: "Duo", widthPoints: 1440, heightPoints: 900, isMain: false)], chatGPTInstalled: false, permissions: .init(screenRecording: true, accessibility: true))
            info.supportsLauncher = true
            info.supportsWindowActions = true
            info.supportsDesktopTools = true
            hostInfo = info
            selectedDisplay = 7
            duoDisplay = 7
            phase = .streaming
            appChoices = [UUID(): "▣ Test Editor · 1", UUID(): "▣ Test Finder · 1"]
        }
        #endif
        videoSink.onNeedsKeyframe = { [weak self] in self?.sendSession(.requestKeyframe) }
    }

    var isActive: Bool {
        switch phase {
        case .idle, .failed: false
        default: true
        }
    }

    // MARK: Lifecycle

    @Published private(set) var switchingDisplay = false
    private var switchToken = UUID()
    private var awaitingCameraAck = false
    private var lastCameraFrame = Date.distantPast

    func sendCamera(_ jpeg: Data?) {
        guard hostInfo?.supportsCamera == true, phase == .streaming else { return }
        guard jpeg == nil || (!awaitingCameraAck && (!voiceLive || Date().timeIntervalSince(lastCameraFrame) >= 1)) else { return }
        if jpeg != nil { lastCameraFrame = Date() }
        awaitingCameraAck = jpeg != nil
        sendSession(.camera(jpeg: jpeg))
    }

    @Published private(set) var speakers = false
    @Published private(set) var windowMoveFailed = false
    func dismissDesktopError() { desktopError = nil; windowMoveFailed = false }
    @Published private(set) var desktopError: String? {
        didSet { if desktopError == nil { windowMoveFailed = false } }
    }
    @Published private(set) var focusPoint: CGPoint?
    @Published private(set) var focusedWindow: CGRect?
    private var windowToken: UUID?
    private var returningWindow: (token: UUID, display: UInt32)?
    @Published private(set) var showingMacWindow = false

    func scrubApps(steps: Int, focus: Bool) {
        guard hostInfo?.supportsAppScrub == true else { return }
        if steps != 0 {
            windowToken = focus ? UUID() : nil
            focusedWindow = nil
        }
        desktop(.scrubApps(steps: steps, focus: windowToken))
    }

    func cycleApp(focus: Bool, sameApp: Bool = false) {
        guard phase == .streaming, !switchingDisplay, skydive?.isWorking != true else { return }
        guard hostInfo?.supportsAppCycle == true else {
            if focus { clearWindow() }
            send(sameApp ? .key(key: .character("`"), modifiers: [.command]) : .key(key: .named(.tab), modifiers: [.command]))
            return
        }
        // Reveal the whole switcher, then fit the selected app on its reply.
        windowToken = focus ? UUID() : nil
        focusedWindow = nil
        desktop(.cycleApp(focus: windowToken, sameApp: sameApp))
    }

    func focusWindow(x: Double, y: Double) {
        guard hostInfo?.supportsWindowFocus == true, !switchingDisplay, phase == .streaming else { return }
        let token = UUID()
        windowToken = token
        desktop(.windowAt(token: token, x: x, y: y))
    }

    @Published private(set) var appIcons: [UUID: Data] = [:]
    @Published private(set) var pendingWindow: UUID?
    @Published private(set) var activeChoice: UUID?
    private var actionToken: UUID?
    private var closingChoice = false

    func windowAction(_ id: UUID, close: Bool) {
        guard pendingWindow == nil, phase == .streaming, !switchingDisplay,
              let name = appChoices?[id], !close || name.hasPrefix("▣ ") else { return }
        guard hostInfo?.supportsWindowActions == true else {
            if !close { desktop(.openOnDuo(id)) }
            return
        }
        let token = UUID()
        closingChoice = close
        actionToken = token
        pendingWindow = id
        activeChoice = nil
        desktopError = nil
        desktop(.windowAction(id: id, close: close, token: token))
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, self.actionToken == token else { return }
            self.actionToken = nil
            self.pendingWindow = nil
            self.desktopError = "Mac did not confirm. Refresh Apps before trying again."
        }
    }

    @Published private(set) var appChoices: [UUID: String]?
    var onDuo: Bool { duoDisplay != nil && selectedDisplay == duoDisplay }
    @Published private(set) var duoDisplay: UInt32?

    func fitFrontWindow() {
        guard hostInfo?.supportsFrontWindow == true, phase == .streaming, !switchingDisplay else { return }
        let token = UUID()
        windowToken = token
        focusedWindow = nil
        desktop(.frontWindow(token: token))
    }

    func clearWindow() {
        returningWindow = nil
        showingMacWindow = false
        if windowToken != nil { desktop(.stopWindow) }
        windowToken = nil
        focusedWindow = nil
    }

    var playSamples: ((Data) -> Void)?

    func desktop(_ message: DesktopMessage) {
        guard hostInfo?.supportsDesktopTools == true, phase == .streaming else { return }
        #if DEBUG && targetEnvironment(simulator)
        if host.id == "preview" {
            if case .windowAction(_, _, let token) = message {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(250))
                    handle(.desktop(.windowReply(token: token, error: nil)))
                }
            }
            return
        }
        #endif
        if case .speakers(let enabled) = message { speakers = enabled; desktopError = nil }
        if case .launcher = message { appChoices = nil; appIcons = [:]; desktopError = nil }
        if case .bringFront = message { desktopError = nil }
        if case .duoApps = message { appChoices = nil; desktopError = nil }
        if case .openOnDuo = message { desktopError = nil }
        if case .extend = message { desktopError = nil }
        sendSession(.desktop(message))
    }

    func selectDisplay(_ display: DisplayInfo) {
        guard hostInfo?.supportsDisplaySelection == true,
              hostInfo?.displays.contains(display) == true else { return }
        guard !switchingDisplay else { return }
        clearWindow()
        dismissDesktopError()
        selectedDisplay = display.isMain ? nil : display.id
        if hostInfo?.supportsLiveSwitch == true, phase == .streaming {
            switchingDisplay = true
            motion = MotionBatch()
            sendSession(.selectDisplay(id: display.id))
            let current = UUID()
            switchToken = current
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard let self, switchToken == current, switchingDisplay else { return }
                connect()
            }
        } else {
            connect()
        }
    }

    func connect() {
        hasStreamed = false
        recovering = false
        policy.recovered()
        retryNumber = 0
        allowAutomaticConnect = true
        beginAttempt()
    }

    // Check the current control path before interrupting video or live voice.
    // Only the matching echo counts, never an older heartbeat still in flight.
    func checkPath() {
        guard allowAutomaticConnect, host.pendingInviteId == nil,
              UIApplication.shared.applicationState == .active else { return }
        switch phase {
        case .connecting, .failed:
            beginAttempt()
        case .streaming, .negotiating:
            guard secure != nil, probe == nil else { return }
            let stamp = Date().timeIntervalSince1970
            probeStamp = stamp
            lastPong = .now()
            let token = attempt
            probe = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled, let self, token == attempt else { return }
                probe = nil
                probeStamp = nil
                guard UIApplication.shared.applicationState == .active else { return }
                transportLost("Network changed. Reconnecting…")
            }
            send(.ping(sentAt: stamp))
        case .idle, .authenticating: break
        }
    }

    private func beginAttempt() {
        teardown()
        startedAt = .now()
        firstFrameMs = nil
        authenticationMs = nil
        fallbackMs = nil
        activeLowData = UserDefaults.standard.bool(forKey: "lowDataScreen")
        let thisAttempt = attempt
        if let latest = identity.hosts.first(where: { $0.id == host.id }) { host = latest }
        phase = .connecting

        var routes: [(String, WebSocketChannel)] = host.addresses.map { (Self.label(for: $0), WebSocketChannel(host: $0, port: host.port, queue: .main)) }
        // Bonjour finds the Mac on the LAN even after its IP changes. Skip it for tunnel-only hosts.
        if !host.addresses.isEmpty {
            routes.append(("Wi-Fi", WebSocketChannel(bonjourServiceName: host.id, queue: .main)))
        }
        if let t = host.tunnelURL, let url = URL(string: t) {
            routes.append(("Cloudflare", WebSocketChannel(url: url, queue: .main)))
        }
        if let base = host.relayURL.flatMap(URL.init(string:)), let id = host.relayHostId, let ticket = host.relayTicket,
           let url = Relay.connectURL(base: base, hostId: id) {
            routes.append(("Relay", WebSocketChannel(url: url, queue: .main, relayTicket: ticket)))
        }

        if UserDefaults.standard.bool(forKey: "directOnly") {
            routes.removeAll { $0.0 == "Cloudflare" || $0.0 == "Relay" }
        }
        #if DEBUG
        // Testing: `defaults write <iOS bundle ID> debugOnlyRoute Relay` forces a single route.
        if let only = UserDefaults.standard.string(forKey: "debugOnlyRoute"), !only.isEmpty {
            routes = routes.filter { $0.0 == only }
        }
        #endif
        guard !routes.isEmpty else {
            phase = .failed(UserDefaults.standard.bool(forKey: "directOnly")
                ? "No direct route. Check Wi-Fi or Tailscale, or turn off Direct Only."
                : "No route to this Mac. Pair again on the same Wi-Fi.")
            return
        }
        // Recreate waiting sockets as Wi-Fi or the VPN comes up after foregrounding.
        // Keep the original deadline for one-time invites and established sessions.
        let initial = host.pendingInviteId == nil && !recovering
        let timeout: Double = recovering && retryNumber == 1 ? 2.5 : (initial && retryNumber < 2 ? 4 : 7)
        after(timeout) { $0.transportLost("Can't reach Mac. Wake it and check C3 and the network.") }
        let total = routes.count
        var failures = 0
        for (label, ch) in routes {
            candidates.append(ch)
            ch.onState = { [weak self, weak ch] state in
                guard let self, let ch, self.attempt == thisAttempt else { return }
                switch state {
                case .ready where self.channel == nil:
                    self.adopt(ch, via: label)
                case .closed(let reason):
                    if self.channel === ch {
                        self.channelClosed(reason)
                    } else if self.channel == nil {
                        failures += 1
                        if failures == total {
                            self.transportLost("Can't reach \(self.host.name). Check the network and make sure C3 is open.")
                        }
                    }
                default:
                    break
                }
            }
            ch.start()
        }
    }

    func disconnect() {
        allowAutomaticConnect = false
        sendSession(.bye(reason: nil))
        teardown()
        phase = .idle
    }

    private static func label(for address: String) -> String {
        if address.lowercased().hasPrefix("fd7a:115c:a1e0:") || address.lowercased().hasSuffix(".ts.net") { return "Tailscale" }
        let p = address.split(separator: ".").compactMap { Int($0) }
        if p.count == 4, p[0] == 100, (64...127).contains(p[1]) { return "Tailscale" }
        return "Wi-Fi"
    }

    private func adopt(_ ch: WebSocketChannel, via label: String) {
        channel = ch
        route = label
        for other in candidates where other !== ch {
            other.onState = nil
            other.close()
        }
        candidates = []
        phase = .authenticating

        let pairing = host.pendingInviteId.flatMap { id in host.pendingToken.map { ClientHandshake.Pairing(inviteId: id, token: $0) } }
        let hs = ClientHandshake(deviceId: identity.deviceId, deviceName: identity.deviceName, privateKey: identity.privateKey,
                                 hostId: host.id, hostPublicKey: host.publicKey, pairing: pairing)
        handshake = hs
        ch.onMessage = { [weak self, weak ch] message in
            guard let self, let ch, self.channel === ch else { return }
            self.receive(message)
        }
        deadline?.cancel()
        if pairing == nil {
            after(6) { $0.transportLost("The Mac did not finish signing in.") }
        } else {
            after(120) { $0.transportLost("Pairing timed out. Scan a new code on the Mac.") }
        }
        ch.send(hs.hello())
    }

    private func after(_ seconds: Double, perform: @escaping @MainActor (HostConnection) -> Void) {
        deadline?.cancel()
        let token = attempt
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.attempt == token else { return }
            perform(self)
        }
    }

    private func channelClosed(_ reason: String?) {
        if !allowAutomaticConnect { teardown(); return }
        transportLost(reason ?? "Lost the connection to your Mac.")
    }

    private func transportLost(_ reason: String) {
        // A saved Mac may be temporarily unreachable even before the first handshake.
        // Never retry a one-time invite or an authentication failure here.
        let established = recovering || secure != nil
        let starting = phase == .connecting && policy.retries < 2
        let canRetry = (established || starting) && host.pendingInviteId == nil
        if host.pendingInviteId != nil { allowAutomaticConnect = false }
        teardown()
        guard canRetry, allowAutomaticConnect, let delay = policy.retryDelay() ?? (hasStreamed ? 15.0 : nil) else {
            retryNumber = 0
            phase = .failed(reason)
            return
        }
        // Established sessions keep a low-frequency foreground retry after
        // the fast burst. A path update can wake this wait immediately.
        recovering = established
        retryNumber = policy.retries
        phase = .connecting
        let token = attempt
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay * Double.random(in: 0.9...1.1)))
            guard !Task.isCancelled, let self, self.attempt == token else { return }
            guard UIApplication.shared.applicationState == .active else {
                self.phase = .failed("Reconnect when C3 is active.")
                return
            }
            self.beginAttempt()
        }
    }

    private func teardown() {
        switchingDisplay = false
        awaitingCameraAck = false
        attempt &+= 1
        deadline?.cancel()
        deadline = nil
        retry?.cancel()
        retry = nil
        motionTask?.cancel()
        motionTask = nil
        motion = MotionBatch()
        receivedOffer = false
        directConnected = false
        displayProbe?.cancel()
        displayProbe = nil
        jpegBusy = false
        latestJPEG = nil
        probe?.cancel()
        probe = nil
        probeStamp = nil
        pingTimer?.invalidate()
        pingTimer = nil
        voiceLive = false
        voice = nil
        skydive = nil
        speakers = false
        desktopError = nil
        returningWindow = nil
        showingMacWindow = false
        windowToken = nil
        focusedWindow = nil
        focusPoint = nil
        if selectedDisplay == duoDisplay { selectedDisplay = nil }
        actionToken = nil
        pendingWindow = nil
        activeChoice = nil
        appIcons = [:]
        appChoices = nil
        duoDisplay = nil
        hostInfo = nil
        notice = nil
        route = nil
        framesThisSecond = 0
        fpsWindowStart = Date()
        peer?.close()
        peer = nil
        videoTrack = nil
        glanceImage = nil
        relayedVideoSize = nil
        fps = nil
        videoSink.reset()
        media = .none
        for c in candidates { c.onState = nil; c.close() }
        candidates = []
        channel?.onMessage = nil
        channel?.onState = nil
        channel?.close()
        channel = nil
        handshake = nil
        secure = nil
        roundTripMs = nil
    }

    // MARK: Signaling

    private func receive(_ message: WireMessage) {
        if secure == nil {
            guard let hs = handshake else { return }
            for step in hs.handle(message) {
                switch step {
                case .send(let m):
                    channel?.send(m)
                case .fail(let r):
                    var text = r.message ?? "Your Mac refused the connection (\(r.reason.rawValue))."
                    if r.reason == .inviteExpired || r.reason == .unpaired { text += " Pair again from C3 on your Mac." }
                    phase = .failed(text)
                    allowAutomaticConnect = false
                    teardown()
                    return
                case .established(_, let name, let ch):
                    secure = ch
                    if host.pendingInviteId != nil || host.name != name {
                        host.pendingInviteId = nil
                        host.pendingToken = nil
                        host.name = name
                        identity.update(host)
                    }
                    phase = .negotiating
                    startPings()
                    authenticatedAt = .now()
                    authenticationMs = Int((authenticatedAt.uptimeNanoseconds - startedAt.uptimeNanoseconds) / 1_000_000)
                    if activeLowData {
                        startGlance()
                    } else {
                        sendSession(.startStream(StreamRequest(displayId: selectedDisplay)))
                        checkDirectDeadline()
                    }
                }
            }
            return
        }
        guard case .sealed(let s) = message, let msg = try? secure?.open(s) else {
            phase = .failed("Got an invalid message from your Mac.")
            allowAutomaticConnect = false
            teardown()
            return
        }
        handle(msg)
    }

    private func handle(_ message: SessionMessage) {
        switch message {
        case .desktop(let update):
            switch update {
            case .windowBounds(let token, let region):
                let rect = region?.rect
                guard token == windowToken, !switchingDisplay else { return }
                if let rect, !WindowFocus.valid(rect) { return }
                focusedWindow = rect
                if rect == nil { windowToken = nil }
            case .samples(let data):
                if speakers, !data.isEmpty, data.count <= 8192, data.count.isMultiple(of: 2) {
                    playSamples?(data)
                    desktop(.played)
                }
            case .speakers(false): speakers = false
            case .focus(let x, let y):
                if !switchingDisplay, (0...1).contains(x), (0...1).contains(y) {
                    focusPoint = CGPoint(x: x, y: y)
                }
            case .windowReply(let token, let error, let focusOnMac):
                guard actionToken == token, let id = pendingWindow else { return }
                actionToken = nil
                pendingWindow = nil
                if focusOnMac == true, !closingChoice, onDuo, !switchingDisplay,
                   hostInfo?.supportsLiveSwitch == true, hostInfo?.supportsDisplaySelection == true,
                   let main = hostInfo?.displays.first(where: { $0.isMain }) {
                    selectDisplay(main)
                    returningWindow = (token, main.id)
                    return
                }
                desktopError = error
                windowMoveFailed = error != nil && !closingChoice && onDuo
                if error == nil {
                    if closingChoice { appChoices?.removeValue(forKey: id) }
                    else { activeChoice = id }
                }
            case .appChoices(let apps):
                if onDuo || hostInfo?.supportsLauncher == true { appChoices = apps }
            case .appIcons(let icons):
                appIcons.merge(icons) { _, new in new }
            case .ready(let id):
                duoDisplay = id
                if let display = hostInfo?.displays.first(where: { $0.id == id }) { selectDisplay(display) }
            case .unavailable(let message): desktopError = message
            default: break
            }
        case .cameraAck:
            awaitingCameraAck = false
        case .displaySelected(let id):
            if let pending = returningWindow {
                guard pending.display == id else { return }
                returningWindow = nil
                switchingDisplay = false
                showingMacWindow = true
                windowToken = pending.token
                desktop(.frontWindow(token: pending.token))
                desktop(.launcher)
            } else { switchingDisplay = false }
        case .selectDisplay, .camera:
            break
        case .hostInfo(let info):
            hostInfo = info
            if let selectedDisplay, !info.displays.contains(where: { $0.id == selectedDisplay }) {
                self.selectedDisplay = nil
                notice = "The selected display is unavailable. Reconnect to use the main display."
            }
            if !info.permissions.screenRecording { notice = "Open C3 on your Mac and allow screen access." }
            else if !info.permissions.accessibility { notice = "Open C3 on your Mac and allow it to click and type." }
        case .offer(let offer):
            guard media == .none else { return }
            receivedOffer = true
            let p = makePeer()
            Task {
                do { try await p.handleOffer(offer) } catch { if peer === p { startGlance() } }
            }
        case .ice(let c):
            peer?.addCandidate(c)
        case .frame(let f):
            guard media == .glance else { return }
            if jpegBusy {
                if latestJPEG != nil { sendSession(.frameAck) }
                latestJPEG = f.jpeg
            } else {
                decodeJPEG(f.jpeg)
            }
        case .video(let chunk):
            guard media == .relayed else { return }
            sendSession(.frameAck)
            guard videoSink.enqueue(chunk) else { return }
            if relayedVideoSize != videoSink.size { relayedVideoSize = videoSink.size }
            if phase != .streaming, displayProbe == nil {
                displayProbe = Task { [weak self] in
                    while !Task.isCancelled {
                        guard let self, self.media == .relayed else { return }
                        if self.videoSink.readyForDisplay {
                            self.frameReady(.relayed)
                            return
                        }
                        try? await Task.sleep(for: .milliseconds(16))
                    }
                }
            }
            countFrame()
        case .hostEvent(let e):
            handleHostEvent(e)
        case .bye(let reason):
            phase = .failed(reason ?? "Your Mac ended the session.")
            allowAutomaticConnect = false
            teardown()
        case .relayAccess(let access):
            host.relayURL = access.baseURL
            host.relayHostId = access.hostId
            host.relayTicket = access.ticket
            identity.update(host)
        case .answer, .startStream, .startGlance, .frameAck, .input, .requestKeyframe:
            break
        }
    }

    private func decodeJPEG(_ data: Data) {
        jpegBusy = true
        let token = attempt
        Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) {
                UIImage(data: data)?.preparingForDisplay()
            }.value
            guard let self, attempt == token, media == .glance else { return }
            sendSession(.frameAck)
            if let image {
                glanceImage = image
                frameReady(.glance)
                countFrame()
            }
            jpegBusy = false
            if let next = latestJPEG {
                latestJPEG = nil
                decodeJPEG(next)
            }
        }
    }

    private func checkDirectDeadline() {
        guard media == .none else { return }
        let limit = SessionPolicy.fallbackDelay(remote: route == "Relay" || route == "Cloudflare",
                                                hasOffer: receivedOffer, connected: directConnected)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - authenticatedAt.uptimeNanoseconds) / 1e9
        if elapsed >= limit { startGlance() }
        else { after(limit - elapsed) { $0.checkDirectDeadline() } }
    }

    /// A renderer has received its first image. This measures readiness, not physical scanout.
    func directFrameReady(for token: Int) {
        if token == attempt { frameReady(.live) }
    }

    private func frameReady(_ kind: Media) {
        guard secure != nil, phase != .streaming else { return }
        if kind == .live {
            guard peer != nil, videoTrack != nil, media == .none else { return }
            media = .live
        } else if media != kind { return }
        deadline?.cancel()
        retryNumber = 0
        policy.recovered()
        recovering = false
        if firstFrameMs == nil {
            firstFrameMs = Int((DispatchTime.now().uptimeNanoseconds - startedAt.uptimeNanoseconds) / 1_000_000)
        }
        hasStreamed = true
        phase = .streaming
    }

    /// No direct WebRTC path: stream the screen over this (tunneled/relayed) socket instead.
    /// H.264 by default (smooth, ~2.5 Mbps); JPEG glance frames if the user picks "Low data".
    private func startGlance() {
        guard secure != nil, media != .glance, media != .relayed else { return }
        if media == .live {
            // A lost direct channel may have swallowed a button-up or mic end.
            if voiceLive {
                voiceLive = false
                sendSession(.input(.voice(.end)))
            }
            motionTask?.cancel()
            motionTask = nil
            motion = MotionBatch()
        }
        phase = .negotiating
        peer?.close()
        peer = nil
        videoTrack = nil
        videoSink.reset()
        fallbackMs = Int((DispatchTime.now().uptimeNanoseconds - authenticatedAt.uptimeNanoseconds) / 1_000_000)
        media = activeLowData ? .glance : .relayed
        var request = activeLowData ? GlanceRequest() : .socketVideo
        request.displayId = selectedDisplay
        request.adaptive = !activeLowData && (UserDefaults.standard.object(forKey: "adaptiveRelay") as? Bool ?? true)
        sendSession(.startGlance(request))
        after(5) { $0.transportLost("The Mac did not send a usable screen. Check Screen Recording access.") }
    }

    private func countFrame() {
        framesThisSecond += 1
        let elapsed = Date().timeIntervalSince(fpsWindowStart)
        if elapsed >= 1 {
            fps = Int((Double(framesThisSecond) / elapsed).rounded())
            framesThisSecond = 0
            fpsWindowStart = Date()
        }
    }

    private func makePeer() -> ClientPeer {
        peer?.close()
        let p = ClientPeer()
        peer = p
        p.onSignal = { [weak self, weak p] message in
            guard let self, let p, self.peer === p else { return }
            self.sendSession(message)
        }
        p.onVideoTrack = { [weak self, weak p] track in
            guard let self, let p, self.peer === p else { return }
            self.videoTrack = track
        }
        p.onState = { [weak self, weak p] state in
            guard let self, let p, self.peer === p else { return }
            switch state {
            case .connected:
                self.directConnected = true
            case .failed:
                self.startGlance()
            default:
                break
            }
        }
        p.onHostEvent = { [weak self, weak p] event in
            guard let self, let p, self.peer === p else { return }
            self.handleHostEvent(event)
        }
        return p
    }

    private func handleHostEvent(_ e: HostEvent) {
        switch e {
        case .pong(let t):
            if let stamp = probeStamp, abs(t - stamp) < 0.0001 {
                probe?.cancel()
                probe = nil
                probeStamp = nil
            }
            lastPong = .now()
            roundTripMs = Int((Date().timeIntervalSince1970 - t) * 1000)
        case .notice(let n): notice = n
        case .cursor: break
        case .skydive(let st):
            if st.isWorking { motion = MotionBatch() }
            skydive = st
        case .voice(let v): voice = v
        }
    }

    private func sendSession(_ message: SessionMessage) {
        guard var s = secure, let wire = try? s.seal(message) else { return }
        secure = s
        channel?.send(wire)
    }

    // MARK: Input

    /// Uses the WebRTC data channel when there is one, otherwise the (tunneled) signaling channel.
    func send(_ event: InputEvent) {
        guard secure != nil else { return }
        if switchingDisplay || skydive?.isWorking == true {
            switch event {
            case .pointerMove, .pointerButton(_, true, _, _), .scroll, .key, .text: return
            default: break
            }
        }
        switch event {
        case .pointerMove, .scroll:
            guard phase == .streaming else { return }
            motion.append(event).forEach(transmit)
            guard motionTask == nil else { return }
            let interval = 1.0 / Double(max(60, UIScreen.main.maximumFramesPerSecond))
            motionTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { return }
                motionTask = nil
                motion.flush().forEach(transmit)
            }
        case .action(.stopAgent), .skydive(.stop):
            motion = MotionBatch()
            transmit(event)
        default:
            motion.append(event).forEach(transmit)
        }
    }

    private func transmit(_ event: InputEvent) {
        if let peer, peer.isControlOpen {
            peer.send(event)
        } else {
            sendSession(.input(event))
        }
    }

    func resumeAfterSignIn() {
        if phase == .idle { connect() }
    }

    func dismissNotice() { notice = nil }

    // MARK: Voice

    func beginVoice() {
        guard phase == .streaming else { return }
        voiceLive = true
        voiceSeq = 0
        send(.voice(.begin(sampleRate: VoiceStreamer.sampleRate)))
    }

    func sendVoice(_ pcm: Data) {
        guard voiceLive else { return }
        voiceSeq += 1
        send(.voice(.chunk(seq: voiceSeq, pcm: pcm)))
    }

    func endVoice() {
        guard voiceLive else { return }
        voiceLive = false
        send(.voice(.end))
    }

    private func startPings() {
        pingTimer?.invalidate()
        lastPong = .now()
        let token = attempt
        pingTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.attempt == token, self.secure != nil else { return }
                if UIApplication.shared.applicationState != .active {
                    self.lastPong = .now()
                    return
                }
                if DispatchTime.now().uptimeNanoseconds - self.lastPong.uptimeNanoseconds > 9_000_000_000 {
                    self.transportLost("Your Mac stopped responding.")
                    return
                }
                self.send(.ping(sentAt: Date().timeIntervalSince1970))
            }
        }
    }
}
