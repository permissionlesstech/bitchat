import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Touch handling

/// Gesture surface over the globe. A single raw-touch handler (rather than stacked
/// recognizers) mirrors the Android picker: centroid pan rotates, pinch zooms in the
/// same gesture, a quick tap focuses immediately and a second tap zooms in.
#if os(iOS)
struct GlobeTouchLayer: UIViewRepresentable {
    let state: GlobeState

    func makeUIView(context: Context) -> GlobeTouchSurface {
        let view = GlobeTouchSurface()
        view.state = state
        return view
    }

    func updateUIView(_ view: GlobeTouchSurface, context: Context) {
        view.state = state
    }
}

final class GlobeTouchSurface: UIView {
    weak var state: GlobeState?

    private static let touchSlop: CGFloat = 8
    private var touches: Set<UITouch> = []
    private var downTime: TimeInterval = 0
    private var downPosition: CGPoint = .zero
    private var moved: CGVector = .zero
    private var dragStarted = false
    private var hadMultipleTouches = false
    private var lastCentroid: CGPoint?
    private var lastSpan: CGFloat?
    private var samples: [(time: TimeInterval, position: CGPoint)] = []
    private var lastTapTime: TimeInterval = 0
    private var lastTapPosition: CGPoint = .zero

    private var lastScrollTranslationY: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear

        // Support iPad trackpad two-finger scroll and mouse wheel zoom without
        // intercepting direct finger touches handled by touchesBegan/Moved/Ended.
        let scrollRecognizer = UIPanGestureRecognizer(target: self, action: #selector(handleScrollZoom(_:)))
        scrollRecognizer.allowedTouchTypes = []
        scrollRecognizer.allowedScrollTypesMask = [.continuous, .discrete]
        addGestureRecognizer(scrollRecognizer)

        // Support iPad trackpad two-finger pinch zoom.
        let pinchRecognizer = UIPinchGestureRecognizer(target: self, action: #selector(handleIndirectPinch(_:)))
        pinchRecognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        addGestureRecognizer(pinchRecognizer)
    }

    @objc private func handleScrollZoom(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            lastScrollTranslationY = 0
            state?.cancelAnimations()
        case .changed:
            let y = recognizer.translation(in: self).y
            let delta = y - lastScrollTranslationY
            lastScrollTranslationY = y
            if delta != 0 {
                state?.zoomBy(Double(exp(delta * 0.008)))
            }
        case .ended, .cancelled, .failed:
            lastScrollTranslationY = 0
        default:
            break
        }
    }

    @objc private func handleIndirectPinch(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            state?.cancelAnimations()
        case .changed:
            let scale = recognizer.scale
            recognizer.scale = 1.0
            if scale > 0, scale != 1.0 {
                state?.zoomBy(Double(scale))
            }
        default:
            break
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func touchesBegan(_ began: Set<UITouch>, with event: UIEvent?) {
        if touches.isEmpty, let first = began.first {
            state?.beginInteraction()
            downTime = first.timestamp
            downPosition = first.location(in: self)
            moved = .zero
            dragStarted = false
            hadMultipleTouches = false
            samples = [(first.timestamp, downPosition)]
        }
        touches.formUnion(began)
        if touches.count > 1 {
            hadMultipleTouches = true
            samples.removeAll()
        }
        resetBaseline()
    }

    override func touchesMoved(_ movedTouches: Set<UITouch>, with event: UIEvent?) {
        guard let state, let previousCentroid = lastCentroid else { return }
        let centroid = currentCentroid()
        let pan = CGVector(dx: centroid.x - previousCentroid.x, dy: centroid.y - previousCentroid.y)
        if pan != .zero {
            moved.dx += pan.dx
            moved.dy += pan.dy
            if !dragStarted && hypot(moved.dx, moved.dy) >= Self.touchSlop {
                dragStarted = true
            }
            if dragStarted { state.rotateBy(dx: Double(pan.dx), dy: Double(pan.dy)) }
        }
        if touches.count > 1, let previousSpan = lastSpan, previousSpan > 0 {
            let span = currentSpan(around: centroid)
            if span > 0 { state.zoomBy(Double(span / previousSpan)) }
            lastSpan = span
        }
        lastCentroid = centroid
        if !hadMultipleTouches, touches.count == 1, let touch = touches.first {
            samples.append((touch.timestamp, touch.location(in: self)))
            if samples.count > 20 { samples.removeFirst(samples.count - 20) }
        }
    }

    override func touchesEnded(_ ended: Set<UITouch>, with event: UIEvent?) {
        if !hadMultipleTouches, touches.count == 1, let touch = ended.first {
            samples.append((touch.timestamp, touch.location(in: self)))
        }
        finish(ended, upTime: ended.first?.timestamp ?? downTime, cancelled: false)
    }

    override func touchesCancelled(_ cancelled: Set<UITouch>, with event: UIEvent?) {
        finish(cancelled, upTime: cancelled.first?.timestamp ?? downTime, cancelled: true)
    }

    private func finish(_ lifted: Set<UITouch>, upTime: TimeInterval, cancelled: Bool) {
        touches.subtract(lifted)
        guard touches.isEmpty else {
            resetBaseline()
            return
        }
        lastCentroid = nil
        lastSpan = nil
        guard let state else { return }
        guard !cancelled else {
            state.endInteraction()
            return
        }

        let isTap = !hadMultipleTouches
            && !dragStarted
            && upTime - downTime < 0.4
            && hypot(moved.dx, moved.dy) < Self.touchSlop
        let r = state.globeRadius
        let tapLocation = r > 0 ? GlobeMath.unproject(
            x: Double((downPosition.x - bounds.midX) / r),
            y: Double((downPosition.y - bounds.midY) / r),
            centerLat: state.camera.centerLat,
            centerLon: state.camera.centerLon
        ) : nil
        if isTap, let location = tapLocation {
            let isDouble = upTime - lastTapTime < 0.35
                && hypot(downPosition.x - lastTapPosition.x, downPosition.y - lastTapPosition.y) < Self.touchSlop * 4
            lastTapTime = upTime
            lastTapPosition = downPosition
            state.focus(lat: location.lat, lon: location.lon, zoomIn: isDouble)
            state.endInteraction()
        } else if dragStarted && !hadMultipleTouches {
            let velocity = releaseVelocity(at: upTime)
            state.endInteraction(flingVelocityX: Double(velocity.dx), flingVelocityY: Double(velocity.dy))
        } else {
            state.endInteraction()
        }
    }

    /// Average velocity over the last 100ms of movement; zero when the finger rested
    /// before lifting.
    private func releaseVelocity(at upTime: TimeInterval) -> CGVector {
        guard let last = samples.last, upTime - last.time < 0.04 else { return .zero }
        let window = samples.filter { last.time - $0.time <= 0.1 }
        guard let first = window.first, last.time - first.time > 0.005 else { return .zero }
        let dt = CGFloat(last.time - first.time)
        return CGVector(dx: (last.position.x - first.position.x) / dt, dy: (last.position.y - first.position.y) / dt)
    }

    private func resetBaseline() {
        let centroid = currentCentroid()
        lastCentroid = centroid
        lastSpan = touches.count > 1 ? currentSpan(around: centroid) : nil
    }

    private func currentCentroid() -> CGPoint {
        guard !touches.isEmpty else { return .zero }
        var x: CGFloat = 0
        var y: CGFloat = 0
        for touch in touches {
            let p = touch.location(in: self)
            x += p.x
            y += p.y
        }
        return CGPoint(x: x / CGFloat(touches.count), y: y / CGFloat(touches.count))
    }

    private func currentSpan(around centroid: CGPoint) -> CGFloat {
        guard !touches.isEmpty else { return 0 }
        let total = touches.reduce(CGFloat(0)) { sum, touch in
            let p = touch.location(in: self)
            return sum + hypot(p.x - centroid.x, p.y - centroid.y)
        }
        return total / CGFloat(touches.count)
    }
}
#else
struct GlobeTouchLayer: NSViewRepresentable {
    let state: GlobeState

    func makeNSView(context: Context) -> GlobeTouchSurface {
        let view = GlobeTouchSurface()
        view.state = state
        return view
    }

    func updateNSView(_ view: GlobeTouchSurface, context: Context) {
        view.state = state
    }
}

/// macOS: click-drag spins, trackpad pinch or scroll zooms, click focuses,
/// double click zooms in.
final class GlobeTouchSurface: NSView {
    weak var state: GlobeState?

    private var lastDrag: CGPoint?
    private var dragDistance: CGFloat = 0
    private var samples: [(time: TimeInterval, position: CGPoint)] = []

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        state?.beginInteraction()
        let p = convert(event.locationInWindow, from: nil)
        lastDrag = p
        dragDistance = 0
        samples = [(event.timestamp, p)]
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let last = lastDrag {
            dragDistance += hypot(p.x - last.x, p.y - last.y)
            state?.rotateBy(dx: Double(p.x - last.x), dy: Double(p.y - last.y))
        }
        lastDrag = p
        samples.append((event.timestamp, p))
        if samples.count > 20 { samples.removeFirst(samples.count - 20) }
    }

    override func mouseUp(with event: NSEvent) {
        guard let state else { return }
        lastDrag = nil
        let p = convert(event.locationInWindow, from: nil)
        let r = state.globeRadius
        if dragDistance < 4 {
            if r > 0, let location = GlobeMath.unproject(
                x: Double((p.x - bounds.midX) / r),
                y: Double((p.y - bounds.midY) / r),
                centerLat: state.camera.centerLat,
                centerLon: state.camera.centerLon
            ) {
                state.focus(lat: location.lat, lon: location.lon, zoomIn: event.clickCount >= 2)
            }
            state.endInteraction()
        } else if let last = samples.last, event.timestamp - last.time < 0.04,
                  let first = samples.first(where: { last.time - $0.time <= 0.1 }),
                  last.time - first.time > 0.005 {
            let dt = CGFloat(last.time - first.time)
            state.endInteraction(
                flingVelocityX: Double((last.position.x - first.position.x) / dt),
                flingVelocityY: Double((last.position.y - first.position.y) / dt)
            )
        } else {
            state.endInteraction()
        }
    }

    override func magnify(with event: NSEvent) {
        state?.cancelAnimations()
        state?.zoomBy(Double(1 + event.magnification))
    }

    override func scrollWheel(with event: NSEvent) {
        state?.cancelAnimations()
        state?.zoomBy(Double(exp(event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.01 : 0.1))))
    }
}
#endif

extension GlobeTouchLayer: Equatable {
    nonisolated static func == (lhs: GlobeTouchLayer, rhs: GlobeTouchLayer) -> Bool {
        lhs.state === rhs.state
    }
}
