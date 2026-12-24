import Foundation
import SwiftUI
import UIKit
import ReadiumShared
import ReadiumStreamer
import ReadiumNavigator

/// Keep the publisher's XHTML, stylesheet, fonts and illustrations together in
/// Readium. The existing text index still serves search, narration and notes.
struct EPUBDisplay: Equatable {
    var style: ReadingStyle
    var facing: Bool
    var night: Bool
    var paper: Bool
    var size: Double

    var preferences: EPUBPreferences {
        EPUBPreferences(
            backgroundColor: .init(rawValue: night ? 0x161616 : (paper ? 0xF9F5E6 : 0xFFFFFF)),
            columnCount: facing ? .two : .one, fontSize: size / 16,
            publisherStyles: true, readingProgression: style == .rightToLeft ? .rtl : .ltr,
            // Reversing taps must not make Readium force vertical scrolling for CJK.
            scroll: style == .vertical, theme: night ? .dark : .light, verticalText: false
        )
    }
}

struct EPUBPage: Equatable {
    let location: BookLocation
    let visible: ClosedRange<Double>
    let index: Int
    let count: Int
}

/// A long XHTML resource can correspond to several entries in the old
/// UTF-16 text index. Keep both coordinates, including for existing libraries.
private struct EPUBSpine {
    let chapters: [EbookChapter]
    let units: [String: [Int]]
    let links: [String: ReadiumShared.Link]
    let order: [ReadiumShared.Link]

    init(chapters: [EbookChapter], publication: Publication) throws {
        self.chapters = chapters
        let groups = Dictionary(grouping: chapters.indices) { chapters[$0].spinePath ?? "" }
        let order = publication.readingOrder.filter { groups[$0.url().path] != nil }
        let links = Dictionary(order.map { ($0.url().path, $0) }, uniquingKeysWith: { first, _ in first })
        guard !order.isEmpty, groups[""] == nil, groups.keys.allSatisfy({ links[$0] != nil }) else {
            throw ComicError.emptyChapter
        }
        self.units = groups
        self.links = links
        self.order = order
    }

    func progression(_ location: BookLocation) -> Double {
        if let saved = location.epubProgression, saved.isFinite { return min(1, max(0, saved)) }
        let chapter = chapters[location.unit]
        let length = max(1, chapter.spineUTF16Length)
        let offset = min(length, max(0, location.offset))
        return min(1, Double(chapter.spineUTF16Start + offset) / Double(length))
    }

    func locator(_ location: BookLocation) -> Locator? {
        guard chapters.indices.contains(location.unit), let path = chapters[location.unit].spinePath,
              let link = links[path] else { return nil }
        return Locator(href: link.url(), mediaType: link.mediaType ?? .xhtml,
                       locations: .init(progression: progression(location)))
    }

    func openingLocator(_ location: BookLocation, scroll: Bool) -> Locator? {
        guard var target = locator(location) else { return nil }
        if location.epubProgression != nil {
            let chapter = chapters[location.unit]
            let end = (Double(chapter.spineUTF16Start) + location.fraction * Double(chapter.text.utf16.count))
                / Double(max(1, chapter.spineUTF16Length))
            target.locations.progression = EPUBPageAnchor(start: progression(location)).landing(end: end, scroll: scroll)
        }
        return target
    }

    func page(_ resource: NavigatorViewport.Resource, scroll: Bool) -> EPUBPage? {
        let range = resource.progression
        guard let indices = units[resource.href.path], let first = indices.first,
              range.lowerBound.isFinite, range.upperBound.isFinite else { return nil }
        let start = max(0, min(1, range.lowerBound)), end = max(0, min(1, range.upperBound))
        let span = end - start
        guard span > 0 else { return nil } // WebKit has not finished the first layout.
        let screens = min(1_000_000, 1 / span)
        let count = max(1, Int(scroll ? ceil(screens) : screens.rounded()))
        let index = min(count - 1, Int((start * screens).rounded()))
        let length = max(1, chapters[first].spineUTF16Length)
        let absolute = Int((start * Double(length)).rounded(.down))
        let unit = indices.last(where: { chapters[$0].spineUTF16Start <= absolute }) ?? first
        let chapter = chapters[unit]
        let localLength = max(1, chapter.text.utf16.count)
        let offset = min(localLength - 1, max(0, absolute - chapter.spineUTF16Start))
        let progress = (end * Double(length) - Double(chapter.spineUTF16Start)) / Double(localLength)
        let location = BookLocation(unit: unit, offset: offset, fraction: min(1, max(0, progress)),
                                    epubProgression: start)
        return EPUBPage(location: location, visible: start...end, index: index, count: count)
    }
}

@MainActor @Observable
final class EPUBSession: EPUBNavigatorDelegate {
    struct Tap: Equatable {
        let id = UUID()
        let fraction: CGFloat
    }

    let controller: EPUBNavigatorViewController
    @ObservationIgnored weak var host: EPUBPageHost?
    private let spine: EPUBSpine
    private var display: EPUBDisplay
    private(set) var page: EPUBPage?
    private(set) var tap: Tap?
    var notice: String?
    private let initialLocation: BookLocation
    @ObservationIgnored private var pendingStart: BookLocation?
    @ObservationIgnored private var resumeCheck: Task<Void, Never>?
    @ObservationIgnored private var provisionalPage: EPUBPage?
    @ObservationIgnored private var navigation: Task<Void, Never>?

    // Park at most one settled page after an explicit close. A new reader
    // must take it exclusively, and only after UIKit detached its old host.
    @ObservationIgnored private var pendingMoves = 0
    private static var parked: EPUBSession?
    private static var expiry: Task<Void, Never>?

    static func discardParked() {
        expiry?.cancel()
        expiry = nil
        parked = nil
    }

    private func ready(at location: BookLocation) -> Bool {
        page?.location == location && pendingMoves == 0 && pendingStart == nil &&
            resumeCheck == nil && controller.currentSelection == nil && notice == nil
    }

    func park(at location: BookLocation) {
        guard ready(at: location), host != nil else { return }
        Self.discardParked()
        Self.parked = self
        Self.expiry = Task {
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            if !Task.isCancelled { Self.discardParked() }
        }
    }

    @ObservationIgnored private weak var source: OpenBook?
    private final class OpenBook {
        let digest: String
        let size: Int
        let modified: Date
        let publication: Publication
        let spine: EPUBSpine
        init(_ digest: String, _ size: Int, _ modified: Date, _ publication: Publication, _ spine: EPUBSpine) {
            self.digest = digest
            self.size = size
            self.modified = modified
            self.publication = publication
            self.spine = spine
        }
    }
    private static let publications: NSCache<NSURL, OpenBook> = {
        let cache = NSCache<NSURL, OpenBook>()
        cache.countLimit = 1
        return cache
    }()

    static func open(_ url: URL, digest: String, chapters: [EbookChapter], location: BookLocation,
                     display: EPUBDisplay) async throws -> EPUBSession {
        try Task.checkCancellation()
        guard let file = FileURL(url: url) else { throw ComicError.missingFile }
        let info = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let candidate = parked
        discardParked()
        if let hit = publications.object(forKey: url as NSURL), hit.digest == digest,
           hit.size == info.fileSize, hit.modified == info.contentModificationDate,
           hit.spine.chapters.count == chapters.count {
            if let candidate, candidate.source === hit, candidate.display == display,
               candidate.controller.parent == nil, candidate.controller.viewIfLoaded?.window == nil,
               candidate.ready(at: location) {
                candidate.tap = nil
                candidate.navigation = nil
                #if targetEnvironment(simulator)
                candidate.completedCurls = 0
                candidate.reused = true
                #endif
                return candidate
            }
            let session = try EPUBSession(publication: hit.publication, map: hit.spine, location: location, display: display)
            session.source = hit
            return session
        }
        let retriever = AssetRetriever(httpClient: DefaultHTTPClient())
        let asset = try await retriever.retrieve(url: file).get()
        try Task.checkCancellation()
        // Keep books local. Layout needs the SDK's own WKUserScripts, not
        // scripts or network resources supplied by an imported document.
        let opener = PublicationOpener(parser: EPUBParser(), onCreatePublication: { manifest, container, _ in
            let html = Set((manifest.readingOrder + manifest.resources)
                .filter { $0.mediaType?.isHTML == true }.map { $0.url().path })
            container = TransformingContainer(container: container) { href, resource in
                guard html.contains(href.path) else { return resource }
                return resource.map { data in EbookContent.offlineChapter(data) }
            }
        })
        let publication = try await opener.open(asset: asset, allowUserInteraction: false).get()
        try Task.checkCancellation()
        let map = try EPUBSpine(chapters: chapters, publication: publication)
        let session = try EPUBSession(publication: publication, map: map, location: location, display: display)
        if let size = info.fileSize, let modified = info.contentModificationDate {
            let entry = OpenBook(digest, size, modified, publication, map)
            publications.setObject(entry, forKey: url as NSURL)
            session.source = entry
        }
        return session
    }

    private init(publication: Publication, map: EPUBSpine, location: BookLocation,
                 display: EPUBDisplay) throws {
        spine = map
        initialLocation = location
        if location.epubProgression != nil && map.progression(location) > 0 { pendingStart = location }
        self.display = display
        controller = try EPUBNavigatorViewController(
            publication: publication, initialLocation: map.openingLocator(location, scroll: display.style == .vertical),
            readingOrder: map.order.count == publication.readingOrder.count ? nil : map.order,
            config: .init(preferences: display.preferences, contentInset: [
                .compact: (top: 20, bottom: 40), .regular: (top: 62, bottom: 68)
            ])
        )
        controller.delegate = self
    }

    // When first attached after a gallery or custom-layout session the
    // navigator still has the location from opening the book. Wait for its
    // initial layout before jumping to the actual reading position.
    func restore(_ target: BookLocation) {
        if let page {
            if !contains(target) || target.epubProgression != nil && page.location != target { go(target) }
        } else if target != initialLocation { pendingStart = target }
    }

    func configure(_ next: EPUBDisplay) {
        guard display != next else { return }
        display = next
        controller.submitPreferences(next.preferences)
    }

    func contains(_ location: BookLocation) -> Bool {
        guard let page, spine.chapters.indices.contains(location.unit),
              spine.chapters[location.unit].spinePath == spine.chapters[page.location.unit].spinePath else { return false }
        return EPUBPageAnchor(start: spine.progression(location)).isVisible(in: page.visible)
    }

    func canStep(_ delta: Int) -> Bool {
        guard let page else { return false }
        let path = spine.chapters[page.location.unit].spinePath
        return delta > 0 ? page.visible.upperBound < 0.999999 || path != spine.order.last?.url().path
                         : page.visible.lowerBound > 0.000001 || path != spine.order.first?.url().path
    }

    // Readium rejects moves while a previous page transition is running.
    // Serialize taps so a double tap at the edge turns two pages.
    func step(_ delta: Int, animated: Bool) {
        cancelResume()
        let previous = navigation
        pendingMoves += 1
        navigation = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { self.pendingMoves -= 1 }
            guard !Task.isCancelled else { return }
            if animated, display.style != .vertical, let host, host.curlEnabled {
                guard await host.curl(delta: delta, style: display.style) else { return }
                #if targetEnvironment(simulator)
                completedCurls += 1
                #endif
                return
            }
            let options = NavigatorGoOptions(animated: animated)
            if display.style == .vertical, let page,
               delta > 0 ? page.visible.upperBound < 0.999999 : page.visible.lowerBound > 0.000001 {
                let span = page.visible.upperBound - page.visible.lowerBound
                var target = page.location
                target.epubProgression = page.visible.lowerBound + Double(delta) * span * 0.94
                if let locator = spine.locator(target) { _ = await controller.go(to: locator, options: options) }
            } else if delta > 0 { await controller.goForward(options: options) }
            else { await controller.goBackward(options: options) }
        }
    }

    func seek(page index: Int) {
        guard let page else { return }
        var target = page.location
        target.epubProgression = Double(index) * (page.visible.upperBound - page.visible.lowerBound)
        go(target)
    }

    func go(_ target: BookLocation, matchText: Bool = false) {
        guard let locator = spine.locator(target) else { return }
        cancelResume()
        if page == nil && !controller.isViewLoaded { pendingStart = target; return }
        let previous = navigation
        pendingMoves += 1
        navigation = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { self.pendingMoves -= 1 }
            guard !Task.isCancelled else { return }
            // Readium reports success for opening the resource even when a
            // quotation is not found. Establish a fallback position first.
            guard await controller.go(to: locator, options: .init()), !Task.isCancelled else { return }
            if matchText {
                let text = spine.chapters[target.unit].text as NSString
                if target.offset >= 0, target.offset < text.length {
                    let range = text.rangeOfComposedCharacterSequences(for:
                        NSRange(location: target.offset, length: min(48, text.length - target.offset)))
                    let quote = text.substring(with: range).prefix { !$0.isNewline && $0 != "\u{FFFC}" }
                    if quote.count >= 3 {
                        var exact = locator
                        exact.text.highlight = String(quote)
                        _ = await controller.go(to: exact, options: .init())
                    }
                }
            }
        }
    }

    func navigator(_ navigator: any ViewportObservingNavigator, viewportDidChange viewport: NavigatorViewport?) {
        guard let resource = viewport?.resources.first,
              let next = spine.page(resource, scroll: display.style == .vertical) else { return }
        if let target = pendingStart {
            if target == initialLocation, target.epubProgression != nil {
                // The first viewport can still be the chapter cover. Do not
                // publish it to the autosave task while images change layout.
                let same = spine.chapters[target.unit].spinePath == spine.chapters[next.location.unit].spinePath
                let anchor = EPUBPageAnchor(start: spine.progression(target))
                // An exact page start can accept input immediately. A chapter
                // cover or a shifted range still needs the layout settling check.
                if same, abs(next.visible.lowerBound - anchor.start) < 0.0000001,
                   anchor.isVisible(in: next.visible) {
                    cancelResume()
                    publish(next)
                    return
                }
                provisionalPage = next
                if resumeCheck == nil { verifyResume(target) }
                return
            }
            pendingStart = nil
            if let locator = spine.locator(target), locator.href != resource.href ||
                !next.visible.contains(spine.progression(target)) || spine.progression(target) == next.visible.upperBound {
                go(target, matchText: target.epubProgression == nil && target.offset > 0)
                return
            }
        }
        publish(next)
    }

    private func cancelResume() {
        resumeCheck?.cancel()
        resumeCheck = nil
        pendingStart = nil
        provisionalPage = nil
    }

    private func verifyResume(_ target: BookLocation) {
        let anchor = EPUBPageAnchor(start: spine.progression(target))
        resumeCheck = Task { [weak self] in
            // Readium coalesces viewport notifications for 300 ms and does
            // not send one when a jump stays on the same page. Always finish
            // using the latest observed viewport, even after a rejected jump.
            for attempt in 0...2 {
                do { try await Task.sleep(for: .milliseconds(attempt == 0 ? 450 : 650)) }
                catch { return }
                guard !Task.isCancelled, let self, let current = provisionalPage,
                      pendingStart == target else { return }
                let sameResource = spine.chapters[target.unit].spinePath == spine.chapters[current.location.unit].spinePath
                guard attempt < 2, !(sameResource && anchor.isVisible(in: current.visible)),
                      var locator = spine.locator(target) else {
                    cancelResume()
                    publish(current)
                    return
                }
                if sameResource {
                    locator.locations.progression = anchor.retry(pageCount: current.count, scroll: display.style == .vertical)
                }
                _ = await controller.go(to: locator, options: .init(animated: false))
            }
        }
    }

    private func publish(_ next: EPUBPage) {
        page = next
        #if targetEnvironment(simulator)
        checkLayout()
        #endif
    }

    func navigator(_ navigator: VisualNavigator, didTapAt point: CGPoint) {
        let width = controller.view.bounds.width
        if width > 0 { tap = Tap(fraction: point.x / width) }
    }

    func navigator(_ navigator: Navigator, presentError error: NavigatorError) {
        notice = "这本书不允许复制所选文字。"
    }

    func navigator(_ navigator: Navigator, presentExternalURL url: URL) {
        notice = "书内的外部链接不会自动打开。"
    }

    #if targetEnvironment(simulator)
    private(set) var reused = false
    private(set) var completedCurls = 0
    private(set) var layoutProbe: String?
    @ObservationIgnored private var probing: Task<Void, Never>?

    private func checkLayout() {
        guard ProcessInfo.processInfo.arguments.contains("--ebook-layout-check") else { return }
        probing?.cancel()
        probing = Task { [weak self] in
            guard let self else { return }
            for _ in 0..<20 {
                let result = try? await controller.evaluateJavaScript(ebookLayoutProbe).get() as? String
                guard !Task.isCancelled else { return }
                layoutProbe = result ?? "pending"
                if layoutProbe != "pending" { return }
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            }
        }
    }
    #endif
}

/// Keep a single live navigator for links, selection and saved locations.
/// During a turn UIKit curls only the two visible WebKit snapshots.
@MainActor
final class EPUBPageHost: UIViewController, UIGestureRecognizerDelegate {
    private let reader: EPUBNavigatorViewController
    private let pan = UIPanGestureRecognizer()
    private var style: ReadingStyle = .vertical
    private var swipe: ((Int) -> Void)?
    var curlEnabled: Bool { pan.isEnabled && viewIfLoaded?.window != nil }

    init(reader: EPUBNavigatorViewController) {
        self.reader = reader
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(reader)
        reader.view.frame = view.bounds
        reader.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        reader.view.accessibilityIdentifier = "reader.book"
        view.addSubview(reader.view)
        reader.didMove(toParent: self)
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        pan.addTarget(self, action: #selector(dragged(_:)))
        view.addGestureRecognizer(pan)
    }

    func configure(style: ReadingStyle, reduceMotion: Bool, swipe: @escaping (Int) -> Void) {
        self.style = style
        self.swipe = swipe
        pan.isEnabled = style != .vertical && !reduceMotion
    }

    func detach() {
        swipe = nil
        pan.isEnabled = false
        guard reader.parent === self else { return }
        reader.willMove(toParent: nil)
        reader.view.removeFromSuperview()
        reader.removeFromParent()
    }

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        let v = pan.velocity(in: view)
        return abs(v.x) > abs(v.y) && reader.currentSelection == nil
    }

    // Let the scroll views handle vertical movement and zoom. A horizontal
    // swipe must not also cause Readium to slide a second page underneath.
    func gestureRecognizer(_ gesture: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard let scroll = other.view as? UIScrollView else { return false }
        return scroll.isDescendant(of: reader.view) && other === scroll.panGestureRecognizer
    }

    @objc private func dragged(_ pan: UIPanGestureRecognizer) {
        guard pan.state == .ended else { return }
        let distance = pan.translation(in: view)
        if let delta = style.swipeStep(dx: distance.x, dy: distance.y,
                                       velocity: pan.velocity(in: view).x, width: view.bounds.width) {
            swipe?(delta)
        }
    }

    private func snapshot(afterUpdates: Bool) -> UIViewController? {
        guard let snapshot = reader.view.snapshotView(afterScreenUpdates: afterUpdates) else { return nil }
        let leaf = UIViewController()
        leaf.view = snapshot
        return leaf
    }

    func curl(delta: Int, style: ReadingStyle) async -> Bool {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0, let before = snapshot(afterUpdates: false) else {
            if delta > 0 { await reader.goForward(options: .init(animated: true)) }
            else { await reader.goBackward(options: .init(animated: true)) }
            return false
        }
        let rtl = style == .rightToLeft
        let spine: UIPageViewController.SpineLocation = rtl ? .max : .min
        let curl = UIPageViewController(transitionStyle: .pageCurl, navigationOrientation: .horizontal,
                                        options: [.spineLocation: NSNumber(value: spine.rawValue)])
        addChild(curl)
        curl.view.frame = view.bounds
        curl.view.isUserInteractionEnabled = false
        curl.view.accessibilityElementsHidden = true
        curl.view.backgroundColor = reader.view.backgroundColor
        curl.setViewControllers([before], direction: .forward, animated: false)
        view.addSubview(curl.view)
        curl.didMove(toParent: self)
        defer {
            curl.willMove(toParent: nil)
            curl.view.removeFromSuperview()
            curl.removeFromParent()
        }

        let moved: Bool
        if delta > 0 { moved = await reader.goForward(options: .init(animated: false)) }
        else { moved = await reader.goBackward(options: .init(animated: false)) }
        guard moved, !Task.isCancelled, curlEnabled, self.style == style,
              view.bounds.size == size, let after = snapshot(afterUpdates: true) else { return false }
        let direction: UIPageViewController.NavigationDirection = (delta > 0) != rtl ? .forward : .reverse
        return await withCheckedContinuation { done in
            curl.setViewControllers([after], direction: direction, animated: true) {
                done.resume(returning: $0)
            }
        }
    }
}

struct EPUBNavigatorSurface: UIViewControllerRepresentable {
    let session: EPUBSession
    let style: ReadingStyle
    let reduceMotion: Bool
    let swipe: (Int) -> Void

    func makeUIViewController(context: Context) -> EPUBPageHost {
        let host = EPUBPageHost(reader: session.controller)
        session.host = host
        return host
    }

    func updateUIViewController(_ host: EPUBPageHost, context: Context) {
        host.configure(style: style, reduceMotion: reduceMotion, swipe: swipe)
    }

    static func dismantleUIViewController(_ host: EPUBPageHost, coordinator: ()) {
        host.detach()
    }
}
