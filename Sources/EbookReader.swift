import Foundation
import PDFKit
import SwiftUI
import UIKit

struct BookLocation: Equatable {
    var unit = 0                     // chapter index, or PDF page index
    var offset = 0                   // UTF-16 index of the first visible line
    var fraction = 0.0               // within this chapter, independent of font size
    var epubProgression: Double? = nil
    var key: String { "\(unit):\(offset)" }
}

/// A single book keeps its identity across chapter changes and PDF page turns.
/// The reading clock and bookmarks use that identity, never the chapter title.
@MainActor
struct EbookReader: View {
    let book: EbookItem

    init(book: EbookItem) {
        self.book = book
        let legacy = UserDefaults.standard.object(forKey: "ebook.publisherLayout") as? Bool
        let fallback: EPUBLayoutChoice = legacy == false ? .native : .automatic
        _layoutChoice = AppStorage(wrappedValue: fallback, "ebook.layout." + book.id)
    }

    @Environment(EbookStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @AppStorage("ebook.fontSize") private var size = 20.0
    @AppStorage("ebook.lineSpacing") private var spacing = 5.0
    @AppStorage("ebook.paragraphGap") private var gap = 5.0
    @AppStorage("ebook.indent") private var indent = true
    @AppStorage("ebook.serif") private var serif = false
    @AppStorage("ebook.night") private var night = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AudioPlayer.self) private var player
    @AppStorage("ebook.readingStyle") private var bookStyle = ReadingStyle.leftToRight
    private var comic = ComicPreferences()
    @AppStorage("ebook.seconds") private var seconds = 10.0
    @AppStorage("ebook.speechRate") private var voiceRate = 1.0
    @State private var speech = BookNarration()
    @State private var starred = false
    @State private var automatic = false
    @State private var bookOrientation = "auto"
    private var orientation: String { comicMode ? comic.orientation : bookOrientation }
    private var resolution: ComicResolution { comicMode && pictureMode ? comic.decodeWidth : .automatic }
    @State private var brightness = Double(UIScreen.main.brightness)
    @State private var originalBrightness: CGFloat?
    @State private var comicMode = false
    @State private var pictures: [EbookPicture] = []
    @State private var imagesOnly = false
    @State private var textAnchor = BookLocation()
    @State private var galleryAnchor: Int?
    @State private var artwork: EbookPictureSource?
    @State private var scrub: Double?
    private var pictureMode: Bool { (comicMode || imagesOnly) && !book.isPDF && !pictures.isEmpty }
    private var style: ReadingStyle { comicMode ? comic.style : bookStyle }
    private var styleBinding: Binding<ReadingStyle> { comicMode ? comic.$style : $bookStyle }
    @State private var viewport = CGSize.zero
    @State private var layout: EbookPageLayout?
    @AppStorage private var layoutChoice: EPUBLayoutChoice
    @State private var richEPUB = false
    private var publisherLayout: Bool {
        layoutChoice.usesPublisher(supported: publisherSupported, rich: richEPUB)
    }
    @State private var epub: EPUBSession?
    @State private var publisherSupported = false
    @State private var offerNative = false
    private var waitingForPublisher: Bool {
        loaded && publisherLayout && !fixedPages && epub?.page == nil
    }
    private var waitingForPage: Bool {
        if !loaded || waitingForPublisher { return true }
        guard let format, !fixedPages else { return false }
        return layout?.format != format
    }
    private var needsPublisher: Bool { publisherLayout && !fixedPages && epub == nil }
    private var publisher: EPUBSession? { publisherLayout && !fixedPages ? epub : nil }
    private var epubDisplay: EPUBDisplay {
        EPUBDisplay(style: style, facing: style == .spreads && viewport.width > viewport.height && viewport.width > 660,
                    night: night, paper: paper, size: size)
    }
    @State private var crossing: BookTurns?
    @State private var pendingSteps: [Int] = []
    @State private var screenStep = ReaderScreenStep()
    @State private var showChrome = false
    @State private var safeArea = EdgeInsets()
    @State private var enabledBatteryMonitoring = false
    @State private var zoomedPages: Set<Int> = []
    @AppStorage("ebook.paper") private var paper = true

    private enum Panel: String, Identifiable {
        case contents, marks, note, appearance, statistics, rating, favorites, automatic, narration, themes, search, music, audiobooks
        var id: Self { self }
    }
    @State private var panel: Panel?
    @State private var chapters: [EbookChapter] = []
    @State private var pdf: PDFDocument?
    @State private var location = BookLocation()
    @State private var generation = UUID()
    @State private var loaded = false
    @State private var failure: String?
    @State private var saveError: String?
    @State private var draft = ""
    @State private var marks: [ReaderBookmark] = []
    @State private var editing: ReaderBookmark?
    @State private var confirmRemoval = false
    @State private var request = UUID()
    @State private var group = 0
    @State private var jump = ""
    private let groupSize = 60

    private var count: Int { pictureMode ? pictures.count : (pdf?.pageCount ?? chapters.count) }
    private var unit: Int { location.unit }
    private var fixedPages: Bool { book.isPDF || pictureMode }
    private var saved: ReaderBookmark? {
        if let publisher, publisher.page != nil {
            var found: ReaderBookmark?
            for mark in marks where mark.pageNumber == unit && !mark.pageKey.hasPrefix("img:") {
                guard let offset = Int(mark.pageKey.split(separator: ":").last ?? ""),
                      publisher.contains(BookLocation(unit: unit, offset: offset, epubProgression: mark.epubProgression))
                else { continue }
                if found != nil { return nil }
                found = mark
            }
            return found
        }
        if let exact = marks.first(where: { $0.pageKey == markKey }) { return exact }
        guard !fixedPages else { return nil }
        // A bookmark may move into the middle of a page after reflow. If
        // several are visible, keep them distinct in the bookmarks list.
        guard !marks.isEmpty, let layout, let turns else { return nil }
        let text = layout.pages(unit)
        let visible = turns.visible(index(in: turns), total: text.ranges.count)
        var match: ReaderBookmark?
        for mark in marks where mark.pageNumber == unit && !mark.pageKey.hasPrefix("img:") {
            guard let offset = Int(mark.pageKey.split(separator: ":").last ?? ""),
                  visible.contains(text.page(containing: offset)) else { continue }
            if match != nil { return nil }
            match = mark
        }
        return match
    }
    private var onVolume: Bool {
        publisher == nil && !fixedPages && chapters.indices.contains(unit) && chapters[unit].volume != nil
    }
    private var background: Color {
        if onVolume { return Color(red: 0.022, green: 0.035, blue: night ? 0.12 : 0.245) }
        if comicMode && fixedPages { return .black }
        if night { return Color(white: 0.085) }
        return paper && !fixedPages ? Color(red: 0.978, green: 0.959, blue: 0.90) : .white
    }
    private var surfaceEdges: Edge.Set {
        if publisher != nil || style != .vertical { return .all }
        return fixedPages && comicMode ? .vertical : []
    }
    private var atEnd: Bool {
        guard loaded else { return false }
        if let publisher { return publisher.page != nil && !publisher.canStep(1) }
        if fixedPages { return !canStep(1) }
        return unit + 1 == count && location.fraction >= 1
    }

    private var readingSurface: some View {
        // Only the paper extends under the system UI. The bars float above
        // the same viewport, so a tap never changes the text pagination.
        ZStack {
            background.ignoresSafeArea()
            surface
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .onGeometryChange(for: CGSize.self) { $0.size } action: { viewport = $0 }
                .ignoresSafeArea(.container, edges: surfaceEdges)
        }
        .overlay(alignment: .top) {
            if showChrome || failure != nil || waitingForPage { topControls }
            else if !fixedPages && !onVolume && chapters.indices.contains(unit), let format, format.height > 470 {
                Text(chapters[unit].title).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22).padding(.top, 4).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottom) {
            if loaded && showChrome {
                controls
            } else if loaded, let page = publisher?.page {
                readingFooter("\(page.index + 1)/\(page.count)")
            } else if loaded, let turns {
                let pages = turns.visible(index(in: turns), total: turns.pages)
                let visible = pages.map { String($0 + 1) }.joined(separator: "–")
                readingFooter("\(visible)/\(turns.pages)")
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if loaded && !pictureMode && (showChrome || speech.active) {
                Button { panel = .narration } label: {
                    Image(systemName: speech.active && !speech.paused ? "waveform" : "headphones")
                        .font(.title3).frame(width: 44, height: 44)
                        .foregroundStyle(.white).background(.black.opacity(0.78), in: Circle())
                }
                .accessibilityLabel("听书").accessibilityIdentifier("ebook.listen")
                .padding(.trailing, 12).padding(.bottom, showChrome ? (automatic ? 178 : 152) : 54)
            }
        }
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { safeArea = $0 }
        .overlay {
            if waitingForPublisher && offerNative {
                Button("用原生排版打开") { layoutChoice = .native }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("ebook.quickNative")
                    .offset(y: 68)
            }
        }
        .task(id: waitingForPublisher) {
            offerNative = false
            guard waitingForPublisher else { return }
            do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
            if !Task.isCancelled && waitingForPublisher { offerNative = true }
        }
        .onChange(of: format) { _, _ in reflow() }
        .task(id: pagination) { await preparePagination() }
    }

    var body: some View {
        readingSurface
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            layout?.trim(keeping: unit)
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(showChrome ? .automatic : .hidden)
        .defersSystemGestures(on: showChrome ? [] : [.bottom])
        .accessibilityAction(.escape) { closeBook() }
        .sheet(item: $panel, onDismiss: refreshStar) { which in
            if which == .music || which == .audiobooks {
                ReaderAudioLibrary(kind: which == .music ? .music : .book)
            } else { sheet(which) }
        }
        .task(id: automatic && !showChrome && scene == .active && loaded && panel == nil && saveError == nil) {
            await runAutomatic()
        }
        .onChange(of: loaded ? orientation : nil) { _, value in
            if let value { ReaderDevice.orient(value) { speech.notice = $0 } }
        }
        .onChange(of: brightness) { _, value in UIScreen.main.brightness = CGFloat(value) }
        .onChange(of: player.playing) { _, playing in if playing { speech.stop() } }
        .alert("阅读提示", isPresented: Binding(get: { speech.notice != nil },
                                                set: { if !$0 { speech.notice = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(speech.notice ?? "") }
        .alert("保存失败", isPresented: Binding(get: { saveError != nil },
                                          set: { if !$0 { saveError = nil } })) {
            Button("好", role: .cancel) {}
            Button("不保存并退出", role: .destructive) { dismiss() }
        } message: { Text(saveError ?? "") }
        .onAppear {
            refreshStar()
            if originalBrightness == nil { originalBrightness = UIScreen.main.brightness }
            if !UIDevice.current.isBatteryMonitoringEnabled {
                UIDevice.current.isBatteryMonitoringEnabled = true
                enabledBatteryMonitoring = true
            }
        }
        .onDisappear {
            speech.stop()
            automatic = false
            if orientation != "auto" { ReaderDevice.orient("auto") { _ in } }
            if let originalBrightness { UIScreen.main.brightness = originalBrightness }
            if enabledBatteryMonitoring {
                UIDevice.current.isBatteryMonitoringEnabled = false
                enabledBatteryMonitoring = false
            }
        }
        .preferredColorScheme(night ? .dark : .light)
        .readingStatistics(chapter: book.reference, enabled: !waitingForPage && panel == nil && saveError == nil,
                           atEnd: atEnd)
        .task(id: request) { await load() }
        .task(id: loaded && needsPublisher) {
            guard loaded, needsPublisher else { return }
            try? await openPublisher(at: location)
        }
        .task(id: waitingForPage ? nil : location) {
            guard !waitingForPage else { return }
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            if !Task.isCancelled { persist() }
        }
        .onChange(of: scene) { _, phase in
            if phase != .active {
                persist()
                if let originalBrightness { UIScreen.main.brightness = originalBrightness }
            } else if originalBrightness != nil { UIScreen.main.brightness = CGFloat(brightness) }
        }
    }

    private func closeBook() {
        guard persist() else { return }
        publisher?.park(at: location)
        dismiss()
    }

    private var topControls: some View {
        HStack(spacing: 0) {
            Button {
                closeBook()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(book.title).font(.subheadline).lineLimit(1).truncationMode(.middle)
                        if comicMode { Text("漫画模式").font(.caption2).foregroundStyle(.secondary) }
                    }
                }.frame(minWidth: 32, maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }.accessibilityLabel("关闭阅读器").accessibilityIdentifier("ebook.close")
            if !waitingForPage {
                topAction("阅读统计", "chart.bar", "statistics") { panel = .statistics }
                topAction("评分与收藏", starred ? "star.fill" : "star", "rating") { panel = .rating }
                topAction("自动阅读", automatic ? "pause.fill" : "play", "auto") {
                    if automatic { automatic = false } else { panel = .automatic }
                }
                topAction(saved == nil ? "添加书签" : "移除书签", saved == nil ? "bookmark" : "bookmark.fill", "bookmark") {
                    if saved?.note != nil { confirmRemoval = true } else { toggleMark() }
                }
                .accessibilityValue(Text(verbatim: saved == nil ? "false" : "true"))
                .confirmationDialog("同时移除书签和笔记？", isPresented: $confirmRemoval) {
                    Button("移除书签和笔记", role: .destructive) { toggleMark() }
                    Button("取消", role: .cancel) {}
                }
                Menu {
                    ForEach(["auto", "portrait", "landscape"], id: \.self) { value in
                        Button {
                            if comicMode { comic.orientation = value }
                            else { bookOrientation = value }
                        } label: {
                            Label(value == "auto" ? "跟随系统" : (value == "portrait" ? "竖屏" : "横屏"),
                                  systemImage: orientation == value ? "checkmark" : "rectangle.rotate")
                        }
                    }
                } label: { topIcon(orientation == "auto" ? "lock.open" : "lock.rotation") }
                    .accessibilityLabel("横竖屏")
                Menu {
                    Button(comicMode ? "切换到书库模式" : "切换到漫画模式",
                           systemImage: comicMode ? "book" : "rectangle.stack") { switchMode() }
                        .accessibilityIdentifier("ebook.toggleMode")
                    Button("书签与笔记", systemImage: "bookmark") { panel = .marks }
                    Button("我的收藏", systemImage: "heart") { panel = .favorites }
                    Button("音乐", systemImage: "music.note") { speech.stop(); panel = .music }
                    Button("听书", systemImage: "headphones") { speech.stop(); panel = .audiobooks }
                    Button("自动阅读设置", systemImage: "timer") { panel = .automatic }
                    Button("阅读排版", systemImage: "textformat.size") { panel = .appearance }
                } label: { topIcon("ellipsis") }
                    .accessibilityLabel("更多阅读选项").accessibilityIdentifier("ebook.more")
            }
        }
        .buttonStyle(.plain).foregroundStyle(.primary)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(.regularMaterial)
    }

    private func topIcon(_ icon: String) -> some View {
        Image(systemName: icon).font(.system(size: 16, weight: .regular))
            .frame(width: viewport.width < 370 ? 36 : 42, height: 44)
            .contentShape(Rectangle())
    }

    private func topAction(_ title: String, _ icon: String, _ id: String,
                           _ action: @escaping () -> Void) -> some View {
        Button(action: action) { topIcon(icon) }
            .accessibilityLabel(title).accessibilityIdentifier("ebook." + id)
    }

    private func readingFooter(_ counter: String) -> some View {
        HStack(spacing: 5) {
            TimelineView(.everyMinute) { tick in
                HStack(spacing: 5) {
                    let charge = UIDevice.current.batteryLevel
                    if charge >= 0 {
                        let level = min(4, Int((charge * 4).rounded())) * 25
                        Image(systemName: "battery.\(level)percent")
                    }
                    Text(tick.date, style: .time)
                }
            }
            .accessibilityHidden(true)
            Spacer(minLength: 8)
            Text(verbatim: counter)
                .accessibilityLabel(Text(verbatim: pageLabel))
                .accessibilityIdentifier("ebook.fullscreen.page")
        }
        .font(.caption2.monospacedDigit()).foregroundStyle(onVolume ? Color.white.opacity(0.72) : Color.secondary)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.horizontal, 22).padding(.bottom, 10)
        .allowsHitTesting(false)
    }

    private func pageTap(_ fraction: CGFloat) {
        guard loaded, panel == nil,
              let direction = style.tapStep(at: fraction, comicMode: comicMode || pictureMode) else { return }
        if direction == 0 {
            showChrome.toggle()
        } else if zoomedPages.isEmpty {
            if speech.active { speech.stop() }
            if publisher == nil && style == .vertical && !fixedPages {
                if screenStep.move(direction) { return }
                if direction < 0, unit > 0 {
                    go(unit - 1, offset: max(0, chapters[unit - 1].text.utf16.count - 1))
                } else { step(direction) }
            } else if crossing != nil {
                pendingSteps.append(direction)
            } else { step(direction) }
        }
    }

    private func finishCrossing() {
        crossing = nil
        while crossing == nil && !pendingSteps.isEmpty {
            let direction = pendingSteps.removeFirst()
            if panel == nil { step(direction) }
        }
    }

    @ViewBuilder private var surface: some View {
        if let failure {
            ContentUnavailableView {
                Label("无法打开图书", systemImage: "book.closed")
            } description: { Text(failure) } actions: {
                Button("重试") { request = UUID() }
            }
        } else if loaded && needsPublisher {
            ProgressView("正在打开原书排版…")
        } else if loaded, let publisher {
            publisherSurface(publisher)
        } else if let turns, let format {
            curl(crossing ?? turns, format: format, token: generation)
        } else if loaded, format == nil, viewport.height > 0 {
            Group {
                if pictureMode {
                    gallery
                } else if let pdf {
                    pdfLeaf(pdf, page: unit, token: generation, continuous: true)
                        .id(generation)
                } else if chapters.indices.contains(unit) {
                    if let title = chapters[unit].volume {
                        VolumeLeaf(number: title.number, name: title.name, night: night)
                    } else { textPage(chapters[unit], requestID: generation) }
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(SpatialTapGesture().onEnded { event in
                if viewport.width > 0 { pageTap(event.location.x / viewport.width) }
            })
        } else {
            ProgressView("正在打开图书…")
        }
    }

    private func publisherSurface(_ session: EPUBSession) -> some View {
        EPUBNavigatorSurface(session: session, style: style, reduceMotion: reduceMotion, swipe: step)
            .onAppear {
                session.configure(epubDisplay)
                session.restore(location)
            }
            .onChange(of: epubDisplay) { _, next in session.configure(next) }
            .onChange(of: session.page) { _, next in
                if let next, publisher === session { location = next.location }
            }
            .onChange(of: session.tap) { _, tap in
                if let tap { pageTap(tap.fraction) }
            }
            .onChange(of: session.notice) { _, message in
                if let message { speech.notice = message; session.notice = nil }
            }
            #if targetEnvironment(simulator)
            .overlay(alignment: .topLeading) {
                if session.reused {
                    Text("·").font(.caption2).allowsHitTesting(false)
                        .accessibilityIdentifier("ebook.epub.reused")
                }
                if let value = session.layoutProbe {
                    Text("·").font(.caption2).allowsHitTesting(false)
                        .accessibilityLabel(Text(verbatim: value))
                        .accessibilityValue(Text(verbatim: String(session.completedCurls)))
                        .accessibilityIdentifier("ebook.epub.layout")
                }
            }
            #endif
    }

    private var format: EbookPageFormat? {
        guard loaded, !needsPublisher, publisher == nil, style != .vertical, viewport.width > 110, viewport.height > 134 else { return nil }
        return EbookPageFormat(width: Int(viewport.width), height: Int(viewport.height), style: style,
                               size: size, spacing: spacing, gap: gap, indent: indent, serif: serif, night: night,
                               top: max(24, safeArea.top + (viewport.height > 470 ? 32 : 10)), bottom: max(42, safeArea.bottom + 34),
                               side: max(0, max(safeArea.leading, safeArea.trailing) - 12))
    }

    private var turns: BookTurns? {
        guard let format else { return nil }
        if fixedPages { return BookTurns(chapter: 0, chapters: 1, pages: count, paired: format.paired) }
        guard let layout, layout.format == format, chapters.indices.contains(unit) else { return nil }
        return BookTurns(chapter: unit, chapters: count, pages: layout.pages(unit).ranges.count,
                         paired: format.paired)
    }

    private struct Pagination: Equatable {
        let format: EbookPageFormat
        let unit: Int
    }

    private var pagination: Pagination? {
        guard let format, !fixedPages, book.format == "epub", chapters.indices.contains(unit) else { return nil }
        return Pagination(format: format, unit: unit)
    }

    private func preparePagination() async {
        guard let job = pagination else { return }
        let next: EbookPageLayout
        if let layout, layout.format == job.format { next = layout }
        else { next = EbookPageLayout(digest: book.digest, format: job.format, chapters: chapters) }
        await next.prepare(job.unit, priority: .userInitiated)
        guard !Task.isCancelled, pagination == job else { return }
        layout = next
        updateFraction()
        // Present the current page before speculatively measuring adjacent
        // chapters. Never let a cancelled resize publish an old set of ranges.
        let epoch = next.memoryEpoch
        await Task.yield()
        for index in [job.unit + 1, job.unit - 1] where chapters.indices.contains(index) {
            guard !Task.isCancelled, pagination == job, next.memoryEpoch == epoch else { return }
            if chapters[index].artwork.isEmpty { await next.prepare(index, priority: .utility) }
        }
    }

    private func reflow() {
        crossing = nil
        pendingSteps.removeAll()
        zoomedPages.removeAll()
        generation = UUID()
        guard let format, !fixedPages else { layout = nil; return }
        if book.format == "epub" {
            if layout?.format != format {
                let next = EbookPageLayout(digest: book.digest, format: format, chapters: chapters)
                // A matching recent page can be presented in this update.
                layout = next.restoreCached(unit) ? next : nil
            }
            return
        }
        layout = EbookPageLayout(digest: book.digest, format: format, chapters: chapters)
        updateFraction()
    }

    private func updateFraction() {
        guard let layout, chapters.indices.contains(unit) else { return }
        let text = layout.pages(unit)
        let fraction = text.fraction(at: text.page(containing: location.offset), paired: layout.format.paired)
        if fraction != location.fraction { location.fraction = fraction }
    }

    private func index(in turns: BookTurns) -> Int {
        if fixedPages { return turns.index(chapter: 0, page: unit) }
        let page = layout?.pages(unit).page(containing: location.offset) ?? 0
        return turns.index(chapter: unit, page: page)
    }

    private func select(_ index: Int, in turns: BookTurns) {
        guard (0..<turns.count).contains(index), panel == nil else { return }
        if speech.active { speech.stop() }
        if fixedPages {
            guard let first = turns.visible(index, total: count).first else { return }
            if !zoomedPages.isEmpty { generation = UUID() }
            location = BookLocation(unit: first, fraction: 1)
        } else if let layout {
            let target = turns.target(index)
            let text = layout.pages(target)
            guard let page = turns.visible(index, total: text.ranges.count).first else { return }
            location = BookLocation(unit: target, offset: text.ranges[page].location,
                                    fraction: text.fraction(at: page, paired: turns.paired))
        }
        zoomedPages.removeAll()
    }

    private func step(_ delta: Int) {
        guard canStep(delta) else { return }
        if speech.active { speech.stop() }
        if let publisher { publisher.step(delta, animated: !reduceMotion); return }
        guard let turns else { go(unit + delta); return }
        let next = index(in: turns) + delta
        // Keep the previous controller alive until its edge leaf has curled.
        if !fixedPages, turns.target(next) != unit { crossing = turns }
        select(next, in: turns)
    }

    private func canStep(_ delta: Int) -> Bool {
        if let publisher { return publisher.canStep(delta) }
        guard crossing == nil, format == nil || turns != nil else { return false }
        if let turns { return (0..<turns.count).contains(index(in: turns) + delta) }
        return (0..<count).contains(unit + delta)
    }

    private var pageLabel: String {
        if let page = publisher?.page {
            return "第 \(page.location.unit + 1) / \(count) 章 · \(page.index + 1) / \(page.count) 页"
        }
        guard let turns else { return "\(unit + 1) / \(count)" }
        let pages = turns.visible(index(in: turns), total: turns.pages)
        let numbers = pages.map { String($0 + 1) }.joined(separator: "–")
        return (fixedPages ? "" : "第 \(unit + 1) / \(count) 章 · ") + "\(numbers) / \(turns.pages) 页"
    }

    private func curl(_ turns: BookTurns, format: EbookPageFormat, token: UUID) -> some View {
        let binding = Binding<Int>(get: { index(in: turns) }, set: { newIndex in
            guard token == generation else { return }
            select(newIndex, in: turns)
        })
        // A logical leaf may contain a spread; group within each chapter so a
        // short final page never consumes the first page of the next chapter.
        return BookPageCurl(index: binding, count: turns.count, style: style, wide: false,
                            reduceMotion: reduceMotion, zoomed: !zoomedPages.isEmpty,
                            turningChanged: { moving in
                                if !moving, token == generation, crossing?.chapter == turns.chapter { finishCrossing() }
                            }, pageBackground: UIColor(background), contentRevision: resolution, pageTap: pageTap) { leaf in
            let target = turns.target(leaf)
            let text = layout?.pages(target)
            let visible = turns.visible(leaf, total: text?.ranges.count ?? count)
            HStack(spacing: 0) {
                ForEach(visible, id: \.self) { page in
                    if pictureMode, let artwork, pictures.indices.contains(page) {
                        BookArtworkPage(source: artwork, item: pictures[page], resolution: resolution, strip: false) { zoom in
                            guard generation == token else { return }
                            if zoom { zoomedPages.insert(page) } else { zoomedPages.remove(page) }
                        }
                    } else if let pdf {
                        pdfLeaf(pdf, page: page, token: token, continuous: false)
                    } else if chapters.indices.contains(target), let title = chapters[target].volume {
                        VolumeLeaf(number: title.number, name: title.name, night: night)
                            .frame(width: format.pageSize.width, height: format.pageSize.height)
                    } else if let text {
                        EbookTextLeaf(content: text, page: page, format: format)
                            .frame(width: format.pageSize.width, height: format.pageSize.height)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(background)
        }
        .id("\(token)-\(turns.chapter)-\(reduceMotion)")
    }

    private func pdfLeaf(_ pdf: PDFDocument, page: Int, token: UUID, continuous: Bool) -> some View {
        BookPDFView(document: pdf, page: page, continuous: continuous, zoomChanged: { zoomed in
            guard token == generation, !continuous, let turns,
                  turns.visible(index(in: turns), total: count).contains(page) else { return }
            if zoomed { zoomedPages.insert(page) } else { zoomedPages.remove(page) }
        }) { destination in
            guard token == generation, destination != unit, (0..<count).contains(destination) else { return }
            if !continuous {
                guard let turns, turns.visible(index(in: turns), total: count).contains(page),
                      destination != page else { return }
                go(destination)
            } else {
                location = BookLocation(unit: destination, fraction: 1)
            }
        }
        .overlay { if night { Color.black.opacity(0.26).allowsHitTesting(false) } }
    }

    private func textPage(_ chapter: EbookChapter, requestID: UUID) -> some View {
        ChapterTextView(area: CGSize(width: max(48, min(760, viewport.width) - 44), height: max(120, viewport.height - 56)), screenStep: screenStep, chapter: chapter, initial: location, size: size, spacing: spacing, gap: gap, indent: indent,
                        serif: serif, night: night) { point in
            guard generation == requestID, point.unit == unit, panel == nil else { return }
            location = point
        }
        .id(requestID)
        .frame(maxWidth: 760)
    }

    @ViewBuilder private var progressControls: some View {
        let pages = fixedPages ? nil : layout?.pages(unit)
        let segments = fixedPages ? count : (publisher?.page?.count ?? pages?.ranges.count ?? 101)
        let pageIndex = publisher?.page?.index ?? pages?.page(containing: location.offset)
        let current = fixedPages ? unit : (pageIndex ?? Int(location.fraction * 100))
        HStack(spacing: 10) {
            if !fixedPages {
                Button { speech.stop(); go(unit - 1) } label: {
                    Label("上一章", systemImage: "backward.end").frame(width: 38, height: 44)
                }.disabled(unit == 0).accessibilityIdentifier("ebook.previousChapter")
            }
            Slider(value: Binding(get: { scrub ?? Double(current) }, set: { scrub = $0 }),
                   in: 0...Double(max(1, segments - 1)), step: 1, onEditingChanged: { editing in
                guard !editing, let value = scrub else { return }
                speech.stop()
                let target = min(segments - 1, max(0, Int(value)))
                if fixedPages { go(target) }
                else if let publisher { publisher.seek(page: target) }
                else if let pages, pages.ranges.indices.contains(target) {
                    go(unit, offset: pages.ranges[target].location)
                } else if chapters.indices.contains(unit) {
                    let body = chapters[unit].text as NSString
                    let offset = max(0, body.length - 1) * target / 100
                    go(unit, offset: body.length == 0 ? 0 : body.rangeOfComposedCharacterSequence(at: offset).location)
                }
                scrub = nil
            })
            .disabled(segments < 2)
            .accessibilityLabel(fixedPages ? "阅读页码" : "章节进度")
            .accessibilityIdentifier("ebook.progress")
            if !fixedPages {
                Button { speech.stop(); go(unit + 1) } label: {
                    Label("下一章", systemImage: "forward.end").frame(width: 38, height: 44)
                }.disabled(unit + 1 == count).accessibilityIdentifier("ebook.nextChapter")
            }
        }.labelStyle(.iconOnly)
    }

    private var controls: some View {
        VStack(spacing: 2) {
            if automatic { Text("自动阅读已暂停 · 收起工具栏继续").font(.footnote) }
            progressControls
            HStack(spacing: 12) {
                Button(fixedPages || publisher != nil || turns != nil ? "上一页" : "上一章", systemImage: "chevron.left") { step(-1) }
                    .disabled(!canStep(-1)).frame(width: 44, height: 44)
                    .accessibilityIdentifier("ebook.previous")
                VStack(spacing: 2) {
                    Text(fixedPages ? "第 \(unit + 1) 页" : title(at: unit))
                        .font(.subheadline.weight(.medium)).lineLimit(1)
                        .accessibilityIdentifier("ebook.reader.current")
                        .accessibilityValue(Text(verbatim: String(unit + 1)))
                    Text(scrub.map { !fixedPages && layout == nil && publisher == nil ? "\(Int($0))%" : "前往第 \(Int($0) + 1) 页" } ?? pageLabel).font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityIdentifier("ebook.pageCounter")
                }
                .frame(maxWidth: .infinity)
                Button(fixedPages || publisher != nil || turns != nil ? "下一页" : "下一章", systemImage: "chevron.right") { step(1) }
                    .disabled(!canStep(1)).frame(width: 44, height: 44)
                    .accessibilityIdentifier("ebook.next")
            }
            .labelStyle(.iconOnly)
            HStack(spacing: 4) {
                tool("目录", "list.bullet", "toc") {
                    speech.stop()
                    group = unit / groupSize
                    jump = ""
                    panel = .contents
                }
                tool("笔记", "square.and.pencil", "note") { edit(saved) }
                tool("亮度", night ? "moon" : "sun.max", "night") { panel = .themes }
                    .simultaneousGesture(LongPressGesture().onEnded { _ in night.toggle() })
                tool(fixedPages ? "翻页" : "排版", fixedPages ? "book.pages" : "textformat.size", "appearance") {
                    panel = .appearance
                }
                if !pictureMode { tool("搜索", "magnifyingglass", "search") { panel = .search } }
            }
        }
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12).padding(.bottom, 2)
        .background(.thinMaterial)
    }

    private func tool(_ title: String, _ icon: String, _ identifier: String,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.body)
                Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.8)
            }.frame(maxWidth: .infinity, minHeight: 46).contentShape(Rectangle())
        }.accessibilityLabel(title).accessibilityIdentifier("ebook." + identifier)
    }

    private func title(at index: Int) -> String {
        if pictureMode { return "第 \(index + 1) 页" }
        if chapters.indices.contains(index) { return chapters[index].title }
        return "第 \(index + 1) 页"
    }

    private func sheet(_ which: Panel) -> some View {
        NavigationStack {
            Group {
                switch which {
                case .statistics, .rating:
                    ReadingBookView(rank: book.reference.summaryRank, fallback: book.title, focusRating: which == .rating)
                case .favorites: FavoriteReadingList()
                case .automatic: automaticControls
                case .themes: themes
                case .narration: listeningControls
                case .music, .audiobooks: EmptyView()
                case .search:
                    BookSearchPanel(chapters: chapters, pdfURL: book.isPDF ? book.url : nil) { page, offset in
                        speech.stop()
                        go(page, offset: book.isPDF ? 0 : offset, matchText: true)
                        panel = nil
                    }
                case .appearance: appearance
                case .contents: contents
                case .marks: bookmarks
                case .note:
                    TextEditor(text: $draft)
                        .font(.body).padding()
                        .accessibilityLabel("笔记正文")
                        .accessibilityIdentifier("ebook.noteText")
                        .navigationTitle("编辑笔记")
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(which == .note ? "取消" : "完成") { panel = nil }
                        .accessibilityIdentifier("ebook.done")
                }
                if which == .note {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存", action: saveNote)
                            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && editing?.note == nil)
                            .accessibilityIdentifier("ebook.saveNote")
                    }
                }
            }
        }
        .presentationDetents(which == .appearance ? [.medium, .large] : [.large])
    }

    private var appearance: some View {
        Form {
            Section(comicMode ? "漫画模式" : "书库模式") {
                Picker("阅读方式", selection: styleBinding) {
                    ForEach(ReadingStyle.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .accessibilityIdentifier("ebook.readingStyle")
                if comicMode && pictureMode {
                    ComicResolutionPicker(decodeWidth: comic.$decodeWidth)
                }
            }
            if !fixedPages, publisherSupported {
                Section {
                    Picker("EPUB 排版", selection: $layoutChoice) {
                        Text("自动").tag(EPUBLayoutChoice.automatic)
                        Text("原生排版").tag(EPUBLayoutChoice.native)
                        Text("原书排版").tag(EPUBLayoutChoice.publisher)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("ebook.epub.style")
                } footer: {
                    Text(publisherLayout ? "本书使用原书排版，保留插图和文字样式。选择只对本书生效。" : "本书使用原生排版，可调整字体、行距和段距。选择只对本书生效。")
                }
            }
            if !fixedPages {
                Section {
                    if publisher == nil {
                        Picker("字体", selection: $serif) {
                            Text("系统").tag(false)
                            Text("宋体").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }
                    HStack {
                        Text("字号")
                        Slider(value: $size, in: 14...34, step: 1)
                        Text(String(Int(size))).monospacedDigit()
                    }
                    if publisher == nil {
                        HStack {
                            Text("行距")
                            Slider(value: $spacing, in: 2...18, step: 1)
                            Text(String(Int(spacing))).monospacedDigit()
                        }
                        HStack {
                            Text("段距")
                            Slider(value: $gap, in: 0...24, step: 1)
                            Text(String(Int(gap))).monospacedDigit()
                        }
                        Toggle("中文首行缩进两字", isOn: $indent)
                    }
                    Toggle("暖色纸张", isOn: $paper)
                    Toggle("夜间阅读", isOn: $night)
                }
            }
        }.navigationTitle(fixedPages ? "翻页设置" : "阅读排版")
    }

    private var contents: some View {
        ScrollViewReader { proxy in
            let lower = group * groupSize
            let upper = min(count, lower + groupSize)
            VStack(spacing: 0) {
                if count > groupSize {
                    HStack {
                        Button("上一组", systemImage: "chevron.left") { group -= 1 }
                            .labelStyle(.iconOnly).disabled(group == 0)
                        Text("\(lower + 1)–\(upper)").monospacedDigit()
                        Button("下一组", systemImage: "chevron.right") { group += 1 }
                            .labelStyle(.iconOnly).disabled(upper >= count)
                        Spacer()
                        TextField(fixedPages ? "页码" : "章号", text: $jump)
                            .textFieldStyle(.roundedBorder).keyboardType(.numberPad).frame(width: 78)
                        Button("前往") {
                            if let n = Int(jump), n > 0, n <= count { go(n - 1); panel = nil }
                        }
                        .disabled(!(1...max(1, count)).contains(Int(jump) ?? 0))
                    }
                    .padding(.horizontal).padding(.vertical, 10)
                }
                List(lower..<upper, id: \.self) { index in
                    Button {
                        go(index)
                        panel = nil
                    } label: {
                        HStack {
                            Text(title(at: index)).foregroundStyle(.primary)
                            Spacer()
                            if unit == index { Image(systemName: "checkmark") }
                        }.contentShape(Rectangle())
                    }
                    .accessibilityLabel(title(at: index))
                    .accessibilityIdentifier("ebook.chapter.\(index)")
                }
                .id(group)
                .onAppear {
                    if (lower..<upper).contains(unit) && unit > lower { proxy.scrollTo(unit, anchor: .center) }
                }
            }
        }
        .navigationTitle(fixedPages ? "页码" : "章节目录")
    }

    private var bookmarks: some View {
        List(marks) { mark in
            Button {
                speech.stop()
                let imageMark = mark.pageKey.hasPrefix("img:")
                if imageMark != pictureMode { switchMode(at: mark.pageNumber) }
                go(mark.pageNumber, offset: imageMark ? 0 : Int(mark.pageKey.split(separator: ":").last ?? "0") ?? 0,
                   epubProgression: mark.epubProgression)
                panel = nil
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(mark.pageKey.hasPrefix("img:") ? "插图第 \(mark.pageNumber + 1) 页" : (chapters.indices.contains(mark.pageNumber) ? chapters[mark.pageNumber].title : title(at: mark.pageNumber))).font(.headline)
                    if let note = mark.note { Text(note).lineLimit(3).foregroundStyle(.primary) }
                    Text(mark.date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .swipeActions {
                Button("编辑笔记", systemImage: "square.and.pencil") { edit(mark) }
            }
        }
        .overlay {
            if marks.isEmpty { ContentUnavailableView("还没有书签或笔记", systemImage: "bookmark") }
        }
        .navigationTitle("书签与笔记")
    }

    private var markKey: String { pictureMode ? "img:\(unit)" : location.key }
    private var modeKey: String { "ebook.comic." + book.id }

    private func refreshStar() {
        if let data = try? ReadingStatisticsStore.shared.bookSummary(book.reference.statisticsKey) {
            starred = data.favorite || data.rating > 0
        }
    }

    private func switchMode(at target: Int? = nil) {
        scrub = nil
        automatic = false
        speech.stop()
        if book.isPDF || pictures.isEmpty || imagesOnly {
            // Even a text-only title can keep separate book and strip layouts.
            // No bytes or positions are copied when switching profiles.
            comicMode.toggle()
        } else if pictureMode {
            let chapter = pictures[unit].chapter
            comicMode = false
            location = textAnchor.unit == chapter ? textAnchor : BookLocation(unit: chapter)
        } else {
            textAnchor = location
            let start = pictures.firstIndex { $0.chapter >= unit } ?? pictures.count - 1
            let last = UserDefaults.standard.integer(forKey: modeKey + ".page")
            let selected = pictures.indices.contains(last) && pictures[last].chapter == unit ? last : start
            comicMode = true
            location = BookLocation(unit: min(max(0, target ?? selected), pictures.count - 1), fraction: 1)
        }
        UserDefaults.standard.set(comicMode, forKey: modeKey)
        galleryAnchor = pictureMode ? unit : nil
        reflow()
        persist()
    }

    private var gallery: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(pictures.indices, id: \.self) { page in
                    if let artwork {
                        BookArtworkPage(source: artwork, item: pictures[page], resolution: resolution, strip: true, zoom: { _ in })
                            .id(page)
                    }
                }
            }.scrollTargetLayout()
        }
        .contentMargins(.top, surfaceEdges.contains(.top) ? safeArea.top : 0, for: .scrollContent)
        .contentMargins(.bottom, surfaceEdges.contains(.bottom) ? safeArea.bottom : 0, for: .scrollContent)
        .scrollPosition(id: $galleryAnchor, anchor: .top)
        .onChange(of: galleryAnchor) { _, page in
            if pictureMode, let page, pictures.indices.contains(page), page != unit {
                location = BookLocation(unit: page, fraction: 1)
            }
        }
    }

    private var automaticControls: some View {
        Form {
            Section {
                HStack {
                    Text("每页停留")
                    Slider(value: $seconds, in: 2...120, step: 1)
                    Text("\(Int(seconds)) 秒").monospacedDigit()
                }
                Button(automatic ? "停止自动阅读" : "开始自动阅读") {
                    speech.stop()
                    automatic.toggle()
                    if automatic { showChrome = false }
                    panel = nil
                }.accessibilityIdentifier("ebook.auto.start")
            } footer: {
                Text("点屏幕中间暂停，收起工具栏继续。读到末页后自动停止。")
            }
        }.navigationTitle("自动阅读")
    }

    private func runAutomatic() async {
        guard automatic, loaded, scene == .active, panel == nil, !showChrome, saveError == nil else { return }
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(min(120, max(2, seconds)))) } catch { return }
            guard automatic, panel == nil, !showChrome, scene == .active, !Task.isCancelled else { return }
            if crossing != nil || !zoomedPages.isEmpty { continue }
            if publisher == nil && style == .vertical && !fixedPages && screenStep.move(1) { continue }
            if !canStep(1) { automatic = false; showChrome = true; return }
            step(1)
        }
    }

    private var listeningControls: some View {
        Form {
            Section {
                if speech.active {
                    Button(speech.paused ? "继续朗读" : "暂停朗读") { speech.pauseOrResume() }
                    Button("停止朗读", role: .destructive) { speech.stop() }
                }
                Button(speech.active ? "从当前页重新朗读" : "从当前页开始朗读") {
                    automatic = false
                    speech.stop()
                    if player.playing || player.preparing { player.toggle() }
                    panel = nil
                    showChrome = false
                    speak(unit, offset: book.isPDF ? 0 : location.offset)
                }.accessibilityIdentifier("ebook.speak")
                HStack {
                    Text("语速")
                    Slider(value: $voiceRate, in: 0.5...1.8, step: 0.1)
                    Text(String(format: "%.1f×", voiceRate)).monospacedDigit()
                }
                if speech.active {
                    Menu {
                        ForEach([0, 10, 20, 30, 60], id: \.self) { n in
                            Button(n == 0 ? "取消定时" : "\(n) 分钟后停止") { speech.sleep(minutes: n) }
                        }
                    } label: {
                        HStack {
                            Text("定时停止")
                            Spacer()
                            if let end = speech.deadline { Text(end, style: .time) }
                        }
                    }
                }
            } footer: { Text("按句朗读正文，语速调整从下一句生效。扫描图片没有可朗读的文字。") }
        }.navigationTitle("听书")
    }

    private func speak(_ chapter: Int, offset: Int) {
        guard !pictureMode, chapter < count else { speech.stop(); return }
        let text = book.isPDF ? pdf?.page(at: chapter)?.string ?? "" : chapters[chapter].text
        let value = text as NSString
        var start = offset
        while let range = ReadingSearchCursor.speechRange(text, offset: start) {
            let sentence = value.substring(with: range).replacingOccurrences(of: "\u{FFFC}", with: "")
            start = NSMaxRange(range)
            if sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            if let publisher {
                let target = BookLocation(unit: chapter, offset: range.location)
                if !publisher.contains(target) { publisher.go(target, matchText: true) }
            } else if chapter != unit || (!book.isPDF && (layout == nil ||
                layout?.pages(unit).page(containing: range.location) != layout?.pages(unit).page(containing: location.offset))) {
                go(chapter, offset: book.isPDF ? 0 : range.location)
            }
            let next = start
            speech.read(sentence, speed: voiceRate) { speak(chapter, offset: next) }
            return
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            speech.stop()
            speech.notice = "本页没有可朗读的文字，请切换到文字页。"
        } else if chapter + 1 < count { speak(chapter + 1, offset: 0) }
        else { speech.stop() }
    }

    private var themes: some View {
        Form {
            Section("亮度") {
                HStack {
                    Image(systemName: "sun.min")
                    Slider(value: $brightness, in: 0.05...1)
                    Image(systemName: "sun.max")
                }
                Toggle("夜间阅读", isOn: $night)
                if !fixedPages { Toggle("暖色纸张", isOn: $paper) }
            }
        }.navigationTitle("亮度与主题")
    }

    private func openPublisher(at start: BookLocation) async throws {
        do {
            let session = try await EPUBSession.open(book.url, digest: book.digest, chapters: chapters,
                                                     location: start, display: epubDisplay)
            try Task.checkCancellation()
            if needsPublisher { epub = session }
        } catch {
            try Task.checkCancellation()
            publisherSupported = false
            speech.notice = "原书排版加载失败，已使用原生排版打开。"
        }
    }

    private func load() async {
        guard !loaded else { return }
        failure = nil
        let url = book.url, readingPDF = book.isPDF
        do {
            guard url.isFileURL else { throw ComicError.missingFile }
            if readingPDF {
                let work = Task.detached(priority: .userInitiated) { () throws -> PDFDocument in
                    guard let doc = PDFDocument(url: url) else { throw ComicError.unreadablePDF }
                    guard !doc.isLocked else { throw ComicError.lockedPDF }
                    guard doc.pageCount > 0 else { throw ComicError.unreadablePDF }
                    return doc
                }
                let document = try await work.value
                try Task.checkCancellation()
                pdf = document
            } else {
                let digest = book.digest
                let work = Task.detached(priority: .userInitiated) {
                    try EbookReadingCache.shared.open(url, digest: digest)
                }
                let content = try await withTaskCancellationHandler(operation: { try await work.value },
                                                                     onCancel: { work.cancel() })
                try Task.checkCancellation()
                guard !content.chapters.isEmpty else { throw ComicError.emptyChapter }
                chapters = content.chapters
                richEPUB = content.richEPUB ?? true
                publisherSupported = book.format == "epub" && !content.imagesOnly && content.supportsPublisherLayout
                UserDefaults.standard.set(content.imagesOnly ? 0 : content.characters, forKey: "ebook.characters." + book.id)
                pictures = content.pictures
                imagesOnly = content.imagesOnly
                if !pictures.isEmpty { artwork = EbookPictureSource(url: url) }
            }
            let record = book.record
            marks = book.bookmarks
            location = BookLocation(unit: min(max(0, record.page), count - 1),
                                    offset: max(0, Int(record.key) ?? 0),
                                    fraction: readingPDF ? 1 : min(max(record.fraction, 0), 1),
                                    epubProgression: record.epubProgression)
            textAnchor = location
            let restoreMode = UserDefaults.standard.bool(forKey: modeKey)
            if imagesOnly || (restoreMode && !pictures.isEmpty) {
                comicMode = UserDefaults.standard.object(forKey: modeKey) == nil ? true : restoreMode
                let index = min(pictures.count - 1, max(0, UserDefaults.standard.integer(forKey: modeKey + ".page")))
                location = BookLocation(unit: index, fraction: 1)
                galleryAnchor = index
            } else { comicMode = restoreMode }
            try Task.checkCancellation()
            loaded = true
            // Let the first frame appear before saving the initial position.
            // Explicit close/background still flushes immediately.
            if book.format != "epub" { persist() }
        } catch is CancellationError { return }
        catch { failure = error.localizedDescription }
    }

    private func go(_ index: Int, offset: Int = 0, epubProgression: Double? = nil, matchText: Bool = false) {
        guard (0..<count).contains(index) else { return }
        let target = BookLocation(unit: index, offset: max(0, offset), fraction: fixedPages ? 1 : 0,
                                  epubProgression: epubProgression)
        if let publisher {
            publisher.go(target, matchText: matchText)
            return
        }
        if book.format == "epub", layout?.cached(index) == nil, index != unit { layout = nil }
        location = target
        location.epubProgression = nil
        if pictureMode { galleryAnchor = index }
        generation = UUID()
        crossing = nil
        pendingSteps.removeAll()
        zoomedPages.removeAll()
        updateFraction()
    }

    @discardableResult private func persist() -> Bool {
        guard loaded, !waitingForPublisher else { return true }
        do {
            var anchor = location
            if pictureMode, pictures.indices.contains(unit) {
                UserDefaults.standard.set(unit, forKey: modeKey + ".page")
                let target = pictures[unit].chapter
                anchor = target == textAnchor.unit ? textAnchor : BookLocation(unit: target)
            }
            try store.save(book, record: ReadingRecord(key: String(anchor.offset), page: anchor.unit,
                                                       fraction: anchor.fraction, epubProgression: anchor.epubProgression))
            return true
        } catch { saveError = error.localizedDescription; return false }
    }

    private func edit(_ mark: ReaderBookmark?) {
        editing = mark
        draft = mark?.note ?? ""
        panel = .note
    }

    private func toggleMark() {
        var copy = marks
        if let saved { copy.removeAll { $0.id == saved.id } }
        else { copy.insert(newMark(), at: 0) }
        save(copy)
    }

    private func newMark() -> ReaderBookmark {
        ReaderBookmark(id: UUID().uuidString, pageKey: markKey, pageNumber: unit, date: .now,
                       epubProgression: publisher == nil ? nil : location.epubProgression)
    }

    private func saveNote() {
        var mark = editing ?? newMark()
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        mark.note = text.isEmpty ? nil : text
        mark.noteCreatedAt = text.isEmpty ? nil : (mark.noteCreatedAt ?? Date())
        var copy = marks
        copy.removeAll { $0.id == mark.id }
        copy.insert(mark, at: 0)
        panel = nil
        save(copy)
    }

    private func save(_ copy: [ReaderBookmark]) {
        do {
            try store.save(book, bookmarks: copy)
            marks = copy
        } catch { saveError = error.localizedDescription }
    }
}

/// The curl controller only needs the current chapter and one neighbouring
/// leaf on either side. The first page stays alone in landscape spreads.
private struct BookTurns {
    let chapter: Int
    let chapters: Int
    let pages: Int
    let paired: Bool

    private var leading: Int { chapter > 0 ? 1 : 0 }
    private var leaves: Int { paired ? pages / 2 + 1 : pages }
    var count: Int { leading + leaves + (chapter + 1 < chapters ? 1 : 0) }

    func index(chapter target: Int, page: Int) -> Int {
        if target < chapter { return 0 }
        if target > chapter { return count - 1 }
        return leading + (paired ? (page + 1) / 2 : page)
    }

    func target(_ index: Int) -> Int {
        if index < leading { return chapter - 1 }
        if index >= leading + leaves { return chapter + 1 }
        return chapter
    }

    func visible(_ index: Int, total: Int) -> [Int] {
        let unit = target(index)
        let start = unit < chapter ? total - 1 : unit > chapter ? 0 :
            (paired ? max(0, 2 * (index - leading) - 1) : index - leading)
        return ReadingStyle.spreads.visiblePages(at: start, count: total, wide: paired)
    }
}

private struct EbookPageFormat: Hashable {
    let width: Int
    let height: Int
    let style: ReadingStyle
    let size: Double
    let spacing: Double
    let gap: Double
    let indent: Bool
    let serif: Bool
    let night: Bool
    let top: CGFloat
    let bottom: CGFloat
    let side: CGFloat
    var paired: Bool { style == .spreads && width > height && width > 660 }
    var pageSize: CGSize {
        let usable = max(72, CGFloat(width) - 2 * side)
        return CGSize(width: min(760, paired ? floor(usable / 2) : usable), height: CGFloat(height))
    }
    var textInsets: UIEdgeInsets {
        UIEdgeInsets(top: top, left: 22, bottom: bottom, right: 22)
    }
    var textArea: CGSize {
        let insets = textInsets
        return CGSize(width: pageSize.width - insets.left - insets.right,
                      height: max(1, pageSize.height - insets.top - insets.bottom - 2))
    }
}

// The worker hands off a finished, immutable attributed string and value
// ranges. Neither its text storage nor its layout manager leaves the worker.
private struct EbookPageRanges: @unchecked Sendable {
    let text: NSAttributedString
    let ranges: [NSRange]
    var overflow = false

    func page(containing offset: Int) -> Int {
        ranges.firstIndex { offset < NSMaxRange($0) } ?? ranges.count - 1
    }

    func fraction(at page: Int, paired: Bool) -> Double {
        let last = ReadingStyle.spreads.visiblePages(at: page, count: ranges.count, wide: paired).last ?? page
        if last == ranges.count - 1 { return 1 }
        return Double(ranges[page].location) / Double(max(1, text.length))
    }
}

@MainActor
private final class EbookPageLayout {
    let format: EbookPageFormat
    let chapters: [EbookChapter]
    private var cache: [Int: EbookPageRanges] = [:]

    // Keep only recently paginated chapters, not another complete book.
    // A different viewport, font, spacing, theme or document must reflow.
    private final class Recent {
        let format: EbookPageFormat
        let result: EbookPageRanges
        init(_ format: EbookPageFormat, _ result: EbookPageRanges) {
            self.format = format
            self.result = result
        }
    }
    private static let recent: NSCache<NSString, Recent> = {
        let entries = NSCache<NSString, Recent>()
        entries.countLimit = 6
        entries.totalCostLimit = 16 << 20
        return entries
    }()
    private let digest: String

    init(digest: String, format: EbookPageFormat, chapters: [EbookChapter]) {
        self.digest = digest
        self.format = format
        self.chapters = chapters
    }

    private(set) var memoryEpoch = 0

    func trim(keeping unit: Int) {
        memoryEpoch &+= 1
        cache = cache.filter { $0.key == unit }
        Self.recent.removeAllObjects()
    }

    func cached(_ unit: Int) -> EbookPageRanges? {
        if let hit = cache[unit] { return hit }
        let key = (digest + ":" + String(unit)) as NSString
        guard let hit = Self.recent.object(forKey: key), hit.format == format else { return nil }
        return hit.result
    }

    func restoreCached(_ unit: Int) -> Bool {
        guard chapters.indices.contains(unit), let hit = cached(unit) else { return false }
        remember(hit, unit)
        return true
    }

    func prepare(_ unit: Int, priority: TaskPriority) async {
        if cache[unit] != nil { return }
        if restoreCached(unit) { return }
        let chapter = chapters[unit], style = format, epoch = memoryEpoch
        // UIKit image attachments stay on the main thread.
        guard chapter.artwork.isEmpty else { _ = pages(unit); return }
        let worker = Task.detached(priority: priority) {
            autoreleasepool { Self.measure(chapter, format: style, cancellable: true) }
        }
        let result = await withTaskCancellationHandler(operation: { await worker.value },
                                                       onCancel: { worker.cancel() })
        guard !Task.isCancelled, cache[unit] == nil,
              epoch == memoryEpoch || priority == .userInitiated else { return }
        remember(result, unit)
    }

    // Also used by the synchronous UIPageViewController data source in case
    // the user turns across a boundary before the neighbour is ready.
    func pages(_ unit: Int) -> EbookPageRanges {
        if let hit = cached(unit) { return hit }
        let result = Self.measure(chapters[unit], format: format)
        remember(result, unit)
        return result
    }

    nonisolated private static func measure(_ chapter: EbookChapter, format: EbookPageFormat, cancellable: Bool = false) -> EbookPageRanges {
        let text = ChapterTypography.attributed(chapter, size: format.size, spacing: format.spacing,
                                               gap: format.gap, indent: format.indent, serif: format.serif,
                                               night: format.night, area: format.textArea)
        // Use the same fonts, paragraph styles, margins and TextKit engine as
        // the selectable text view. Never divide Chinese text by byte count.
        if chapter.volume != nil {
            return EbookPageRanges(text: text, ranges: [NSRange(location: 0, length: text.length)])
        }
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        let area = format.textArea
        var ranges: [NSRange] = []
        var start = 0
        while start < storage.length {
            if cancellable && Task.isCancelled { break }
            let box = NSTextContainer(size: area)
            box.lineFragmentPadding = 0
            manager.addTextContainer(box)
            manager.ensureLayout(for: box)
            let glyphs = manager.glyphRange(for: box)
            guard glyphs.length > 0 else { break }
            let end = NSMaxRange(manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
            guard end > start else { break }
            ranges.append(NSRange(location: start, length: end - start))
            start = end
        }
        // Very small split views can be shorter than a single line.
        if start < text.length || ranges.isEmpty {
            ranges.append(NSRange(location: start, length: text.length - start))
        }
        return EbookPageRanges(text: text, ranges: ranges, overflow: start < text.length)
    }

    private func remember(_ result: EbookPageRanges, _ unit: Int) {
        let key = (digest + ":" + String(unit)) as NSString
        if cache.count >= 3, let farthest = cache.keys.max(by: { abs($0 - unit) < abs($1 - unit) }) {
            cache.removeValue(forKey: farthest)
        }
        if chapters[unit].artwork.isEmpty {
            Self.recent.setObject(Recent(format, result), forKey: key, cost: result.text.length * 8)
        }
        cache[unit] = result
    }
}

private struct EbookTextLeaf: UIViewRepresentable {
    let content: EbookPageRanges
    let page: Int
    let format: EbookPageFormat

    // A non-scrolling UITextView can report the intrinsic width of a whole
    // paragraph. Use the same column that TextKit measured for pagination.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        format.pageSize
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: false)
        view.backgroundColor = .clear
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.dataDetectorTypes = []
        view.contentInsetAdjustmentBehavior = .never
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.textContainerInset = format.textInsets
        view.textContainer.widthTracksTextView = true
        view.textContainer.lineFragmentPadding = 0
        view.accessibilityIdentifier = "ebook.text"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        view.isScrollEnabled = content.overflow && page == content.ranges.count - 1
        let range = content.ranges[page]
        let pageText = NSMutableAttributedString(attributedString: content.text.attributedSubstring(from: range))
        // A continued paragraph must not receive a second first-line indent.
        if range.location > 0, pageText.length > 0, (content.text.string as NSString).character(at: range.location - 1) != 10,
           let previous = pageText.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
           let style = previous.mutableCopy() as? NSMutableParagraphStyle {
            style.firstLineHeadIndent = style.headIndent
            let first = (pageText.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
            pageText.addAttribute(.paragraphStyle, value: style, range: first)
        }
        if view.attributedText?.isEqual(to: pageText) != true { view.attributedText = pageText }
    }
}

/// Only the selected chapter is laid out. Use a character index so a change of
/// font, screen size or orientation returns to the same passage.
private struct ChapterTextView: UIViewRepresentable {
    let area: CGSize
    let screenStep: ReaderScreenStep
    let chapter: EbookChapter
    let initial: BookLocation
    let size: Double
    let spacing: Double
    let gap: Double
    let indent: Bool
    let serif: Bool
    let night: Bool
    let moved: (BookLocation) -> Void

    func makeUIView(context: Context) -> BookTextSurface {
        let text = BookTextSurface(frame: .zero, textContainer: nil)
        text.isEditable = false
        text.isSelectable = true
        text.dataDetectorTypes = []
        text.backgroundColor = .clear
        text.contentInsetAdjustmentBehavior = .never
        text.textContainerInset = UIEdgeInsets(top: 24, left: 22, bottom: 32, right: 22)
        text.textContainer.lineFragmentPadding = 0
        text.accessibilityIdentifier = "ebook.text"
        screenStep.scroll = text
        text.position = initial
        return text
    }

    func updateUIView(_ text: BookTextSurface, context: Context) {
        text.moved = moved
        let style = BookTextSurface.Style(size: size, spacing: spacing, gap: gap, indent: indent, serif: serif, night: night, area: area)
        guard text.style != style else { return }
        text.style = style
        text.attributedText = ChapterTypography.attributed(chapter, size: size, spacing: spacing, gap: gap, indent: indent, serif: serif, night: night, area: area)
        text.needsPosition = true
        text.setNeedsLayout()
    }
}

private enum ChapterTypography {
    static func attributed(_ chapter: EbookChapter, size: Double, spacing: Double, gap: Double, indent: Bool,
                           serif: Bool, night: Bool, area: CGSize) -> NSAttributedString {
        let points = CGFloat(max(14, min(34, size)))
        let system = UIFont.systemFont(ofSize: points)
        let fallback = system.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: points) }
        let face = serif ? (UIFont(name: "SongtiSC-Regular", size: points) ?? fallback ?? system) : system
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = CGFloat(max(2, min(18, spacing)))
        paragraph.paragraphSpacing = CGFloat(max(0, min(24, gap)))
        paragraph.alignment = .justified
        let body = NSMutableAttributedString(string: chapter.text, attributes: [
            .font: face, .foregroundColor: UIColor(white: night ? 0.83 : 0.12, alpha: 1),
            .paragraphStyle: paragraph
        ])
        body.beginEditing()
        let first = paragraph.mutableCopy() as! NSMutableParagraphStyle
        first.firstLineHeadIndent = min(points * 2, max(0, area.width - 4 * points))
        let headings = chapter.headingLines
        var artIndex = 0, headingIndex = 0
        let string = chapter.text as NSString
        var start = 0
        while start < string.length {
            let line = string.paragraphRange(for: NSRange(location: start, length: 0))
            guard NSMaxRange(line) > start else { break }
            defer { start = NSMaxRange(line) }
            let value = string.substring(with: line).trimmingCharacters(in: .newlines)
            guard let scalar = value.unicodeScalars.first else { continue }
            if value == "\u{FFFC}" && artIndex < chapter.artwork.count {
                defer { artIndex += 1 }
                guard let image = UIImage(data: chapter.artwork[artIndex]), image.size.height > 0, image.size.width > 0 else { continue }
                let ornament = headingIndex < headings.count && start == 0
                let maxWidth = min(area.width * (ornament ? 0.55 : 0.94), 560)
                let maxHeight = min(area.height * (ornament ? 0.32 : 0.54), ornament ? 224 : 380)
                let scale = min(maxWidth / image.size.width, maxHeight / image.size.height)
                let attachment = NSTextAttachment()
                attachment.image = image
                attachment.bounds = CGRect(x: 0, y: 0, width: image.size.width * scale, height: image.size.height * scale)
                let style = NSMutableParagraphStyle()
                style.alignment = ornament ? .left : .center
                style.paragraphSpacing = 10
                body.addAttribute(.paragraphStyle, value: style, range: line)
                body.addAttribute(.attachment, value: attachment, range: NSRange(location: start, length: 1))
            } else if headingIndex < headings.count && value == headings[headingIndex] {
                let heading = NSMutableParagraphStyle()
                heading.alignment = .center
                heading.paragraphSpacing = headingIndex + 1 == headings.count ? points * 1.45 : 5
                let font = UIFont.systemFont(ofSize: points + (headingIndex == 0 ? 2 : 1), weight: .semibold)
                body.addAttributes([.font: font, .paragraphStyle: heading], range: line)
                headingIndex += 1
            } else if indent, !scalar.properties.isWhitespace, value.utf16.count > 3,
                      value.prefix(48).unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) }) {
                body.addAttribute(.paragraphStyle, value: first, range: line)
            }
        }
        body.endEditing()
        return NSAttributedString(attributedString: body)
    }
}

private struct VolumeLeaf: View {
    let number: String
    let name: String
    let night: Bool

    var body: some View {
        VStack(spacing: 18) {
            Text(number.map(String.init).joined(separator: "\n")).lineSpacing(4)
            if !name.isEmpty {
                Text(name.map(String.init).joined(separator: "\n")).lineSpacing(3)
                    .padding(.horizontal, 5).padding(.vertical, 3)
                    .overlay(alignment: .leading) { Rectangle().frame(width: 0.8) }
                    .overlay(alignment: .trailing) { Rectangle().frame(width: 0.8) }
            }
        }
        .font(.system(size: 19, weight: .semibold, design: .serif))
        .minimumScaleFactor(0.52).multilineTextAlignment(.center)
        .foregroundStyle(Color(white: night ? 0.8 : 0.96))
        .padding(.vertical, 56)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.022, green: 0.035, blue: night ? 0.12 : 0.245).ignoresSafeArea())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(number + " " + name)
        .accessibilityIdentifier("ebook.volume")
    }
}

private final class BookTextSurface: UITextView {
    struct Style: Equatable {
        let size: Double, spacing: Double, gap: Double
        let indent: Bool, serif: Bool, night: Bool
        let area: CGSize
    }
    var style: Style?
    var moved: ((BookLocation) -> Void)?
    var position = BookLocation()
    var needsPosition = true
    private var lastSize = CGSize.zero
    private var lastReported: BookLocation?

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 60, bounds.height > 40, textStorage.length > 0 else { return }
        let manager = layoutManager
        guard manager.numberOfGlyphs > 0 else { return }
        let restoring = needsPosition || bounds.size != lastSize
        if restoring {
            needsPosition = false
            lastSize = bounds.size
            manager.ensureLayout(for: textContainer)
            let offset = min(max(0, position.offset), textStorage.length - 1)
            let glyph = manager.glyphIndexForCharacter(at: offset)
            let top = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
            let end = max(0, contentSize.height - bounds.height)
            let target = position.fraction >= 1 && offset > 0 ? end : min(top, end)
            setContentOffset(CGPoint(x: 0, y: target), animated: false)
        }
        let extent = max(0, contentSize.height - bounds.height)
        let y = min(extent, max(0, contentOffset.y))
        if !restoring {
            guard y.isFinite else { return }
            let glyph = manager.glyphIndex(for: CGPoint(x: 1, y: y + 1), in: textContainer)
            guard glyph < manager.numberOfGlyphs else { return }
            var line = NSRange()
            _ = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &line)
            position.offset = manager.characterIndexForGlyph(at: line.location)
        }
        position.fraction = extent - y <= 1 ? 1 : Double(y / extent)
        guard position != lastReported else { return }
        lastReported = position
        DispatchQueue.main.async { [weak self] in
            guard let self, let point = self.lastReported else { return }
            self.moved?(point)
        }
    }
}

/// Keep PDFKit text selection and zoom. Do not follow external links or open
/// documents referenced by a PDF. Internal page links update the same progress.
private struct BookPDFView: UIViewRepresentable {
    let document: PDFDocument
    let page: Int
    let continuous: Bool
    let zoomChanged: (Bool) -> Void
    let changed: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> EbookPDFSurface {
        let view = EbookPDFSurface()
        view.accessibilityIdentifier = "ebook.pdf"
        view.displayBox = .cropBox
        view.displaysPageBreaks = false
        view.displayMode = continuous ? .singlePageContinuous : .singlePage
        view.displayDirection = continuous ? .vertical : .horizontal
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.document = document
        view.autoScales = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.pageChanged(_:)),
                                                name: .PDFViewPageChanged, object: view)
        return view
    }

    func updateUIView(_ view: EbookPDFSurface, context: Context) {
        view.zoomChanged = continuous ? nil : zoomChanged
        context.coordinator.changed = changed
        if continuous {
            view.requestPage(page)
            return
        }
        if let current = view.currentPage, document.index(for: current) == page { return }
        if let requested = document.page(at: page) { view.go(to: requested) }
    }

    final class Coordinator: NSObject, PDFViewDelegate {
        var changed: ((Int) -> Void)?
        func pdfViewWillClick(onLink sender: PDFView, with url: URL) {}
        func pdfViewOpenPDF(_ sender: PDFView, forRemoteGoToAction action: PDFActionRemoteGoTo) {}

        @objc func pageChanged(_ notification: Notification) {
            guard let view = notification.object as? EbookPDFSurface, !view.isPositioning else { return }
            DispatchQueue.main.async { [weak self, weak view] in
                guard let view, !view.isPositioning, let page = view.displayedIndex else { return }
                self?.changed?(page)
            }
        }
    }
}

/// At fit size let the shared page controller handle a one-finger drag.
/// Once zoomed, PDFKit owns the drag until the page returns to fit size.
private final class EbookPDFSurface: PDFView {
    var zoomChanged: ((Bool) -> Void)?
    private var lastZoom: Bool?
    private var requested: Int?
    private var pending: Int?
    private var scheduled = false
    private var previousSize = CGSize.zero
    var isPositioning: Bool { pending != nil || scheduled }
    var displayedIndex: Int? {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let visible = displayMode == .singlePageContinuous ? page(for: center, nearest: true) : currentPage
        guard let document, let visible else { return nil }
        return document.index(for: visible)
    }

    // PDFKit initially reports page 1 while the representable still has zero
    // bounds. Only accept scroll updates after the requested page is positioned.
    func requestPage(_ index: Int) {
        guard requested != index else { return }
        requested = index
        if !isPositioning && window != nil && !bounds.isEmpty && displayedIndex == index { return }
        pending = index
        schedulePosition()
    }

    private func schedulePosition() {
        guard !scheduled, pending != nil, window != nil, !bounds.isEmpty else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            defer { self.scheduled = false }
            guard self.window != nil, !self.bounds.isEmpty, let index = self.pending,
                  let target = self.document?.page(at: index) else { return }
            self.layoutIfNeeded()
            self.go(to: target)
            self.layoutIfNeeded()
            self.fitUndersizedPage()
            self.pending = nil
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        schedulePosition()
    }

    override func layoutSubviews() {
        if previousSize != bounds.size {
            previousSize = bounds.size
            pending = requested
        }
        super.layoutSubviews()
        schedulePosition()
        guard zoomChanged != nil, scaleFactorForSizeToFit > 0 else { return }
        let zoomed = scaleFactor > scaleFactorForSizeToFit * 1.02
        func update(_ view: UIView) {
            if let scroll = view as? UIScrollView { scroll.panGestureRecognizer.isEnabled = zoomed }
            for child in view.subviews { update(child) }
        }
        update(self)
        guard lastZoom != zoomed else { return }
        lastZoom = zoomed
        DispatchQueue.main.async { [weak self] in self?.zoomChanged?(zoomed) }
    }
}
