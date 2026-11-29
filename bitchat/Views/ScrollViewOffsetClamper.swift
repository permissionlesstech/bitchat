import SwiftUI
#if os(iOS)
import UIKit
#endif

struct ScrollChromeInsetsModifier: ViewModifier {
    let top: CGFloat
    let bottom: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            content
                .contentMargins(.top, top, for: .scrollContent)
                .contentMargins(.bottom, bottom, for: .scrollContent)
                .contentMargins(.top, top, for: .scrollIndicators)
                .contentMargins(.bottom, bottom, for: .scrollIndicators)
        } else {
            content
        }
    }
}

#if os(iOS)
/// Guards the SwiftUI-backed `UIScrollView` against programmatic overscroll
/// past `-adjustedContentInset.top` or beyond the bottom bound when
/// `.contentMargins` or keyboard safe-area insets change on a short timeline.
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
        context.coordinator.clampIfNeeded()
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
            guard let found, found !== scrollView else { return }
            observations.removeAll()
            scrollView = found

            observations.append(found.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.clampIfNeeded()
                }
            })
            observations.append(found.observe(\.adjustedContentInset, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.clampIfNeeded()
                    self?.scheduleDeferredClamp()
                }
            })
            observations.append(found.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.clampIfNeeded()
                    self?.scheduleDeferredClamp()
                }
            })
            clampIfNeeded()
        }

        func clampIfNeeded() {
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
            let clampedY = min(max(currentY, minY), maxY)
            guard abs(currentY - clampedY) > 0.5 else { return }

            isClamping = true
            sv.contentOffset.y = clampedY
            isClamping = false
        }

        private func scheduleDeferredClamp() {
            DispatchQueue.main.async { [weak self] in
                self?.clampIfNeeded()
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
