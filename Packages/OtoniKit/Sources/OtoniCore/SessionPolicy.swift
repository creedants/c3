#if C3_BLOOD
import C3Blood
#endif
import Foundation

/// Retain the beginning of a voice turn until the virtual input is ready.
/// Only the matching turn may drain its buffer. The cap is in bytes so
/// changing packet duration does not change the time limit (25 s at 16 kHz).
public struct VoicePreroll {
    private var pending: ArraySlice<Data> = []
    private var bytes = 0
    private var turn: UUID?
    public init() {}

    public mutating func begin() -> UUID {
        cancel()
        let id = UUID()
        turn = id
        return id
    }

    public func isHolding(_ id: UUID) -> Bool { turn == id }

    public mutating func hold(_ data: Data) -> Bool {
        guard turn != nil else { return false }
        guard !data.isEmpty else { return true }
        pending.append(data)
        bytes += data.count
        while bytes > 800_000 { bytes -= pending.removeFirst().count }
        return true
    }

    public mutating func drain(_ id: UUID) -> [Data] {
        guard isHolding(id) else { return [] }
        defer { cancel() }
        return Array(pending)
    }

    public mutating func cancel() {
        turn = nil
        pending = []
        bytes = 0
    }
}

public struct SessionPolicy {
    public init() {}
    public private(set) var retries = 0
    public mutating func recovered() { retries = 0 }

    /// The caller limits initial route retries for saved Macs to two.
    /// The caller cancels retries on an explicit exit or authentication failure.
    public mutating func retryDelay() -> Double? {
#if C3_BLOOD
        let ms = c3_retry_ms(Int64(retries))
        guard ms > 0 else { return nil }
        retries += 1
        return Double(ms) / 1000
#else
        let delays = [0.15, 0.4, 0.9, 1.8, 3.6]
        guard retries < delays.count else { return nil }
        defer { retries += 1 }
        return delays[retries]
#endif
    }

    /// Give an active local negotiation more time than a silent or remote one.
    public static func fallbackDelay(remote: Bool, hasOffer: Bool, connected: Bool) -> Double {
#if C3_BLOOD
        return c3_fallback(remote, hasOffer, connected)
#else
        if connected { return 2.5 }
        return remote || !hasOffer ? 0.7 : 2.0
#endif
    }
}

/// Coalesce only adjacent motion. Button edges and all other events are barriers.
public struct MotionBatch {
    private var move: InputEvent?
    private var dx = 0.0
    private var dy = 0.0
    public init() {}

    public mutating func append(_ event: InputEvent) -> [InputEvent] {
        switch event {
        case .pointerMove:
            let ready = dx != 0 || dy != 0 ? flush() : []
            move = event
            return ready
        case .scroll(let x, let y):
            dx += x
            dy += y
            return []
        default:
            return flush() + [event]
        }
    }

    public mutating func flush() -> [InputEvent] {
        var ready: [InputEvent] = []
        if let move { ready.append(move) }
        if dx != 0 || dy != 0 { ready.append(.scroll(dx: dx, dy: dy)) }
        self = MotionBatch()
        return ready
    }
}

/// Conservative relay pacing. Use a filtered ACK time and hysteresis, leaving
/// the requested bitrate and frame window as hard upper bounds.
public struct RelayPacing {
    public private(set) var kbps: Int
    public private(set) var window: Int
    private let ceiling: Int
    private let maxWindow: Int
    private var baseline = Double.infinity
    private var smoothed = 0.0
    private var samples = 0

    public init(kbps: Int, window: Int) {
        ceiling = max(1, kbps)
        maxWindow = max(1, window)
        self.kbps = ceiling
        self.window = maxWindow
    }

    public mutating func observe(milliseconds ms: Double, fps: Double) {
        guard ms.isFinite, ms > 0, fps.isFinite, fps > 0 else { return }
        baseline = min(baseline, ms)
        smoothed = samples == 0 ? ms : 0.85 * smoothed + 0.15 * ms
        samples += 1
        guard samples.isMultiple(of: 30) else { return }
#if C3_BLOOD
        kbps = Int(c3_bitrate(Int64(kbps), Int64(ceiling), smoothed, baseline))
#else
        let floor = min(ceiling, 600)
        if smoothed > baseline * 1.5 + 25 {
            kbps = max(floor, kbps * 4 / 5)
        } else if smoothed < baseline * 1.15 + 15 {
            kbps = min(ceiling, kbps + max(1, ceiling / 20))
        }
#endif
        window = min(maxWindow, max(2, Int(ceil(min(60, baseline * fps / 1000))) + 1))
    }
}

/// Process-local evidence from an explicit, successful ScreenCaptureKit test.
/// A subsequent positive preflight restores normal revocation detection.
public final class ScreenAccessCheck: @unchecked Sendable {
    private let lock = NSLock()
    private var tested = false

    public init() {}

    public func allowed(preflight: Bool) -> Bool {
        lock.withLock {
            if preflight { tested = false }
            return preflight || tested
        }
    }

    public func recordCapture(success: Bool) {
        lock.withLock { tested = success }
    }
}
