import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// MARK: - Signaling wire format
//
// Every WebSocket text frame on the signaling connection is one JSON-encoded `WireMessage`.
// Only the handshake travels in the clear. After `auth` succeeds, everything is a `sealed`
// message whose payload is a ChaCha20-Poly1305 encrypted `SessionMessage` (see `SecureChannel`).
//
//   client                                   host
//     | -- hello(deviceId, nonce, pairing?) -> |   pairing present => verify one-time token
//     | <- challenge(hostId, nonce, proof) --- |   proof = HMAC(K, "host" | cN | hN)
//     | -- auth(proof) ----------------------> |   proof = HMAC(K, "client" | cN | hN)
//     | <======== sealed(SessionMessage) =====> |   offer / answer / ICE / bye
//
// K is the long-term per-device key derived from X25519(hostKey, deviceKey). It never crosses the wire.

public enum WireMessage: Codable, Equatable, Sendable {
    case hello(Hello)
    case challenge(Challenge)
    case auth(Auth)
    case rejected(Rejected)
    case sealed(Sealed)

    public struct Hello: Codable, Equatable, Sendable {
        public var protocolVersion: Int
        public var deviceId: String
        public var deviceName: String
        public var nonce: Data
        /// Present only the first time a device connects, using a token from a `PairingInvite`.
        public var pairing: PairingRequest?

        public init(protocolVersion: Int = OtoniConstants.protocolVersion, deviceId: String, deviceName: String, nonce: Data, pairing: PairingRequest?) {
            self.protocolVersion = protocolVersion
            self.deviceId = deviceId
            self.deviceName = deviceName
            self.nonce = nonce
            self.pairing = pairing
        }
    }

    public struct PairingRequest: Codable, Equatable, Sendable {
        public var inviteId: String
        public var clientPublicKey: Data
        /// HMAC(inviteToken, clientPublicKey | deviceId)
        public var proof: Data

        public init(inviteId: String, clientPublicKey: Data, proof: Data) {
            self.inviteId = inviteId
            self.clientPublicKey = clientPublicKey
            self.proof = proof
        }
    }

    public struct Challenge: Codable, Equatable, Sendable {
        public var hostId: String
        public var hostName: String
        public var nonce: Data
        public var proof: Data

        public init(hostId: String, hostName: String, nonce: Data, proof: Data) {
            self.hostId = hostId
            self.hostName = hostName
            self.nonce = nonce
            self.proof = proof
        }
    }

    public struct Auth: Codable, Equatable, Sendable {
        public var proof: Data
        public init(proof: Data) { self.proof = proof }
    }

    public struct Rejected: Codable, Equatable, Sendable {
        public enum Reason: String, Codable, Sendable {
            case unpaired, badProof, inviteExpired, versionMismatch, busy, rateLimited, internalError
        }
        public var reason: Reason
        public var message: String?
        public init(reason: Reason, message: String? = nil) {
            self.reason = reason
            self.message = message
        }
    }

    public struct Sealed: Codable, Equatable, Sendable {
        public var seq: UInt64
        public var box: Data
        public init(seq: UInt64, box: Data) {
            self.seq = seq
            self.box = box
        }
    }
}

// MARK: - Session messages (inside `sealed`)

public enum SessionMessage: Codable, Equatable, Sendable {
    /// Host -> client once authenticated: what is being shared.
    case hostInfo(HostInfo)
    /// Client -> host: start (or restart) the media session. Host replies with `offer`.
    case startStream(StreamRequest)
    // Sent only after HostInfo advertises support.
    case selectDisplay(id: UInt32)
    case displaySelected(id: UInt32)
    case camera(jpeg: Data?)
    case cameraAck
    case offer(SessionDescription)
    case answer(SessionDescription)
    case ice(IceCandidate)
    case bye(reason: String?)

    // Glance mode: when no direct WebRTC path exists (e.g. phone on cellular, Mac behind strict NAT),
    // the host sends JPEG frames over this (tunneled) channel instead. One frame in flight; the client
    // acks each one, which gives natural flow control on slow links.
    case startGlance(GlanceRequest)
    case frame(GlanceFrame)
    /// H.264 access unit (screen video sent over the signaling socket, e.g. through the tunnel/relay).
    case video(VideoChunk)
    /// Client -> host: start the H.264 socket stream over from a keyframe.
    case requestKeyframe
    case frameAck
    /// Input and host events also travel here when the WebRTC data channel isn't available.
    case input(InputEvent)
    case hostEvent(HostEvent)
    /// Host -> client: how to reach this Mac through the relay from anywhere.
    case relayAccess(RelayAccess)
    case desktop(DesktopMessage)
}

/// Only sent after the authenticated host advertises desktop tools.
public enum DesktopMessage: Codable, Equatable, Sendable {
    case windowAction(id: UUID, close: Bool, token: UUID)
    case windowReply(token: UUID, error: String?, focusOnMac: Bool? = nil)
    case launcher
    case appIcons([UUID: Data])
    case bringFront
    case duoApps
    case appChoices([UUID: String])
    case openOnDuo(UUID)
    case frontWindow(token: UUID)
    case scrubApps(steps: Int, focus: UUID?)
    case workspaceMap(Bool)
    case workspaceAction(slot: Int, window: String?, move: Bool)
    case speakers(Bool)
    case samples(Data)
    case played
    case windowAt(token: UUID, x: Double, y: Double)
    case windowBounds(token: UUID, rect: WindowRegion?)
    case cycleApp(focus: UUID?, sameApp: Bool)
    case stopWindow
    case focusRequest
    case focus(x: Double, y: Double)
    case extend(width: Int, height: Int)
    case ready(UInt32)
    case unavailable(String)

    public static func displaySize(_ viewport: CGSize, readable: Bool = false) -> CGSize? {
        guard viewport.width.isFinite, viewport.height.isFinite,
              viewport.width >= 240, viewport.height >= 180 else { return nil }
        let scale = (readable ? 1080 : 1440) / max(viewport.width, viewport.height)
        func even(_ length: CGFloat) -> CGFloat { max(480, (length * scale / 2).rounded() * 2) }
        return CGSize(width: even(viewport.width), height: even(viewport.height))
    }
}

public struct GlanceRequest: Codable, Equatable, Sendable {
    public enum Codec: String, Codable, Sendable { case jpeg, h264 }
    public var maxLongEdge: Int
    public var maxFramesPerSecond: Double
    public var jpegQuality: Double
    /// Optional extensions. Old hosts ignore both fields.
    public var displayId: UInt32?
    public var adaptive: Bool?
    /// nil = jpeg (back-compat).
    public var codec: Codec?
    /// Frames allowed in flight before the host waits for acks (nil = 1).
    public var window: Int?
    /// H.264 target bitrate.
    public var bitrateKbps: Int?
    public init(maxLongEdge: Int = 1600, maxFramesPerSecond: Double = 4, jpegQuality: Double = 0.5,
                codec: Codec? = nil, window: Int? = nil, bitrateKbps: Int? = nil) {
        self.maxLongEdge = maxLongEdge
        self.maxFramesPerSecond = maxFramesPerSecond
        self.jpegQuality = jpegQuality
        self.codec = codec
        self.window = window
        self.bitrateKbps = bitrateKbps
    }

    /// Smooth screen over a relayed socket: H.264, 30 fps, 6 frames in flight.
    public static let socketVideo = GlanceRequest(maxLongEdge: 1600, maxFramesPerSecond: 30, codec: .h264, window: 6, bitrateKbps: 2500)
}

/// One H.264 access unit in AVCC form (4-byte length-prefixed NAL units).
public struct VideoChunk: Codable, Equatable, Sendable {
    public var seq: Int
    public var data: Data
    public var keyframe: Bool
    /// SPS and PPS (raw NAL units, no start codes), present on keyframes.
    public var parameterSets: [Data]?
    public var width: Int
    public var height: Int
    /// Presentation time in microseconds (host clock).
    public var ptsMicros: Int64
    public init(seq: Int, data: Data, keyframe: Bool, parameterSets: [Data]?, width: Int, height: Int, ptsMicros: Int64) {
        self.seq = seq
        self.data = data
        self.keyframe = keyframe
        self.parameterSets = parameterSets
        self.width = width
        self.height = height
        self.ptsMicros = ptsMicros
    }
}

public struct GlanceFrame: Codable, Equatable, Sendable {
    public var jpeg: Data
    public var width: Int
    public var height: Int
    public init(jpeg: Data, width: Int, height: Int) {
        self.jpeg = jpeg
        self.width = width
        self.height = height
    }
}

public struct WorkspaceWindow: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var slot: Int
    public var app: String
}

public struct HostInfo: Codable, Equatable, Sendable {
    public var hostName: String
    public var displays: [DisplayInfo]
    public var chatGPTInstalled: Bool
    public var permissions: HostPermissions
    public var supportsDisplaySelection: Bool?
    public var supportsLiveSwitch: Bool?
    public var supportsCamera: Bool?
    public var supportsDesktopTools: Bool?
    public var supportsWindowFocus: Bool?
    public var supportsAppCycle: Bool?
    public var keyboardPlatform: String?
    public var supportsAppScrub: Bool?
    public var supportsWindowActions: Bool?
    public var supportsLauncher: Bool?
    public var actionProfile: String?
    public var supportsDuoApps: Bool?
    public var supportsAdaptiveDisplay: Bool?
    public var supportsFrontWindow: Bool?
    public var attention: [String]?
    public var supportsWorkspaceMap: Bool?
    public var workspaceWindows: [WorkspaceWindow]?
    public var activeSlot: Int?
    public var slotWindows: [Int]?
    public var isOmarchy: Bool { keyboardPlatform == "omarchy" }

    public init(hostName: String, displays: [DisplayInfo], chatGPTInstalled: Bool, permissions: HostPermissions) {
        self.hostName = hostName
        self.displays = displays
        self.chatGPTInstalled = chatGPTInstalled
        self.permissions = permissions
    }
}

public struct HostPermissions: Codable, Equatable, Sendable {
    public var screenRecording: Bool
    public var accessibility: Bool
    public init(screenRecording: Bool, accessibility: Bool) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
    }
}

public struct DisplayInfo: Codable, Equatable, Sendable, Identifiable {
    public var id: UInt32
    public var name: String
    public var widthPoints: Int
    public var heightPoints: Int
    public var isMain: Bool
    public init(id: UInt32, name: String, widthPoints: Int, heightPoints: Int, isMain: Bool) {
        self.id = id
        self.name = name
        self.widthPoints = widthPoints
        self.heightPoints = heightPoints
        self.isMain = isMain
    }
}

public struct StreamRequest: Codable, Equatable, Sendable {
    /// nil = main display.
    public var displayId: UInt32?
    /// Cap on the longest edge of the encoded video, in pixels.
    public var maxLongEdge: Int
    public var maxFramerate: Int
    public var maxBitrateKbps: Int

    public init(displayId: UInt32? = nil, maxLongEdge: Int = 2560, maxFramerate: Int = 60, maxBitrateKbps: Int = 12_000) {
        self.displayId = displayId
        self.maxLongEdge = maxLongEdge
        self.maxFramerate = maxFramerate
        self.maxBitrateKbps = maxBitrateKbps
    }
}

public struct SessionDescription: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case offer, answer, pranswer, rollback }
    public var kind: Kind
    public var sdp: String
    public init(kind: Kind, sdp: String) {
        self.kind = kind
        self.sdp = sdp
    }
}

public struct IceCandidate: Codable, Equatable, Sendable {
    public var sdp: String
    public var sdpMLineIndex: Int32
    public var sdpMid: String?
    public init(sdp: String, sdpMLineIndex: Int32, sdpMid: String?) {
        self.sdp = sdp
        self.sdpMLineIndex = sdpMLineIndex
        self.sdpMid = sdpMid
    }
}

// MARK: - Control channel (WebRTC data channel, already DTLS-encrypted)

/// Client -> host. Coordinates are normalized to the streamed display: (0,0) top-left, (1,1) bottom-right.
public enum InputEvent: Codable, Equatable, Sendable {
    case pointerMove(x: Double, y: Double)
    case pointerButton(button: MouseButton, down: Bool, x: Double, y: Double)
    /// Finger movement in points (UIKit axes). Content follows the finger, like scrolling on iOS.
    case scroll(dx: Double, dy: Double)
    /// Press-and-release of a key with modifiers (e.g. cmd+c, escape, return).
    case key(key: KeyName, modifiers: [Modifier])
    /// Insert literal text into whatever has focus on the Mac.
    case text(String, method: TextMethod, submit: Bool)
    case action(HostAction)
    /// Keep-alive + latency probe; host echoes it back as `HostEvent.pong`.
    case ping(sentAt: Double)
    /// Drive OpenAI Skydive directly (through its own UI via Accessibility; never moves the mouse).
    case skydive(SkydiveCommand)
    /// Live voice from the phone, played into the "C3 Microphone" virtual input on the Mac.
    case voice(VoiceEvent)
}

public enum SkydiveCommand: Codable, Equatable, Sendable {
    /// Put text into Skydive's instruction box and (optionally) submit it.
    case send(text: String, submit: Bool)
    /// Press Skydive's "Speak to Skydive" button.
    case speak
    /// Press Skydive's "Stop Skydive" button (falls back to Escape twice).
    case stop
    /// Open Skydive's launcher.
    case open
}

public enum VoiceEvent: Codable, Equatable, Sendable {
    /// Start of a voice turn. Audio is mono signed 16-bit little-endian PCM.
    case begin(sampleRate: Int)
    case chunk(seq: Int, pcm: Data)
    case end
}

/// What C3 can see of Skydive on the Mac, sent to the phone whenever it changes.
public struct SkydiveState: Codable, Equatable, Sendable {
    public var installed: Bool
    public var running: Bool
    /// The launcher pill is on screen.
    public var launcherVisible: Bool
    /// Current contents of Skydive's instruction box.
    public var input: String
    /// Text Skydive is showing (status, replies, questions), in screen order.
    public var lines: [String]
    /// Labels of Skydive's buttons, e.g. "Speak to Skydive", "Stop Skydive".
    public var buttons: [String]
    /// Skydive's turn state, read directly (no OCR): "Connecting…", "Starting voice…", "Listening", "Working", …
    public var status: String?

    public init(installed: Bool = false, running: Bool = false, launcherVisible: Bool = false, input: String = "", lines: [String] = [], buttons: [String] = [], status: String? = nil) {
        self.installed = installed
        self.running = running
        self.launcherVisible = launcherVisible
        self.input = input
        self.lines = lines
        self.buttons = buttons
        self.status = status
    }

    public var isListening: Bool { status?.hasPrefix("Listening") == true || buttons.contains("Mute microphone") }
    public var isWorking: Bool { status?.hasPrefix("Working") == true }
}

public struct VoiceStatus: Codable, Equatable, Sendable {
    /// The virtual microphone can be used (macOS 14.2+ and permission granted).
    public var available: Bool
    /// The virtual microphone is currently the Mac's default input.
    public var active: Bool
    public var message: String?
    public init(available: Bool, active: Bool, message: String? = nil) {
        self.available = available
        self.active = active
        self.message = message
    }
}

public enum MouseButton: String, Codable, Sendable { case left, right, middle }

public enum Modifier: String, Codable, Sendable, CaseIterable { case command, shift, option, control, function, superKey }

/// Named keys. Single characters ("a", "1", "/") are passed as `.character`.
public enum KeyName: Codable, Equatable, Sendable {
    case named(Named)
    case character(String)

    public enum Named: String, Codable, Sendable, CaseIterable {
        case escape, `return`, tab, space, delete, forwardDelete
        case up, down, left, right, home, end, pageUp, pageDown
        case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12
    }
}

public enum TextMethod: String, Codable, Sendable {
    /// Synthesized key events carrying Unicode. Works almost everywhere, layout independent.
    case type
    /// Put the text on the pasteboard, press cmd+V, then restore the previous pasteboard.
    case paste
}

public enum HostAction: String, Codable, Sendable {
    /// Bring the ChatGPT app to the front.
    case focusChatGPT
    /// Press the user-configured Skydive start shortcut on the host.
    case skydiveShortcut
    /// Skydive's documented stop gesture: Escape twice.
    case stopAgent
}

/// Host -> client over the control channel.
public enum HostEvent: Codable, Equatable, Sendable {
    case pong(sentAt: Double)
    case cursor(x: Double, y: Double)
    case notice(String)
    case skydive(SkydiveState)
    case voice(VoiceStatus)
}

// MARK: - Coding helpers

public enum OtoniCoding {
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        try encoder().encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
}

/// Sent by the Mac over the encrypted channel after each successful handshake, so the phone can reach it
/// through the relay next time it's away from home.
public struct RelayAccess: Codable, Equatable, Sendable {
    public var baseURL: String
    public var hostId: String
    public var ticket: String
    public init(baseURL: String, hostId: String, ticket: String) {
        self.baseURL = baseURL
        self.hostId = hostId
        self.ticket = ticket
    }
}


/// Explicit wire representation independent of platform graphics conformances.
public struct WindowRegion: Codable, Equatable, Sendable {
    public let x, y, width, height: Double

    public init(_ rect: CGRect) {
        x = rect.origin.x
        y = rect.origin.y
        width = rect.size.width
        height = rect.size.height
    }

    public var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

/// Display-relative geometry. The Mac's global coordinate origin can be negative.
public enum WindowFocus {
    public static func matches(_ frame: CGRect, expected: CGRect) -> Bool {
        abs(frame.minX - expected.minX) <= 3 && abs(frame.minY - expected.minY) <= 3 &&
        abs(frame.width - expected.width) <= 3 && abs(frame.height - expected.height) <= 3
    }

    public static func normalized(_ window: CGRect, on display: CGRect) -> CGRect? {
        let visible = window.intersection(display)
        guard !visible.isNull, visible.width >= 32, visible.height >= 32 else { return nil }
        return CGRect(x: (visible.minX - display.minX) / display.width,
                      y: (visible.minY - display.minY) / display.height,
                      width: visible.width / display.width, height: visible.height / display.height)
    }

    public static func valid(_ rect: CGRect) -> Bool {
        rect.size.width > 0 && rect.size.height > 0 && rect.minX >= 0 && rect.minY >= 0 &&
            rect.maxX <= 1.000001 && rect.maxY <= 1.000001
    }

    /// Letterbox the selected window, clipping the rest of the desktop.
    public static func layout(_ rect: CGRect, desktop: CGSize, viewport: CGSize) -> (frame: CGRect, content: CGSize, offset: CGPoint)? {
        guard valid(rect), desktop.width > 0, desktop.height > 0,
              viewport.width > 0, viewport.height > 0 else { return nil }
        let scale = min(viewport.width / (desktop.width * rect.width), viewport.height / (desktop.height * rect.height))
        let size = CGSize(width: desktop.width * scale, height: desktop.height * scale)
        guard size.width <= 65536, size.height <= 65536 else { return nil }
        let w = size.width * rect.width, h = size.height * rect.height
        return (CGRect(x: (viewport.width - w) / 2, y: (viewport.height - h) / 2, width: w, height: h),
                size, CGPoint(x: rect.minX * size.width, y: rect.minY * size.height))
    }
}
