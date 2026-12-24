import SwiftUI
import UIKit

/// Observe the original finger path before the page is transformed by UIKit.
/// Never win a gesture or hold back text selection, pinching or an edge swipe.
private final class PaperContact: UIGestureRecognizer {
    private var start: CGPoint = .zero
    private var beganAt: TimeInterval = 0
    private var movement: CGFloat = 0
    private var elapsed: TimeInterval = 0
    private var single = true

    var isTap: Bool { single && movement <= 10 && elapsed <= 0.45 }
    var allowsCurl: Bool {
        // A quick flick is valid. A small held drag must leave progress intact.
        single && (movement >= min(60, (view?.bounds.width ?? 400) * 0.12)
                   || (movement > 10 && elapsed < 0.30))
    }

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first else { return }
        single = numberOfTouches <= 1 && touches.count == 1
        start = touch.location(in: view)
        beganAt = touch.timestamp
        elapsed = 0
        movement = 0
    }

    private func record(_ touches: Set<UITouch>) {
        guard let touch = touches.first else { return }
        let point = touch.location(in: view)
        movement = max(movement, hypot(point.x - start.x, point.y - start.y))
        elapsed = touch.timestamp - beganAt
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { record(touches) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        record(touches)
        state = .failed
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        single = false
        state = .failed
    }
}

/// The image leaf supplies the zoom action. Only taps on its centre have to
/// wait for a possible second tap. A side tap is always a page turn at fit.
@MainActor protocol ComicZoomTarget: AnyObject {
    func toggleZoom(at point: CGPoint)
}

/// Native, interactive page curling. Only the visible leaf and its neighbours
/// have controllers; a 500-page archive never becomes 500 decoded images.
struct BookPageCurl<Content: View>: UIViewControllerRepresentable {
    @Binding var index: Int
    let count: Int
    let style: ReadingStyle
    let wide: Bool
    let reduceMotion: Bool
    let zoomed: Bool
    let turningChanged: (Bool) -> Void
    let pageBackground: UIColor
    var contentRevision: AnyHashable? = nil
    let pageTap: (CGFloat) -> Void
    @ViewBuilder let content: (Int) -> Content

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let controller = UIPageViewController(
            transitionStyle: reduceMotion ? .scroll : .pageCurl,
            navigationOrientation: .horizontal,
            options: reduceMotion ? nil : [.spineLocation: NSNumber(value: (style == .rightToLeft
                ? UIPageViewController.SpineLocation.max : .min).rawValue)])
        controller.view.backgroundColor = pageBackground
        controller.view.accessibilityIdentifier = "reader.book"
        if !reduceMotion { controller.isDoubleSided = false }
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        context.coordinator.installTaps(on: controller)
        context.coordinator.synchronize(controller, animated: false)
        return controller
    }

    func updateUIViewController(_ controller: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        controller.view.backgroundColor = pageBackground
        context.coordinator.synchronize(controller, animated: !reduceMotion)
    }

    static func dismantleUIViewController(_ controller: UIPageViewController, coordinator: Coordinator) {
        controller.dataSource = nil
        controller.delegate = nil
        coordinator.disposed = true
        coordinator.cache.removeAll()
    }

    final class Leaf: UIHostingController<Content> {
        let position: Int
        var contentRevision: AnyHashable?
        init(position: Int, content: Content) {
            self.position = position
            super.init(rootView: content)
            safeAreaRegions = []
            view.backgroundColor = .black
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
        var parent: BookPageCurl
        var cache: [Int: Leaf] = [:]
        var disposed = false
        private var transitioning = false

        init(_ parent: BookPageCurl) { self.parent = parent }

        private let contact = PaperContact(target: nil, action: nil)
        private weak var doubleTap: UITapGestureRecognizer?
        private weak var centreTap: UITapGestureRecognizer?
        private var nativeGestures: [UIGestureRecognizer] = []

        func installTaps(on controller: UIPageViewController) {
            nativeGestures = controller.gestureRecognizers
            // UIKit's narrow curl hotspots would otherwise turn a second page.
            for gesture in nativeGestures where gesture is UITapGestureRecognizer {
                gesture.isEnabled = false
            }
            contact.cancelsTouchesInView = false
            contact.delaysTouchesEnded = false
            controller.view.addGestureRecognizer(contact)
            let side = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            let centre = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            let double = UITapGestureRecognizer(target: self, action: #selector(zoom(_:)))
            double.numberOfTapsRequired = 2
            doubleTap = double
            centreTap = centre
            centre.require(toFail: double)
            for gesture in [side, centre, double] {
                gesture.cancelsTouchesInView = false
                gesture.delegate = self
                controller.view.addGestureRecognizer(gesture)
            }
        }

        private func canvas(under view: UIView?) -> (UIView & ComicZoomTarget)? {
            var current = view
            while let node = current {
                if let image = node as? (UIView & ComicZoomTarget) { return image }
                current = node.superview
            }
            return nil
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard !disposed, let view = gesture.view, view.bounds.width > 0 else { return false }
            var current = touch.view
            while let node = current, node !== view {
                if node is UIControl { return false }
                if let text = node as? UITextView, text.selectedRange.length > 0 { return false }
                current = node.superview
            }
            let fraction = touch.location(in: view).x / view.bounds.width
            let middle = parent.style.tapStep(at: fraction) == 0
            if gesture === doubleTap {
                return (middle || parent.zoomed) && canvas(under: touch.view) != nil
            }
            return gesture === centreTap ? middle : !middle && !parent.zoomed
        }

        @objc private func zoom(_ tap: UITapGestureRecognizer) {
            guard let view = tap.view,
                  let image = canvas(under: view.hitTest(tap.location(in: view), with: nil)) else { return }
            image.toggleZoom(at: tap.location(in: image))
        }

        @objc private func tapped(_ tap: UITapGestureRecognizer) {
            guard !disposed, contact.isTap, let view = tap.view, view.bounds.width > 0 else { return }
            parent.pageTap(tap.location(in: view).x / view.bounds.width)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        private func reportTurning(_ value: Bool) {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.disposed else { return }
                self.parent.turningChanged(value)
            }
        }

        private var anchor: Int { parent.style.leaf(at: parent.index, count: parent.count, wide: parent.wide) }

        private func leaf(_ position: Int) -> Leaf {
            if let cached = cache[position] { return cached }
            let controller = Leaf(position: position, content: parent.content(position))
            controller.contentRevision = parent.contentRevision
            controller.view.backgroundColor = parent.pageBackground
            cache[position] = controller
            return controller
        }

        private func neighbour(_ position: Int, after: Bool) -> Int? {
            parent.style.turn(from: position, count: parent.count, wide: parent.wide,
                              forward: parent.style == .rightToLeft ? !after : after)
        }

        func synchronize(_ controller: UIPageViewController, animated: Bool) {
            guard !disposed, !transitioning, parent.count > 0 else { return }
            let position = anchor
            for (key, leaf) in cache {
                // Comic leaves are scoped to one chapter/style. Updating the
                // controls or saving progress does not change their contents.
                if let revision = parent.contentRevision, revision == leaf.contentRevision { continue }
                leaf.contentRevision = parent.contentRevision
                leaf.rootView = parent.content(key)
                leaf.view.backgroundColor = parent.pageBackground
            }
            for gesture in nativeGestures where !(gesture is UITapGestureRecognizer) {
                if let pan = gesture as? UIPanGestureRecognizer { pan.maximumNumberOfTouches = 1 }
                gesture.isEnabled = !parent.zoomed
            }
            guard (controller.viewControllers?.first as? Leaf)?.position != position else {
                trim(around: position)
                return
            }
            let current = (controller.viewControllers?.first as? Leaf)?.position
            let forward = current.map { position > $0 } ?? true
            let physicalForward = parent.style == .rightToLeft ? !forward : forward
            transitioning = true
            reportTurning(true)
            controller.setViewControllers([leaf(position)], direction: physicalForward ? .forward : .reverse,
                                          animated: animated && current != nil) { [weak self, weak controller] _ in
                guard let self, let controller, !self.disposed else { return }
                self.transitioning = false
                self.reportTurning(false)
                self.trim(around: position)
                // A slider or bookmark can move again while a turn is running.
                // Apply the latest target after UIKit finishes, never overlap turns.
                if self.anchor != (controller.viewControllers?.first as? Leaf)?.position { self.synchronize(controller, animated: false) }
            }
        }

        private func trim(around position: Int) {
            let keep = Set([position, neighbour(position, after: false), neighbour(position, after: true)].compactMap { $0 })
            cache = cache.filter { keep.contains($0.key) }
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                viewControllerBefore viewController: UIViewController) -> UIViewController? {
            guard !parent.zoomed, let current = viewController as? Leaf,
                  let previous = neighbour(current.position, after: false) else { return nil }
            return leaf(previous)
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                viewControllerAfter viewController: UIViewController) -> UIViewController? {
            guard !parent.zoomed, let current = viewController as? Leaf,
                  let next = neighbour(current.position, after: true) else { return nil }
            return leaf(next)
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                willTransitionTo pendingViewControllers: [UIViewController]) {
            transitioning = true
            reportTurning(true)
        }

        func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            transitioning = false
            reportTurning(false)
            guard !disposed else { return }
            // UIKit can report a completed turn for a small drag that was
            // held near the edge. Snap back to the unmodified binding below.
            if completed, contact.allowsCurl, let current = pageViewController.viewControllers?.first as? Leaf {
                // Cancelled drags must not save the prospective page as progress.
                parent.index = current.position
                trim(around: current.position)
            }
            synchronize(pageViewController, animated: false)
        }
    }
}
