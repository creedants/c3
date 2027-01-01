// Compile with the app's HostConnection and OtoniCore messages. These stand-ins
// exercise lifecycle timing and dispatch only, never cryptography or real media.
import Foundation

protocol ObservableObject {}
@propertyWrapper struct Published<T> { var wrappedValue: T }
struct RTCVideoTrack {}
struct UIImage {
    init?(data: Data) {}
    func preparingForDisplay() -> UIImage? { self }
}
struct UIApplication {
    static let shared = UIApplication()
    enum State { case active }
    var applicationState = State.active
}
struct UIScreen {
    static let main = UIScreen()
    var maximumFramesPerSecond = 60
}
class VideoSink {
    var onNeedsKeyframe: (() -> Void)?
    var readyForDisplay = true
    var size = CGSize.zero
    func reset() {}
    func enqueue(_ chunk: VideoChunk) -> Bool { true }
}
struct PairedHost {
    var id = "mac", name = "mac", publicKey = Data(), port: UInt16 = 7420, addresses = ["local"]
    var tunnelURL: String?, relayURL: String?, relayHostId: String?, relayTicket: String?, pendingInviteId: String?,
        pendingToken: Data?
}
class ClientIdentity {
    var hosts: [PairedHost] = []
    let deviceId = "id", deviceName = "device", privateKey = Data()
    func update(_ h: PairedHost) {}
}
enum Relay { static func connectURL(base: URL, hostId: String) -> URL? { base } }
class WebSocketChannel {
    static var opened = [WebSocketChannel]()
    enum State {
        case ready, connecting
        case closed(String?)
    }
    var onState: ((State) -> Void)?, onMessage: ((WireMessage) -> Void)?
    init(host: String, port: UInt16, queue: DispatchQueue) {}
    init(bonjourServiceName: String, queue: DispatchQueue) {}
    init(url: URL, queue: DispatchQueue, relayTicket: String? = nil) {}
    func start() { Self.opened.append(self) }
    func close() {}
    func send(_ message: WireMessage) {}
}
struct SecureChannel {
    static var sent = [SessionMessage]()
    static var next = SessionMessage.frameAck
    mutating func seal(_ msg: SessionMessage) throws -> WireMessage {
        Self.sent.append(msg)
        return .auth(.init(proof: Data()))
    }
    mutating func open(_ m: WireMessage.Sealed) throws -> SessionMessage { Self.next }
}
class ClientHandshake {
    struct Pairing {
        let inviteId: String
        let token: Data
    }
    init(
        deviceId: String, deviceName: String, privateKey: Data, hostId: String, hostPublicKey: Data, pairing: Pairing?
    ) {}
    enum Step {
        case established(String, String, SecureChannel)
        case send(WireMessage)
        case fail(WireMessage.Rejected)
    }
    func hello() -> WireMessage { .auth(.init(proof: Data())) }
    func handle(_ m: WireMessage) -> [Step] {
        if case .rejected(let r) = m { return [.fail(r)] }
        return [.established("mac", "mac", SecureChannel())]
    }
}
class ClientPeer {
    enum State { case connected, failed, other }
    var isControlOpen = false
    var onSignal: ((SessionMessage) -> Void)?, onVideoTrack: ((RTCVideoTrack) -> Void)?, onState: ((State) -> Void)?,
        onHostEvent: ((HostEvent) -> Void)?
    func handleOffer(_ offer: SessionDescription) async throws {}
    func addCandidate(_ c: IceCandidate) {}
    func send(_ event: InputEvent) {}
    func close() {}
}
struct VoiceStreamer { static let sampleRate = 16000 }
@main struct Run {
    @MainActor static func main() async throws {
        let saved = HostConnection(host: PairedHost(), identity: ClientIdentity())
        saved.connect()
        // No callbacks at all, as when every socket is waiting for a route.
        let waiting = WebSocketChannel.opened.last!
        try await Task.sleep(for: .milliseconds(4400))
        precondition(saved.retryNumber == 1 && WebSocketChannel.opened.last !== waiting)
        let recovered = WebSocketChannel.opened.last!
        recovered.onState?(.ready)
        recovered.onMessage?(.auth(.init(proof: Data())))
        precondition(saved.phase == .negotiating)
        saved.disconnect()
        print("Silent initial route timeout recovered on a fresh socket")
        saved.connect()
        for i in 1...3 {
            let routes = Array(WebSocketChannel.opened.suffix(2))
            for route in routes { route.onState?(.closed(nil)) }
            if i < 3 {
                precondition(saved.retryNumber == i && saved.phase == .connecting)
                try await Task.sleep(for: .milliseconds(i == 1 ? 250 : 600))
                precondition(WebSocketChannel.opened.last !== routes.last)
            } else {
                precondition(!saved.isActive && saved.allowAutomaticConnect)
            }
        }
        saved.connect()
        WebSocketChannel.opened.suffix(2).forEach { $0.onState?(.closed(nil)) }
        saved.disconnect()
        let count = WebSocketChannel.opened.count
        try await Task.sleep(for: .milliseconds(250))
        precondition(WebSocketChannel.opened.count == count && saved.phase == .idle)
        var invite = PairedHost()
        invite.pendingInviteId = "pending"
        let fresh = HostConnection(host: invite, identity: ClientIdentity())
        fresh.connect()
        WebSocketChannel.opened.suffix(2).forEach { $0.onState?(.closed(nil)) }
        precondition(!fresh.isActive && !fresh.allowAutomaticConnect)
        WebSocketChannel.opened.removeAll()
        print("Saved Mac initial retries, retry limit, cancellation and pending pairing passed")
        let c = HostConnection(host: PairedHost(), identity: ClientIdentity())
        c.connect()
        let ch = WebSocketChannel.opened.first!
        ch.onState?(.ready)
        ch.onMessage?(.auth(.init(proof: Data())))
        precondition(c.phase == .negotiating)
        try await Task.sleep(for: .milliseconds(850))
        precondition(c.media == .relayed)
        print("Silent negotiation fallback (ms)", c.fallbackMs!)
        SecureChannel.next = .video(
            .init(seq: 1, data: Data(), keyframe: true, parameterSets: nil, width: 1, height: 1, ptsMicros: 1))
        ch.onMessage?(.sealed(.init(seq: 1, box: Data())))
        try await Task.sleep(for: .milliseconds(40))
        precondition(c.phase == .streaming)
        let screen = DisplayInfo(id: 7, name: "Desk", widthPoints: 100, heightPoints: 100, isMain: false)
        var info = HostInfo(hostName: "Mac", displays: [screen], chatGPTInstalled: false,
                            permissions: .init(screenRecording: true, accessibility: true))
        info.supportsDisplaySelection = true
        info.supportsLiveSwitch = true
        info.supportsCamera = true
        func receive(_ message: SessionMessage) {
            SecureChannel.next = message
            ch.onMessage?(.sealed(.init(seq: 2, box: Data())))
        }
        receive(.hostInfo(info))
        c.desktop(.speakers(true))
        precondition(!c.speakers) // earlier hosts cannot decode new commands
        info.supportsDesktopTools = true
        receive(.hostInfo(info))
        var played = 0
        c.playSamples = { played += $0.count }
        c.desktop(.speakers(true))
        receive(.desktop(.samples(Data([1]))))
        receive(.desktop(.samples(Data([0, 1]))))
        precondition(played == 2 && SecureChannel.sent.last == .desktop(.played))
        c.desktop(.speakers(false))
        receive(.desktop(.samples(Data([0, 1]))))
        precondition(played == 2)
        receive(.desktop(.focus(x: -1, y: 1)))
        precondition(c.focusPoint == nil)
        receive(.desktop(.focus(x: 0.2, y: 0.4)))
        precondition(c.focusPoint == CGPoint(x: 0.2, y: 0.4))
        c.focusWindow(x: 0.2, y: 0.3)
        precondition(SecureChannel.sent.last == .desktop(.speakers(false)))
        c.cycleApp(focus: false)
        precondition(SecureChannel.sent.last == .input(.key(key: .named(.tab), modifiers: [.command])))
        info.supportsAppCycle = true
        info.supportsWindowFocus = true
        receive(.hostInfo(info))
        c.focusWindow(x: 0.2, y: 0.3)
        guard case .desktop(.windowAt(let token, _, _)) = SecureChannel.sent.last else { fatalError() }
        let region = CGRect(x: 0.1, y: 0.2, width: 0.4, height: 0.5)
        receive(.desktop(.windowBounds(token: UUID(), rect: WindowRegion(region))))
        precondition(c.focusedWindow == nil)
        receive(.desktop(.windowBounds(token: token, rect: WindowRegion(region))))
        precondition(c.focusedWindow == region)
        c.cycleApp(focus: true)
        guard case .desktop(.cycleApp(let first?, false)) = SecureChannel.sent.last else { fatalError() }
        precondition(c.focusedWindow == nil)
        c.cycleApp(focus: true)
        guard case .desktop(.cycleApp(let second?, false)) = SecureChannel.sent.last else { fatalError() }
        receive(.desktop(.windowBounds(token: first, rect: WindowRegion(region))))
        precondition(c.focusedWindow == nil && first != second)
        receive(.desktop(.windowBounds(token: second, rect: WindowRegion(region))))
        precondition(c.focusedWindow == region)
        c.cycleApp(focus: false, sameApp: true)
        precondition(SecureChannel.sent.last == .desktop(.cycleApp(focus: nil, sameApp: true)))
        c.focusWindow(x: 0.2, y: 0.3)
        guard case .desktop(.windowAt(let current, _, _)) = SecureChannel.sent.last else { fatalError() }
        receive(.desktop(.windowBounds(token: current, rect: WindowRegion(region))))
        print("Command Tab fallback, repeated taps, stale focus and same-app cycling passed")
        let attempt = c.attempt
        receive(.desktop(.ready(screen.id)))
        receive(.desktop(.windowBounds(token: current, rect: WindowRegion(region))))
        precondition(c.focusedWindow == nil)
        print("Window focus capability, selection, display switch and stale responses passed")
        precondition(c.switchingDisplay && c.attempt == attempt && SecureChannel.sent.last == .selectDisplay(id: 7))
        receive(.displaySelected(id: 7))
        precondition(!c.switchingDisplay && c.phase == .streaming)
        c.sendCamera(Data([1]))
        c.sendCamera(Data([2]))
        precondition(SecureChannel.sent.last == .camera(jpeg: Data([1])))
        receive(.cameraAck)
        c.sendCamera(Data([3]))
        precondition(SecureChannel.sent.last == .camera(jpeg: Data([3])))
        c.sendCamera(nil)
        precondition(SecureChannel.sent.last == .camera(jpeg: nil))
        print("Display switch retained session and camera respected backpressure")
        let main = DisplayInfo(id: 1, name: "Main", widthPoints: 1470, heightPoints: 956, isMain: true)
        info.supportsLauncher = true
        info.supportsDuoApps = true
        info.supportsAdaptiveDisplay = true
        info.displays = [main, screen]
        receive(.hostInfo(info))
        precondition(c.onDuo)
        let app = UUID()
        c.desktop(.bringFront)
        precondition(SecureChannel.sent.last == .desktop(.bringFront))
        c.desktop(.launcher)
        precondition(c.appChoices == nil && c.appIcons.isEmpty)
        receive(.desktop(.appIcons([app: Data([1])])))
        precondition(c.appIcons[app] == Data([1]))
        c.desktop(.duoApps)
        receive(.desktop(.appChoices([app: "Example"])))
        precondition(c.appChoices?[app] == "Example")
        info.supportsWindowActions = true
        receive(.hostInfo(info))
        receive(.desktop(.appChoices([app: "▣ Test · 1"])))
        c.windowAction(app, close: false)
        guard case .desktop(.windowAction(_, false, let action)) = SecureChannel.sent.last else { fatalError() }
        receive(.desktop(.windowReply(token: UUID(), error: nil)))
        precondition(c.pendingWindow == app && c.activeChoice == nil)
        receive(.desktop(.windowReply(token: action, error: nil)))
        precondition(c.pendingWindow == nil && c.activeChoice == app)
        c.windowAction(app, close: true)
        guard case .desktop(.windowAction(_, true, let close)) = SecureChannel.sent.last else { fatalError() }
        receive(.desktop(.windowReply(token: close, error: "Save prompt")))
        precondition(c.appChoices?[app] != nil && c.desktopError == "Save prompt")
        c.windowAction(app, close: true)
        guard case .desktop(.windowAction(_, true, let retry)) = SecureChannel.sent.last else { fatalError() }
        receive(.desktop(.windowReply(token: retry, error: nil)))
        precondition(c.appChoices?[app] == nil && c.desktopError == nil)
        print("Window confirmation, stale replies, save prompt and close passed")
        c.desktop(.openOnDuo(app))
        precondition(SecureChannel.sent.last == .desktop(.openOnDuo(app)))
        for (w, h) in [(952, 1440), (1440, 952), (1440, 640)] {
            c.desktop(.extend(width: w, height: h))
            info.displays[1].widthPoints = w
            info.displays[1].heightPoints = h
            receive(.hostInfo(info))
            receive(.desktop(.ready(screen.id)))
            precondition(c.switchingDisplay && SecureChannel.sent.last == .selectDisplay(id: screen.id))
            receive(.displaySelected(id: screen.id))
            precondition(c.onDuo && !c.switchingDisplay && c.attempt == attempt)
        }
        let grok = CGRect(x: 0, y: 33, width: 1470, height: 923)
        precondition(WindowFocus.matches(grok, expected: grok))
        precondition(!WindowFocus.matches(CGRect(x: 0, y: 33, width: 1470, height: 32), expected: grok))
        receive(.desktop(.appChoices([app: "▣ Test · 1"])))
        c.windowAction(app, close: false)
        guard case .desktop(.windowAction(_, false, let fallback)) = SecureChannel.sent.last else { fatalError() }
        receive(.desktop(.windowReply(token: UUID(), error: "Failed", focusOnMac: true)))
        precondition(c.onDuo && !c.switchingDisplay)
        receive(.desktop(.windowReply(token: fallback, error: "Failed", focusOnMac: true)))
        precondition(c.switchingDisplay && SecureChannel.sent.last == .selectDisplay(id: main.id))
        receive(.displaySelected(id: screen.id))
        precondition(c.switchingDisplay)
        receive(.displaySelected(id: main.id))
        precondition(c.showingMacWindow && SecureChannel.sent.suffix(2).first == .desktop(.frontWindow(token: fallback)))
        receive(.desktop(.windowBounds(token: fallback, rect: WindowRegion(CGRect(x: 0, y: 0, width: 1, height: 1)))))
        precondition(c.focusedWindow?.width == 1)
        c.clearWindow()
        precondition(!c.onDuo && c.selectedDisplay == nil && c.phase == .streaming)
        c.desktop(.launcher)
        precondition(c.appIcons.isEmpty && c.appChoices == nil)
        receive(.desktop(.appChoices([app: "Main app"])))
        precondition(c.appChoices?[app] == "Main app")
        print("Duo app choice, portrait, landscape, half fold and return to main passed")
        let oldHandler = ch.onMessage
        ch.onState?(.closed(nil))
        precondition(c.retryNumber == 1)
        try await Task.sleep(for: .milliseconds(250))
        let next = WebSocketChannel.opened.last!
        precondition(next !== ch && c.phase == .connecting)
        next.onState?(.ready)
        oldHandler?(.rejected(.init(reason: .badProof)))
        precondition(c.phase == .authenticating)
        next.onMessage?(.rejected(.init(reason: .unpaired)))
        c.checkPath()
        precondition(!c.allowAutomaticConnect && !c.isActive)
        c.connect()
        let third = WebSocketChannel.opened.last!
        third.onState?(.ready)
        third.onMessage?(.auth(.init(proof: Data())))
        third.onState?(.closed(nil))
        c.disconnect()
        c.checkPath()
        let n = WebSocketChannel.opened.count
        try await Task.sleep(for: .milliseconds(300))
        precondition(c.phase == .idle && WebSocketChannel.opened.count == n)
        print("Recovery, stale channel, authentication rejection and explicit disconnect passed")

        // Exercise repeated handoffs without a clock or network dependency for video.
        // Each new transport still waits for the production retry timer.
        let cycles = Int(ProcessInfo.processInfo.environment["OTONI_TEST_HANDOFFS"] ?? "1") ?? 1
        UserDefaults.standard.set(true, forKey: "lowDataScreen")
        defer { UserDefaults.standard.removeObject(forKey: "lowDataScreen") }
        c.connect()
        var route = WebSocketChannel.opened.last!
        for i in 0...max(0, cycles) {
            route.onState?(.ready)
            route.onMessage?(.auth(.init(proof: Data())))
            precondition(c.media == .glance)
            SecureChannel.next = .frame(.init(jpeg: Data([1]), width: 1, height: 1))
            route.onMessage?(.sealed(.init(seq: 1, box: Data())))
            let deadline = ContinuousClock.now + .seconds(1)
            while c.phase != .streaming && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            precondition(c.phase == .streaming && c.retryNumber == 0)
            if i == cycles { break }
            c.beginVoice()
            c.send(.pointerMove(x: 0.7, y: 0.4))
            route.onState?(.closed(nil))
            let sent = SecureChannel.sent.count
            let timeout = ContinuousClock.now + .seconds(1)
            while WebSocketChannel.opened.last === route && ContinuousClock.now < timeout {
                try await Task.sleep(for: .milliseconds(5))
            }
            precondition(WebSocketChannel.opened.last !== route)
            route = WebSocketChannel.opened.last!
            precondition(SecureChannel.sent.count == sent)
        }
        c.sendVoice(Data([1]))
        precondition(!SecureChannel.sent.contains { if case .input(.voice(.chunk)) = $0 { true } else { false } })
        c.disconnect()
        c.connect()
        let live = WebSocketChannel.opened.last!
        live.onState?(.ready)
        live.onMessage?(.auth(.init(proof: Data())))
        let original = c.attempt
        c.checkPath()
        guard case .input(.ping(let stamp)) = SecureChannel.sent.last else { fatalError() }
        SecureChannel.next = .hostEvent(.pong(sentAt: stamp))
        live.onMessage?(.sealed(.init(seq: 1, box: Data())))
        try await Task.sleep(for: .milliseconds(1650))
        precondition(c.attempt == original)
        c.checkPath()
        SecureChannel.next = .hostEvent(.pong(sentAt: stamp))
        live.onMessage?(.sealed(.init(seq: 2, box: Data())))
        try await Task.sleep(for: .milliseconds(1850))
        precondition(c.attempt != original && WebSocketChannel.opened.last !== live && c.retryNumber == 1)
        c.disconnect()
        print("Healthy path preserved, stale echo ignored and silent path replaced")
        print("Completed \(cycles) simulated handoffs without replaying motion or microphone data")
    }
}
