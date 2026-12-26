import Foundation

/// Local pointer for the phone's indirect trackpad. Reuse the same normalized
/// coordinates as direct touch, so existing Mac hosts understand every event.
public struct RemotePointer: Equatable {
    public private(set) var x = 0.5
    public private(set) var y = 0.5
    public private(set) var dragging = false

    public init() {}

    public var position: InputEvent { .pointerMove(x: x, y: y) }

    /// Continue from the last direct touch when switching to indirect control.
    public mutating func place(x: Double, y: Double) {
        guard x.isFinite, y.isFinite else { return }
        self.x = min(0.9999, max(0, x))
        self.y = min(0.9999, max(0, y))
    }

    /// Use the same sensitivity on both axes in display points.
    public mutating func move(dx: Double, dy: Double, width: Double, aspect: Double) -> InputEvent {
        guard width > 0, aspect > 0, dx.isFinite, dy.isFinite else { return position }
        place(x: x + dx / width, y: y + dy * aspect / width)
        return position
    }

    public func click(_ button: MouseButton) -> [InputEvent] {
        guard !dragging else { return [] }
        return [position, .pointerButton(button: button, down: true, x: x, y: y),
                .pointerButton(button: button, down: false, x: x, y: y)]
    }

    public mutating func setDragging(_ down: Bool) -> [InputEvent] {
        guard dragging != down else { return [] }
        dragging = down
        let event = InputEvent.pointerButton(button: .left, down: down, x: x, y: y)
        return down ? [position, event] : [event]
    }
}

/// Keys that are awkward to reach on an iPhone keyboard. Each shortcut is
/// atomic, so there are no held modifiers to release after a disconnect.
public enum RemoteKey: String, CaseIterable, Sendable {
    case escape, tab, space, delete, enter, left, up, down, right
    case undo, redo, selectAll, cut, copy, paste, find, switchApp, spotlight, skyfall
    case interrupt, clearScreen, lineStart, lineEnd, address, newTab, reopenTab, reload, save, palette, quickOpen

    public func event(omarchy: Bool) -> InputEvent {
        guard omarchy else { return event }
        switch self {
        case .spotlight: return .key(key: .named(.space), modifiers: [.superKey])
        case .switchApp: return event // Home intercepts Command-Tab to cycle Hyprland windows.
        default:
            guard case .key(let key, let mods) = event else { return event }
            return .key(key: key, modifiers: mods.map { $0 == .command ? .control : $0 })
        }
    }

    public var event: InputEvent {
        switch self {
        case .escape: .key(key: .named(.escape), modifiers: [])
        case .tab: .key(key: .named(.tab), modifiers: [])
        case .space: .key(key: .named(.space), modifiers: [])
        case .delete: .key(key: .named(.delete), modifiers: [])
        case .enter: .key(key: .named(.return), modifiers: [])
        case .left: .key(key: .named(.left), modifiers: [])
        case .up: .key(key: .named(.up), modifiers: [])
        case .down: .key(key: .named(.down), modifiers: [])
        case .right: .key(key: .named(.right), modifiers: [])
        case .undo: .key(key: .character("z"), modifiers: [.command])
        case .redo: .key(key: .character("z"), modifiers: [.command, .shift])
        case .selectAll: .key(key: .character("a"), modifiers: [.command])
        case .cut: .key(key: .character("x"), modifiers: [.command])
        case .copy: .key(key: .character("c"), modifiers: [.command])
        case .paste: .key(key: .character("v"), modifiers: [.command])
        case .find: .key(key: .character("f"), modifiers: [.command])
        case .switchApp: .key(key: .named(.tab), modifiers: [.command])
        case .spotlight: .key(key: .named(.space), modifiers: [.command])
        case .skyfall: .key(key: .named(.space), modifiers: [.control])
        case .interrupt: .key(key: .character("c"), modifiers: [.control])
        case .clearScreen: .key(key: .character("l"), modifiers: [.control])
        case .lineStart: .key(key: .character("a"), modifiers: [.control])
        case .lineEnd: .key(key: .character("e"), modifiers: [.control])
        case .address: .key(key: .character("l"), modifiers: [.command])
        case .newTab: .key(key: .character("t"), modifiers: [.command])
        case .reopenTab: .key(key: .character("t"), modifiers: [.command, .shift])
        case .reload: .key(key: .character("r"), modifiers: [.command])
        case .save: .key(key: .character("s"), modifiers: [.command])
        case .palette: .key(key: .character("p"), modifiers: [.command, .shift])
        case .quickOpen: .key(key: .character("p"), modifiers: [.command])
        }
    }
}

public enum KeyProfile: String, CaseIterable {
    case standard = "General"
    case terminal = "Terminal"
    case browser = "Browser"
    case editor = "Editor"

    public func keys(pinned: String) -> [RemoteKey] {
        let preferred: [RemoteKey]
        switch self {
        case .standard: preferred = []
        case .terminal: preferred = [.escape, .tab, .interrupt, .up, .down, .enter, .lineStart, .lineEnd, .clearScreen]
        case .browser: preferred = [.address, .newTab, .reopenTab, .reload, .find, .enter]
        case .editor: preferred = [.palette, .quickOpen, .save, .undo, .redo, .find, .tab]
        }
        let pins = pinned.split(separator: ",").compactMap { RemoteKey(rawValue: String($0)) }
        var seen = Set<RemoteKey>()
        return (pins + preferred + RemoteKey.allCases).filter { seen.insert($0).inserted }
    }
}

/// A modifier applies to one atomic key event. Nothing is held down on the Mac.
public struct QuickKeyState {
    public var control = false
    public init() {}

    public mutating func take(_ key: KeyName) -> InputEvent {
        defer { control = false }
        return .key(key: key, modifiers: control ? [.control] : [])
    }
}

/// One-shot modifiers keep the Mac from retaining a held key across posture changes.
public struct LaptopKeys {
    public private(set) var modifiers: [Modifier] = []
    public init() {}

    public mutating func toggle(_ modifier: Modifier) {
        if let i = modifiers.firstIndex(of: modifier) { modifiers.remove(at: i) }
        else { modifiers.append(modifier) }
    }

    public mutating func press(_ key: KeyName) -> InputEvent {
        defer { modifiers.removeAll() }
        return .key(key: key, modifiers: modifiers)
    }

    public func label(_ character: Character) -> String {
        guard modifiers.contains(.shift) else { return String(character) }
        let plain = Array("1234567890-=[]\\;',./`")
        let shifted = Array("!@#$%^&*()_+{}|:\"<>?~")
        if let index = plain.firstIndex(of: character) { return String(shifted[index]) }
        return String(character).uppercased()
    }
}

/// The initial touch consumes any one-shot modifiers. Repeats are separate
/// key presses, so no remote key can be left down after a disconnect.
public struct BackspaceRepeat {
    private var characters = 0

    public init() {}

    public mutating func next() -> (delayMS: Int, event: InputEvent) {
        let word = characters >= 12
        let delay = switch characters {
        case 0: 450
        case 1...4: 110
        case 5...11: 75
        default: 250
        }
        if !word { characters += 1 }
        return (delay, .key(key: .named(.delete), modifiers: word ? [.option] : []))
    }
}

public enum LaptopLayout: String, CaseIterable {
    case full = "Full"
    case code = "Code"
    case left = "Trackpad Left"
    case right = "Trackpad Right"

    public var hasPad: Bool { self == .left || self == .right }
}

public enum PointerViewport {
    /// Keep the pointer inside a central area without panning on every movement.
    public static func offset(pointer: CGFloat, content: CGFloat, viewport: CGFloat,
                              current: CGFloat, center: Bool) -> CGFloat {
        guard content > viewport else { return (content - viewport) / 2 }
        let point = pointer * content
        let margin = viewport * 0.2
        let target = center ? point - viewport / 2 :
            min(point - margin, max(current, point - viewport + margin))
        return max(0, min(content - viewport, target))
    }
}

/// Leave space for both the Mac display and five or six rows of keys.
/// A real hinge always takes precedence over this flat-screen sizing policy.
public enum FlatKeyboard {
    public static func height(in size: CGSize) -> CGFloat? {
        guard size.width >= 540, size.height >= 440 else { return nil }
        return min(330, max(236, size.height * 0.46))
    }
}

public enum DesktopGesture: Equatable {
    case previous, next, keyboard

    public static func resolve(dx: CGFloat, dy: CGFloat) -> Self? {
        if abs(dx) >= 55 && abs(dx) > abs(dy) * 1.5 { return dx < 0 ? .next : .previous }
        if dy <= -50 && abs(dy) > abs(dx) * 1.5 { return .keyboard }
        return nil
    }

    public var shortcut: InputEvent? {
        switch self {
        case .previous: .key(key: .named(.left), modifiers: [.control])
        case .next: .key(key: .named(.right), modifiers: [.control])
        case .keyboard: nil
        }
    }
}

public enum SessionControls {
    public static func workspace(_ slot: Int) -> InputEvent? {
        guard (1...10).contains(slot) else { return nil }
        return .key(key: .character(String(slot % 10)), modifiers: [.superKey])
    }

    // Never let a line break, tab or control character submit or redirect input.
    public static func passwordEvent(_ text: String) -> InputEvent? {
        guard !text.isEmpty, text.utf8.count <= 4096,
              text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
        return .text(text, method: .type, submit: false)
    }
}

public enum DockShortcuts {
    public static func keys(_ value: String) -> [RemoteKey] {
        var seen = Set<RemoteKey>()
        return value.split(separator: ",").compactMap { RemoteKey(rawValue: String($0)) }
            .filter { seen.insert($0).inserted }
    }

    public static func toggle(_ key: RemoteKey, in value: String) -> String {
        let current = keys(value)
        let updated = current.contains(key) ? current.filter { $0 != key } : [key] + current
        return updated.map(\.rawValue).joined(separator: ",")
    }
}
