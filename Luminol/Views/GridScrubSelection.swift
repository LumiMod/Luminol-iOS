import SwiftUI
import UIKit

/// Pure, testable range-selection state machine for hold-and-drag scrub selection.
struct GridScrubSelectionState {
    enum Mode: Equatable {
        case selecting
        case deselecting
    }

    private(set) var isActive: Bool = false
    private(set) var mode: Mode = .selecting
    private(set) var anchorIndex: Int = 0
    private(set) var currentIndex: Int = 0
    private var preScrubSelection: Set<String> = []

    mutating func begin(at index: Int, orderedHashes: [String], currentSelection: Set<String>) -> Set<String> {
        guard index >= 0 && index < orderedHashes.count else { return currentSelection }
        preScrubSelection = currentSelection
        let hash = orderedHashes[index]
        mode = currentSelection.contains(hash) ? .deselecting : .selecting
        anchorIndex = index
        currentIndex = index
        isActive = true
        return applyRange(orderedHashes: orderedHashes)
    }

    mutating func update(to index: Int, orderedHashes: [String]) -> Set<String> {
        guard isActive, index >= 0 && index < orderedHashes.count else { return preScrubSelection }
        currentIndex = index
        return applyRange(orderedHashes: orderedHashes)
    }

    mutating func end() {
        isActive = false
        preScrubSelection.removeAll(keepingCapacity: false)
    }

    private func applyRange(orderedHashes: [String]) -> Set<String> {
        var result = preScrubSelection
        let lo = max(0, min(anchorIndex, currentIndex))
        let hi = min(orderedHashes.count - 1, max(anchorIndex, currentIndex))
        guard lo <= hi else { return result }
        if mode == .selecting {
            for i in lo...hi { result.insert(orderedHashes[i]) }
        } else {
            for i in lo...hi { result.remove(orderedHashes[i]) }
        }
        return result
    }
}

/// Non-`@Published` frame registry so updating cell coordinates during scrolling causes ZERO SwiftUI re-renders.
final class GridScrubFrameStore {
    var frames: [String: CGRect] = [:]

    func hitTest(globalPoint: CGPoint, orderedHashes: [String]) -> Int? {
        // 1. Exact cell hit
        for (idx, hash) in orderedHashes.enumerated() {
            if let rect = frames[hash], rect.contains(globalPoint) {
                return idx
            }
        }
        // 2. Nearest visible cell fallback across 2pt gaps / date section headers (<= 48pt)
        var bestIdx: Int? = nil
        var bestDistSq: CGFloat = 48.0 * 48.0
        for (idx, hash) in orderedHashes.enumerated() {
            guard let rect = frames[hash] else { continue }
            let clampedX = min(max(globalPoint.x, rect.minX), rect.maxX)
            let clampedY = min(max(globalPoint.y, rect.minY), rect.maxY)
            let dx = globalPoint.x - clampedX
            let dy = globalPoint.y - clampedY
            let distSq = dx * dx + dy * dy
            if distSq <= bestDistSq {
                bestDistSq = distSq
                bestIdx = idx
            }
        }
        return bestIdx
    }
}

struct GridScrubFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct TrackScrubCellFrameModifier: ViewModifier {
    let id: String
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.background(
                GeometryReader { geo in
                    Color.clear.preference(
                        key: GridScrubFramesKey.self,
                        value: [id: geo.frame(in: .global)]
                    )
                }
            )
        } else {
            content
        }
    }
}

private struct ConditionalContextMenuModifier<MenuContent: View>: ViewModifier {
    let enabled: Bool
    let menuContent: () -> MenuContent

    func body(content: Content) -> some View {
        if enabled {
            content.contextMenu { menuContent() }
        } else {
            content
        }
    }
}

extension View {
    func trackScrubCellFrame(id: String, enabled: Bool) -> some View {
        modifier(TrackScrubCellFrameModifier(id: id, enabled: enabled))
    }

    func conditionalContextMenu<MenuContent: View>(
        enabled: Bool,
        @ViewBuilder menuItems: @escaping () -> MenuContent
    ) -> some View {
        modifier(ConditionalContextMenuModifier(enabled: enabled, menuContent: menuItems))
    }
}

/// Attaches a single `UILongPressGestureRecognizer` directly onto the enclosing `UIScrollView`.
/// - Normal vertical swipes move immediately (> 12 pt) and fail the long-press, keeping 120 Hz scrolling intact.
/// - Holding briefly (~0.22 s) on a cell activates haptic scrub-selection, locks scrolling,
///   selects/deselects a contiguous range smoothly, and auto-scrolls near the top/bottom edges.
struct ScrollViewScrubBridge: UIViewRepresentable {
    let isEnabled: Bool
    let orderedHashes: [String]
    let frameStore: GridScrubFrameStore
    @Binding var selectedHashes: Set<String>

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.onAttached = { [weak coordinator = context.coordinator] scrollView in
            coordinator?.attach(to: scrollView)
        }
        return v
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        context.coordinator.parent = self
        if let sv = uiView.enclosingScrollView() {
            context.coordinator.attach(to: sv)
        }
        context.coordinator.syncEnabled(isEnabled)
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class ProbeView: UIView {
        var onAttached: ((UIScrollView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil, let sv = enclosingScrollView() {
                onAttached?(sv)
            }
        }

        func enclosingScrollView() -> UIScrollView? {
            var cur = superview
            while let v = cur {
                if let sv = v as? UIScrollView { return sv }
                cur = v.superview
            }
            return nil
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: ScrollViewScrubBridge
        private weak var scrollView: UIScrollView?
        private var longPress: UILongPressGestureRecognizer?
        private var displayLink: CADisplayLink?
        private var lastOrderedHashes: [String] = []
        private var lastGlobalPoint: CGPoint = .zero
        private var state = GridScrubSelectionState()
        private let impactGen = UIImpactFeedbackGenerator(style: .light)
        private let selectGen = UISelectionFeedbackGenerator()
        private var wasScrollEnabled = true

        private final class WeakDisplayLinkProxy {
            weak var target: Coordinator?
            init(_ target: Coordinator) { self.target = target }
            @objc func tick() { target?.autoScrollTick() }
        }

        init(_ parent: ScrollViewScrubBridge) {
            self.parent = parent
            self.lastOrderedHashes = parent.orderedHashes
        }

        deinit {
            stopAutoScroll()
        }

        func attach(to sv: UIScrollView) {
            guard scrollView !== sv else { return }
            detach()
            scrollView = sv
            let lp = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            lp.minimumPressDuration = 0.22
            lp.allowableMovement = 12
            lp.cancelsTouchesInView = true
            lp.delegate = self
            lp.isEnabled = parent.isEnabled
            sv.addGestureRecognizer(lp)
            longPress = lp
        }

        func syncEnabled(_ enabled: Bool) {
            longPress?.isEnabled = enabled
            if !enabled {
                if state.isActive { endScrub() }
                parent.frameStore.frames.removeAll(keepingCapacity: false)
            } else if state.isActive && lastOrderedHashes != parent.orderedHashes {
                // P2-12: Cancel active scrub if live-sync mutated the grid list mid-drag.
                endScrub()
            }
            lastOrderedHashes = parent.orderedHashes
        }

        func detach() {
            endScrub()
            if let lp = longPress, let sv = scrollView {
                sv.removeGestureRecognizer(lp)
            }
            longPress = nil
            scrollView = nil
        }

        // MARK: - UIGestureRecognizerDelegate

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard parent.isEnabled, let sv = scrollView else { return false }
            let globalPt = gestureRecognizer.location(in: nil)
            // Also verify point sits inside the visible scroll view viewport
            let viewport = sv.convert(sv.bounds, to: nil)
            guard viewport.contains(globalPt) else { return false }
            return parent.frameStore.hitTest(globalPoint: globalPt, orderedHashes: parent.orderedHashes) != nil
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Do not fire concurrently while scrub is active; allow normal pan to win before hold completes
            if state.isActive { return false }
            return true
        }

        // MARK: - Long-Press Scrub Lifecycle

        @objc private func handleLongPress(_ gr: UILongPressGestureRecognizer) {
            switch gr.state {
            case .began:
                guard parent.isEnabled, let sv = scrollView else { return }
                let pt = gr.location(in: nil)
                lastGlobalPoint = pt
                guard let hitIdx = parent.frameStore.hitTest(globalPoint: pt, orderedHashes: parent.orderedHashes) else {
                    return
                }
                impactGen.prepare()
                selectGen.prepare()
                impactGen.impactOccurred()

                wasScrollEnabled = sv.isScrollEnabled
                sv.isScrollEnabled = false

                let next = state.begin(
                    at: hitIdx,
                    orderedHashes: parent.orderedHashes,
                    currentSelection: parent.selectedHashes
                )
                parent.selectedHashes = next
                startAutoScroll()

            case .changed:
                guard state.isActive else { return }
                lastGlobalPoint = gr.location(in: nil)
                updateSelectionAtCurrentPoint()

            case .ended, .cancelled, .failed:
                endScrub()

            default:
                break
            }
        }

        private func updateSelectionAtCurrentPoint() {
            guard state.isActive else { return }
            guard let hitIdx = parent.frameStore.hitTest(globalPoint: lastGlobalPoint, orderedHashes: parent.orderedHashes) else {
                return
            }
            if hitIdx != state.currentIndex {
                selectGen.selectionChanged()
                let next = state.update(to: hitIdx, orderedHashes: parent.orderedHashes)
                if next != parent.selectedHashes {
                    parent.selectedHashes = next
                }
            }
        }

        private func startAutoScroll() {
            stopAutoScroll()
            let proxy = WeakDisplayLinkProxy(self)
            let link = CADisplayLink(target: proxy, selector: #selector(WeakDisplayLinkProxy.tick))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        private func stopAutoScroll() {
            displayLink?.invalidate()
            displayLink = nil
        }

        @objc private func autoScrollTick() {
            guard state.isActive, let sv = scrollView else {
                stopAutoScroll()
                return
            }
            let viewport = sv.convert(sv.bounds, to: nil)
            let edgeZone: CGFloat = 64.0
            let maxStep: CGFloat = 14.0
            var deltaY: CGFloat = 0

            if lastGlobalPoint.y < viewport.minY + edgeZone {
                let ratio = min(1.0, max(0.0, (viewport.minY + edgeZone - lastGlobalPoint.y) / edgeZone))
                deltaY = -maxStep * ratio
            } else if lastGlobalPoint.y > viewport.maxY - edgeZone {
                let ratio = min(1.0, max(0.0, (lastGlobalPoint.y - (viewport.maxY - edgeZone)) / edgeZone))
                deltaY = maxStep * ratio
            }

            if abs(deltaY) > 0.25 {
                let minOffsetY = -sv.adjustedContentInset.top
                let maxOffsetY = max(minOffsetY, sv.contentSize.height - sv.bounds.height + sv.adjustedContentInset.bottom)
                let newY = min(maxOffsetY, max(minOffsetY, sv.contentOffset.y + deltaY))
                if abs(newY - sv.contentOffset.y) > 0.25 {
                    sv.contentOffset.y = newY
                    updateSelectionAtCurrentPoint()
                }
            }
        }

        private func endScrub() {
            stopAutoScroll()
            if state.isActive {
                state.end()
                scrollView?.isScrollEnabled = wasScrollEnabled
            }
        }
    }
}
