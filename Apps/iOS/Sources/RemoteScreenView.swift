import AVFoundation
import SwiftUI
import OtoniCore
import UIKit
@preconcurrency import WebRTC

/// Shows the Mac's screen (live WebRTC video or the latest glance frame).
///
/// When `interactive` (full screen):
/// - tap: click where you tap (tap twice quickly = double click)
/// - two-finger tap: right click
/// - long-press then drag: click and drag
/// - two-finger drag: scroll
/// - pinch: zoom the view; one finger pans while zoomed
struct RemoteScreenView: UIViewRepresentable {
    var track: RTCVideoTrack?
    var image: UIImage?
    var sink: VideoSink? = nil
    var sinkSize: CGSize? = nil
    var interactive: Bool
    var pointer: RemotePointer? = nil
    var fill = false
    var focusedWindow: CGRect? = nil
    var gestures: DesktopGestureBridge? = nil
    var onDesktopGesture: ((DesktopGesture) -> Void)? = nil
    var zoomRequest = 0
    var zoomTarget: RemotePointer? = nil
    var zoomChanged: ((Bool) -> Void)? = nil
    var directFrameReady: (() -> Void)? = nil
    var send: (InputEvent) -> Void = { _ in }

    func makeUIView(context: Context) -> RemoteScreenUIView { RemoteScreenUIView() }

    func updateUIView(_ v: RemoteScreenUIView, context: Context) {
        v.send = send
        v.directFrameReady = directFrameReady
        v.zoomChanged = zoomChanged
        v.zoomTarget = zoomTarget
        v.pointer = pointer
        v.interactive = interactive
        v.setTrack(track)
        v.setImage(track == nil ? image : nil)
        v.setSink(sink, size: sinkSize)
        gestures?.screen = v
        v.desktopGesture = onDesktopGesture
        v.focusedWindow = focusedWindow
        v.fill = fill
        v.applyZoomRequest(zoomRequest)
    }

    static func dismantleUIView(_ v: RemoteScreenUIView, coordinator: ()) {
        v.setTrack(nil)
        v.setSink(nil, size: nil)
    }
}

final class RemoteScreenUIView: UIView, UIScrollViewDelegate, RTCVideoViewDelegate, UIGestureRecognizerDelegate {
    var send: (InputEvent) -> Void = { _ in }
    var directFrameReady: (() -> Void)?
    var interactive = false {
        didSet {
            guard interactive != oldValue else { return }
            gestures.forEach { $0.isEnabled = interactive }
            updateZoomGestures()
            if !interactive && zoomTarget == nil { scroll.zoomScale = 1 }
        }
    }

    private func updateZoomGestures() {
        scroll.pinchGestureRecognizer?.isEnabled = interactive && focusedWindow == nil
        scroll.panGestureRecognizer.isEnabled = interactive && focusedWindow == nil
    }

    private var previousCrop: CGRect?
    private var previousViewport: CGSize = .zero
    var focusedWindow: CGRect? {
        didSet {
            guard oldValue != focusedWindow else { return }
            updateZoomGestures()
            setNeedsLayout()
        }
    }

    private let scroll = UIScrollView()
    private let content = UIView()
    private let pointerRing = UIView(frame: CGRect(x: 0, y: 0, width: 18, height: 18))
    var pointer: RemotePointer? {
        didSet {
            guard pointer != oldValue else { return }
            updatePointer()
            if let pointer { reveal(pointer, center: false) }
        }
    }

    var zoomChanged: ((Bool) -> Void)?
    var zoomTarget: RemotePointer?
    private var lastZoomRequest = 0
    private var reportedZoom = false
    private var resizing = false

    var desktopGesture: ((DesktopGesture) -> Void)?
    var fill = false {
        didSet {
            guard fill != oldValue else { return }
            applySizing()
        }
    }

    private var fillScale: CGFloat {
        guard content.bounds.width > 0, content.bounds.height > 0 else { return 1 }
        return min(5, max(1, max(bounds.width / content.bounds.width, bounds.height / content.bounds.height)))
    }

    private func applySizing() {
        guard focusedWindow == nil, bounds.width > 0, bounds.height > 0 else { return }
        scroll.setZoomScale(fill ? fillScale : 1, animated: false)
        centerContent()
        if let target = zoomTarget { reveal(target, center: true) }
    }

    func fitDesktop() {
        scroll.setZoomScale(1, animated: false)
        centerContent()
    }

    func pinch(_ factor: CGFloat) {
        guard focusedWindow == nil, factor.isFinite, factor > 0, let target = zoomTarget else { return }
        scroll.setZoomScale(min(5, max(1, scroll.zoomScale * factor)), animated: false)
        reveal(target, center: true)
    }

    func applyZoomRequest(_ request: Int) {
        guard request != lastZoomRequest, let target = zoomTarget else { return }
        lastZoomRequest = request
        layoutIfNeeded()
        let animate = !UIAccessibility.isReduceMotionEnabled
        if scroll.zoomScale > 1.01 {
            scroll.setZoomScale(1, animated: animate)
        } else {
            let scale = min(3, max(2, fillScale))
            let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
            let x = CGFloat(target.x) * content.bounds.width - size.width / 2
            let y = CGFloat(target.y) * content.bounds.height - size.height / 2
            let rect = CGRect(x: min(max(0, x), max(0, content.bounds.width - size.width)),
                              y: min(max(0, y), max(0, content.bounds.height - size.height)),
                              width: size.width, height: size.height)
            scroll.zoom(to: rect, animated: animate)
        }
    }

    func follow(_ point: CGPoint) {
        guard !scroll.isZooming, !scroll.isDragging, !scroll.isDecelerating,
              content.bounds.width > 0, content.bounds.height > 0 else { return }
        let scale = scroll.zoomScale > 1.01 ? scroll.zoomScale : 1.8
        let w = bounds.width / scale, h = bounds.height / scale
        let x = point.x * content.bounds.width, y = point.y * content.bounds.height
        if scroll.zoomScale > 1.01 {
            let visible = scroll.convert(scroll.bounds, to: content)
            if visible.insetBy(dx: w * 0.18, dy: h * 0.22).contains(CGPoint(x: x, y: y)) { return }
        }
        scroll.zoom(to: CGRect(x: max(0, min(x - w / 2, content.bounds.width - w)),
                               y: max(0, min(y - h / 2, content.bounds.height - h)), width: w, height: h),
                    animated: !UIAccessibility.isReduceMotionEnabled)
    }

    private func reveal(_ target: RemotePointer, center: Bool) {
        guard focusedWindow == nil, scroll.zoomScale > 1.01, !scroll.isZooming, !scroll.isDragging,
              bounds.width > 0, bounds.height > 0 else { return }
        let current = scroll.contentOffset
        let next = CGPoint(
            x: PointerViewport.offset(pointer: CGFloat(target.x), content: content.frame.width,
                                      viewport: bounds.width, current: current.x, center: center),
            y: PointerViewport.offset(pointer: CGFloat(target.y), content: content.frame.height,
                                      viewport: bounds.height, current: current.y, center: center))
        if current != next { scroll.setContentOffset(next, animated: false) }
    }

    // Use the fitted video bounds, including any letterboxing on the phone.
    private func updatePointer() {
        pointerRing.isHidden = pointer == nil
        guard let pointer else { return }
        pointerRing.center = CGPoint(x: CGFloat(pointer.x) * content.bounds.width,
                                     y: CGFloat(pointer.y) * content.bounds.height)
        pointerRing.backgroundColor = UIColor.black.withAlphaComponent(pointer.dragging ? 0.65 : 0.25)
    }

    private let video = RTCMTLVideoView()
    private let imageView = UIImageView()
    private let sampleLayer = AVSampleBufferDisplayLayer()
    private weak var sink: VideoSink?
    private var track: RTCVideoTrack?
    private var contentSize = CGSize(width: 16, height: 10)
    private var lastScroll = CGPoint.zero
    private var gestures: [UIGestureRecognizer] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        scroll.delegate = self
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 5
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.panGestureRecognizer.maximumNumberOfTouches = 1
        scroll.panGestureRecognizer.isEnabled = false
        scroll.pinchGestureRecognizer?.isEnabled = false
        addSubview(scroll)
        scroll.addSubview(content)

        video.videoContentMode = .scaleAspectFit
        video.delegate = self
        video.isUserInteractionEnabled = false
        imageView.contentMode = .scaleAspectFit
        content.addSubview(imageView)
        content.addSubview(video)
        sampleLayer.videoGravity = .resizeAspect
        content.layer.addSublayer(sampleLayer)
        pointerRing.isUserInteractionEnabled = false
        pointerRing.isHidden = true
        pointerRing.layer.cornerRadius = 9
        pointerRing.layer.borderWidth = 2
        pointerRing.layer.borderColor = UIColor.white.cgColor
        content.addSubview(pointerRing)

        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap(_:)))
        let twoTap = UITapGestureRecognizer(target: self, action: #selector(onTwoFingerTap(_:)))
        twoTap.numberOfTouchesRequired = 2
        let press = UILongPressGestureRecognizer(target: self, action: #selector(onLongPress(_:)))
        press.minimumPressDuration = 0.35
        let pan = UIPanGestureRecognizer(target: self, action: #selector(onTwoFingerPan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.delegate = self
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(onHover(_:)))
        let secondary = UITapGestureRecognizer(target: self, action: #selector(onTwoFingerTap(_:)))
        secondary.buttonMaskRequired = .secondary
        secondary.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(onTwoFingerPan(_:)))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []
        let desktops = UIPanGestureRecognizer(target: self, action: #selector(onDesktopPan(_:)))
        desktops.minimumNumberOfTouches = 3
        desktops.maximumNumberOfTouches = 3
        gestures = [tap, twoTap, press, pan, hover, secondary, wheel, desktops]
        for g in gestures {
            g.isEnabled = false
            content.addGestureRecognizer(g)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func setTrack(_ t: RTCVideoTrack?) {
        guard t !== track else { return }
        track?.remove(video)
        track = t
        t?.add(video)
        video.isHidden = t == nil
    }

    @MainActor
    func setSink(_ newSink: VideoSink?, size: CGSize?) {
        if newSink !== sink {
            sink?.detach(sampleLayer)
            sink = newSink
            newSink?.attach(sampleLayer)
        }
        sampleLayer.isHidden = newSink == nil
        if let size, size.width > 0, newSink != nil, size != contentSize {
            contentSize = size
            setNeedsLayout()
        }
    }

    func setImage(_ img: UIImage?) {
        guard img !== imageView.image else { return }
        imageView.image = img
        imageView.isHidden = img == nil
        if let img, img.size != contentSize {
            contentSize = img.size
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0, contentSize.width > 0 else { return }
        let s = min(bounds.width / contentSize.width, bounds.height / contentSize.height)
        let crop = focusedWindow.flatMap { WindowFocus.layout($0, desktop: contentSize, viewport: bounds.size) }
        let fit = crop?.content ?? CGSize(width: contentSize.width * s, height: contentSize.height * s)
        guard previousViewport != bounds.size || previousCrop != focusedWindow || content.bounds.size != fit else { return }
        let resetZoom = previousCrop != nil || crop != nil
        previousViewport = bounds.size
        previousCrop = focusedWindow
        resizing = true
        let zoom = resetZoom ? 1 : scroll.zoomScale
        scroll.zoomScale = 1
        scroll.frame = crop?.frame ?? bounds
        content.frame = CGRect(origin: .zero, size: fit)
        updatePointer()
        video.frame = content.bounds
        imageView.frame = content.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sampleLayer.frame = content.bounds
        CATransaction.commit()
        scroll.contentSize = fit
        scroll.zoomScale = crop == nil && fill ? fillScale : zoom
        resizing = false
        scrollViewDidZoom(scroll)
        if let crop {
            scroll.contentInset = .zero
            scroll.contentOffset = crop.offset
            return
        }
        if let target = zoomTarget { reveal(target, center: true) }
    }

    private func centerContent() {
        guard focusedWindow == nil else { return }
        let w = content.frame.width, h = content.frame.height
        let inset = UIEdgeInsets(top: max(0, (bounds.height - h) / 2), left: max(0, (bounds.width - w) / 2), bottom: 0, right: 0)
        scroll.contentInset = inset
        // Setting an inset doesn't move the scroll position; without this the top of the screen is cut off.
        if scroll.zoomScale <= scroll.minimumZoomScale + 0.001 {
            scroll.contentOffset = CGPoint(x: -inset.left, y: -inset.top)
        }
    }

    // MARK: Delegates

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { content }
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
        pointerRing.transform = CGAffineTransform(scaleX: 1 / scroll.zoomScale, y: 1 / scroll.zoomScale)
        let zoomed = scroll.zoomScale > 1.01
        guard !resizing, zoomed != reportedZoom else { return }
        reportedZoom = zoomed
        DispatchQueue.main.async { [weak self] in
            guard let self, self.reportedZoom == zoomed else { return }
            self.zoomChanged?(zoomed)
        }
    }

    func videoView(_ videoView: any RTCVideoRenderer, didChangeVideoSize size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        contentSize = size
        setNeedsLayout()
        if track != nil, let ready = directFrameReady {
            DispatchQueue.main.async { ready() }
        }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other is UIPinchGestureRecognizer
    }

    // MARK: Gestures

    /// Normalized position inside the remote display, from the content view's own (unzoomed) bounds.
    private func normalized(_ g: UIGestureRecognizer) -> (Double, Double) {
        let p = g.location(in: content)
        let b = content.bounds
        return (Double(p.x / max(b.width, 1)), Double(p.y / max(b.height, 1)))
    }

    @objc private func onDesktopPan(_ g: UIPanGestureRecognizer) {
        let delta = g.translation(in: self)
        if g.state == .ended, let command = DesktopGesture.resolve(dx: delta.x, dy: delta.y) {
            desktopGesture?(command)
        }
    }

    @objc private func onHover(_ g: UIHoverGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        let (x, y) = normalized(g)
        send(.pointerMove(x: x, y: y))
    }

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        let (x, y) = normalized(g)
        send(.pointerMove(x: x, y: y))
        send(.pointerButton(button: .left, down: true, x: x, y: y))
        send(.pointerButton(button: .left, down: false, x: x, y: y))
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    @objc private func onTwoFingerTap(_ g: UITapGestureRecognizer) {
        let (x, y) = normalized(g)
        send(.pointerMove(x: x, y: y))
        send(.pointerButton(button: .right, down: true, x: x, y: y))
        send(.pointerButton(button: .right, down: false, x: x, y: y))
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    @objc private func onLongPress(_ g: UILongPressGestureRecognizer) {
        let (x, y) = normalized(g)
        switch g.state {
        case .began:
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            send(.pointerMove(x: x, y: y))
            send(.pointerButton(button: .left, down: true, x: x, y: y))
        case .changed:
            send(.pointerMove(x: x, y: y))
        case .ended, .cancelled, .failed:
            send(.pointerButton(button: .left, down: false, x: x, y: y))
        default:
            break
        }
    }

    @objc private func onTwoFingerPan(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        switch g.state {
        case .began:
            lastScroll = .zero
            let (x, y) = normalized(g)
            send(.pointerMove(x: x, y: y)) // scroll whatever is under the fingers
        case .changed:
            let d = CGPoint(x: t.x - lastScroll.x, y: t.y - lastScroll.y)
            lastScroll = t
            send(.scroll(dx: Double(d.x) * 2, dy: Double(d.y) * 2))
        default:
            break
        }
    }
}

// MARK: - Indirect trackpad

@MainActor
final class DesktopGestureBridge {
    weak var screen: RemoteScreenUIView?
}

/// Separate from the screen's pinch/zoom recognizers. Report incremental deltas
/// so lifting a finger and starting a new stroke never resets the pointer.
struct TrackpadSurface: UIViewRepresentable {
    var move: (CGPoint, CGFloat) -> Void
    var scroll: (CGPoint, Bool) -> Void
    var click: (MouseButton) -> Void
    var drag: (Bool) -> Void
    var desktopGesture: ((DesktopGesture) -> Void)? = nil
    var pinch: ((CGFloat) -> Void)? = nil

    func makeUIView(context: Context) -> Pad {
        let view = Pad(frame: .zero)
        view.input = self
        return view
    }

    func updateUIView(_ view: Pad, context: Context) { view.input = self }

    final class Pad: UIView, UIGestureRecognizerDelegate {
        var input: TrackpadSurface?
        private var previous = CGPoint.zero
        private var scrolling = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isMultipleTouchEnabled = true
            let tap = UITapGestureRecognizer(target: self, action: #selector(click(_:)))
            let right = UITapGestureRecognizer(target: self, action: #selector(click(_:)))
            right.numberOfTouchesRequired = 2
            tap.require(toFail: right)
            let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan(_:)))
            pan.maximumNumberOfTouches = 2
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(onHold(_:)))
            hold.minimumPressDuration = 0.35
            addGestureRecognizer(tap)
            addGestureRecognizer(right)
            addGestureRecognizer(pan)
            addGestureRecognizer(hold)
            let desktop = UIPanGestureRecognizer(target: self, action: #selector(onDesktopPan(_:)))
            desktop.minimumNumberOfTouches = 3
            desktop.maximumNumberOfTouches = 3
            addGestureRecognizer(desktop)
            let zoom = UIPinchGestureRecognizer(target: self, action: #selector(onPinch(_:)))
            zoom.delegate = self
            addGestureRecognizer(zoom)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        private var pinching = false
        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer is UIPinchGestureRecognizer { return input?.pinch != nil }
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer && (other as? UIPanGestureRecognizer)?.maximumNumberOfTouches == 2
        }

        @objc private func onPinch(_ g: UIPinchGestureRecognizer) {
            if g.state == .began { pinching = false }
            if g.state == .ended || g.state == .cancelled { pinching = false; return }
            guard g.state == .changed, pinching || abs(g.scale - 1) > 0.07 else { return }
            pinching = true
            input?.pinch?(g.scale)
            g.scale = 1
        }

        @objc private func onDesktopPan(_ g: UIPanGestureRecognizer) {
            let delta = g.translation(in: self)
            if g.state == .ended, let command = DesktopGesture.resolve(dx: delta.x, dy: delta.y) {
                input?.desktopGesture?(command)
            }
        }

        @objc private func click(_ g: UITapGestureRecognizer) {
            input?.click(g.numberOfTouchesRequired == 2 ? .right : .left)
        }

        @objc private func onPan(_ g: UIPanGestureRecognizer) {
            guard g.state == .began || g.state == .changed else { return }
            let delta = g.translation(in: self)
            g.setTranslation(.zero, in: self)
            if g.state == .began { scrolling = false }
            if pinching { scrolling = true; return }
            if g.numberOfTouches == 2 {
                input?.scroll(delta, !scrolling)
                scrolling = true
            } else if !scrolling {
                input?.move(delta, bounds.width)
            }
        }

        @objc private func onHold(_ g: UILongPressGestureRecognizer) {
            let p = g.location(in: self)
            switch g.state {
            case .began:
                previous = p
                input?.drag(true)
            case .changed:
                input?.move(CGPoint(x: p.x - previous.x, y: p.y - previous.y), bounds.width)
                previous = p
            case .ended, .failed, .cancelled:
                input?.drag(false)
            default: break
            }
        }
    }
}
