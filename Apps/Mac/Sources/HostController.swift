import AppKit
import Combine
import Foundation
import IOKit.pwr_mgt
import ServiceManagement
import OtoniCore

@MainActor
final class HostController: ObservableObject {
    /// Signaling port (OTONI_DEBUG_PORT overrides it in Debug builds, e.g. to run two hosts side by side).
    nonisolated static let port: UInt16 = {
        #if DEBUG
        if let p = ProcessInfo.processInfo.environment["OTONI_DEBUG_PORT"].flatMap(UInt16.init) { return p }
        #endif
        return OtoniConstants.defaultPort
    }()

    @Published private(set) var permissions = Permissions.current
    @Published private(set) var listenerStatus = "Starting…"
    @Published private(set) var pairedDevices: [HostIdentity.PairedDevice] = []
    @Published private(set) var cloudDevices: [CloudDeviceRecord] = []
    @Published private(set) var connectedDevice: String?
    @Published private(set) var connectedDeviceId: String?
    @Published private(set) var media: ClientSession.Media = .none
    @Published private(set) var invite: PairingInvite?
    @Published private(set) var addresses: [String] = []
    @Published var keepAwake: Bool = UserDefaults.standard.object(forKey: "keepAwake") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(keepAwake, forKey: "keepAwake")
            Perf.measure("updatePower()") { updatePower() }
        }
    }
    @Published var skydiveShortcut: String = UserDefaults.standard.string(forKey: "skydiveShortcut") ?? "" {
        didSet { UserDefaults.standard.set(skydiveShortcut, forKey: "skydiveShortcut") }
    }
    @Published var launchAtLogin: Bool = Perf.measure("SMAppService.status") { SMAppService.mainApp.status == .enabled } {
        didSet {
            guard launchAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("C3: launch at login failed: \(error)")
                // Show the real state instead of a switch that's on but did nothing.
                DispatchQueue.main.async { self.launchAtLogin = SMAppService.mainApp.status == .enabled }
            }
        }
    }

    var iCloudStatus: String { Perf.measure("iCloudStatus") { iCloudStatusImpl } }
    private var iCloudStatusImpl: String {
        if !CloudDirectory.isEnabled { return "Off in this build. Pair with a QR code instead." }
        if !CloudDirectory.isSignedIn { return "Sign in to iCloud in System Settings to connect automatically." }
        return "On. iPhones signed in to your Apple ID find this Mac automatically."
    }


    // MARK: Skydive + voice

    @Published private(set) var skydiveState = SkydiveState(installed: SkydiveBridge.isInstalled)
    @Published private(set) var voiceStatus = VoiceStatus(available: VirtualMicrophone.isSupported, active: false)
    /// The virtual microphone has worked at least once on this Mac (permission granted).
    @Published private(set) var voiceReady = UserDefaults.standard.bool(forKey: "voiceVerified")
    var skydiveInstalled: Bool { Perf.measure("skydiveInstalled") { SkydiveBridge.isInstalled } }
    let skydive = SkydiveBridge()
    let microphone = VirtualMicrophone()
    @Published private(set) var voiceCheck = false

    /// Creates "C3 Microphone" once so macOS asks for System Audio Recording, then removes it again.
    func setUpVoice() {
        guard !voiceCheck, !microphone.status.active else { return }
        voiceCheck = true
        microphone.activate()
    }

    let identity = HostIdentity()
    let tunnel = TunnelManager(localPort: HostController.port)
    let relay = RelayClient()
    private var relayObserver: AnyCancellable?
    private let injector = InputInjector()
    private lazy var server = SignalingServer(port: HostController.port, serviceName: identity.hostId)
    private var sessions: [UUID: ClientSession] = [:]
    private var active: ClientSession?
    private let idleSleep = PowerAssertion()
    private let displaySleep = PowerAssertion()
    private var timers: [Timer] = []
    private var tunnelObserver: AnyCancellable?
    private var accountObserver: AnyCancellable?
    @Published private(set) var servicesRunning = false

    /// After any configured account check, starts listening for the phone,
    /// the relay connection and the Skydive watcher. Idempotent.
    func startServices() {
        guard !servicesRunning else { return }
        servicesRunning = true
        skydive.start()
        server.start()
        relay.start()
        if tunnel.enabled { tunnel.start() }
        publishToCloud()
        updatePower()
        NSLog("C3: account approved, services started")
    }

    /// Signed out or back on the waitlist: drop phones and stop listening.
    func stopServices() {
        guard servicesRunning else { return }
        servicesRunning = false
        disconnectAll()
        injector.endVoiceSession(reason: "signed out")
        updatePower()
        // Give the "bye" a moment to reach phones (relay phones included) before closing the transports.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
            guard !servicesRunning else { return }
            server.stop()
            relay.stop()
            tunnel.stop()
            skydive.stop()
        }
        NSLog("C3: account not approved, services stopped")
    }

    init() {
        Perf.startWatchdog()
        Perf.log("HostController.init begin")
        Perf.measure("restoreAfterCrash") { VirtualMicrophone.restoreAfterCrash() }
        injector.skydive = skydive
        injector.microphone = microphone
        skydive.activateMicrophone = { [microphone] in microphone.activate() }
        injector.onVoicePaused = { [weak self] message in
            DispatchQueue.main.async {
                guard let self else { return }
                self.active?.sendHostEvent(.voice(VoiceStatus(available: true, active: false, message: message)))
            }
        }
        skydive.speakText = { [microphone] in microphone.speak($0) }
        skydive.onState = { [weak self] state in
            guard let self else { return }
            self.skydiveState = state
            self.active?.sendHostEvent(.skydive(state))
        }
        skydive.onNotice = { [weak self] in self?.active?.sendHostEvent(.notice($0)) }
        microphone.onStatus = { [weak self] status in
            guard let self else { return }
            self.voiceStatus = status
            if status.active, !self.voiceReady {
                self.voiceReady = true
                UserDefaults.standard.set(true, forKey: "voiceVerified")
            }
            if self.voiceCheck {
                self.voiceCheck = false
                if status.active, self.active == nil { self.microphone.deactivate() }
            }
            self.active?.sendHostEvent(.voice(status))
        }
        // Services start only once the account is approved (see startServices()).
        refresh()
        Perf.measure("refreshDevices()") { refreshDevices() }
        identity.onDevicesChanged = { [weak self] in self?.refreshDevices() }
        CloudDirectory.shared.observe { [weak self] in Task { @MainActor in self?.refreshDevices() } }

        server.onState = { [weak self] in self?.listenerStatus = $0 }
        server.onConnection = { [weak self] in self?.accept($0) }


        relay.onChannel = { [weak self] in self?.accept($0) }
        relayObserver = relay.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }


        tunnel.onURLChange = { [weak self] _ in self?.publishToCloud() }
        tunnelObserver = tunnel.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }


        updatePower()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPermissions() }
        }
        timers.append(Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPermissions(); self?.refreshAlerts() }
        })
        // Addresses change when you switch networks; keep iCloud current. Also keep the pairing QR fresh.
        timers.append(Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.servicesRunning else { return }
                self.publishToCloud()
                if self.invite != nil, Date().timeIntervalSince(self.inviteCreatedAt) > OtoniConstants.pairingInviteLifetime - 90 {
                    self.createInvite()
                }
            }
        })
        // Quitting (menu, ⌘Q, logout, SIGTERM): give the Mac its real mic back and end Skydive's session now.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdownForQuit() }
        }
        accountObserver = AccountStore.shared.$state.sink { [weak self] state in
            guard let self else { return }
            if case .approved = state { self.startServices() } else if case .checking = state { } else { self.stopServices() }
        }

        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["OTONI_DEBUG_LOG_SKYDIVE"] != nil {
            let prev = skydive.onState
            skydive.onState = { s in
                print("SKYDIVE running=\(s.running) launcher=\(s.launcherVisible) input=\(s.input.debugDescription) buttons=\(s.buttons) lines=\(s.lines)")
                fflush(stdout)
                prev?(s)
            }
            let prevMic = microphone.onStatus
            microphone.onStatus = { st in
                print("VOICE \(st) defaultInput=\(CoreAudio.defaultInputDevice().flatMap(CoreAudio.uid(of:)) ?? "nil")")
                fflush(stdout)
                prevMic?(st)
            }
        }
        // OTONI_DEBUG_SKYDIVE_SEND="text": type it into Skydive and submit, as if from the phone.
        if let text = env["OTONI_DEBUG_SKYDIVE_SEND"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.injector.handle(.skydive(.send(text: text, submit: true))) }
        }
        // OTONI_DEBUG_VOICE_FILE=/path.pcm (16 kHz mono s16le): play it into C3 Microphone, as if spoken on the phone.
        if let path = env["OTONI_DEBUG_VOICE_FILE"], let pcm = FileManager.default.contents(atPath: path) {
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [injector] in
                injector.handle(.voice(.begin(sampleRate: 16_000)))
                // Wait until Skydive is actually listening (can take ~8 s).
                for _ in 0..<60 where !(self.skydive.currentState.isListening) { Thread.sleep(forTimeInterval: 0.2) }
                Thread.sleep(forTimeInterval: 0.5)
                var seq = 0
                for start in stride(from: 0, to: pcm.count, by: 1280) {
                    seq += 1
                    injector.handle(.voice(.chunk(seq: seq, pcm: pcm.subdata(in: start..<min(start + 1280, pcm.count)))))
                    Thread.sleep(forTimeInterval: 0.04)
                }
                injector.handle(.voice(.end))
                print("VOICE file played (\(pcm.count / 32000)s)"); fflush(stdout)
                Thread.sleep(forTimeInterval: Double(env["OTONI_DEBUG_VOICE_WAIT"] ?? "15") ?? 15)
                injector.handle(.skydive(.stop))
                injector.endVoiceSession()
                Thread.sleep(forTimeInterval: 1)
                print("VOICE test done; default input now \(CoreAudio.defaultInputDevice().flatMap(CoreAudio.uid(of:)) ?? "nil")"); fflush(stdout)
            }
        }
        // For automated testing: OTONI_DEBUG_INVITE_PATH=/path makes the host write a fresh pairing link there.
        // OTONI_DEBUG_TUNNEL_ONLY=1 leaves only the tunnel URL in it, to test the remote path.
        if let path = ProcessInfo.processInfo.environment["OTONI_DEBUG_INVITE_PATH"] {
            Task {
                let tunnelOnly = ProcessInfo.processInfo.environment["OTONI_DEBUG_TUNNEL_ONLY"] != nil
                if tunnelOnly { while tunnel.url == nil { try? await Task.sleep(for: .milliseconds(300)) } }
                let addrs = tunnelOnly ? [] : ["127.0.0.1"] + (await NetworkAddresses.pairingAddresses())
                let inv = identity.makeInvite(port: HostController.port, addresses: addrs, tunnelURL: tunnel.url?.absoluteString)
                invite = inv
                try? PrivateFile.write(Data(inv.url.absoluteString.utf8), to: path)
            }
        }
        #endif
    }

    // MARK: Pairing

    private var inviteCreatedAt = Date.distantPast

    /// A fresh pairing code. Older codes stop working, so only the QR on screen can pair.
    func createInvite() {
        Task {
            let addrs = await NetworkAddresses.pairingAddresses()
            identity.cancelInvites()
            inviteCreatedAt = Date()
            invite = identity.makeInvite(port: HostController.port, addresses: addrs, tunnelURL: tunnel.url?.absoluteString)
        }
    }

    func cancelInvite() {
        identity.cancelInvites()
        invite = nil
    }

    /// Runs synchronously while the app quits.
    private func shutdownForQuit() {
        injector.shutdownNow()
        microphone.shutdownNow()
        skydive.stopNowIfOurs()
        idleSleep.release()
        displaySleep.release()
    }

    func unpair(_ id: String) {
        identity.remove(id)
        relay.revoke(id)
        refreshDevices()
        for s in sessions.values where s.deviceId == id { s.disconnect(reason: "This device was removed on the Mac.") }
    }

    func disconnectAll() {
        for s in sessions.values { s.disconnect(reason: "Disconnected from the Mac.") }
    }

    private func refreshDevices() {
        pairedDevices = identity.devices.values.sorted { $0.pairedAt > $1.pairedAt }
        cloudDevices = identity.cloudDevices
    }

    /// Tell my other devices (same Apple ID) how to reach this Mac right now.
    private func publishToCloud() {
        guard servicesRunning else { return } // signed out / waitlisted: don't advertise this Mac
        Task {
            let addrs = await NetworkAddresses.pairingAddresses()
            addresses = addrs
            guard CloudDirectory.isEnabled else { return }
            Perf.log("publishToCloud: publishing")
            // Relay tickets for my other iCloud devices, so a phone can connect from anywhere without ever pairing on the LAN.
            var tickets: [String: String] = [:]
            if relay.isConfigured {
                for d in identity.cloudDevices { tickets[d.deviceId] = relay.ticket(for: d.deviceId) }
            }
            Perf.measure("CloudDirectory.publish") { CloudDirectory.shared.publish(CloudHostRecord(
                hostId: identity.hostId, name: identity.hostName, publicKey: identity.privateKey.publicKey.rawRepresentation,
                port: HostController.port, addresses: addrs, tunnelURL: tunnel.url?.absoluteString,
                relayURL: relay.isConfigured ? relay.baseURL : nil, relayHostId: relay.isConfigured ? relay.hostId : nil,
                relayTickets: tickets.isEmpty ? nil : tickets
            )) }
        }
    }

    // MARK: Sessions

    private func accept(_ channel: SignalingChannel) {
        let s = ClientSession(channel: channel, identity: identity, injector: injector) { [weak self] in
            self?.hostInfo() ?? HostInfo(hostName: "Mac", displays: [], chatGPTInstalled: false, permissions: Permissions.current)
        }
        sessions[s.id] = s
        s.onAuthenticated = { [weak self] s in
            guard let self else { return }
            // One controller at a time. The newest connection wins (e.g. phone reconnecting after a network switch).
            // Through the relay, the device must be the one whose ticket the relay checked.
            if let relayed = s.channel as? RelayChannel, let expected = relayed.deviceId, expected != s.deviceId {
                s.disconnect(reason: "This connection isn't for this device.")
                return
            }
            if let old = self.active, old.id != s.id {
                old.disconnect(reason: "Another device connected.")
                self.injector.endVoiceSession(reason: "controller changed")
            }
            self.active = s
            if let id = s.deviceId { self.identity.markSeen(id) }
            if let inv = self.invite, self.identity.inviteToken(id: inv.inviteId) == nil { self.invite = nil }
            s.sendHostEvent(.skydive(self.skydive.currentState))
            if let id = s.deviceId, let access = self.relay.access(for: id) { s.sendMessage(.relayAccess(access)) }
            s.sendHostEvent(.voice(self.microphone.status))
            self.refresh()
        }
        s.onHandshakeFailed = { [weak self] s in self?.server.recordFailure(key: s.channel.peerKey) }
        s.onChange = { [weak self] _ in self?.refresh() }
        s.onClosed = { [weak self] s in
            guard let self else { return }
            self.sessions[s.id] = nil
            if self.active?.id == s.id {
                self.active = nil
                self.injector.endVoiceSession()
            }
            self.refresh()
        }
        s.start()
    }

    private func refresh() {
        skydive.setReadsReplies(active != nil || ProcessInfo.processInfo.environment["OTONI_DEBUG_LOG_SKYDIVE"] != nil)
        connectedDevice = active?.deviceName
        connectedDeviceId = active?.deviceId
        media = active?.media ?? .none
        updatePower()
    }

    private var profile = "General"
    private var alerts: [String] = []
    private var dialogID: String?

    // No titles, dialog contents, screenshots or process IDs leave the host.
    private func refreshAlerts() {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/c3-alerts")
        let push = FileManager.default.fileExists(atPath: root.appendingPathComponent("watch").path)
        guard servicesRunning, active != nil || push else { alerts = []; dialogID = nil; return }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let visible = windows.contains { item in
            guard let pid = item[kCGWindowOwnerPID as String] as? pid_t,
                  let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                  ["com.apple.SecurityAgent", "com.apple.UserNotificationCenter", "com.apple.CoreServicesUIAgent"].contains(bundle),
                  let bounds = item[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
            return (bounds["Width"] ?? 0) >= 150 && (bounds["Height"] ?? 0) >= 70
        }
        if visible != (dialogID != nil) {
            dialogID = visible ? "permission:" + UUID().uuidString : nil
        }
        if push {
            let flag = root.appendingPathComponent("dialog")
            if let dialogID {
                if (try? String(contentsOf: flag, encoding: .utf8)) != dialogID {
                    try? Data(dialogID.utf8).write(to: flag, options: .atomic)
                }
            } else { try? FileManager.default.removeItem(at: flag) }
        }
        var next = [dialogID].compactMap { $0 }
        for kind in ["waiting", "failed", "done"] {
            let url = root.appendingPathComponent(kind)
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == 36,
                  let modified = values.contentModificationDate, Date().timeIntervalSince(modified) < 3600,
                  let raw = try? String(contentsOf: url, encoding: .utf8), let id = UUID(uuidString: raw) else { continue }
            next.append(kind + ":" + id.uuidString)
        }
        let name = NSWorkspace.shared.frontmostApplication?.localizedName?.lowercased() ?? ""
        let current = ["T3 Code", "Finder", "Terminal", "Browser", "Editor"].first { category in
            let names: [String]
            switch category {
            case "T3 Code": names = ["t3 code", "t3code"]
            case "Finder": names = ["finder"]
            case "Terminal": names = ["terminal", "ghostty", "iterm", "warp", "kitty", "alacritty"]
            case "Browser": names = ["chrome", "safari", "firefox", "brave", "arc", "edge", "zen"]
            default: names = ["visual studio code", "cursor", "zed", "xcode"]
            }
            return names.contains { name.contains($0) }
        } ?? "General"
        if next != alerts || current != profile {
            profile = current
            alerts = next
            active?.sendMessage(.hostInfo(hostInfo()))
        }
    }

    private func hostInfo() -> HostInfo {
        let displays = NSScreen.screens.compactMap { screen -> DisplayInfo? in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
            return DisplayInfo(id: id, name: screen.localizedName, widthPoints: Int(screen.frame.width),
                               heightPoints: Int(screen.frame.height), isMain: id == CGMainDisplayID())
        }
        let chatGPT = OtoniConstants.chatGPTBundleIDs.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first != nil
        var info = HostInfo(hostName: identity.hostName, displays: displays, chatGPTInstalled: chatGPT, permissions: Permissions.current)
        info.supportsDisplaySelection = true
        info.supportsLiveSwitch = true
        info.supportsCamera = true
        info.supportsDesktopTools = true
        info.supportsWindowFocus = true
        info.supportsAppCycle = true
        info.supportsAppScrub = true
        info.supportsWindowActions = true
        info.supportsLauncher = true
        info.actionProfile = profile
        info.supportsDuoApps = true
        info.supportsAdaptiveDisplay = true
        info.supportsFrontWindow = true
        info.attention = alerts
        return info
    }

    // MARK: Power

    /// Keep the Mac reachable (no idle sleep) and keep the display on while streaming,
    /// otherwise the screen locks and capture shows the lock screen.
    private func updatePower() {
        if keepAwake, servicesRunning {
            idleSleep.hold(kIOPMAssertionTypePreventUserIdleSystemSleep as String, reason: "C3: reachable from your phone")
        } else {
            idleSleep.release()
        }
        if media != .none {
            displaySleep.hold(kIOPMAssertionTypePreventUserIdleDisplaySleep as String, reason: "C3: streaming to your phone")
        } else {
            displaySleep.release()
        }
    }

    /// Checking permission must never start a capture or issue a consent prompt.
    func refreshPermissions() {
        let now = Perf.measure("Permissions.current") { Permissions.current }
        guard now != permissions else { return }
        permissions = now
        active?.sendMessage(.hostInfo(hostInfo()))
    }

    func requestScreenRecording() {
        refreshPermissions()
        guard !permissions.screenRecording else { return }
        Permissions.requestScreenRecording()
        refreshPermissions()
    }

    func requestAccessibility() {
        refreshPermissions()
        guard !permissions.accessibility else { return }
        Permissions.requestAccessibility()
        refreshPermissions()
    }

    @Published private(set) var testingScreen = false
    @Published private(set) var screenTestResult = "Untested"

    func testScreenAccess() async {
        guard !testingScreen else { return }
        testingScreen = true
        defer { testingScreen = false }
        do {
            try await Permissions.testScreen()
            screenTestResult = "Passed"
        } catch {
            Permissions.captureFailed()
            let failure = error as NSError
            screenTestResult = "\(failure.domain) (\(failure.code))"
        }
        refreshPermissions()
    }

    var permissionReport: String {
        """
        \(ProcessInfo.processInfo.operatingSystemVersionString)
        Bundle: \(Bundle.main.bundleIdentifier ?? "unknown")
        Screen preflight: \(CGPreflightScreenCaptureAccess())
        Last screen test: \(screenTestResult)
        Accessibility: \(Permissions.accessibility)
        Post events: \(CGPreflightPostEventAccess())
        """
    }
}
