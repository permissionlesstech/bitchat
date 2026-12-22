import SwiftUI
#if os(iOS)
import UIKit
#endif

struct ScrollChromeInsetsModifier: ViewModifier {
    let top: CGFloat
    let bottom: CGFloat

    func body(content: Content) -> some View {
        content
            .contentMargins(.top, top, for: .scrollContent)
            .contentMargins(.bottom, bottom, for: .scrollContent)
            .contentMargins(.top, top, for: .scrollIndicators)
            .contentMargins(.bottom, bottom, for: .scrollIndicators)
    }
}

/// Anchors scrollable chat timelines to the bottom on initial layout without
/// changing short-timeline top alignment under the header.
struct ChatDefaultScrollAnchorModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.defaultScrollAnchor(.bottom, for: .initialOffset)
    }
}

/// Snapshot of the viewport state derived from SwiftUI's `ScrollGeometry`.
/// Returned as the `Equatable` transform value of `.onScrollGeometryChange` so
/// SwiftUI only notifies when `isAtBottom` or `hasScrollableOverflow` flips
/// rather than on every scroll frame.
struct ScrollViewportMetrics: Equatable, Sendable {
    let isAtBottom: Bool
    let hasScrollableOverflow: Bool
}

extension ScrollViewportMetrics {
    init?(geometry: ScrollGeometry) {
        // Use `visibleRect.height` (the scroll view's full bounds height, matching
        // `UIScrollView.bounds.height`) rather than `containerSize.height`, which
        // already subtracts safe-area/content insets on iOS.
        let viewportHeight = geometry.visibleRect.height
        guard viewportHeight.isFinite, viewportHeight > 0 else { return nil }
        let minY = -geometry.contentInsets.top
        let maxY = max(minY, geometry.contentSize.height - viewportHeight + geometry.contentInsets.bottom)
        let visibleHeight = viewportHeight - geometry.contentInsets.top - geometry.contentInsets.bottom
        self.isAtBottom = geometry.contentOffset.y >= maxY - 8
        self.hasScrollableOverflow = geometry.contentSize.height > visibleHeight + 1
    }
}

/// Cross-platform bridge exposing live scroll bottom/overflow geometry and
/// user-drag notifications to `MessageListView` via `.onScrollGeometryChange`
/// and `.onScrollPhaseChange`.
@MainActor
final class ScrollViewportMonitor {
    private(set) var metrics: ScrollViewportMetrics?
    var onUserInteraction: (() -> Void)?

    /// True when the viewport is physically within 8pt of its maximum vertical
    /// offset (also true for non-scrollable short timelines).
    var isAtBottom: Bool? {
        metrics?.isAtBottom
    }

    /// True when the content is taller than the visible inset viewport.
    var hasScrollableOverflow: Bool? {
        metrics?.hasScrollableOverflow
    }

    func update(_ metrics: ScrollViewportMetrics?) {
        self.metrics = metrics
    }

    func reset() {
        metrics = nil
    }

    func handleScrollPhaseChange(_ phase: ScrollPhase) {
        if phase == .tracking || phase == .interacting {
            onUserInteraction?()
        }
    }
}

struct ScrollViewportMonitorModifier: ViewModifier {
    let monitor: ScrollViewportMonitor

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: ScrollViewportMetrics?.self) { geometry in
                ScrollViewportMetrics(geometry: geometry)
            } action: { _, newMetrics in
                monitor.update(newMetrics)
            }
            .onScrollPhaseChange { _, newPhase in
                monitor.handleScrollPhaseChange(newPhase)
            }
    }
}

#if os(iOS)
/// Guards the SwiftUI-backed `UIScrollView` against programmatic overscroll
/// past `-adjustedContentInset.top` or beyond the bottom bound when
/// `.contentMargins` or keyboard safe-area insets change on a short timeline.
/// Top overscroll clamps immediately; bottom overscroll clamps on the next
/// main-queue tick so an in-flight programmatic `scrollTo` is never truncated
/// while `LazyVStack` is still expanding `contentSize`.
/// Never touches `scrollView.delegate` and never interferes while the user is
/// tracking, dragging, or decelerating.
struct ScrollViewOffsetClamper: UIViewRepresentable {
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> ClamperAnchorView {
        let view = ClamperAnchorView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onMoveToWindow = { [weak coordinator = context.coordinator] anchor in
            coordinator?.attachIfNeeded(from: anchor)
        }
        return view
    }

    func updateUIView(_ uiView: ClamperAnchorView, context: Context) {
        context.coordinator.attachIfNeeded(from: uiView)
        context.coordinator.clampIfNeeded(allowBottomClamp: false)
    }

    final class ClamperAnchorView: UIView {
        var onMoveToWindow: ((UIView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onMoveToWindow?(self)
        }
    }

    @MainActor
    final class Coordinator {
        private weak var scrollView: UIScrollView?
        private var observations: [NSKeyValueObservation] = []
        private var isClamping = false
        private var deferredClampScheduled = false

        deinit {
            observations.removeAll()
        }

        func attachIfNeeded(from anchor: UIView) {
            var current = anchor.superview
            var found: UIScrollView?
            while let view = current {
                if let sv = view as? UIScrollView {
                    found = sv
                    break
                }
                current = view.superview
            }
            guard let found else { return }
            guard found !== scrollView else { return }
            observations.removeAll()
            scrollView = found

            observations.append(found.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.handleContentOffsetChange()
                }
            })
            observations.append(found.observe(\.adjustedContentInset, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.clampIfNeeded(allowBottomClamp: false)
                    self?.scheduleDeferredClamp()
                }
            })
            observations.append(found.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.clampIfNeeded(allowBottomClamp: false)
                    self?.scheduleDeferredClamp()
                }
            })
            clampIfNeeded(allowBottomClamp: false)
            scheduleDeferredClamp()
        }

        private func handleContentOffsetChange() {
            guard let sv = scrollView else { return }
            if sv.isTracking || sv.isDragging {
                return
            }
            clampIfNeeded(allowBottomClamp: false)
            guard sv.window != nil, sv.bounds.height > 0, !sv.isDecelerating else { return }
            let minY = -sv.adjustedContentInset.top
            let maxY = max(minY, sv.contentSize.height - sv.bounds.height + sv.adjustedContentInset.bottom)
            if sv.contentOffset.y > maxY + 0.5 {
                scheduleDeferredClamp()
            }
        }

        func clampIfNeeded(allowBottomClamp: Bool) {
            guard !isClamping,
                  let sv = scrollView,
                  sv.window != nil,
                  sv.bounds.height > 0,
                  !sv.isTracking,
                  !sv.isDragging,
                  !sv.isDecelerating else { return }

            let minY = -sv.adjustedContentInset.top
            let maxY = max(minY, sv.contentSize.height - sv.bounds.height + sv.adjustedContentInset.bottom)
            let currentY = sv.contentOffset.y
            let targetY: CGFloat
            if currentY < minY - 0.5 {
                targetY = minY
            } else if allowBottomClamp && currentY > maxY + 0.5 {
                targetY = maxY
            } else {
                return
            }

            isClamping = true
            sv.contentOffset.y = targetY
            isClamping = false
        }

        private func scheduleDeferredClamp() {
            guard !deferredClampScheduled else { return }
            deferredClampScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.deferredClampScheduled = false
                self.clampIfNeeded(allowBottomClamp: true)
            }
        }
    }
}
#endif

extension ChannelID {
    var contextKey: String {
        switch self {
        case .mesh:             "mesh"
        case .location(let ch): "geo:\(ch.geohash)"
        }
    }
}
