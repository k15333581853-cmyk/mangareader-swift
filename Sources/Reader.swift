import PDFKit
import SwiftUI
import UIKit

// Only page metadata grows with the reading session. All mounted chapters
// share one decoded-image budget. Their scroll IDs never depend on focus.
private struct StripChapter {
    let reference: ChapterReference
    let entry: LibraryEntry?
    let source: ComicPages
    let pages: [ComicPage]
    let start: Int
    let danmakuOwner: UUID?
}

struct ReaderFlow: View {
    @State private var session = UUID()
    @State private var reference: ChapterReference

    init(reference: ChapterReference) {
        _reference = State(initialValue: reference)
    }

    var body: some View {
        // Keep the orientation lock across chapter changes, release on exit.
        ZStack {
            // A fresh session is needed only for an explicit directory jump
            // or a paged reader transition. Scrolling never calls this closure.
            ReaderScreen(chapter: reference) {
                reference = $0
                session = UUID()
            }.id(session)
        }
        .onDisappear { ReaderDevice.orient("auto") { _ in } }
    }
}

private struct ReaderScreen: View {
    private enum Sheet: String, Identifiable {
        case contents, bookmarks, autoTurn, settings, progress, note, statistics, rating, music, audiobooks
        var id: Self { self }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @Environment(LibraryStore.self) private var library
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var chapter: ChapterReference
    @State private var images = ComicImageCache<ComicFrame>()
    @State private var chapters = StripWindow<StripChapter>()
    @State private var trackedStripRow: String?
    @State private var retryPrevious = 0
    @State private var previousError: String?
    @State private var rows: [StripRow] = []
    @State private var activeSlot = 0
    let changeChapter: (ChapterReference) -> Void

    init(chapter: ChapterReference, changeChapter: @escaping (ChapterReference) -> Void) {
        _chapter = State(initialValue: chapter)
        self.changeChapter = changeChapter
    }

    @State private var source: ComicPages?
    @State private var entry: LibraryEntry?
    @State private var pages: [ComicPage] = []
    @State private var index = 0
    @State private var bookMode = false
    @State private var bookStyle = ReadingStyle.leftToRight
    private var comic = ComicPreferences()
    private var style: ReadingStyle { bookMode ? bookStyle : comic.style }
    private var styleBinding: Binding<ReadingStyle> { bookMode ? $bookStyle : comic.$style }
    private var profileKey: String { "reader.bookProfile." + chapter.subject.statisticsKey }
    private func switchProfile() {
        autoTurnEnabled = false
        if bookMode {
            UserDefaults.standard.set(style.rawValue, forKey: profileKey + ".bookStyle")
        } else {
            bookStyle = ReadingStyle(rawValue: UserDefaults.standard.string(forKey: profileKey + ".bookStyle") ?? "") ?? .leftToRight
        }
        bookMode.toggle()
        if style == .vertical, pages.indices.contains(index) {
            stripPendingID = stripID(index)
            stripPosition = ReaderStripPosition(pageID: stripID(index), fraction: CGFloat(stripFraction))
        }
        UserDefaults.standard.set(bookMode, forKey: profileKey)
        persist()
    }
    @State private var screenStep = ReaderScreenStep()
    @State private var stripPendingID: String?
    @State private var stripPosition: ReaderStripPosition?
    @State private var stripAspectRatios: [String: CGFloat] = [:]
    @State private var stripFraction = 0.0
    @State private var restoreStrip = false
    @State private var prepared = false
    @State private var readingError: String?
    @State private var enhancementError: String?
    @State private var sheet: Sheet?
    @State private var showChrome = false
    @State private var mutedWorks = Set<UUID>()
    private var danmakuOwner: UUID? {
        chapters.indices.contains(activeSlot) ? chapters[activeSlot].danmakuOwner : nil
    }
    private var showDanmaku: Bool {
        get { danmakuOwner.map { !mutedWorks.contains($0) } ?? false }
        nonmutating set {
            guard let owner = danmakuOwner else { return }
            if newValue { mutedWorks.remove(owner) } else { mutedWorks.insert(owner) }
            UserDefaults.standard.set(!newValue, forKey: ComicDanmaku.mutedKey(owner))
        }
    }

    private func resolveDanmaku(_ entry: LibraryEntry?) async -> UUID? {
        guard let entry, let candidates = try? library.danmakuCandidates(for: entry),
              !candidates.isEmpty, let owner = await ComicDanmaku.shared.binding(in: candidates) else { return nil }
        if UserDefaults.standard.bool(forKey: ComicDanmaku.mutedKey(owner)) { mutedWorks.insert(owner) }
        return owner
    }

    @State private var selectedEnhancements: Set<String> = []
    @State private var enhancementTask: Task<Void, Never>?
    @State private var pendingPage: String?
    private var resolution: ComicResolution { comic.decodeWidth.applied(to: chapter.kind, bookMode: bookMode) }
    @AppStorage("mangareader.smoothing") private var smoothingValue = SmoothingLevel.gentle.rawValue
    @AppStorage("mangareader.protectText") private var protectText = true
    private var smoothing: SmoothingLevel { SmoothingLevel(rawValue: smoothingValue) ?? .gentle }
    @AppStorage("mangareader.enhancementScale") private var enhancementFactor = 2
    private var enhancementEnabled: Bool { enhancementFactor != 0 }
    private var enhancementScale: EnhancementScale { EnhancementScale(rawValue: enhancementFactor) ?? .two }
    @State private var saving: Task<Void, Never>?
    @State private var memoryLimit = false
    @State private var pressureEpoch = 0
    @State private var prefetchDirection = 1
    @State private var next: LibraryEntry?
    @State private var nextResolved = false
    @State private var nextUnavailable = false
    @State private var reachedStripEnd = false
    @State private var retryStrip = 0
    @State private var jumpToNext = false
    @State private var appendError: String?
    @State private var stripNotice: String?
    @State private var seriesName = ""
    @State private var jumpOrigin: (page: Int, fraction: Double)?
    @State private var notePage = 0
    @State private var removalPage: Int?
    @State private var zoomedPages: Set<String> = []
    @AppStorage("mangareader.readerNight") private var readerNight = false
    @State private var readerBrightness = Double(UIScreen.main.brightness)
    @State private var originalBrightness: CGFloat?
    @State private var bookOrientation = "auto"
    private var orientationBinding: Binding<String> { bookMode ? $bookOrientation : comic.$orientation }
    @State private var settingsError: String?
    @State private var stripLoaded: Set<String> = []
    @State private var horizontalLoaded: Set<String> = []
    @State private var stripPageHeight: CGFloat = 800
    @State private var viewIsWide = false
    private var readerAccent: Color {
        readerNight ? Color(red: 0.68, green: 0.81, blue: 1) : Color(red: 0.15, green: 0.36, blue: 0.65)
    }
    private var readerBackground: UIColor { readerNight ? UIColor(white: 0.07, alpha: 1) : .white }

    @AppStorage("mangareader.autoTurnSeconds") private var autoTurnSeconds = 10.0
    @State private var autoTurnEnabled = false
    @State private var pageTurning = false
    @State private var autoTurnNotice: String?

    private var turnInterval: Double {
        min(120, max(2, autoTurnSeconds.isFinite ? autoTurnSeconds : 10))
    }

    private struct PrefetchState: Hashable {
        let chapterID: String
        let index: Int
        let direction: Int
        let style: ReadingStyle
        let ready: Bool
        let resolution: ComicResolution
        let smoothing: String
        let protectText: Bool
        let pdfDisplayWidth: Int?
        let enabled: Bool
    }

    private struct StripRequest: Hashable {
        let current: ChapterReference
        let backwards: Bool
        let neighborID: String?
        let retry: Int
        let lowMemory: Bool
        let width: Int
        let resolution: ComicResolution
        let smoothing: SmoothingLevel
        let protectText: Bool
    }

    private func stripRequest(_ width: Int?, backwards: Bool, opening: Bool = false) -> StripRequest? {
        guard (opening || (prepared && scenePhase == .active)), comicStrip, let width,
              StripRow.shouldLoadNeighbor(active: activeSlot, slots: chapters.indices,
                  distance: backwards ? index : pages.count - 1 - index,
                  backwards: backwards, lowMemory: memoryLimit) else { return nil }
        if backwards {
            // A passive scrollPosition binding may be nil until the first drag.
            // Readiness is determined by the real page, never the binding.
            guard opening || (stripPendingID == nil && !restoreStrip && stripLoaded.contains(stripID(index))) else { return nil }
        } else if next == nil { return nil }
        return StripRequest(current: chapter, backwards: backwards, neighborID: backwards ? nil : next?.id,
                            retry: backwards ? retryPrevious : retryStrip, lowMemory: memoryLimit,
                            width: width, resolution: comic.decodeWidth, smoothing: smoothing, protectText: protectText)
    }

    private struct ComicLeafAppearance: Hashable {
        let night: Bool
        let lowMemory: Bool
        let resolution: ComicResolution
        let smoothing: String
        let protectText: Bool
        let enhancementScale: Int
        let enhancedPages: Set<String>
    }

    private struct AutoTurnState: Hashable {
        let index: Int
        let style: ReadingStyle
        let wide: Bool
        let enabled: Bool
        let interval: Double
        let paused: Bool
    }

    private var displaysDanmaku: Bool {
        (comicStrip || showDanmaku) && !bookMode && prepared && scenePhase == .active &&
        (sheet == .settings || (!showChrome && sheet == nil)) && zoomedPages.isEmpty &&
        (comicStrip || chapter.kind != .pdf) && pages.indices.contains(index)
    }

    private var comicStrip: Bool { style == .vertical && !bookMode }

    private var viewport: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width > geometry.size.height && geometry.size.width > 660
            let pdfDisplayWidth = stripDisplayWidth(geometry.size.width)
            // Changing the scroll viewport or its content margins shifts the
            // artwork even when a tap never issues a scroll command.
            let fullStrip = comicStrip && prepared
            let inlineBars = style == .vertical && bookMode
            let edges: Edge.Set = fullStrip ? .vertical : (style == .vertical || bookMode ? [] : .all)
            VStack(spacing: 0) {
                if inlineBars && showChrome && readingError == nil {
                    topBar.transition(.opacity)
                }
                readingSurface(width: geometry.size.width, wide: wide, pdfDisplayWidth: pdfDisplayWidth,
                               stripInsets: fullStrip ? geometry.safeAreaInsets : EdgeInsets())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .padding(.horizontal, bookMode ? 14 : 0)
                    .padding(.vertical, bookMode ? 22 : 0)
                    .overlay(alignment: .bottom) {
                        if bookMode && !showChrome && prepared {
                            Text("第 \(index + 1) / \(pages.count) 页").font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary).padding(.bottom, 4).allowsHitTesting(false)
                        }
                    }
                    .overlay { Color.black.opacity(readerNight ? 0.16 : 0).allowsHitTesting(false) }
                    .ignoresSafeArea(.container, edges: edges)
                if inlineBars && showChrome && prepared {
                    bottomBar(wide: wide).transition(.opacity)
                }
            }
            .background((fullStrip ? Color.black : Color(uiColor: readerBackground)).ignoresSafeArea())
            .overlay(alignment: .top) {
                if !inlineBars && showChrome && sheet != .settings && readingError == nil {
                    topBar.background(Color(uiColor: readerBackground)).transition(.opacity)
                }
            }
            .overlay(alignment: .bottom) {
                if !inlineBars && showChrome && sheet != .settings && prepared {
                    bottomBar(wide: wide).background(Color(uiColor: readerBackground)).transition(.opacity)
                }
            }
            .overlay {
                if displaysDanmaku && style != .vertical, let owner = danmakuOwner {
                    HStack(spacing: 0) {
                        ForEach(style.visiblePages(at: index, count: pages.count, wide: wide), id: \.self) { position in
                            DanmakuOverlay(owner: owner, chapter: chapter.name, page: pages[position].id, preview: sheet == .settings)
                                .id(pages[position].id).frame(maxWidth: .infinity)
                        }
                    }.allowsHitTesting(false)
                }
            }
            .allowsHitTesting(sheet != .settings)
            .readingStatistics(chapter: chapter,
                               enabled: canCountReading(wide: wide),
                               atEnd: style == .vertical ? reachedStripEnd : isLastLeaf(wide: wide))
            .task { await prepare(width: geometry.size.width) }
            .task(id: AutoTurnState(index: index, style: style, wide: wide, enabled: autoTurnEnabled,
                                   interval: turnInterval,
                                   paused: showChrome || sheet != nil || scenePhase != .active || pageTurning
                                       || !zoomedPages.isEmpty || pendingPage != nil || !prepared)) {
                await autoTurn(wide: wide)
            }
            .task(id: PrefetchState(chapterID: chapter.id, index: index, direction: prefetchDirection, style: style, ready: prepared,
                                    resolution: resolution, smoothing: smoothingValue,
                                    protectText: protectText, pdfDisplayWidth: pdfDisplayWidth,
                                    enabled: !memoryLimit && scenePhase == .active)) {
                await prefetch(pdfDisplayWidth: pdfDisplayWidth)
            }
            .task(id: stripRequest(pdfDisplayWidth, backwards: false)) {
                if let plan = stripRequest(pdfDisplayWidth, backwards: false) { await mountNeighbor(plan) }
            }
            .task(id: stripRequest(pdfDisplayWidth, backwards: true)) {
                if let plan = stripRequest(pdfDisplayWidth, backwards: true) { await mountNeighbor(plan) }
            }
        }
    }

    private var configuredViewport: some View {
        viewport
        .preferredColorScheme(readerNight ? .dark : .light)
        .tint(readerAccent)
        .onAppear {
            if originalBrightness == nil { originalBrightness = UIScreen.main.brightness; readerBrightness = Double(UIScreen.main.brightness) }
        }
        .onChange(of: readerBrightness) { _, value in UIScreen.main.brightness = CGFloat(min(1, max(0.05, value))) }
        .onChange(of: prepared ? orientationBinding.wrappedValue : nil) { _, value in
            if let value { ReaderDevice.orient(value) { settingsError = $0 } }
        }
        .onChange(of: sheet) { _, value in
            if value == nil && autoTurnEnabled { showChrome = false }
        }
        .statusBarHidden(comicStrip || !showChrome)
        .persistentSystemOverlays(showChrome ? .automatic : .hidden)
        .defersSystemGestures(on: showChrome ? [] : [.bottom])
        .onChange(of: protectText) { _, _ in
            enhancementTask?.cancel()
            selectedEnhancements.removeAll()
        }
        .onChange(of: smoothingValue) { _, _ in
            enhancementTask?.cancel()
            selectedEnhancements.removeAll()
        }
        .onChange(of: enhancementFactor) { _, _ in
            enhancementTask?.cancel()
            selectedEnhancements.removeAll()
        }
        .onChange(of: StripRow(activeSlot, index)) { previous, current in
            prefetchDirection = (current.slot, current.page) < (previous.slot, previous.page) ? -1 : 1
            enhancementTask?.cancel()
            zoomedPages.removeAll()
            autoTurnNotice = nil
            scheduleSave()
        }
        .onChange(of: style) { _, updated in
            zoomedPages.removeAll()
            reachedStripEnd = false
            jumpToNext = false
            if updated == .vertical, pages.indices.contains(index) {
                stripPendingID = stripID(index)
                stripPosition = ReaderStripPosition(pageID: stripID(index), fraction: CGFloat(stripFraction))
                restoreStrip = stripFraction > 0
            }
            scheduleSave()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                jumpToNext = false
                autoTurnEnabled = false
                if let originalBrightness { UIScreen.main.brightness = originalBrightness }
                enhancementTask?.cancel()
                persist()
            } else if originalBrightness != nil { UIScreen.main.brightness = CGFloat(readerBrightness) }
        }
    }

    private func receivedMemoryWarning() {
        memoryLimit = true
        pressureEpoch &+= 1
        for volume in chapters where volume.reference.id != chapter.id {
            Task {
                await volume.source.handleMemoryWarning()
                await volume.source.releaseContainer()
            }
        }
        enhancementTask?.cancel()
        Task { await source?.handleMemoryWarning() }
    }

    private var recoveryID: Int? {
        memoryLimit && scenePhase == .active ? pressureEpoch : nil
    }

    private func recoverPageCache() async {
        guard memoryLimit, scenePhase == .active else { return }
        var goodSamples = 0
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            goodSamples = NativePageBudget.headroom >= (512 << 20) ? goodSamples + 1 : 0
            if goodSamples >= 2 {
                images.restoreLimits()
                memoryLimit = false
                return
            }
        }
    }

    var body: some View {
        configuredViewport
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            receivedMemoryWarning()
        }
        .task(id: recoveryID) {
            await recoverPageCache()
        }
        .onDisappear {
            autoTurnEnabled = false
            saving?.cancel()
            enhancementTask?.cancel()
            if let originalBrightness { UIScreen.main.brightness = originalBrightness }
            persist()
        }
        .sheet(item: $sheet) { selection in
            if selection == .contents || selection == .bookmarks {
                readerSheet(selection)
                    .presentationBackground(Color(uiColor: .systemBackground))
                    .presentationDragIndicator(.visible)
                    .preferredColorScheme(readerNight ? .dark : .light)
            } else {
                readerSheet(selection).preferredColorScheme(readerNight ? .dark : .light)
            }
        }
        .alert("阅读设置", isPresented: Binding(get: { settingsError != nil }, set: { if !$0 { settingsError = nil } })) {
            Button("好", role: .cancel) { settingsError = nil }
        } message: { Text(settingsError ?? "") }
    }

    @ViewBuilder private func readingSurface(width: CGFloat, wide: Bool, pdfDisplayWidth: Int?, stripInsets: EdgeInsets) -> some View {
        if prepared, let source, !pages.isEmpty {
            if style == .vertical {
                vertical(width: width, pdfDisplayWidth: pdfDisplayWidth, insets: stripInsets)
            } else {
                horizontal(source, wide: wide)
            }
        } else if let readingError {
            ContentUnavailableView {
                Label("无法打开漫画", systemImage: "book.closed")
            } description: {
                Text(readingError).foregroundStyle(.secondary)
            } actions: {
                Button("关闭") { dismiss() }.buttonStyle(.bordered)
            }
        } else {
            ProgressView("正在打开漫画…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture(perform: toggleChrome)
        }
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            Button { persist(); dismiss() } label: {
                Label("关闭阅读器", systemImage: "chevron.left")
                    .labelStyle(.iconOnly).frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            Menu {
                Button(bookMode ? "切换到漫画模式" : "切换到书库模式",
                       systemImage: bookMode ? "rectangle.stack" : "book") { switchProfile() }
                    .accessibilityIdentifier("reader.toggleMode")
                Button("阅读统计", systemImage: "chart.bar") { sheet = .statistics }
                Button("评分与收藏", systemImage: "star") { sheet = .rating }
                Button("音乐", systemImage: "music.note") { sheet = .music }
                Button("听书", systemImage: "headphones") { sheet = .audiobooks }
                Button("隐藏工具栏", systemImage: "rectangle.expand.vertical") { toggleChrome() }
                Button("阅读设置", systemImage: "gearshape") { sheet = .settings }
                Button("自动翻页与速度", systemImage: "timer") { sheet = .autoTurn }
                Button("章节目录", systemImage: "list.bullet") { sheet = .contents }
                Button("书签", systemImage: "bookmark") { sheet = .bookmarks }
                Button(noteLabel, systemImage: "square.and.pencil") { editNote(at: index) }
                Picker("阅读方式", selection: styleBinding) {
                    ForEach(ReadingStyle.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            } label: {
                VStack(spacing: 2) {
                    Text(shelfChapterCaption(chapter.name)).font(.system(size: 16, weight: .semibold))
                    if !seriesName.isEmpty, seriesName != chapter.name, seriesName != shelfChapterCaption(chapter.name) {
                        Text(seriesName).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("阅读选项").accessibilityIdentifier("reader.options")
            .disabled(!prepared)
            if !bookMode && chapter.kind != .pdf {
                Button {
                    guard pages.indices.contains(index) else { return }
                    guard let owner = danmakuOwner else {
                        settingsError = "这部漫画还没有绑定弹幕。在「我的下载」选中弹幕 JSON 或 ZIP，点「加入」并选择这部漫画。旧版弹幕需要重新指定漫画。"
                        return
                    }
                    let chapterID = chapter.id
                    let pageID = pages[index].id
                    showDanmaku.toggle()
                    if showDanmaku {
                        Task {
                            let rows = try? await ComicDanmaku.shared.comments(for: owner, chapter: chapter.name, page: pageID)
                            guard chapter.id == chapterID, owner == danmakuOwner, showDanmaku, showChrome, pages.indices.contains(index), pages[index].id == pageID else { return }
                            if rows?.isEmpty != false { settingsError = "当前页暂无弹幕。" }
                            else { toggleChrome() }
                        }
                    }
                } label: {
                    Text("弹").font(.callout.bold())
                        .foregroundStyle(showDanmaku ? Color.white : Color.primary)
                        .frame(width: 28, height: 26)
                        .background(showDanmaku ? readerAccent : Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(showDanmaku ? "关闭弹幕" : "打开弹幕")
                .accessibilityIdentifier("reader.danmaku")
                .disabled(!prepared)
            }
            Button(action: bookmark) {
                Label(isBookmarked ? "移除书签" : "添加书签", systemImage: isBookmarked ? "bookmark.fill" : "bookmark")
                    .labelStyle(.iconOnly).frame(width: 44, height: 44)
                    .foregroundStyle(isBookmarked ? readerAccent : Color.primary)
                    .contentShape(Rectangle())
            }
            .disabled(!prepared)
            .contextMenu {
                Button(noteLabel, systemImage: "square.and.pencil") { editNote(at: index) }
                Button("书签与笔记", systemImage: "bookmark") { sheet = .bookmarks }
            }
            .confirmationDialog("同时移除此页的书签和笔记？", isPresented: Binding(
                get: { removalPage != nil }, set: { if !$0 { removalPage = nil } }
            ), titleVisibility: .visible, presenting: removalPage) { page in
                Button("移除书签和笔记", role: .destructive) { toggleBookmark(at: page) }
                Button("取消", role: .cancel) {}
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .padding(.horizontal, 6)
        .padding(.bottom, 6)
    }

    private func mark(at page: Int) -> ReaderBookmark? {
        guard pages.indices.contains(page) else { return nil }
        return entry?.bookmarks.first { $0.pageKey == pages[page].id }
    }

    private var isBookmarked: Bool { mark(at: index) != nil }
    private var noteLabel: String { mark(at: index)?.note?.isEmpty == false ? "编辑笔记" : "写笔记" }

    private func toolbarAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 19))
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity, minHeight: 50).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(.primary)
        .accessibilityLabel(title).accessibilityIdentifier("reader.toolbar.\(title)")
    }

    private func canCountReading(wide: Bool) -> Bool {
        guard prepared, pages.indices.contains(index), readingError == nil, sheet == nil,
              pendingPage == nil, removalPage == nil, settingsError == nil else { return false }
        if style == .vertical { return stripLoaded.contains(stripID(index)) }
        guard !pageTurning else { return false }
        return style.visiblePages(at: index, count: pages.count, wide: wide).allSatisfy {
            horizontalLoaded.contains(pages[$0].id)
        }
    }

    private func isLastLeaf(wide: Bool) -> Bool {
        !pages.isEmpty && style.visiblePages(at: index, count: pages.count, wide: wide).last == pages.count - 1
    }

    private func bottomBar(wide: Bool) -> some View {
        VStack(spacing: 0) {
            if style != .vertical && isLastLeaf(wide: wide) { continuationCard }
            if autoTurnEnabled {
                HStack {
                    Text("自动阅读已暂停 · \(Int(turnInterval)) 秒/页").font(.footnote)
                    Spacer()
                    Button("继续") { showChrome = false }
                    Button("停止") { autoTurnEnabled = false }
                }.padding(.horizontal, 16).padding(.top, 6)
            }
            if let autoTurnNotice { Text(autoTurnNotice).font(.footnote).foregroundStyle(.secondary).padding(4) }
            HStack(spacing: 0) {
                Button { step(-1, wide: wide) } label: {
                    Image(systemName: "chevron.left").frame(width: 44, height: 44)
                }
                .accessibilityLabel("向前翻页").disabled(index == 0)
                Text("\(index + 1) / \(pages.count)")
                    .monospacedDigit().frame(minWidth: 64, minHeight: 44)
                    .accessibilityIdentifier("reader.pageCounter")
                    .overlay {
                        Color.clear.contentShape(Rectangle())
                            .onTapGesture { viewIsWide = wide; sheet = .progress }
                            .accessibilityHidden(true)
                    }
                Button {
                    if isLastLeaf(wide: wide) { continueReading() } else { step(1, wide: wide) }
                } label: {
                    Image(systemName: "chevron.right").frame(width: 44, height: 44)
                }
                .accessibilityLabel(isLastLeaf(wide: wide) ? "阅读下一话" : "向后翻页")
                .disabled(isLastLeaf(wide: wide) && next == nil)
            }
            .buttonStyle(.plain).font(.subheadline).foregroundStyle(.secondary)
            Divider()
            HStack(spacing: 0) {
                toolbarAction("目录", icon: "list.bullet") { sheet = .contents }
                toolbarAction("进度", icon: "slider.horizontal.3") { viewIsWide = wide; sheet = .progress }
                toolbarAction(readerNight ? "日间" : "夜间", icon: readerNight ? "sun.max" : "moon") { readerNight.toggle() }
                toolbarAction("设置", icon: "gearshape") { sheet = .settings }
            }.padding(.horizontal, 8).padding(.top, 4)
        }
    }

    private var continuationCard: some View {
        Button(action: continueReading) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(next != nil || !nextResolved ? "下一话" : (nextUnavailable ? "未能确认下一话" : "本话已读完"))
                        .font(.caption).foregroundStyle(.secondary)
                    Text(next.map { shelfChapterCaption($0.name) } ?? (nextResolved ? "查看章节目录" : "正在查找下一话…"))
                        .font(.system(size: 16, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if nextResolved { Image(systemName: "arrow.right").font(.title3) }
                else { ProgressView() }
            }
            .padding(.horizontal, 18).frame(minHeight: 60)
            .background(readerNight ? Color(white: 0.15) : Color(red: 0.94, green: 0.945, blue: 0.96),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain).disabled(!nextResolved)
        .accessibilityIdentifier("reader.nextChapter")
        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 6)
        .task(id: prepared) { await resolveContinuation() }
    }

    @MainActor private func resolveContinuation() async {
        guard prepared, !nextResolved else { return }
        do {
            let item = try library.nextChapter(after: chapter)
            try Task.checkCancellation()
            next = item
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            nextUnavailable = true
        }
        nextResolved = true
    }

    private func stripID(_ page: Int) -> String { StripRow(activeSlot, page).id }

    private func pulledAtStart() {
        guard comicStrip, activeSlot == chapters.startIndex, index == 0,
              stripPendingID == nil, !restoreStrip, scenePhase == .active, sheet == nil else { return }
        if let previousError { stripNotice = previousError }
        retryPrevious += 1
    }

    private func pulledAtEnd() {
        guard comicStrip, sheet == nil, scenePhase == .active, stripPendingID == nil,
              !restoreStrip, activeSlot == chapters.endIndex - 1 else { return }
        do {
            // Refresh only at the real tail so a newly imported chapter can
            // be appended without leaving this scroll view.
            let following = try library.nextChapter(after: chapter)
            next = following
            nextResolved = true
            nextUnavailable = false
            if following == nil { stripNotice = "已经看完了" }
            else if let appendError {
                stripNotice = appendError
                retryStrip += 1
            }
        } catch { stripNotice = "无法查找下一话，" + error.localizedDescription }
    }

    private func continueReading() {
        guard let next else { sheet = .contents; return }
        if comicStrip {
            if chapters.indices.contains(activeSlot + 1) {
                jumpToOpening(activeSlot + 1)
            } else {
                jumpToNext = true
                if appendError != nil { retryStrip += 1 }
            }
            return
        }
        persist()
        sheet = nil
        changeChapter(library.reference(next))
    }

    private func jumpToOpening(_ slot: Int) {
        focus(StripRow(slot, 0), fraction: 0)
        let id = stripID(0)
        stripPendingID = id
        stripPosition = ReaderStripPosition(pageID: id, fraction: 0)
        showChrome = false
    }

    private func progressControls(wide: Bool) -> some View {
        VStack(spacing: 10) {
            if autoTurnEnabled {
                HStack {
                    Text("自动阅读已暂停").font(.subheadline)
                    Spacer()
                    Button("继续") { sheet = nil; showChrome = false }
                    Button("停止") { autoTurnEnabled = false }
                }.padding(.horizontal, 8)
            }
            if let source {
                ReaderPageSlider(source: source, pages: pages, index: index,
                                 previous: { step(-1, wide: wide) },
                                 next: { step(1, wide: wide) },
                                 jump: { jump(to: $0) })
            }
            if let origin = jumpOrigin {
                Button("回到第 \(origin.page + 1) 页", systemImage: "arrow.uturn.backward") {
                    jumpOrigin = nil
                    go(to: origin.page, fraction: origin.fraction)
                    sheet = nil
                }.accessibilityIdentifier("reader.returnToPage")
            }
            HStack {
                Button("书签与笔记", systemImage: "bookmark") { sheet = .bookmarks }
                Spacer()
                Button("画质增强", systemImage: "sparkles") { sheet = .settings }
            }
            .font(.subheadline).buttonStyle(.bordered).padding(.horizontal, 8)
            if next != nil && isLastLeaf(wide: wide) {
                Button("下一章节", systemImage: "arrow.right", action: continueReading)
            }
        }
        .padding(.horizontal, 12)
    }

    private func jump(to target: Int) {
        guard target != index, pages.indices.contains(target) else { return }
        jumpOrigin = (index, style == .vertical ? stripFraction : 0)
        go(to: target)
    }

    private func horizontal(_ source: ComicPages, wide: Bool) -> some View {
        BookPageCurl(index: $index, count: pages.count, style: style, wide: wide,
                     reduceMotion: reduceMotion, zoomed: !zoomedPages.isEmpty,
                     turningChanged: { pageTurning = $0 }, pageBackground: readerBackground,
                     contentRevision: ComicLeafAppearance(night: readerNight, lowMemory: memoryLimit,
                                                         resolution: resolution, smoothing: smoothingValue, protectText: protectText,
                                                         enhancementScale: enhancementFactor, enhancedPages: selectedEnhancements),
                     pageTap: { fraction in
                         guard sheet == nil else { return }
                         let direction = style.tapStep(at: fraction)
                         if direction == 0 {
                             if style == .spreads, wide {
                                 let spread = style.visiblePages(at: index, count: pages.count, wide: wide)
                                 if let page = fraction < 0.5 ? spread.first : spread.last { go(to: page) }
                             }
                             toggleChrome()
                         } else if zoomedPages.isEmpty,
                                   let target = style.turn(from: index, count: pages.count, wide: wide, forward: direction > 0) {
                             go(to: target)
                         }
                     }) { anchor in
            HStack(spacing: 0) {
                ForEach(style.visiblePages(at: anchor, count: pages.count, wide: wide), id: \.self) { position in
                    let page = pages[position]
                    let request = rasterRequest(page, vertical: false)
                    Group {
                        if chapter.kind == .pdf && request.enhanced == nil && smoothing == .off && resolution == .automatic {
                            PreparedPDFPage(source: source, index: position, background: readerBackground, tap: toggleChrome,
                                          visible: { trackHorizontalPage(page.id, visible: $0) },
                                          zoomChanged: { zoomChanged($0, page: page, anchor: anchor, wide: wide) })
                        } else {
                            PageImage(source: source, page: page, request: request, background: readerBackground,
                                      visible: { trackHorizontalPage(page.id, visible: $0) },
                                      zoomChanged: { zoomChanged($0, page: page, anchor: anchor, wide: wide) })
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .id(page.id)
                }
            }
        }
        .id("\(style.rawValue)-\(wide)-\(reduceMotion)")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func trackHorizontalPage(_ id: String, visible: Bool) {
        guard horizontalLoaded.contains(id) != visible else { return }
        if visible { horizontalLoaded.insert(id) } else { horizontalLoaded.remove(id) }
    }

    private func zoomChanged(_ zoomed: Bool, page: ComicPage, anchor: Int, wide: Bool) {
        guard style.leaf(at: index, count: pages.count, wide: wide) == anchor,
              zoomedPages.contains(page.id) != zoomed else { return }
        if zoomed { zoomedPages.insert(page.id) } else { zoomedPages.remove(page.id) }
    }

    private func stripDisplayWidth(_ width: CGFloat) -> Int? {
        guard style == .vertical else { return nil }
        let pixels = width * displayScale
        guard pixels.isFinite, pixels > 0 else { return 1_200 }
        return Int(min(memoryLimit ? 1_200 : 3_000, max(1, pixels.rounded(.up))))
    }

    private func mountNeighbor(_ plan: StripRequest, opening: Bool = false) async {
        let backwards = plan.backwards
        do {
            try Task.checkCancellation()
            let item = backwards ? try library.previousChapter(before: plan.current) : next
            guard let item, backwards || item.id == plan.neighborID else { return }
            let reference = library.reference(item)
            guard !reference.isRemote, !chapters.contains(where: { $0.reference.id == reference.id }) else { return }
            if backwards { previousError = nil } else { appendError = nil }
            let acquired = ComicPages(reference, cache: images)
            let listing = try await acquired.list()
            try Task.checkCancellation()
            guard !listing.isEmpty else { throw ComicError.emptyChapter }
            // Join the real edge page, never the history position of the adjacent chapter.
            let edge = backwards ? listing.count - 1 : 0
            let resolution = plan.resolution.applied(to: reference.kind, bookMode: false)
            let request = ComicRasterRequest(enhanced: nil,
                budget: .init(vertical: true, lowMemory: plan.lowMemory, resolution: resolution),
                pdfWidth: resolution == .screen ? ComicResolution.screenPixels : plan.width,
                smoothing: plan.smoothing, protectText: plan.protectText)
            let image = try await acquired.displayImage(listing[edge], request: request)
            let owner = await resolveDanmaku(item)
            try Task.checkCancellation()
            guard stripRequest(plan.width, backwards: backwards, opening: opening) == plan else { return }
            let slot = backwards ? chapters.startIndex - 1 : chapters.endIndex
            let first = chapters.first?.start ?? 0
            let volume = StripChapter(reference: reference, entry: item, source: acquired, pages: listing,
                                      start: backwards ? first - listing.count : first + rows.count, danmakuOwner: owner)
            let inserted = listing.indices.map { StripRow(slot, $0) }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                stripAspectRatios[StripRow(slot, edge).id] = CGFloat(image.height) / CGFloat(max(1, image.width))
                if backwards {
                    chapters.prepend(volume)
                    rows.insert(contentsOf: inserted, at: 0)
                } else {
                    chapters.append(volume)
                    rows.append(contentsOf: inserted)
                    if jumpToNext { jumpToOpening(slot) }
                }
            }
        } catch {
            guard !Task.isCancelled, chapter.id == plan.current.id else { return }
            if backwards {
                previousError = "无法打开上一话，" + error.localizedDescription
            } else {
                appendError = "无法打开下一话，" + error.localizedDescription
                if jumpToNext || reachedStripEnd { stripNotice = appendError }
                jumpToNext = false
            }
        }
    }

    // A change of focus updates chapter-local tools, never scroll position.
    // The same row, raster view, page source and native pan remain mounted.
    private func focus(_ row: StripRow, fraction: CGFloat) {
        guard chapters.indices.contains(row.slot), chapters[row.slot].pages.indices.contains(row.page) else { return }
        if row.slot != activeSlot {
            let old = activeSlot
            let volume = chapters[row.slot]
            saving?.cancel()
            enhancementTask?.cancel()
            persist()
            activeSlot = row.slot
            chapter = volume.reference
            entry = volume.entry
            pages = volume.pages
            source = volume.source
            index = row.page
            stripFraction = Double(fraction)
            prefetchDirection = row.slot > old ? 1 : -1
            jumpOrigin = nil
            jumpToNext = false
            stripNotice = nil
            appendError = nil
            previousError = nil
            reachedStripEnd = false
            selectedEnhancements.removeAll()
            nextUnavailable = false
            next = chapters.indices.contains(row.slot + 1) ? chapters[row.slot + 1].entry : nil
            nextResolved = next != nil
            scheduleSave()
            for slot in (max(chapters.startIndex, old - 1)...min(chapters.endIndex - 1, old + 1)) where abs(slot - row.slot) > 1 {
                let retired = chapters[slot].source
                Task { await retired.releaseContainer() }
            }
        } else {
            if index != row.page { index = row.page }
            if abs(stripFraction - Double(fraction)) > 0.04 { stripFraction = Double(fraction); scheduleSave() }
        }
    }

    private func prefetch(pdfDisplayWidth: Int?) async {
        do {
            guard let source, prepared, !memoryLimit, scenePhase == .active else { return }
            let direction = prefetchDirection
            let start = index
            let strip = style == .vertical
            if !strip { try await Task.sleep(for: .milliseconds(150)) }
            let offsets = strip ? (1...6).map { $0 * direction } : [direction, 2 * direction, -direction]
            for offset in offsets {
                try Task.checkCancellation()
                guard !memoryLimit, scenePhase == .active, start == index else { return }
                if resolution == .original && (offset != direction || NativePageBudget.headroom < 320 << 20) { break }
                if strip && abs(offset) > source.readAhead { break }
                let target = start + offset
                guard pages.indices.contains(target) else { continue }
                let request = rasterRequest(pages[target], vertical: style == .vertical, pdfWidth: pdfDisplayWidth)
                if chapter.kind == .pdf && style != .vertical && request.enhanced == nil && smoothing == .off && resolution == .automatic {
                    _ = try await source.pdfDocument(target)
                } else {
                    _ = try await source.displayImage(pages[target], request: request)
                }
                await Task.yield()
            }
        } catch { }
    }

    private var visibleStripRows: ArraySlice<StripRow> {
        guard bookMode, chapters.indices.contains(activeSlot) else { return rows[...] }
        let start = chapters[activeSlot].start - (chapters.first?.start ?? 0)
        return rows[start..<(start + pages.count)]
    }

    private func stripCell(_ row: StripRow, width: CGFloat, pdfWidth: Int?, proxy: ScrollViewProxy) -> some View {
        let volume = chapters[row.slot]
        let page = volume.pages[row.page]
        let id = row.id
        let request = rasterRequest(page, vertical: true, pdfWidth: pdfWidth, owner: volume.reference)
        return StripImage(source: volume.source, page: page, anchorID: id, request: request,
                          viewportWidth: width, aspectRatio: stripAspectRatios[id], onTap: { fraction in
            guard let direction = style.tapStep(at: fraction, comicMode: !bookMode) else { return }
            if direction == 0 { toggleChrome() }
            else { screenStep.move(direction) }
        }, unloaded: { stripLoaded.remove(id) }) { ratio in
            if stripAspectRatios[id] != ratio { stripAspectRatios[id] = ratio }
            stripLoaded.insert(id)
            if id == stripPendingID { finishStripPosition(id, proxy: proxy) }
        }
        .id(id)
        .anchorPreference(key: StripDanmakuFrames.self, value: .bounds) {
            guard displaysDanmaku, let owner = volume.danmakuOwner, !mutedWorks.contains(owner),
                  stripLoaded.contains(id) else { return [:] }
            return [id: $0]
        }
        .background { ReaderStripPageMarker(pageID: id).allowsHitTesting(false) }
    }

    private func vertical(width: CGFloat, pdfDisplayWidth: Int?, insets: EdgeInsets) -> some View {
        let items = visibleStripRows
        let tail = items.last?.id
        let chapterEnd = stripID(pages.count - 1)
        let atTail = bookMode || (activeSlot == chapters.endIndex - 1 &&
            ((nextResolved && next == nil) || appendError != nil))
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(items) { row in
                        stripCell(row, width: width, pdfWidth: pdfDisplayWidth, proxy: proxy)
                    }
                    if bookMode { continuationCard }
                }
                .scrollTargetLayout()
                .background {
                    ReaderAutoScroll(screenStep: screenStep, enabled: autoTurnEnabled && !showChrome && sheet == nil && scenePhase == .active
                                         && pages.indices.contains(index) && stripLoaded.contains(stripID(index)),
                                     position: stripPosition,
                                     positionReady: stripPosition.map { stripAspectRatios[$0.pageID] != nil } == true,
                                     positionConsumed: { stripPosition = nil; stripPendingID = nil; restoreStrip = false },
                                     pointsPerSecond: Double(stripPageHeight) / turnInterval,
                                     canFinish: atTail && tail.map { stripLoaded.contains($0) } == true,
                                     chapterEndID: stripLoaded.contains(chapterEnd) ? chapterEnd : nil,
                                     lastPageID: tail,
                                     atEnd: { if reachedStripEnd != $0 { reachedStripEnd = $0 } },
                                     draggedToStart: pulledAtStart,
                                     draggedToEnd: pulledAtEnd,
                                     visible: { id, fraction, height in
                        guard !restoreStrip, stripPendingID == nil, let row = StripRow(id),
                              row.slot == activeSlot || (comicStrip && stripLoaded.contains(id)) else { return }
                        focus(row, fraction: fraction)
                        if abs(stripPageHeight - height) > 1 { stripPageHeight = height }
                    }) {
                        autoTurnEnabled = false
                        autoTurnNotice = "已到最后一页，自动翻页已停止。"
                        showChrome = true
                    }.frame(width: 0, height: 0)
                }
            }
            // Track the visible page by stable identity. Prepending a variable-height
            // chapter must not reset the viewport or synthesize a navigation jump.
            .scrollPosition(id: $trackedStripRow)
            .scrollBounceBehavior(.always, axes: .vertical)
            .overlayPreferenceValue(StripDanmakuFrames.self) { frames in
                if displaysDanmaku && !frames.isEmpty {
                    StripDanmaku(chapters: chapters, frames: frames, preview: sheet == .settings)
                        .clipped().allowsHitTesting(false)
                }
            }
            .task(id: chapter.id) { if comicStrip { await resolveContinuation() } }
            .overlay {
                if comicStrip, let stripNotice {
                    Text(stripNotice).font(.subheadline).foregroundStyle(.white)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(.black.opacity(0.75), in: Capsule())
                        .allowsHitTesting(false)
                        .task(id: stripNotice) {
                            do { try await Task.sleep(for: .seconds(2)) } catch { return }
                            self.stripNotice = nil
                        }
                }
            }
            .contentMargins(.top, insets.top, for: .scrollContent)
            .contentMargins(.bottom, insets.bottom, for: .scrollContent)
            .frame(width: max(1, width))
            .accessibilityIdentifier("reader.stripViewport")
            .coordinateSpace(name: "ReadingStrip")
            .onChange(of: width) { _, _ in
                guard pages.indices.contains(index) else { return }
                stripPendingID = stripID(index)
                stripPosition = ReaderStripPosition(pageID: stripID(index), fraction: CGFloat(stripFraction))
            }
            .task(id: stripPendingID) {
                guard let id = stripPendingID else { return }
                await Task.yield()
                guard !Task.isCancelled, stripPendingID == id else { return }
                if stripLoaded.contains(id) { finishStripPosition(id, proxy: proxy) }
                else { proxy.scrollTo(id, anchor: .top) }
            }
            .scrollIndicators(.hidden)
        }
    }

    private func finishStripPosition(_ id: String, proxy: ScrollViewProxy) {
        guard stripPendingID == id else { return }
        let tenth = min(9, max(0, Int((stripFraction * 10).rounded())))
        stripPendingID = nil
        restoreStrip = false
        proxy.scrollTo(tenth > 0 ? id + "#strip" + String(tenth) : id, anchor: .top)
    }

    @ViewBuilder private func readerSheet(_ selection: Sheet) -> some View {
        if selection == .statistics || selection == .rating {
            NavigationStack {
                ReadingBookView(rank: chapter.subject.summaryRank, fallback: chapter.name, focusRating: selection == .rating)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { sheet = nil } } }
            }
        } else if selection == .music || selection == .audiobooks {
            ReaderAudioLibrary(kind: selection == .music ? .music : .book)
        } else if selection == .note {
            ReaderNoteEditor(page: notePage, initial: mark(at: notePage)?.note ?? "", save: { text in
                guard let entry, pages.indices.contains(notePage) else { throw ComicError.missingFile }
                try library.saveBookmark(entry, page: notePage, key: pages[notePage].id, note: text)
            }, close: { sheet = nil })
        } else if selection == .settings {
            ReaderSettingsPanel(comicMode: !bookMode, danmakuAvailable: !bookMode && chapter.kind != .pdf, danmakuBound: danmakuOwner != nil,
                                decodeWidth: !bookMode ? comic.$decodeWidth : nil,
                                showDanmaku: Binding(get: { showDanmaku }, set: { showDanmaku = $0 }), style: styleBinding, brightness: $readerBrightness, orientation: orientationBinding,
                                automatic: $autoTurnEnabled, seconds: $autoTurnSeconds,
                                protectText: $protectText, smoothing: $smoothingValue, enhancementScale: $enhancementFactor, processing: pendingPage != nil,
                                enhanced: pages.indices.contains(index) && selectedEnhancements.contains(pages[index].id),
                                enhance: { if pages.indices.contains(index) { enhance(pages[index]) } },
                                cancelEnhancement: { enhancementTask?.cancel() }, done: { sheet = nil })
                .presentationDragIndicator(.visible)
                .presentationBackgroundInteraction(.enabled)
        .alert("画质增强", isPresented: Binding(get: { enhancementError != nil }, set: {
            if !$0 { enhancementError = nil }
        })) {
            Button("好", role: .cancel) {}
        } message: { Text(enhancementError ?? "") }

        } else {
        NavigationStack {
            if selection == .progress {
                ScrollView { progressControls(wide: viewIsWide).padding(.vertical, 12) }
                    .navigationTitle("阅读进度").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { sheet = nil } } }
            } else if selection == .contents {
                ReaderContents(chapter: chapter, pageNumber: index + 1, bookmarks: bookmarkList, open: {
                    persist()
                    sheet = nil
                    changeChapter(library.reference($0))
                })
            } else if selection == .autoTurn {
                Form {
                    Section {
                        LabeledContent("翻页间隔", value: "\(Int(turnInterval)) 秒/页")
                            .accessibilityIdentifier("reader.autoInterval")
                        Stepper("每页停留时间", value: $autoTurnSeconds, in: 2...120, step: 1)
                        ScrollView(.horizontal) {
                            HStack {
                                ForEach([2, 5, 10, 15, 30], id: \.self) { seconds in
                                    Button("\(seconds) 秒") { autoTurnSeconds = Double(seconds) }
                                        .buttonStyle(.bordered)
                                        .accessibilityLabel("每页 \(seconds) 秒")
                                }
                            }
                        }.scrollIndicators(.hidden)
                    } footer: {
                        Text("页面加载完成后计时。显示工具栏、放大查看和翻页过程中暂停；切到后台停止。")
                    }
                    Section {
                        Button(autoTurnEnabled ? "继续自动翻页" : "开始自动翻页", systemImage: "play.fill") {
                            autoTurnNotice = nil
                            autoTurnEnabled = true
                            sheet = nil
                            showChrome = false
                        }
                        .disabled(style != .vertical && index >= pages.count - 1)
                        if autoTurnEnabled {
                            Button("停止自动翻页", systemImage: "pause.fill") {
                                autoTurnEnabled = false
                                sheet = nil
                            }
                        }
                        if style == .vertical {
                            Text("卷轴模式按页面高度连续滚动。").font(.footnote)
                        } else if index >= pages.count - 1 {
                            Text("已到最后一页。").font(.footnote)
                        }
                    }
                }
                .navigationTitle("自动翻页")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { sheet = nil } } }
            } else {
                bookmarkList
            }
        }
        .presentationDetents(selection == .contents ? [.fraction(0.65), .large] : [.medium, .large])
        }
    }

    private var bookmarkList: some View {
        List {
            Button(noteLabel, systemImage: "square.and.pencil") { editNote(at: index) }
            // Bookmarks are embedded in the current chapter's single SwiftData record.
            ForEach((entry?.bookmarks ?? []).sorted(by: { ($0.pageNumber, $0.id) < ($1.pageNumber, $1.id) })) { mark in
                let number = pages.firstIndex { $0.id == mark.pageKey } ?? mark.pageNumber
                HStack(spacing: 12) {
                    Button {
                        jump(to: number)
                        sheet = nil
                    } label: {
                        HStack(spacing: 12) {
                            if let source, pages.indices.contains(number) {
                                ReaderPageThumbnail(source: source, page: pages[number]).frame(width: 48, height: 62)
                            }
                            VStack(alignment: .leading, spacing: 5) {
                                Text("第 \(number + 1) 页").font(.headline)
                                if let note = mark.note, !note.isEmpty {
                                    Text(note).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    .accessibilityIdentifier("reader.bookmark.page.\(number + 1)")
                    Button { editNote(at: number) } label: {
                        Image(systemName: "square.and.pencil").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("编辑第 \(number + 1) 页笔记")
                    .buttonStyle(.borderless)
                }
                .disabled(!pages.indices.contains(number))
            }
            if entry?.bookmarks.isEmpty != false {
                ContentUnavailableView("没有书签", systemImage: "bookmark")
            }
        }
        .navigationTitle("书签与笔记")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { sheet = nil } } }
    }

    private func prepare(width: CGFloat) async {
        guard !prepared else { return }
        do {
            guard chapter.url.isFileURL, !chapter.isRemote else {
                throw ComicError.remote("这是旧版远程记录，请先在「连接」下载并导入漫画。")
            }
            let acquired = ComicPages(chapter, cache: images)
            source = acquired
            if memoryLimit { await acquired.handleMemoryWarning() }
            let listing = try await acquired.list()
            try Task.checkCancellation()
            let entry = try library.entry(chapter.id)
            let record = entry?.reading ?? .init()
            index = listing.firstIndex(where: { $0.id == record.key }) ?? min(max(0, record.page), listing.count - 1)
            // Only the book profile restores its mode from chapter history.
            bookMode = UserDefaults.standard.bool(forKey: profileKey)
            if bookMode { bookStyle = record.style }
            stripPendingID = style == .vertical ? stripID(index) : nil
            stripPosition = style == .vertical ? ReaderStripPosition(pageID: stripID(index), fraction: CGFloat(record.fraction)) : nil
            stripFraction = record.fraction
            restoreStrip = style == .vertical && record.fraction > 0
            // LazyVStack can start the third visible row before the first.
            // Decode only the requested page first, off the main actor, and
            // reserve its exact height before mounting the scrolling stack.
            // A damaged page still gets the normal inline error and skip UI.
            if style == .vertical {
                let first = listing[index]
                let request = rasterRequest(first, vertical: true, pdfWidth: stripDisplayWidth(width))
                var raster = acquired.cachedDisplayImage(first, request: request)
                if raster == nil { raster = try? await acquired.displayImage(first, request: request) }
                try Task.checkCancellation()
                if let raster {
                    stripAspectRatios[stripID(index)] = CGFloat(raster.height) / CGFloat(max(1, raster.width))
                }
            }
            let owner = await resolveDanmaku(entry)
            try Task.checkCancellation()
            chapters = StripWindow()
            chapters.append(StripChapter(reference: chapter, entry: entry, source: acquired, pages: listing,
                                         start: 0, danmakuOwner: owner))
            rows = listing.indices.map { StripRow(0, $0) }
            pages = listing
            self.entry = entry
            // Build the leading edge before presenting a directly opened chapter.
            // The very first drag can then cross the seam, even without an earlier
            // scroll event. Keep the selected page (including its saved fraction)
            // as the initial target, not the first page of the preceding chapter.
            if let plan = stripRequest(stripDisplayWidth(width), backwards: true, opening: true) {
                await mountNeighbor(plan, opening: true)
                try Task.checkCancellation()
                if chapters.startIndex < 0 { trackedStripRow = stripID(index) }
            }
            if let entry { seriesName = (try? library.resumeTitle(entry)) ?? "" }
            prepared = true
            persist()
        } catch is CancellationError {
        } catch { readingError = error.localizedDescription }
    }

    private func go(to target: Int, fraction: Double = 0) {
        guard !pages.isEmpty else { return }
        let position = min(max(0, target), pages.count - 1)
        if index != position || (style == .vertical && fraction != stripFraction) {
            index = position
            stripFraction = min(1, max(0, fraction))
            if style == .vertical {
                stripPendingID = stripID(position)
                stripPosition = ReaderStripPosition(pageID: stripID(position), fraction: CGFloat(stripFraction))
                restoreStrip = stripFraction > 0
            }
        }
    }

    private func step(_ value: Int, wide: Bool) {
        if style == .spreads, wide {
            let visible = style.visiblePages(at: index, count: pages.count, wide: true)
            if value > 0 { go(to: (visible.last ?? index) + 1) }
            else { go(to: max(0, (visible.first ?? index) - 1)) }
        } else { go(to: index + value) }
    }

    private func autoTurn(wide: Bool) async {
        guard autoTurnEnabled, prepared, scenePhase == .active, !showChrome, sheet == nil,
              !pageTurning, zoomedPages.isEmpty, pendingPage == nil, style != .vertical,
              let source, pages.indices.contains(index) else { return }
        guard let target = style.turn(from: index, count: pages.count, wide: wide, forward: true) else {
            autoTurnEnabled = false
            autoTurnNotice = "已到最后一页，自动翻页已停止。"
            showChrome = true
            return
        }
        do {
            // A slow connection must never consume the page's reading time.
            let request = rasterRequest(pages[index], vertical: false)
            if chapter.kind == .pdf && request.enhanced == nil && smoothing == .off && resolution == .automatic { _ = try await source.pdfDocument(index) }
            else { _ = try await source.displayImage(pages[index], request: request) }
            try Task.checkCancellation()
            try await Task.sleep(for: .seconds(turnInterval))
            try Task.checkCancellation()
            go(to: target)
        } catch is CancellationError {
        } catch {
            autoTurnEnabled = false
            autoTurnNotice = "当前页未能加载，自动翻页已停止。"
            showChrome = true
        }
    }

    private func toggleChrome() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { showChrome.toggle() }
    }

    private func editNote(at page: Int) {
        guard pages.indices.contains(page) else { return }
        notePage = page
        sheet = .note
    }

    private func bookmark() {
        if mark(at: index)?.note?.isEmpty == false {
            removalPage = index
        } else {
            toggleBookmark(at: index)
        }
    }

    private func toggleBookmark(at page: Int) {
        guard let entry, pages.indices.contains(page) else { return }
        do { try library.toggleBookmark(entry, page: page, key: pages[page].id) }
        catch { settingsError = error.localizedDescription }
    }

    private func scheduleSave() {
        saving?.cancel()
        saving = Task {
            do { try await Task.sleep(for: .milliseconds(250)); persist() } catch {}
        }
    }

    private func persist() {
        guard prepared, let entry, pages.indices.contains(index) else { return }
        let record = ReadingRecord(key: pages[index].id, page: index,
                                   fraction: style == .vertical ? stripFraction : 0, style: style)
        do { try library.updateProgress(entry, record: record) }
        catch { library.failure = error.localizedDescription }
    }

    private func rasterRequest(_ page: ComicPage, vertical: Bool, pdfWidth: Int? = nil,
                               owner: ChapterReference? = nil) -> ComicRasterRequest {
        let reference = owner ?? chapter
        let quality = comic.decodeWidth.applied(to: reference.kind, bookMode: bookMode)
        let enhanced = reference.id == chapter.id ? enhancedURL(page).flatMap(ComicRasterFile.init) : nil
        return ComicRasterRequest(enhanced: enhanced,
                           budget: ComicRasterBudget(vertical: vertical, lowMemory: memoryLimit, resolution: quality),
                           pdfWidth: quality == .screen ? ComicResolution.screenPixels : pdfWidth,
                           smoothing: smoothing, protectText: protectText)
    }

    private func enhancedURL(_ page: ComicPage) -> URL? {
        guard enhancementEnabled, selectedEnhancements.contains(page.id) else { return nil }
        return Enhancement.shared.cachedURL(chapter: chapter, page: page, directory: library.cache, scale: enhancementScale, namespace: "", smoothing: smoothing, protectText: protectText)
    }

    private func enhance(_ page: ComicPage) {
        guard enhancementEnabled else { return }
        if selectedEnhancements.remove(page.id) != nil { return }
        guard let source, enhancementTask == nil else { return }
        let destination = Enhancement.shared.cachedURL(chapter: chapter, page: page, directory: library.cache, scale: enhancementScale, namespace: "", smoothing: smoothing, protectText: protectText)
        if FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: destination.path)
            selectedEnhancements.insert(page.id)
            return
        }
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else {
            enhancementError = "低电量模式下暂停画质增强。关闭低电量模式后可重试。"
            return
        }
        let temperature = ProcessInfo.processInfo.thermalState
        guard temperature != .serious && temperature != .critical else {
            enhancementError = "设备温度较高，请稍后重试。"
            return
        }
        let scale = enhancementScale
        let smoothing = self.smoothing
        let protectText = self.protectText
        pendingPage = page.id
        enhancementTask = Task {
            defer { pendingPage = nil; enhancementTask = nil }
            do {
                let image = try await source.imageForEnhancement(page, scale: scale, smoothing: smoothing, protectText: protectText)
                try Task.checkCancellation()
                try await Enhancement.shared.render(source: image, to: destination, scale: scale, protectText: protectText)
                try Task.checkCancellation()
                if enhancementEnabled, scale == enhancementScale, smoothing == self.smoothing,
                   protectText == self.protectText, pages.indices.contains(index), pages[index].id == page.id {
                    selectedEnhancements.insert(page.id)
                }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { enhancementError = error.localizedDescription }
            }
        }
    }
}

private struct ReaderContents<Bookmarks: View>: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    let chapter: ChapterReference
    let pageNumber: Int
    let bookmarks: Bookmarks
    let open: (LibraryEntry) -> Void
    @State private var batch: LibraryChapterBatch?
    @State private var folder: LibraryEntry?
    @State private var parent: LibraryEntry?
    @State private var descending = false
    @State private var problem: String?
    @State private var showingBookmarks = false
    @State private var scrollRequest = 0
    @State private var anchorID: String?

    private var highlight: Color {
        scheme == .dark ? Color(red: 0.09, green: 0.17, blue: 0.26) : Color(red: 0.92, green: 0.95, blue: 1)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let problem {
                Text(problem).foregroundStyle(.red).padding()
            }
            if let batch {
                if let folder, parent != nil || batch.hasFolders {
                    HStack(spacing: 12) {
                        if let parent {
                            Button { load(page: nil, in: parent) } label: {
                                Label("全部分卷", systemImage: "chevron.left")
                            }
                            .accessibilityIdentifier("reader.contents.volumes")
                        }
                        Spacer(minLength: 4)
                        Text(parent == nil ? folder.displayName : shelfChapterCaption(folder.name))
                            .lineLimit(1).fontWeight(.semibold)
                        if batch.total <= 1 && batch.currentID != nil {
                            Text("共 \(batch.total) 项").foregroundStyle(.secondary)
                        }
                    }
                    .font(.subheadline).padding(.horizontal, 18).frame(minHeight: 44)
                    Divider()
                }
                if batch.total > 1 || batch.currentID == nil {
                    navigator(batch)
                    Divider()
                }
                chapterList(batch)
            } else if !chapter.isRemote && problem == nil {
                ProgressView().padding()
            }
            if batch == nil { Spacer(minLength: 0) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(uiColor: .systemBackground))
        .navigationTitle("章节目录")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showingBookmarks) { bookmarks }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("书签与笔记", systemImage: "bookmark") { showingBookmarks = true }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("reader.contents.bookmarks")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
        .task { if batch == nil { load(page: nil) } }
    }

    private func chapterList(_ batch: LibraryChapterBatch) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                // The store only supplies the requested range (up to twelve entries).
                VStack(spacing: 0) {
                    ForEach(batch.items) { item in
                        let current = item.id == batch.currentID
                        let target = batch.imageChapters[item.id] ?? item
                        Button {
                            if target.kind == .folder { load(page: nil, in: target) }
                            else if target.id == chapter.id { dismiss() }
                            else { open(target) }
                        } label: {
                            chapterRow(item, target: target, current: current)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(current ? .isSelected : [])
                        .accessibilityIdentifier("reader.contents.chapter." + item.id)
                        .id(item.id)
                        if !current && item.id != batch.items.last?.id {
                            Divider().padding(.leading, 48)
                        }
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
            .task(id: scrollRequest) {
                guard let anchorID else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                proxy.scrollTo(anchorID, anchor: batch.currentID == anchorID ? .center : .top)
            }
        }
    }

    private func chapterRow(_ item: LibraryEntry, target: LibraryEntry, current: Bool) -> some View {
        let directory = target.kind == .folder
        let title = shelfChapterCaption(item.readerName)
        let page: Int? = directory ? nil : (current ? pageNumber : (target.readingData.isEmpty ? nil : target.reading.page + 1))
        return HStack(spacing: 12) {
            Image(systemName: current ? "book.fill" : target.kind.symbol)
                .font(.body).frame(width: 24)
                .foregroundStyle(current ? Palette.accent : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(current ? .semibold : .regular))
                    .foregroundStyle(Color.primary).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if directory {
                    Text(current ? "正在阅读这一卷" : "查看章节").font(.footnote).foregroundStyle(.secondary)
                } else if let page {
                    HStack(spacing: 6) {
                        if current {
                            Text("正在阅读").fontWeight(.medium).foregroundStyle(Palette.accent)
                            Text("·").accessibilityHidden(true)
                        }
                        Text("第 \(page) 页").monospacedDigit()
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if directory {
                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
            } else if current {
                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Palette.accent)
                    .accessibilityHidden(true)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 12).padding(.vertical, 11).frame(minHeight: 56)
        .background(current ? highlight : Color(uiColor: .systemBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title + (current ? "，正在阅读" : "") + (page.map { "，第 \($0) 页" } ?? "")))
    }

    private func navigator(_ batch: LibraryChapterBatch) -> some View {
        HStack(spacing: 0) {
            Button { descending.toggle(); load(page: nil) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.arrow.down")
                    if !typeSize.isAccessibilitySize { Text(descending ? "倒序" : "正序") }
                }
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(descending ? "倒序" : "正序")
            .accessibilityIdentifier("reader.contents.sort")
            Spacer(minLength: 0)
            if batch.pageCount > 1 {
                Button { load(page: batch.page - 1) } label: {
                    Image(systemName: "chevron.left").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("上一组")
                .disabled(batch.page == 0)
                .accessibilityIdentifier("reader.contents.previous")
                let first = batch.page * LibraryChapterBatch.size + 1
                Menu {
                    ForEach(0..<batch.pageCount, id: \.self) { page in
                        let lower = page * LibraryChapterBatch.size + 1
                        let upper = min(batch.total, lower + LibraryChapterBatch.size - 1)
                        Button { load(page: page) } label: {
                            if page == batch.page { Label("第 \(lower)–\(upper) 项", systemImage: "checkmark") }
                            else { Text("第 \(lower)–\(upper) 项") }
                        }
                    }
                } label: {
                    Text("\(first)–\(first + batch.items.count - 1) / \(batch.total) ⌄")
                        .font(.subheadline.weight(.medium)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.72)
                        .foregroundStyle(Color.primary)
                }.accessibilityLabel("跳到指定组")
                Button {
                    if let page = batch.next { load(page: page) }
                } label: {
                    Image(systemName: "chevron.right").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("下一组")
                .disabled(batch.next == nil)
                .accessibilityIdentifier("reader.contents.next")
            } else {
                Text("共 \(batch.total) 项").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button { load(page: nil, locate: true) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "scope")
                    if !typeSize.isAccessibilitySize { Text("定位") }
                }
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("定位当前话")
            .accessibilityIdentifier("reader.contents.locate")
        }
        .font(.subheadline.weight(.medium))
        .buttonStyle(.borderless)
        .tint(Palette.accent)
        .padding(.horizontal, 18).padding(.vertical, 2)
    }

    private func load(page: Int?, in requested: LibraryEntry? = nil, locate: Bool = false) {
        guard !chapter.isRemote else { return }
        do {
            guard let current = try library.entry(chapter.id) else { throw ComicError.missingFile }
            let book: LibraryEntry
            if !locate, let selection = requested ?? folder { book = selection }
            else { book = try library.contentsFolder(for: current) }
            let result = try library.chapterBatch(in: book, page: page, descending: descending, resume: current)
            // Only the opened volume and its current page are fetched.
            if let group = try library.volumeParent(of: book) { parent = group }
            else if let requested, let folder, requested.parentID == folder.id { parent = folder }
            else if folder?.id != book.id || locate { parent = nil }
            folder = book
            batch = result
            anchorID = page == nil ? (result.currentID ?? result.items.first?.id) : result.items.first?.id
            scrollRequest += 1
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}

private struct PreparedPDFPage: View {
    let source: ComicPages
    let index: Int
    let background: UIColor
    let tap: () -> Void
    let visible: (Bool) -> Void
    let zoomChanged: (Bool) -> Void
    @State private var document: PDFDocument?
    @State private var error: String?
    @State private var retry = 0

    var body: some View {
        Group {
            if let document {
                VectorPDFPage(document: document, index: index, background: background, zoomChanged: zoomChanged)
                    .onAppear { visible(true) }
                    .onDisappear { visible(false) }
            } else if let error {
                VStack(spacing: 16) {
                    Text(error).font(.callout).multilineTextAlignment(.center)
                    Button("重试此页") { retry += 1 }
                    Button("显示阅读工具栏", action: tap)
                }.padding(24)
            } else {
                ProgressView("正在打开…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
        }
        .task(id: retry) {
            guard document == nil else { return }
            error = nil
            do { document = try await source.pdfDocument(index) }
            catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }
}

private struct VectorPDFPage: UIViewRepresentable {
    let document: PDFDocument
    let index: Int
    let background: UIColor
    let zoomChanged: (Bool) -> Void

    func makeUIView(context: Context) -> BookPDFView {
        let pdf = BookPDFView()
        pdf.zoomChanged = zoomChanged
        pdf.accessibilityIdentifier = "reader.vectorPDF"
        pdf.backgroundColor = background
        pdf.displayBox = .cropBox
        pdf.displayMode = .singlePage
        pdf.displaysPageBreaks = false
        pdf.autoScales = true
        pdf.document = document
        return pdf
    }

    func updateUIView(_ view: BookPDFView, context: Context) {
        view.zoomChanged = zoomChanged
        view.backgroundColor = background
        if view.document !== document { view.document = document }
        if let page = view.document?.page(at: index), view.currentPage != page { view.go(to: page) }
    }
}

extension PDFView {
    // PDFKit sometimes keeps the fit from the initial, narrower page host.
    // Correct only an undersized page, preserving the reader's pinch zoom.
    func fitUndersizedPage() {
        guard displayMode == .singlePage, window != nil, !bounds.isEmpty, let page = currentPage else { return }
        let crop = page.bounds(for: displayBox)
        let rotated = abs(page.rotation % 180) == 90
        let width = rotated ? crop.height : crop.width
        let height = rotated ? crop.width : crop.height
        guard width > 0, height > 0 else { return }
        let target = min(bounds.width / width, bounds.height / height)
        if target.isFinite, target > 0, scaleFactor < target * 0.98 {
            scaleFactor = target
        }
    }
}

private final class BookPDFView: PDFView {
    private var fittedSize = CGSize.zero
    private weak var fittedPage: PDFPage?
    var zoomChanged: ((Bool) -> Void)?
    override func layoutSubviews() {
        super.layoutSubviews()
        if window != nil, currentPage != nil, fittedSize != bounds.size || fittedPage !== currentPage {
            fittedSize = bounds.size
            fittedPage = currentPage
            fitUndersizedPage()
        }
        let fitting = scaleFactorForSizeToFit
        guard fitting > 0 else { return }
        let zoomed = scaleFactor > fitting * 1.02
        func update(_ view: UIView) {
            if let scroll = view as? UIScrollView { scroll.panGestureRecognizer.isEnabled = zoomed }
            for child in view.subviews { update(child) }
        }
        update(self)
        DispatchQueue.main.async { [weak self] in self?.zoomChanged?(zoomed) }
    }
}

private struct StripImage: View {
    let source: ComicPages
    let page: ComicPage
    let anchorID: String
    let request: ComicRasterRequest
    let viewportWidth: CGFloat
    let aspectRatio: CGFloat?
    let onTap: (CGFloat) -> Void
    let unloaded: () -> Void
    let loaded: (CGFloat) -> Void

    private var positionAnchors: some View {
        VStack(spacing: 0) {
            ForEach(0..<10, id: \.self) { tenth in
                Color.clear.frame(maxHeight: .infinity).id(anchorID + "#strip" + String(tenth))
            }
        }.allowsHitTesting(false)
    }
    @State private var nativeDetail = false
    private func picture(_ image: ComicFrame) -> some View {
        let ratio = CGFloat(image.height) / CGFloat(max(1, image.width))
        let width = max(1, viewportWidth)
        #if targetEnvironment(simulator)
        let accessibilityDetail = ProcessInfo.processInfo.arguments.contains("--native-check") && image.jpeg != nil
            ? (nativeDetail ? "native detail" : "native \(image.width)x\(image.height) at \(image.image.width)")
            : ProcessInfo.processInfo.arguments.contains("--strip-pdf-budget-check") || ProcessInfo.processInfo.arguments.contains("--resolution-check")
            ? "\(image.width)x\(image.height)" : "平滑：" + request.smoothing.label
        #else
        let accessibilityDetail = "平滑：" + request.smoothing.label
        #endif
        return Group {
            if let jpeg = image.jpeg {
                ZoomImage(image: image.image, background: .clear, zoomChanged: { _ in }, jpeg: jpeg,
                          detailChanged: { nativeDetail = $0 })
            } else {
                Image(image.image, scale: 1, label: Text("漫画页 \(page.label)"))
                    .resizable().interpolation(.high).scaledToFit()
            }
        }
            .frame(width: width, height: width * ratio)
            .overlay { positionAnchors.accessibilityHidden(true) }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel("漫画页 \(page.label)")
            .accessibilityIdentifier("reader.stripPage.\(page.id)")
            .accessibilityValue(accessibilityDetail)
            .onAppear { loaded(ratio) }
    }

    var body: some View {
        ReaderRaster(source: source, page: page, request: request) { rendered, problem in
            if let rendered {
                picture(rendered)
            } else if problem {
                Label("此页无法读取，向下滑动跳过", systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                ProgressView().frame(width: max(1, viewportWidth),
                                     height: aspectRatio.map { max(1, viewportWidth) * $0 } ?? 320)
            }
        }
        .frame(width: max(1, viewportWidth))
        .contentShape(Rectangle())
        .onTapGesture { point in onTap(point.x / max(1, viewportWidth)) }
        .accessibilityElement(children: .contain)
        .onDisappear(perform: unloaded)
    }
}

private struct PageImage: View {
    let source: ComicPages
    let page: ComicPage
    let request: ComicRasterRequest
    let background: UIColor
    let visible: (Bool) -> Void
    let zoomChanged: (Bool) -> Void

    var body: some View {
        ReaderRaster(source: source, page: page, request: request) { rendered, problem in
            if let rendered {
                ZoomImage(image: rendered.image, background: background, zoomChanged: zoomChanged, jpeg: rendered.jpeg)
                    .onAppear { visible(true) }
                    .onDisappear { visible(false) }
                    .accessibilityLabel("漫画页 \(page.label)")
            } else if problem {
                ContentUnavailableView("此页无法读取", systemImage: "exclamationmark.triangle",
                                       description: Text("可用底部按钮翻到下一页。"))
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ReaderRaster<Content: View>: View {
    let source: ComicPages
    let page: ComicPage
    let request: ComicRasterRequest
    @ViewBuilder let content: (ComicFrame?, Bool) -> Content
    @State private var image: ComicFrame?
    @State private var failed = false
    @State private var onScreen = false

    var body: some View {
        // A stable wrapper keeps the load alive when the placeholder becomes an image.
        // A cache hit can draw during the first body evaluation, before
        // SwiftUI delivers onAppear. Never clear a visible frame on a miss.
        let visible = image ?? (onScreen || failed ? nil : source.cachedDisplayImage(page, request: request))
        ZStack { content(visible, failed) }
            .onAppear {
                onScreen = true
                failed = false
                if let visible { image = visible }
            }
            .onChange(of: request) { old, updated in
                guard onScreen else { return }
                failed = false
                if let cached = source.cachedDisplayImage(page, request: updated) { image = cached }
                else if updated.budget.lowMemory && !old.budget.lowMemory && image?.jpeg == nil { image = nil }
            }
            .task(id: onScreen ? request : nil) {
                // On iOS 17+ SwiftUI can start a task before onAppear. If so
                // the visibility transition must start the actual load.
                guard onScreen else { return }
                if request.enhanced == nil, let hit = source.cachedDisplayImage(page, request: request) {
                    image = hit
                    return
                }
                do {
                    let decoded = try await source.displayImage(page, request: request)
                    guard onScreen, !Task.isCancelled else { return }
                    image = decoded
                    failed = false
                } catch {
                    if onScreen && !Task.isCancelled { failed = true }
                }
            }
            .onDisappear {
                onScreen = false
                image = nil
                failed = false
            }
    }
}

struct ZoomImage: UIViewRepresentable {
    let image: CGImage
    let background: UIColor
    let zoomChanged: (Bool) -> Void

    var jpeg: NativeJPEG? = nil
    var detailChanged: ((Bool) -> Void)? = nil

    func makeUIView(context: Context) -> Canvas {
        let view = Canvas()
        view.imageView.image = UIImage(cgImage: image)
        view.backgroundColor = background
        view.zoomChanged = zoomChanged
        view.detailChanged = detailChanged
        view.jpeg = jpeg
        view.publishZoom()
        return view
    }

    func updateUIView(_ view: Canvas, context: Context) {
        if view.imageView.image?.cgImage !== image { view.imageView.image = UIImage(cgImage: image) }
        view.backgroundColor = background
        view.zoomChanged = zoomChanged
        view.detailChanged = detailChanged
        view.jpeg = jpeg
        view.publishZoom()
    }

    final class Canvas: UIScrollView, UIScrollViewDelegate, ComicZoomTarget {
        let imageView = UIImageView()
        private let detail = UIImageView()
        private var rendering: Task<CGImage?, Never>?
        private var delivery: Task<Void, Never>?
        var detailChanged: ((Bool) -> Void)?
        var jpeg: NativeJPEG? {
            didSet {
                guard jpeg !== oldValue else { return }
                discardDetail()
                updateZoomLimit()
                scheduleDetail()
            }
        }

        private func updateZoomLimit() {
            guard let jpeg, bounds.width > 0, bounds.height > 0 else { maximumZoomScale = 4; return }
            let native = max(CGFloat(jpeg.width) / bounds.width, CGFloat(jpeg.height) / bounds.height)
            maximumZoomScale = max(4, native / max(1, traitCollection.displayScale))
        }

        private func discardDetail() {
            rendering?.cancel()
            delivery?.cancel()
            rendering = nil
            delivery = nil
            if detail.image != nil {
                detail.image = nil
                detailChanged?(false)
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { discardDetail() }
            else { updateZoomLimit(); scheduleDetail() }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) { scheduleDetail() }

        private func scheduleDetail() {
            guard let jpeg else { return }
            guard window != nil, zoomScale > 1.01 else { discardDetail(); return }
            rendering?.cancel()
            delivery?.cancel()
            // Keep the overview and previous aligned detail in place while moving.
            delivery = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                self?.requestDetail(jpeg)
            }
        }

        private func requestDetail(_ source: NativeJPEG) {
            let box = imageView.bounds
            let fit = min(box.width / CGFloat(source.width), box.height / CGFloat(source.height))
            guard fit > 0, let overview = imageView.image?.cgImage, overview.width < source.width else { return }
            let size = CGSize(width: CGFloat(source.width) * fit, height: CGFloat(source.height) * fit)
            let paper = CGRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2,
                               width: size.width, height: size.height)
            let visible = imageView.convert(bounds, from: self).intersection(paper)
            guard !visible.isEmpty else { return }
            let x = max(0, Int(floor((visible.minX - paper.minX) / fit)))
            let y = max(0, Int(floor((visible.minY - paper.minY) / fit)))
            let w = min(source.width, Int(ceil((visible.maxX - paper.minX) / fit))) - x
            let h = min(source.height, Int(ceil((visible.maxY - paper.minY) / fit))) - y
            let budget = NativePageBudget(pressure: source.pressure)
            guard let step = budget.step(width: w, height: h),
                  step * overview.width < source.width else { return }
            let rect = CGRect(x: paper.minX + CGFloat(x) * fit, y: paper.minY + CGFloat(y) * fit,
                              width: CGFloat(w) * fit, height: CGFloat(h) * fit)
            let work = Task.detached(priority: .userInitiated) {
                source.render(x: x, y: y, w: w, h: h, step: step, rows: budget.rows)
            }
            rendering = work
            delivery = Task { @MainActor [weak self] in
                guard let tile = await work.value, !Task.isCancelled, let self, jpeg === source else { return }
                detail.frame = rect
                detail.image = UIImage(cgImage: tile)
                detailChanged?(step == 1)
                rendering = nil
                delivery = nil
            }
        }

        var zoomChanged: ((Bool) -> Void)?
        private var lastSize = CGSize.zero

        init() {
            super.init(frame: .zero)
            imageView.contentMode = .scaleAspectFit
            imageView.addSubview(detail)
            addSubview(imageView)
            delegate = self
            minimumZoomScale = 1
            maximumZoomScale = 4
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            backgroundColor = .black
            // Unzoomed drags belong to the native book controller. The pinch
            // recognizer stays enabled; panning becomes active after zooming in.
            panGestureRecognizer.isEnabled = false

        }

        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            if lastSize != bounds.size, bounds.width > 0, bounds.height > 0 {
                lastSize = bounds.size
                let oldZoom = zoomScale
                let oldOffset = contentOffset
                setZoomScale(1, animated: false)
                imageView.frame = CGRect(origin: .zero, size: bounds.size)
                contentSize = bounds.size
                updateZoomLimit()
                discardDetail()
                setZoomScale(oldZoom, animated: false)
                scheduleDetail()
                setContentOffset(oldOffset, animated: false)
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            panGestureRecognizer.isEnabled = zoomScale > 1.01
            scheduleDetail()
            publishZoom()
        }

        func publishZoom() {
            let zoomed = zoomScale > 1.01
            DispatchQueue.main.async { [weak self] in self?.zoomChanged?(zoomed) }
        }

        func toggleZoom(at point: CGPoint) {
            if zoomScale > 1.01 { setZoomScale(1, animated: true); return }
            let location = imageView.convert(point, from: self)
            let size = CGSize(width: bounds.width / 2.2, height: bounds.height / 2.2)
            zoom(to: CGRect(x: location.x - size.width / 2, y: location.y - size.height / 2,
                            width: size.width, height: size.height), animated: true)
        }

    }
}

private struct StripDanmakuFrames: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct StripDanmaku: View {
    let chapters: StripWindow<StripChapter>
    let frames: [String: Anchor<CGRect>]
    let preview: Bool

    var body: some View {
        GeometryReader { proxy in
            ForEach(frames.keys.sorted(), id: \.self) { id in
                if let anchor = frames[id], let rect = DanmakuPlan.visibleFrame(proxy[anchor], in: proxy.size),
                   let row = StripRow(id), chapters.indices.contains(row.slot),
                   chapters[row.slot].pages.indices.contains(row.page), let owner = chapters[row.slot].danmakuOwner {
                    let volume = chapters[row.slot]
                    DanmakuOverlay(owner: owner, chapter: volume.reference.name, page: volume.pages[row.page].id, preview: preview)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                }
            }
        }
    }
}

private struct DanmakuOverlay: View {
    let owner: UUID
    let chapter: String
    let page: String
    let preview: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lines: [String] = []
    var options = DanmakuPreferences()

    var body: some View {
        GeometryReader { frame in
            if !lines.isEmpty {
                let size = CGFloat(DanmakuPlan.fontSize(options.size))
                let lanes = min(7, options.rows, max(1, Int((frame.size.height - 12) / (size + 20))))
                DanmakuStream(lines: lines, width: Double(frame.size.width), fontSize: size, lanes: max(1, lanes),
                               speed: DanmakuPlan.multiplier(options.speed), preview: preview,
                               reduceMotion: reduceMotion)
                    .equatable()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(Double(options.opacity) / 100)
                    .padding(.top, 10)
            }
        }
        .task {
            do {
                let rows = try await ComicDanmaku.shared.comments(for: owner, chapter: chapter, page: page)
                try Task.checkCancellation()
                lines = rows.map { String($0.prefix(180)).replacingOccurrences(of: "\n", with: " ") }
            } catch { lines = [] }
        }
        .clipped().allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct DanmakuStream: UIViewRepresentable, Equatable {
    let lines: [String]
    let width: Double
    let fontSize: CGFloat
    let lanes: Int
    let speed: Double
    let preview: Bool
    let reduceMotion: Bool

    func makeUIView(context: Context) -> DanmakuView { DanmakuView() }
    func updateUIView(_ view: DanmakuView, context: Context) {
        view.configure(self, scale: context.environment.displayScale)
    }
    static func dismantleUIView(_ view: DanmakuView, coordinator: ()) { view.stop() }
}

// Draw each line once. Core Animation owns the horizontal movement, including
// while the scroll view is tracking a finger or decoding the next page.
private final class DanmakuView: UIView {
    private let track = CALayer()
    private var stream: DanmakuStream?
    private var scale: CGFloat = 1
    private var plan = DanmakuPlan()
    private var cursor = 0
    private var active: [(layer: CALayer, lane: Int, exit: Double)] = []
    private var wake: Task<Void, Never>?
    private var group = -1

    func stop() {
        wake?.cancel()
        wake = nil
        for item in active { item.layer.removeFromSuperlayer() }
        active.removeAll()
        plan = DanmakuPlan()
        cursor = 0
        group = -1
        stream = nil
    }

    func configure(_ value: DanmakuStream, scale: CGFloat) {
        guard value.width > 0, !value.lines.isEmpty else { stop(); return }
        if track.superlayer == nil {
            isUserInteractionEnabled = false
            clipsToBounds = true
            layer.addSublayer(track)
        }
        let reset = stream?.width != value.width || stream?.fontSize != value.fontSize ||
            stream?.lines != value.lines || stream?.reduceMotion != value.reduceMotion ||
            stream?.preview != value.preview || self.scale != scale
        if !reset && stream == value { return }
        if reset { stop() }
        if stream?.lanes != value.lanes { group = -1 }
        self.scale = scale
        // Rebase the track clock on a speed change without moving existing text.
        let now = CACurrentMediaTime()
        let elapsed = reset ? 0 : track.convertTime(now, from: nil)
        track.beginTime = layer.convertTime(now, from: nil)
        track.timeOffset = elapsed
        track.speed = Float(value.speed)
        stream = value
        schedule()
    }

    private func schedule() {
        wake?.cancel()
        guard let value = stream else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let time = max(0, track.convertTime(CACurrentMediaTime(), from: nil))
        let velocity = DanmakuPlan.velocity(viewport: value.width)
        let distance = time * velocity
        let next: Double
        if value.reduceMotion {
            let page = Int(time / 5)
            if page != group {
                for item in active { item.layer.removeFromSuperlayer() }
                active.removeAll()
                group = page
                for (row, line) in value.lines.dropFirst(page * value.lanes).prefix(value.lanes).enumerated() {
                    let tile = makeTile(line, lane: row, value: value)
                    tile.position.x = 10
                    active.append((tile, row, 0))
                }
            }
            next = active.isEmpty ? time : Double(page + 1) * 5
        } else {
            active.removeAll { item in
                if item.exit <= distance { item.layer.removeFromSuperlayer(); return true }
                item.layer.isHidden = item.lane >= value.lanes
                return false
            }
            // Queue only the next fraction of a second. A late wake starts new
            // comments at the edge instead of skipping their opening words.
            while cursor < value.lines.count {
                let slot = plan.slot(lanes: value.lanes, distance: distance)
                guard slot.start <= distance + velocity * 0.4 else { break }
                let tile = makeTile(value.lines[cursor], lane: slot.lane, value: value)
                let width = Double(tile.bounds.width)
                let exit = plan.reserve(slot, width: width, viewport: value.width)
                tile.position.x = -tile.bounds.width
                let slide = CABasicAnimation(keyPath: "position.x")
                slide.fromValue = value.width
                slide.toValue = -width
                slide.beginTime = slot.start / velocity
                slide.duration = (value.width + width) / velocity
                slide.timingFunction = CAMediaTimingFunction(name: .linear)
                let fps = Float(window?.screen.maximumFramesPerSecond ?? 120)
                slide.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, fps), maximum: fps, preferred: fps)
                tile.add(slide, forKey: "slide")
                active.append((tile, slot.lane, exit))
                cursor += 1
            }
            let entry = cursor < value.lines.count
                ? plan.slot(lanes: value.lanes, distance: distance).start / velocity - 0.35
                : (plan.end + 18) / velocity
            next = min(entry, (active.map(\.exit).min() ?? .infinity) / velocity)
        }
        if next <= time {
            if value.preview { stop(); configure(value, scale: scale) }
            return
        }
        let delay = max(0.01, (next - time) / value.speed)
        wake = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.schedule()
        }
    }

    private func makeTile(_ line: String, lane: Int, value: DanmakuStream) -> CALayer {
        let font = UIFont.systemFont(ofSize: value.fontSize, weight: .semibold)
        let text = line as NSString
        let measured = ceil(text.size(withAttributes: [.font: font]).width)
        let width = value.reduceMotion ? min(measured, max(1, CGFloat(value.width) - 24)) : measured
        let size = CGSize(width: width + 4, height: ceil(font.lineHeight) + 4)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.setLineJoin(.round)
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2)
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            // Draw the fill last so the outline never eats into fine strokes.
            text.draw(in: rect, withAttributes: [.font: font, .paragraphStyle: style,
                      .strokeColor: UIColor.black.withAlphaComponent(0.85), .strokeWidth: 9])
            text.draw(in: rect, withAttributes: [.font: font, .paragraphStyle: style, .foregroundColor: UIColor.white])
        }
        let tile = CALayer()
        tile.anchorPoint = .zero
        tile.bounds = CGRect(origin: .zero, size: size)
        tile.position.y = CGFloat(lane) * (value.fontSize + 20)
        tile.contentsScale = scale
        tile.contents = image.cgImage
        track.addSublayer(tile)
        return tile
    }
}
