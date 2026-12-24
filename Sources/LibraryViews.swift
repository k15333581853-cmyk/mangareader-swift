import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct ShelfSeriesRoute: Hashable {
    let id: String
}

private struct ShelfResumeEntry: Identifiable {
    let id: String
    let title: String
    let cover: LibraryEntry
    let chapter: LibraryEntry
}

struct Bookshelf: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.dynamicTypeSize) private var textSize
    let open: (LibraryEntry) -> Void
    let chooseSource: () -> Void
    var searchRequest = 0
    @AppStorage("mangareader.shelfColumns") private var columns = 3
    @AppStorage("mangareader.shelfDescending") private var descending = false
    @State private var books: [LibraryEntry] = []
    @State private var recent: [ShelfResumeEntry] = []
    @State private var recentCursor: HistoryCursor?
    @State private var cursor: String?
    @State private var showingSettings = false
    @State private var showingShelfManager = false
    @State private var showingHistory = false
    @State private var clearHistoryPrompt = false
    @State private var historySelection: LibraryEntry?
    @State private var hasShelfEntries = false
    @State private var searching = false
    @State private var query = ""
    @State private var showingRoot = false

    @State private var shelfWidth: CGFloat = 0

    private var extraColumns: Int { min(4, max(0, Int((shelfWidth - 430) / 155))) }

    private var grid: [GridItem] {
        let preferred = min(4, max(2, columns))
        // Preserve phone density in narrow windows. Let larger windows fit
        // additional covers instead of stretching the same three columns.
        let count = textSize.isAccessibilitySize ? 1 : preferred + extraColumns
        return Array(repeating: GridItem(.flexible(minimum: 0), spacing: 13, alignment: .top), count: count)
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !term.isEmpty && books.isEmpty {
                    ContentUnavailableView.search(text: term)
                } else {
                    if books.isEmpty && recent.isEmpty && !hasShelfEntries {
                        emptyShelf
                    }
                    if !recent.isEmpty && term.isEmpty { resumeStrip }
                    if !books.isEmpty || (hasShelfEntries && term.isEmpty) { localBooks }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shelfWidth = $0 }
            .frame(maxWidth: 1180, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: searchRequest) { _, _ in searching = true }
        .searchable(text: $query, isPresented: $searching,
                    placement: .navigationBarDrawer(displayMode: .automatic), prompt: "搜索作品名称")
        .navigationDestination(isPresented: $showingRoot) {
            DirectoryScreen(folderID: LibraryStore.rootID, open: open)
        }
        .background(Palette.background)
        .navigationTitle("书库")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: ShelfSeriesRoute.self) { route in
            ShelfSeriesDetail(bookID: route.id, open: open)
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { shelfMenu }
        }
        .sheet(isPresented: $showingSettings) { LibrarySettings() }
        .sheet(isPresented: $showingShelfManager) { ShelfManager() }
        .sheet(isPresented: $showingHistory, onDismiss: {
            if let item = historySelection { historySelection = nil; open(item) }
        }) {
            ReadingHistory { item in historySelection = item; showingHistory = false }
        }
        .confirmationDialog("清空阅读历史？", isPresented: $clearHistoryPrompt, titleVisibility: .visible) {
            Button("清空历史", role: .destructive) { perform { _ = try library.clearAllHistory() } }
            Button("取消", role: .cancel) {}
        } message: { Text("所有漫画的每一话都会从第 1 页重新开始，包括旧版隐藏的进度。漫画文件、书签、笔记和阅读设置都会保留。") }
        .onAppear { refresh() }
        .onChange(of: library.revision) { _, _ in refresh() }
        .onChange(of: term) { _, _ in load(reset: true) }
        .onChange(of: descending) { _, _ in load(reset: true) }
    }

    private var shelfMenu: some View {
        Menu {
            Button("目录", systemImage: "folder") { showingRoot = true }
                .accessibilityIdentifier("shelf.directory")
            Button("搜索作品", systemImage: "magnifyingglass") { searching = true }
                .accessibilityIdentifier("shelf.search")
            Button("历史记录", systemImage: "clock.arrow.circlepath") { showingHistory = true }
                .accessibilityIdentifier("shelf.history")
            if hasShelfEntries {
                Button("管理我的漫画", systemImage: "slider.horizontal.3") { showingShelfManager = true }
                    .accessibilityIdentifier("shelf.manage")
            }
            Picker("每行封面", selection: $columns) {
                ForEach(2...4, id: \.self) { value in Text("\(value + extraColumns) 列").tag(value) }
            }.pickerStyle(.menu)
            Button("设置", systemImage: "gearshape") { showingSettings = true }
                .accessibilityIdentifier("shelf.settings")
            Divider()
            Button("清空阅读历史", systemImage: "trash", role: .destructive) { clearHistoryPrompt = true }
                .accessibilityIdentifier("shelf.clearHistory")
        } label: { Label("漫画选项", systemImage: "ellipsis") }
        .accessibilityIdentifier("shelf.more")
    }

    private var resumeStrip: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("继续阅读").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { showingHistory = true } label: {
                    HStack(spacing: 4) { Text("历史记录"); Image(systemName: "chevron.right").font(.caption) }
                        .font(.subheadline).frame(minHeight: 44)
                }.accessibilityIdentifier("shelf.resumeHistory")
            }
            ScrollView(.horizontal) {
                LazyHStack(spacing: 12) {
                    ForEach(recent) { item in
                        Button { open(item.chapter) } label: { ShelfResumeCard(item: item) }
                            .buttonStyle(.plain)
                            .containerRelativeFrame(.horizontal) { width, _ in
                                width >= 700 ? (width - 12) / 2 : width
                            }
                            .accessibilityIdentifier("shelf.resume." + item.chapter.id)
                            .contextMenu {
                                Button("移除记录并重置本话进度", systemImage: "clock.badge.xmark", role: .destructive) {
                                    perform { try library.clearHistory(item.chapter) }
                                }
                            }
                    }
                    if recentCursor != nil {
                        Button("更多作品", systemImage: "plus.circle") { loadRecent(reset: false) }
                            .frame(minWidth: 128, minHeight: 88)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
            .id(recent.first?.chapter.id)
        }
    }

    private var sortButton: some View {
        Button { descending.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.up.arrow.down").font(.caption)
                Text(descending ? "按名倒序" : "默认排序")
            }.font(.subheadline).frame(minHeight: 44)
        }
        .accessibilityLabel(descending ? "书名倒序，切换为正序" : "书名正序，切换为倒序")
        .accessibilityIdentifier("shelf.sort")
    }

    private var localBooks: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("我的漫画").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                sortButton
            }
            if books.isEmpty {
                Text("已移出的漫画保留在目录中，也可在“管理我的漫画”重新加入。")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: grid, alignment: .leading, spacing: 18) {
                ForEach(books) { book in
                    NavigationLink(value: ShelfSeriesRoute(id: book.id)) {
                        ShelfBookTile(book: book)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("shelf.book." + book.id)
                    .modifier(ShelfBookActions(comic: book, direct: { open(book) }))
                }
            }
            if cursor != nil {
                Button("载入更多") { load(reset: false) }
                    .buttonStyle(.bordered).frame(maxWidth: .infinity)
            }
        }
    }

    private var emptyShelf: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "books.vertical.fill")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Palette.heroText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("添加第一部漫画").font(.title.bold()).foregroundStyle(.white)
                Text("点右上角的加号，使用 WiFi 传书或从「我的下载」导入漫画。")
                    .font(.subheadline).foregroundStyle(Palette.heroText)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { emptyActions }
                VStack(alignment: .leading, spacing: 10) { emptyActions }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.hero, in: RoundedRectangle(cornerRadius: 22))
    }

    @ViewBuilder private var emptyActions: some View {
        Button("前往导入", systemImage: "square.and.arrow.down", action: chooseSource)
            .buttonStyle(.borderedProminent).tint(Palette.heroText).foregroundStyle(Palette.hero)
    }

    private func perform(_ operation: () throws -> Void) {
        do { try operation() } catch { library.failure = error.localizedDescription }
    }

    private func refresh() {
        perform { hasShelfEntries = try library.hasShelfEntries() }
        load(reset: true)
        loadRecent(reset: true)
    }

    private func load(reset: Bool) {
        perform {
            let result = try library.shelfResults(after: reset ? nil : cursor, query: term, descending: descending)
            if reset { books = result.items } else { books.append(contentsOf: result.items) }
            cursor = result.next
        }
    }

    private func loadRecent(reset: Bool) {
        perform {
            let page = try library.history(after: reset ? nil : recentCursor)
            var entries = reset ? [] : recent
            var seen = Set(entries.map(\.id))
            for chapter in page.items {
                let remote = library.remoteSeries(chapter)
                let book = try library.shelfSeries(chapter)
                guard !book.shelfHidden else { continue }
                let key = remote?.key ?? book.id
                guard seen.insert(key).inserted else { continue }
                let cover: LibraryEntry
                if let remote, let cached = try library.remoteEntry("folder|" + remote.key) {
                    cover = cached
                } else { cover = book }
                entries.append(ShelfResumeEntry(id: key, title: remote?.title ?? book.displayName,
                                                cover: cover, chapter: chapter))
            }
            recent = entries
            recentCursor = page.next
        }
    }
}

private struct ShelfBookTile: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.dynamicTypeSize) private var textSize
    let book: LibraryEntry
    @State private var details = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            CoverArt(entry: book, aspect: 120.0 / 169.0)
                .frame(maxWidth: textSize.isAccessibilitySize ? 170 : .infinity)
            VStack(alignment: .leading, spacing: 2) {
                Text(book.displayName).font(.subheadline.weight(.semibold)).lineLimit(2)
                if !book.shelfTags.isEmpty { Text(book.shelfTags).font(.caption2).foregroundStyle(.tint).lineLimit(1) }
                Text(details).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .multilineTextAlignment(.leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .task(id: library.revision) {
            do {
                if let current = try library.shelfResume(book) {
                    if current.id == book.id || (current.kind == .images && ShelfChapterName(current.readerName).number == nil) {
                        details = "读到第 \(current.reading.page + 1) 页"
                    } else {
                        let name = ShelfChapterName(current.readerName)
                        details = (name.number == nil ? "读到 " : "读到") + name.shortCaption
                    }
                } else if book.kind == .folder {
                    let count = try library.chapterCount(book)
                    details = try library.containsSubfolders(book) ? "共 \(count) 项" : "共 \(count) 话"
                } else { details = "未读" }
            } catch { details = "无法读取进度" }
        }
    }
}

private struct ShelfResumeCard: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var textSize
    let item: ShelfResumeEntry
    private let shape = RoundedRectangle(cornerRadius: 21, style: .continuous)

    private var progress: String {
        let page = "第 \(item.chapter.reading.page + 1) 页"
        if item.title == item.chapter.readerName { return page }
        return ShelfChapterName(item.chapter.readerName).shortCaption + " · " + page
    }

    var body: some View {
        LoadedCover(entry: item.cover) { bitmap in
            HStack(spacing: 15) {
                if !textSize.isAccessibilitySize {
                    CoverThumbnail(bitmap: item.cover.customCover.flatMap { UIImage(data: $0)?.cgImage } ?? bitmap, symbol: item.cover.kind.symbol, aspect: 120.0 / 169.0)
                        .frame(width: 78)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.title).font(.title3.bold()).lineLimit(2)
                    Text(progress).font(.subheadline.monospacedDigit()).lineLimit(2)
                        .foregroundStyle(scheme == .dark ? Color.white.opacity(0.88) : Color.secondary)
                    HStack(spacing: 6) {
                        Text("继续阅读")
                        Image(systemName: "arrow.right").accessibilityHidden(true)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(scheme == .dark ? Palette.heroText : Palette.accent)
                    .padding(.top, 7)
                }
                Spacer(minLength: 0)
            }
            .multilineTextAlignment(.leading)
            .padding(15)
            .frame(maxWidth: .infinity, minHeight: 139, alignment: .leading)
            .background { backdrop(bitmap) }
            .overlay { shape.strokeBorder(.primary.opacity(0.08), lineWidth: 1).allowsHitTesting(false) }
            .contentShape(shape)
            .accessibilityElement(children: .combine)
        }
    }

    private func backdrop(_ bitmap: CGImage?) -> some View {
        ZStack {
            if scheme == .dark { Palette.hero } else { Palette.panel }
            if !reduceTransparency, let bitmap {
                GeometryReader { geometry in
                    Image(decorative: bitmap, scale: 1).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped().blur(radius: 25).opacity(scheme == .dark ? 0.26 : 0.16)
                }
            }
        }
        .clipShape(shape)
        .accessibilityHidden(true)
    }
}

private struct ShelfSeriesDetail: View {
    @Environment(EbookStore.self) private var ebooks
    @State private var copyingBook = false
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.colorScheme) private var scheme
    let bookID: String
    let open: (LibraryEntry) -> Void
    @State private var book: LibraryEntry?
    @State private var resume: LibraryEntry?
    @State private var batch: LibraryChapterBatch?
    @State private var descending = false
    @State private var problem: String?
    @State private var target: String?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let problem {
                        ContentUnavailableView("无法读取作品", systemImage: "exclamationmark.triangle",
                                               description: Text(problem))
                        Button("重新读取") { load() }.frame(maxWidth: .infinity)
                    } else if let book, let batch {
                        header(book, batch: batch)
                        readButton(book, batch: batch)
                        chapters(batch)
                    } else {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                }
                .frame(maxWidth: 850, alignment: .leading)
                .padding(.horizontal, 19).padding(.top, 15).padding(.bottom, 28)
                .frame(maxWidth: .infinity)
            }
            .task(id: target) {
                guard let target else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                proxy.scrollTo(target, anchor: .center)
                self.target = nil
            }
        }
        .background(Palette.background)
        .navigationTitle("作品详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let book {
                    Menu {
                        NavigationLink(value: LocalRoute.folder(book.kind == .folder ? book.id : book.parentID)) {
                            Label("在目录中查看", systemImage: "folder")
                        }
                        if book.kind == .pdf, !library.reference(book).isRemote {
                            Button("复制到书库并阅读", systemImage: "books.vertical") {
                                let file = library.reference(book).url
                                copyingBook = true
                                Task {
                                    defer { copyingBook = false }
                                    do { ebooks.opened = try await ebooks.add(file) }
                                    catch { library.failure = error.localizedDescription }
                                }
                            }.disabled(copyingBook)
                        }
                        if book.parentID.isEmpty || book.series {
                            Button(book.shelfHidden ? "加入书架" : "移出书架",
                                   systemImage: book.shelfHidden ? "plus.circle" : "minus.circle") {
                                do {
                                    let hide = !book.shelfHidden
                                    try library.setShelfVisible(book, visible: !hide)
                                    if hide { dismiss() }
                                } catch { library.failure = error.localizedDescription }
                            }
                        }
                    } label: { Label("作品选项", systemImage: "ellipsis") }
                    .accessibilityIdentifier("series.more")
                }
            }
        }
        .onAppear { load() }
        .onChange(of: library.revision) { _, _ in load() }
    }

    private func header(_ item: LibraryEntry, batch: LibraryChapterBatch) -> some View {
        HStack(spacing: 19) {
            if !textSize.isAccessibilitySize {
                CoverArt(entry: item, aspect: 120.0 / 169.0).frame(width: 100)
            }
            VStack(alignment: .leading, spacing: 7) {
                Text(item.displayName).font(.title2.bold()).lineLimit(3).accessibilityAddTraits(.isHeader)
                Text(source(item)).font(.subheadline).foregroundStyle(.secondary)
                Text(batch.hasFolders ? "共 \(batch.total) 项" : "共 \(batch.total) 话")
                    .font(.subheadline).foregroundStyle(.secondary)
                if item.kind == .folder {
                    NavigationLink(value: LocalRoute.folder(item.id)) {
                        Label("查看目录", systemImage: "folder")
                            .font(.subheadline).frame(minHeight: 38)
                    }
                    .accessibilityIdentifier("series.directory")
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func source(_ item: LibraryEntry) -> String {
        let origin: String
        if item.remoteKey.hasPrefix("opds|") || item.remoteKey.hasPrefix("folder|opds|") {
            origin = "OPDS 离线"
        } else if item.remoteKey == "folder|webdav-offline" {
            origin = "离线下载"
        } else { origin = item.remoteKey.isEmpty ? "本机" : "WebDAV 离线" }
        switch item.kind {
        case .pdf: return origin + " · PDF"
        case .archive: return origin + " · " + (item.name as NSString).pathExtension.uppercased()
        case .images: return origin + " · 图片"
        case .folder: return origin + " · 文件夹"
        }
    }

    private var readTitle: String {
        guard let resume else { return "开始阅读" }
        let page = "第 \(resume.reading.page + 1) 页"
        if resume.id == bookID || resume.readerName == book?.displayName { return "继续读" + page }
        let name = ShelfChapterName(resume.readerName)
        return (name.number == nil ? "继续读 " : "继续读") + name.shortCaption + " · " + page
    }

    private func readButton(_ item: LibraryEntry, batch: LibraryChapterBatch) -> some View {
        Button {
            do {
                if let resume { open(resume) }
                else if let first = try library.firstChapter(in: item) { open(first) }
                else { library.failure = ComicError.emptyChapter.localizedDescription }
            } catch { library.failure = error.localizedDescription }
        } label: {
            Label(readTitle, systemImage: "book")
                .font(.headline).multilineTextAlignment(.center)
                .padding(.horizontal, 12).padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 47)
                .foregroundStyle(scheme == .dark ? Color(red: 0.06, green: 0.13, blue: 0.21) : .white)
                .background(Palette.accent, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(batch.total == 0)
        .opacity(batch.total == 0 ? 0.5 : 1)
        .accessibilityIdentifier("series.read")
    }

    private func chapters(_ batch: LibraryChapterBatch) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(batch.hasFolders && batch.items.contains(where: { ShelfChapterName($0.name).isVolume }) ? "分卷与章节" : "章节").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    descending.toggle()
                    load()
                } label: {
                    Label(descending ? "倒序" : "正序", systemImage: "arrow.up.arrow.down")
                        .font(.subheadline).frame(minHeight: 44)
                }
                .accessibilityIdentifier("series.sort")
            }
            if batch.items.isEmpty {
                ContentUnavailableView("这里还没有漫画", systemImage: "folder")
            } else {
                HStack(spacing: 4) {
                    ranges(batch)
                    Button("定位到当前话", systemImage: "scope") {
                        load()
                        target = self.batch?.currentID ?? self.batch?.items.first?.id
                    }
                    .labelStyle(.iconOnly).frame(width: 44, height: 44)
                    .accessibilityIdentifier("series.locate")
                }
                ForEach(Array(batch.items.enumerated()), id: \.element.id) { offset, item in
                    chapterRow(item, offset: offset, batch: batch)
                    if offset + 1 < batch.items.count { Divider() }
                }
            }
        }
    }

    private func ranges(_ batch: LibraryChapterBatch) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 4) {
                    ForEach(0..<batch.pageCount, id: \.self) { page in
                        let selected = batch.page == page
                        Button { load(page: page) } label: {
                            Text(rangeTitle(page, total: batch.total))
                                .font(.footnote.weight(selected ? .semibold : .regular))
                                .monospacedDigit()
                                .foregroundStyle(selected ? Color.primary : .secondary)
                                .padding(.horizontal, 12).frame(minHeight: 34)
                                .background(Color.primary.opacity(selected ? 0.13 : 0),
                                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("series.range.\(page)")
                        .id(page)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .task(id: batch.page) { proxy.scrollTo(batch.page, anchor: .center) }
        }
    }

    private func rangeTitle(_ page: Int, total: Int) -> String {
        let offset = page * LibraryChapterBatch.size
        let first = descending ? total - offset : offset + 1
        let last = descending ? max(1, first - LibraryChapterBatch.size + 1) : min(total, offset + LibraryChapterBatch.size)
        return first == last ? String(first) : "\(first)–\(last)"
    }

    @ViewBuilder private func chapterRow(_ item: LibraryEntry, offset: Int, batch: LibraryChapterBatch) -> some View {
        let selected = batch.currentID == item.id
        let position = batch.page * LibraryChapterBatch.size + offset
        let index = descending ? batch.total - position : position + 1
        Group {
            if let images = batch.imageChapters[item.id] {
                Button { open(images) } label: {
                    rowLabel(item, index: index, selected: selected, imageChapter: images)
                }
            } else if item.kind == .folder {
                NavigationLink(value: ShelfSeriesRoute(id: item.id)) {
                    rowLabel(item, index: index, selected: selected)
                }
            } else {
                Button { open(item) } label: { rowLabel(item, index: index, selected: selected) }
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("series.chapter." + item.id)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .id(item.id)
    }

    private func rowLabel(_ item: LibraryEntry, index: Int, selected: Bool,
                          imageChapter: LibraryEntry? = nil) -> some View {
        let chapter = imageChapter ?? item
        let folder = chapter.kind == .folder
        let name = ShelfChapterName(item.name)
        let progress = selected ? resume : chapter
        let label = chapter.remoteKey.isEmpty ? "本机" : "已离线"
        return HStack(spacing: 12) {
            Group {
                if selected { Image(systemName: "book") }
                else if folder { Image(systemName: "folder") }
                else { Text(String(name.number ?? index)).monospacedDigit().font(.subheadline) }
            }
            .frame(minWidth: 24)
            .foregroundStyle(selected ? Palette.accent : Color.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(folder ? (name.group == nil ? item.displayName : name.caption) : (selected || name.title.isEmpty || name.isVolume ? name.caption : name.title))
                    .font(.subheadline.weight(.semibold)).lineLimit(2)
                    .foregroundStyle(selected ? Palette.accent : Color.primary)
                if let progress, !progress.readingData.isEmpty {
                    Text("第 \(progress.reading.page + 1) 页 · \(folder ? progress.displayName : label)")
                        .font(.caption).lineLimit(2)
                        .foregroundStyle(selected ? Palette.accent : Color.secondary)
                } else {
                    Text(folder ? "文件夹" : label).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: folder ? "chevron.right" : "checkmark.circle")
                .foregroundStyle(folder ? Color.secondary : Color.mint)
                .accessibilityHidden(true)
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 8).frame(minHeight: 60)
        .background {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Palette.accent.opacity(selected ? 0.14 : 0))
                .padding(.horizontal, -9)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func load(page: Int? = nil) {
        do {
            guard let item = try library.entry(bookID) else { throw ComicError.missingFile }
            let current = try library.shelfResume(item)
            let result = try library.chapterBatch(in: item, page: page, descending: descending, resume: current)
            book = item
            resume = current
            batch = result
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}

private struct ShelfManager: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var items: [LibraryEntry] = []
    @State private var cursor: String?
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(items) { item in
                        HStack(spacing: 12) {
                            Image(systemName: item.kind.symbol).foregroundStyle(Palette.accent)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.displayName).lineLimit(2)
                                Text(item.shelfHidden ? "已移出，文件仍在目录中" : "已在我的漫画中")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Button(item.shelfHidden ? "加入书架" : "移出书架") {
                                do { try library.setShelfVisible(item, visible: item.shelfHidden) }
                                catch { problem = error.localizedDescription }
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel((item.shelfHidden ? "加入书架：" : "移出书架：") + item.displayName)
                            .accessibilityIdentifier("shelf.manage." + (item.shelfHidden ? "add." : "remove.") + item.id)
                        }.padding(.vertical, 4)
                    }
                    if cursor != nil { Button("载入更多") { load(reset: false) } }
                } footer: { Text("仅调整“我的漫画”的展示。文件、阅读位置和书签会保留，可随时重新加入。") }
            }
            .navigationTitle("管理我的漫画").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .task { load(reset: true) }
        .onChange(of: library.revision) { _, _ in load(reset: true) }
        .alert("操作未完成", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("好", role: .cancel) { problem = nil }
        } message: { Text(problem ?? "") }
    }

    private func load(reset: Bool) {
        do {
            let page = try library.shelf(after: reset ? nil : cursor, includingRemoved: true)
            if reset { items = page.items } else { items.append(contentsOf: page.items) }
            cursor = page.next
        } catch { problem = error.localizedDescription }
    }
}

struct ReadingHistory: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    let open: (LibraryEntry) -> Void
    @State private var items: [LibraryEntry] = []
    @State private var cursor: HistoryCursor?
    @State private var confirming = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            List {
                if items.isEmpty {
                    ContentUnavailableView("暂无阅读历史", systemImage: "clock")
                }
                ForEach(items) { item in
                    HStack {
                        Button { open(item) } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(item.displayName).foregroundStyle(.primary).lineLimit(2)
                                Text("第 \(item.reading.page + 1) 页").font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain)
                            .accessibilityIdentifier("history.open." + item.id)
                        Button("移除记录并重置本话进度", systemImage: "xmark.circle", role: .destructive) {
                            do { try library.clearHistory(item) } catch { problem = error.localizedDescription }
                        }.labelStyle(.iconOnly).frame(width: 44, height: 44)
                            .accessibilityIdentifier("history.remove." + item.id)
                    }
                }
                if cursor != nil { Button("载入更多") { load(reset: false) } }
            }
            .navigationTitle("阅读历史").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("清空历史", role: .destructive) { confirming = true }
                }
            }
        }
        .task { load(reset: true) }
        .onChange(of: library.revision) { _, _ in load(reset: true) }
        .confirmationDialog("清空阅读历史？", isPresented: $confirming, titleVisibility: .visible) {
            Button("确认清空", role: .destructive) {
                do { _ = try library.clearAllHistory() } catch { problem = error.localizedDescription }
            }
            Button("取消", role: .cancel) {}
        } message: { Text("所有漫画的每一话都会从第 1 页重新开始，包括旧版隐藏的进度。漫画文件、书签、笔记和阅读设置都会保留。") }
        .alert("操作未完成", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("好", role: .cancel) { problem = nil }
        } message: { Text(problem ?? "") }
    }

    private func load(reset: Bool) {
        do {
            let page = try library.history(after: reset ? nil : cursor)
            if reset { items = page.items } else { items.append(contentsOf: page.items) }
            cursor = page.next
        } catch { problem = error.localizedDescription }
    }
}

struct CoverArt: View {
    let entry: LibraryEntry
    let aspect: CGFloat

    var body: some View {
        LoadedCover(entry: entry) { bitmap in
            CoverThumbnail(bitmap: entry.customCover.flatMap { UIImage(data: $0)?.cgImage } ?? bitmap, symbol: entry.kind.symbol, aspect: aspect)
        }
    }
}

private struct CoverThumbnail: View {
    let bitmap: CGImage?
    let symbol: String
    let aspect: CGFloat

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Palette.panel
                if let bitmap {
                    Image(decorative: bitmap, scale: 1).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                } else {
                    Image(systemName: symbol)
                        .font(.largeTitle.weight(.light))
                        .foregroundStyle(Palette.accent.opacity(0.8))
                }
            }
        }
        .aspectRatio(aspect, contentMode: .fit)
        .overlay(alignment: .leading) {
            LinearGradient(colors: [.black.opacity(0.16), .white.opacity(0.15), .black.opacity(0.05), .clear],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: 7)
        }
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(.primary.opacity(0.09), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
        .accessibilityHidden(true)
    }
}

private struct LoadedCover<Content: View>: View {
    @Environment(LibraryStore.self) private var library
    @State private var bitmap: CGImage?
    let entry: LibraryEntry
    @ViewBuilder let content: (CGImage?) -> Content

    var body: some View {
        content(bitmap)
            .task(id: entry.id + entry.version + entry.relativePath) { await load() }
    }

    @MainActor private func load() async {
        bitmap = nil
        if entry.kind == .folder {
            let folder = library.diskURL(entry.relativePath)
            for name in ["cover.jpg", "cover.png", "folder.jpg", "封面.jpg", "封面.png"] {
                let url = folder.appending(path: name)
                if let art = await CoverCache.shared.file(url) {
                    if !Task.isCancelled { bitmap = art }
                    return
                }
            }
        }
        guard let chapter = try? library.firstChapter(in: entry) else { return }
        let image = await CoverCache.shared.cover(library.reference(chapter))
        if !Task.isCancelled { bitmap = image }
    }
}

private actor CoverCache {
    static let shared = CoverCache()
    private let images: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 22 * 1024 * 1024
        return cache
    }()

    func cover(_ chapter: ChapterReference) async -> CGImage? {
        let key = (chapter.id + chapter.url.path + chapter.version) as NSString
        if let image = images.object(forKey: key) { return image }
        guard !Task.isCancelled, let image = try? await ComicPages(chapter).cover(maxPixel: 420) else { return nil }
        images.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }

    func file(_ url: URL) -> CGImage? {
        let key = url.path as NSString
        if let image = images.object(forKey: key) { return image }
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              let image = ImageSourceSupport.thumbnail(data: data, maxPixel: 420) else { return nil }
        images.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}

struct DirectoryScreen: View {
    @Environment(LibraryStore.self) private var library
    let folderID: String
    let open: (LibraryEntry) -> Void
    @State private var folder: LibraryEntry?
    @State private var entries: [LibraryEntry] = []
    @State private var cursor: String?
    @State private var prompt: DirectoryPrompt?
    @State private var proposedName = ""
    @State private var moveItem: LibraryEntry?
    @State private var deleteItem: LibraryEntry?
    @State private var importRequest: LibraryImportRequest?

    var body: some View {
        List {
            if let folder, folder.kind == .folder {
                Section {
                    Button {
                        perform { try library.setSeries(folder) }
                    } label: {
                        Label(folder.series ? "取消设为作品" : "设为作品",
                              systemImage: folder.series ? "bookmark.slash" : "bookmark")
                    }
                    .accessibilityIdentifier("directory.series." + folder.id)
                }
            }
            ForEach(entries) { item in
                row(item)
            }
            if cursor != nil { Button("载入更多") { reload(reset: false) } }
            if entries.isEmpty {
                ContentUnavailableView("这里还没有漫画", systemImage: "folder",
                                       description: Text("可以导入漫画或新建文件夹。"))
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(folder?.displayName ?? "目录")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("新建文件夹", systemImage: "folder.badge.plus") {
                    proposedName = ""
                    prompt = .new
                }
                .disabled(library.importing)
            }
            ToolbarItem(placement: .topBarTrailing) { ImportMenu(allowInbox: folderID.isEmpty) { importRequest = $0 } }
        }
        .modifier(LibraryImporter(parentID: folderID, request: $importRequest, open: open))
        .onAppear { reload(reset: true) }
        .onChange(of: library.revision) { _, _ in reload(reset: true) }
        .refreshable {
            do { try await library.refreshLocalFiles() }
            catch is CancellationError { }
            catch { library.failure = error.localizedDescription }
        }
        .alert(prompt?.title ?? "名称", isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } })) {
            TextField("名称", text: $proposedName)
            Button("取消", role: .cancel) {}
            Button("保存") {
                perform {
                    if case .rename(let item) = prompt {
                        try library.move(item, to: item.parentID, name: proposedName)
                    } else {
                        try library.createFolder(proposedName, parent: folderID)
                    }
                }
            }
        }
        .alert("删除本机文件？", isPresented: Binding(
            get: { deleteItem != nil },
            set: { if !$0 { deleteItem = nil } }
        ), presenting: deleteItem) { item in
            Button("确认删除", role: .destructive) {
                perform { try library.deleteLocalFiles([item.id]) }
                deleteItem = nil
            }
            Button("取消", role: .cancel) { deleteItem = nil }
        } message: { item in
            Text(item.kind == .folder
                 ? "将删除“\(item.displayName)”及其中所有漫画文件和阅读记录，无法撤销。"
                 : "将删除“\(item.displayName)”的本机文件和阅读记录，无法撤销。")
        }
        .sheet(item: $moveItem) { item in
            NavigationStack {
                MovePicker(item: item, folder: nil)
                    .navigationDestination(for: LocalRoute.self) { route in
                        if case .folder(let id) = route { MovePicker(item: item, folder: try? library.entry(id)) }
                    }
            }
        }
    }

    @ViewBuilder private func row(_ item: LibraryEntry) -> some View {
        Group {
            if item.kind == .folder {
                NavigationLink {
                    DirectoryScreen(folderID: item.id, open: open).id(item.id)
                } label: { rowLabel(item) }
            } else {
                Button { open(item) } label: {
                    HStack {
                        rowLabel(item)
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .accessibilityIdentifier("directory.item." + item.id)
        .contextMenu {
            if item.kind != .images {
                Button("改名", systemImage: "pencil") {
                    proposedName = item.displayName
                    prompt = .rename(item)
                }
                Button("移动", systemImage: "folder") { moveItem = item }
                Button("删除", systemImage: "trash", role: .destructive) { deleteItem = item }
                    .disabled(library.importing)
                    .accessibilityIdentifier("directory.delete." + item.id)
            }
        }
    }

    private func rowLabel(_ item: LibraryEntry) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.displayName).foregroundStyle(.primary)
                if item.lastRead > Date.distantPast {
                    Text("读到第 \(item.reading.page + 1) 页").font(.caption).foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: item.kind.symbol).foregroundStyle(Palette.accent).frame(width: 27)
        }
        .padding(.vertical, 3)
    }

    private func reload(reset: Bool) {
        perform {
            if reset { folder = try library.entry(folderID) }
            let result = try library.children(folderID, after: reset ? nil : cursor)
            if reset { entries = result.items } else { entries.append(contentsOf: result.items) }
            cursor = result.next
        }
    }

    private func perform(_ operation: () throws -> Void) {
        do { try operation() } catch { library.failure = error.localizedDescription }
    }

    private enum DirectoryPrompt {
        case new, rename(LibraryEntry)
        var title: String { if case .rename = self { return "改名" }; return "新建文件夹" }
    }
}

private struct MovePicker: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    let item: LibraryEntry
    let folder: LibraryEntry?
    var finished: (() -> Void)? = nil
    @State private var options: [LibraryEntry] = []
    @State private var cursor: String?
    @State private var error: String?
    private var parent: String { folder?.id ?? LibraryStore.rootID }

    var body: some View {
        List {
            ForEach(options) { option in
                NavigationLink(value: LocalRoute.folder(option.id)) { Label(option.displayName, systemImage: "folder") }
            }
            if cursor != nil { Button("载入更多") { load() } }
            Button("移动到这里") {
                do {
                    try library.move(item, to: parent, name: item.name)
                    if let finished { finished() } else { dismiss() }
                } catch { self.error = error.localizedDescription }
            }
            .disabled(parent == item.parentID)
            if let error { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle(folder?.displayName ?? "选择目标目录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
        }
        .task { if options.isEmpty { load() } }
    }

    private func load() {
        do {
            let result = try library.children(parent, after: cursor)
            options.append(contentsOf: result.items.filter { $0.kind == .folder && $0.id != item.id })
            cursor = result.next
        } catch { self.error = error.localizedDescription }
    }
}

enum LibraryImportRequest: Hashable, Identifiable {
    case file, files, folder, inbox
    var id: Self { self }
}

struct ImportMenu: View {
    @Environment(LibraryStore.self) private var library
    let allowInbox: Bool
    let select: (LibraryImportRequest) -> Void

    var body: some View {
        Menu {
            Button("选择 PDF / CBZ / ZIP", systemImage: "doc.badge.plus") { select(.file) }
            Button("批量导入文件", systemImage: "doc.on.doc") { select(.files) }
            Button("导入整个文件夹", systemImage: "folder.badge.plus") { select(.folder) }
            if allowInbox {
                Button("导入本机接收文件", systemImage: "tray.and.arrow.down") { select(.inbox) }
            }
        } label: {
            Image(systemName: "plus").accessibilityLabel("导入漫画")
        }
        .accessibilityIdentifier("comic-import-menu")
        .disabled(library.importing)
    }
}

/// A picker is the sheet's content. Let SwiftUI own presentation and dismissal,
/// and take results only from UIDocumentPickerDelegate. A sheet dismissal alone
/// cannot tell a swipe cancellation from a successful selection.
struct LibraryDocumentPicker: UIViewControllerRepresentable {
    let mode: LibraryImportRequest
    var forBooks = false
    let complete: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let folder = mode == .folder
        let types: [UTType]
        if folder { types = [.folder] }
        else if forBooks {
            types = [.pdf, .zip, UTType(filenameExtension: "cbz") ?? .archive, .plainText, UTType(filenameExtension: "epub") ?? UTType(importedAs: "org.idpf.epub-container")]
                + ["mobi", "azw"].compactMap { UTType(filenameExtension: $0) }
        } else {
            types = [.pdf, .zip, UTType(filenameExtension: "cbz") ?? .archive]
        }
        // File imports need a private copy, never editing access to the original.
        // Directory import must keep the scoped URL to enumerate its children.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: !folder)
        picker.allowsMultipleSelection = mode == .files
        picker.delegate = context.coordinator
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["MANGA_CHECK_PICKER_PDF"] != nil {
            picker.directoryURL = URL.documentsDirectory
        }
        #endif
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(complete: complete) }

    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private var completion: (([URL]) -> Void)?
        init(complete: @escaping ([URL]) -> Void) { completion = complete }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            finish([])
        }

        private func finish(_ urls: [URL]) {
            let callback = completion
            completion = nil
            callback?(urls)
        }
    }
}

struct LibraryImporter: ViewModifier {
    @Environment(LibraryStore.self) private var library
    let parentID: String
    @Binding var request: LibraryImportRequest?
    let open: (LibraryEntry) -> Void
    var onImported: () -> Void = {}

    private var pickerRequest: Binding<LibraryImportRequest?> {
        Binding(get: { request == .inbox ? nil : request }, set: { request = $0 })
    }

    @State private var task: Task<Void, Never>?
    @State private var currentFile: String?
    @State private var notice: Notice?
    @State private var duplicate: URL?

    func body(content: Content) -> some View {
        content
            .sheet(item: pickerRequest) { mode in
                LibraryDocumentPicker(mode: mode) { selected in
                    request = nil
                    if !selected.isEmpty { start(selected) }
                }
            }
            .onChange(of: request) { _, newValue in
                if newValue == .inbox {
                    request = nil
                    startInbox()
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if task != nil || notice != nil || duplicate != nil { statusBar }
            }
    }

    private var statusBar: some View {
        HStack(spacing: 10) {
            if task != nil {
                ProgressView()
                Text(currentFile ?? "正在导入本机接收文件…").lineLimit(2)
                Spacer()
                Button("取消") { task?.cancel() }
            } else if let duplicate {
                Text("已有同名项目：\(duplicate.lastPathComponent)").lineLimit(2)
                Spacer()
                Button("跳过") { self.duplicate = nil }
                Button("保留两份") { start([duplicate], keepBoth: true) }
            } else if let notice {
                Text(notice.message).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("comic-import-result")
                Spacer()
                if let item = notice.item {
                    if item.kind == .folder {
                        NavigationLink("查看文件夹", value: LocalRoute.folder(item.id))
                    } else {
                        Button("阅读") {
                            self.notice = nil
                            open(item)
                        }
                    }
                }
                Button("关闭导入提示", systemImage: "xmark.circle.fill") { self.notice = nil }
                    .labelStyle(.iconOnly)
            }
        }
        .font(.subheadline)
        .padding(13)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
    }

    private func start(_ sources: [URL], keepBoth: Bool = false) {
        guard task == nil else { return }
        duplicate = nil
        notice = nil
        task = Task {
            defer { task = nil; currentFile = nil }
            var imported = 0
            var skipped = 0
            var failed = 0
            var firstFailure: String?
            var first: LibraryEntry?
            do {
                for (index, source) in sources.enumerated() {
                    try Task.checkCancellation()
                    currentFile = "正在导入 \(index + 1)/\(sources.count) · \(source.lastPathComponent)"
                    do {
                        if let item = try await library.importURL(source, parent: parentID, keepBoth: keepBoth) {
                            imported += 1
                            if first == nil { first = item }
                        }
                    } catch ComicError.duplicateName {
                        if sources.count == 1 { duplicate = source; return }
                        skipped += 1
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if firstFailure == nil { firstFailure = Self.explain(error, source: source) }
                        failed += 1
                    }
                }
                var totals: [String] = []
                if imported > 0 {
                    onImported()
                    totals.append("已导入 \(imported) 项")
                }
                if skipped > 0 { totals.append("跳过 \(skipped) 项同名文件") }
                if let firstFailure { totals.append("\(failed) 项未能导入。\(firstFailure)") }
                let message = totals.isEmpty ? "没有可追加的新章节" : totals.joined(separator: "，")
                notice = Notice(message: message, item: imported == 1 ? first : nil)
            } catch is CancellationError {
                notice = Notice(message: "已取消，已导入 \(imported) 项")
            } catch {
                library.failure = error.localizedDescription
            }
        }
    }

    private static func explain(_ error: Error, source: URL) -> String {
        let issue = error as NSError
        if issue.domain == NSCocoaErrorDomain && issue.code == NSFileReadNoPermissionError {
            return "无法读取「\(source.lastPathComponent)」。请在「文件」中将它复制到「我的 iPhone → 漫画书库」，再用「导入本机接收文件」。"
        }
        return "「\(source.lastPathComponent)」\(error.localizedDescription)"
    }

    private func startInbox() {
        guard task == nil else { return }
        duplicate = nil
        notice = nil
        task = Task {
            defer { task = nil }
            do {
                let (count, item) = try await library.importSharedFiles()
                if count > 0 { onImported() }
                notice = Notice(message: count > 0 ? "已导入 \(count) 项" :
                    "没有新文件。请先复制到「文件」App 中设备本机的「漫画书库」文件夹。", item: item)
            } catch is CancellationError {
                notice = Notice(message: "已取消导入本机接收文件")
            } catch {
                notice = Notice(message: error.localizedDescription)
            }
        }
    }

    private struct Notice {
        let message: String
        var item: LibraryEntry?
    }
}

struct LibrarySettings: View {
    @AppStorage("mangareader.navigationHaptics") private var navigationHaptics = true
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var library
    @State private var exporting = false
    @State private var importing = false
    @State private var backup: ProgressDocument?
    @State private var message: String?
    @AppStorage("mangareader.appearance") private var appearance = "dark"

    var body: some View {
        NavigationStack {
            Form {
                Picker("外观", selection: $appearance) {
                    Text("深色").tag("dark")
                    Text("浅色").tag("light")
                    Text("跟随系统").tag("system")
                }
                Section("阅读") {
                    Toggle("是否开启震动反馈", isOn: $navigationHaptics)
                        .accessibilityIdentifier("settings.haptics")
                        .accessibilityHint("切换底部标签或书库分类时提供轻触反馈。")
                    Label("阅读方向和画质在阅读页调整", systemImage: "book")
                    Label("2× / 4× 画质增强可离线使用", systemImage: "sparkles")
                }
                Section {
                    NavigationLink { StorageManagement() } label: {
                        Label("空间整理", systemImage: "internaldrive")
                    }.accessibilityIdentifier("settings.storage")
                }
                Section("漫画阅读记录") {
                    Button("导出阅读记录", systemImage: "square.and.arrow.up") {
                        do {
                            backup = ProgressDocument(data: try library.readingBackup())
                            exporting = true
                        } catch { message = error.localizedDescription }
                    }
                    Button("恢复阅读记录", systemImage: "arrow.down.doc") { importing = true }
                }
                Section("关于") {
                    LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.2")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .fileExporter(isPresented: $exporting, document: backup, contentType: .json,
                      defaultFilename: "漫画阅读记录") { result in
            if case .failure(let error) = result { message = error.localizedDescription }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let file = try result.get()
                let scoped = file.startAccessingSecurityScopedResource()
                defer { if scoped { file.stopAccessingSecurityScopedResource() } }
                let outcome = try library.restoreReadingBackup(Data(contentsOf: file))
                message = "已恢复 \(outcome.restored) 个章节，\(outcome.skipped) 个章节未找到匹配文件。"
            } catch { message = error.localizedDescription }
        }
        .alert("阅读记录", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(message ?? "") }
    }
}

struct StorageManagement: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.colorScheme) private var scheme
    @State private var usage: AppStorageUsage?
    @State private var offline: LibraryEntry?
    @State private var busy = false
    @State private var confirming = false
    @State private var clearImages = true
    @State private var clearOnline = true
    @State private var message: String?
    @State private var showingApp = false
    @State private var showingBooks = false
    @State private var showingFiles = false

    private var track: Color { Color.primary.opacity(scheme == .dark ? 0.075 : 0.065) }
    private var available: Color { Color.primary.opacity(0.20) }
    private var canClean: Bool { !busy && !library.importing && (usage.map(selectedCache) ?? 0) > 0 }

    private func size(_ bytes: Int64) -> String {
        bytes == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func percent(_ bytes: Int64, of total: Int64) -> String {
        guard bytes > 0, total > 0 else { return "0%" }
        let value = min(1, Double(bytes) / Double(total))
        return value < 0.001 ? "<0.1%" : value.formatted(.percent.precision(.fractionLength(0...1)))
    }

    private func selectedCache(_ report: AppStorageUsage) -> Int64 {
        (clearImages ? report.images : 0) + (clearOnline ? report.online : 0)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                overview.padding(.horizontal, 4).padding(.top, 18).padding(.bottom, 24)
                if let usage {
                    fileCards(usage)
                    transferCards(usage)
                    cacheCard(usage)
                    documentsCard(usage)
                } else if !busy {
                    Button("重新统计", systemImage: "arrow.clockwise") { Task { await reload() } }
                        .buttonStyle(.bordered).frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: 700)
            .padding(.horizontal, 20).padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("空间整理").navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            if busy { ToolbarItem(placement: .topBarTrailing) { ProgressView() } }
        }
        .task { await reload() }
        .refreshable { await reload() }
        .confirmationDialog("清理所选缓存？", isPresented: $confirming, titleVisibility: .visible) {
            Button("确认清理缓存", role: .destructive) { Task { await clear() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("本次选择 \(size(usage.map(selectedCache) ?? 0))。增强图片和旧版 PDF 临时文件可按需重新生成。图书、漫画、离线下载、书签、笔记和进度都会保留。")
        }
        .alert("存储空间", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) { message = nil }
        } message: { Text(message ?? "") }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(usage.map { size($0.total) } ?? (busy ? "正在计算…" : "暂时无法统计"))
                .font(.system(size: 36, weight: .bold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.65)
                .accessibilityIdentifier("storage.total")
            if let usage {
                if usage.capacity > 0 {
                    Text("手机可用空间 \(size(usage.free)) · 已用空间 \(percent(usage.capacity - usage.free, of: usage.capacity))")
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("storage.device")
                    GeometryReader { proxy in
                        let width = proxy.size.width
                        let used = width * CGFloat(max(0, usage.capacity - usage.free)) / CGFloat(usage.capacity)
                        let app = min(used, max(usage.total > 0 ? 2 : 0, width * CGFloat(usage.total) / CGFloat(usage.capacity)))
                        HStack(spacing: 0) {
                            Color.red.frame(width: app)
                            Color.orange.frame(width: max(0, used - app))
                            available.frame(width: max(0, width - used))
                        }.clipShape(Capsule())
                    }
                    .frame(height: 10).padding(.vertical, 7).accessibilityHidden(true)
                    HStack(spacing: 15) {
                        legend("本应用", .red, bytes: usage.total)
                        legend("其他应用与系统", .orange, bytes: usage.otherDevice)
                        legend("手机可用", available, bytes: usage.free)
                    }.font(.caption).foregroundStyle(.secondary)
                }
                if usage.partial {
                    Text("部分文件暂时无法读取，已统计可读取的内容。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func legend(_ title: String, _ color: Color, bytes: Int64) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(title)
        }.accessibilityElement(children: .combine).accessibilityValue(Text(size(bytes)))
    }

    @ViewBuilder private func fileCards(_ report: AppStorageUsage) -> some View {
        card("应用占用空间", symbol: "app.fill", tint: .blue, bytes: report.application + report.other,
             detail: "应用本体、阅读数据与设置，无需清理。") {
            detailsButton($showingApp, color: .blue, id: "storage.appDetails")
        } extra: {
            if showingApp {
                row("应用本体", report.application)
                row("阅读数据、索引与设置", report.other)
            }
        }
        card("书库电子书", symbol: "book.closed.fill", tint: .teal, bytes: report.books.total,
             detail: "包括移出书架后仍保留在本机的图书。") {
            detailsButton($showingBooks, color: .teal, id: "storage.books")
        } extra: {
            if showingBooks {
                row("EPUB", report.books.epub)
                row("MOBI / AZW", report.books.mobipocket)
                row("TXT", report.books.text)
                row("PDF", report.books.pdf)
            }
        }
        card("本地漫画", symbol: "books.vertical.fill", tint: .cyan, bytes: max(0, report.comics - report.offline),
             detail: "本机导入的漫画，可按文件夹查看和管理。") {
            NavigationLink {
                StorageComicList(folderID: LibraryStore.rootID, title: "本机漫画", downloads: false)
            } label: { pill("管理", .cyan) }
            .accessibilityLabel("管理本地漫画")
            .accessibilityIdentifier("storage.manageLocal")
        } extra: { EmptyView() }
    }

    @ViewBuilder private func transferCards(_ report: AppStorageUsage) -> some View {
        card("我的下载", symbol: "arrow.down.circle.fill", tint: .indigo, bytes: report.inbox,
             detail: "移除下载副本后，已导入的内容仍会保留。") {
            NavigationLink { DownloadList() } label: { pill("管理", .indigo) }
                .accessibilityLabel("管理下载副本")
        } extra: { EmptyView() }
        card("已入库的离线漫画", symbol: "books.vertical", tint: .indigo, bytes: report.offline,
             detail: "下载到本机的离线漫画，清理缓存时会保留。") {
            if let offline {
                NavigationLink {
                    StorageComicList(folderID: offline.id, title: "离线下载", downloads: true)
                } label: { pill("管理", .indigo) }
                .accessibilityLabel("管理离线下载")
                .accessibilityIdentifier("storage.manageOffline")
            } else {
                pill("管理", .indigo, enabled: false)
            }
        } extra: { EmptyView() }
        card("WiFi 传书", symbol: "wifi", tint: .blue, bytes: report.wireless,
             detail: "正在接收或导入的临时文件，传书结束后自动处理。") {
            pill("保留", .blue, enabled: false)
        } extra: { EmptyView() }
    }

    private func cacheCard(_ report: AppStorageUsage) -> some View {
        card("阅读缓存", symbol: "doc.richtext.fill", tint: .orange, bytes: report.cache,
             detail: "可按需重新生成，清理不会影响原件和阅读记录。") {
            Button { confirming = true } label: { pill("清理", .orange, enabled: canClean) }
                .disabled(!canClean)
                .accessibilityLabel("清理所选缓存")
                .accessibilityIdentifier("storage.clearCache")
        } extra: {
            Divider().padding(.top, 4)
            Toggle(isOn: $clearImages) { row("增强图片缓存", report.images) }.disabled(busy || confirming)
            Toggle(isOn: $clearOnline) { row("旧版 PDF 临时文件", report.online) }.disabled(busy || confirming)
            if report.activeOnline > 0 { row("正在阅读的 PDF（保留）", report.activeOnline) }
            Text("已选 " + size(selectedCache(report))).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func documentsCard(_ report: AppStorageUsage) -> some View {
        card("其他文稿", symbol: "folder.fill", tint: .mint, bytes: report.received,
             detail: "通过“文件”存入的其他文稿，可能包含未导入的原件。") {
            detailsButton($showingFiles, color: .mint, id: "storage.documentDetails")
        } extra: {
            if showingFiles {
                Text("在“文件”中打开“我的 iPhone → 漫画书库”查看。导出到其他位置的备份不计入本应用。")
                    .font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func card<Action: View, Extra: View>(
        _ title: String, symbol: String, tint: Color, bytes: Int64, detail: String,
        @ViewBuilder action: () -> Action, @ViewBuilder extra: () -> Extra
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(tint)
                    .frame(width: 22, height: 22)
                    .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityHidden(true)
                Text(title).font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                action().buttonStyle(.plain)
            }
            GeometryReader { proxy in
                let width = proxy.size.width
                let fraction = min(1, CGFloat(bytes) / CGFloat(max(1, usage?.total ?? 0)))
                Capsule().fill(track)
                    .overlay(alignment: .leading) {
                        if bytes > 0 {
                            Capsule().fill(tint.opacity(0.88))
                                .frame(width: min(width, max(8, width * fraction)))
                        }
                    }
            }.frame(height: 8).accessibilityHidden(true)
            HStack {
                Text(size(bytes)).font(.body.monospacedDigit())
                Spacer()
                Text("占比 " + percent(bytes, of: usage?.total ?? 0))
                    .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }.padding(.top, 6)
            Text(detail).font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            extra()
        }
        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 16)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func row(_ title: String, _ bytes: Int64) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 4)
            Text(size(bytes)).monospacedDigit().foregroundStyle(.secondary)
        }.font(.subheadline)
    }

    private func detailsButton(_ showing: Binding<Bool>, color: Color, id: String) -> some View {
        Button {
            showing.wrappedValue.toggle()
        } label: { pill(showing.wrappedValue ? "收起" : "详情", color) }
        .accessibilityIdentifier(id)
    }

    private func pill(_ title: String, _ color: Color, enabled: Bool = true) -> some View {
        Text(title).font(.subheadline.weight(.medium))
            .foregroundStyle(enabled ? Color.white : Color.secondary)
            .padding(.horizontal, 14).frame(minWidth: 56, minHeight: 34)
            .background(enabled ? (scheme == .dark ? color : color.opacity(0.95)) : track, in: Capsule())
            .frame(minHeight: 44).contentShape(Rectangle())
    }

    private func reload() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            offline = try library.remoteEntry("folder|webdav-offline")
            let data = library.documents.deletingLastPathComponent(), root = library.root, cache = library.cache
            let downloaded = offline.map { library.diskURL($0.relativePath) }
            let bundle = Bundle.main.bundleURL, temporary = FileManager.default.temporaryDirectory
            let owned = library.storageDataURLs
            let result = try await Task.detached(priority: .utility) {
                try AppStorageUsage.scan(dataRoot: data, bundle: bundle, library: root, offline: downloaded, cache: cache, temporary: temporary, ownedData: owned)
            }.value
            if !Task.isCancelled { usage = result }
        } catch { if !Task.isCancelled { usage = nil; message = "部分文件暂时无法统计，请刷新重试。" } }
    }
    private func clear() async {
        guard canClean else { return }
        busy = true
        let images = clearImages, online = clearOnline
        let before = usage.map(selectedCache) ?? 0
        do {
            if images { try await Enhancement.shared.clearCache(directory: library.cache) }
            if online {
                let temporary = FileManager.default.temporaryDirectory
                try await Task.detached(priority: .utility) { try AppStorageUsage.clearOnlineFiles(in: temporary) }.value
            }
            busy = false
            await reload()
            if let usage {
                message = "清理完成，所选缓存减少 \(size(max(0, before - selectedCache(usage))))。图书、漫画和阅读记录已保留。"
            }
        } catch { busy = false; await reload(); message = error.localizedDescription }
    }
}

private struct StorageComicList: View {
    @Environment(LibraryStore.self) private var library
    let folderID: String
    let title: String
    let downloads: Bool
    @State private var downloadRoot: String?

    // The downloads folder may have been moved inside a regular local folder.
    // Its ancestors remain browsable, but cannot be deleted from this list.
    private func canManage(_ item: LibraryEntry, root: String?) -> Bool {
        guard let root else { return !downloads }
        let path = item.relativePath
        if downloads { return path.hasPrefix(root + "/") }
        return path != root && !root.hasPrefix(path + "/") && !path.hasPrefix(root + "/")
    }

    @State private var items: [LibraryEntry] = []
    @State private var cursors: [String?] = [nil]
    @State private var next: String?
    @State private var selected: Set<String> = []
    @State private var sizes: [String: Int64] = [:]
    @State private var confirming = false
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        List {
            if items.isEmpty { ContentUnavailableView("没有可管理的文件", systemImage: "folder", description: Text("图片目录可返回上一级，选择整个文件夹。")) }
            ForEach(items) { item in
                HStack {
                    Button {
                        if !selected.insert(item.id).inserted { selected.remove(item.id) }
                    } label: { Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle").font(.system(size: 20)).frame(width: 44, height: 44) }
                        .buttonStyle(.plain).disabled(item.kind == .images || busy || !canManage(item, root: downloadRoot))
                        .accessibilityLabel("选择：" + item.displayName).accessibilityIdentifier("storage.select." + item.id)
                    if item.kind == .folder {
                        NavigationLink { StorageComicList(folderID: item.id, title: item.displayName, downloads: downloads) } label: { fileLabel(item) }
                    } else { fileLabel(item) }
                }
                .task(id: item.id) {
                    let id = item.id, url = library.diskURL(item.relativePath)
                    do {
                        let value = try await Task.detached(priority: .utility) { try AppStorageUsage.bytes(at: url) }.value
                        try Task.checkCancellation()
                        sizes[id] = value
                    } catch { if !Task.isCancelled { message = error.localizedDescription } }
                }
            }
            if cursors.count > 1 || next != nil {
                HStack {
                    Button("上一页") { cursors.removeLast(); load() }.disabled(cursors.count == 1 || busy)
                    Spacer()
                    Text("第 \(cursors.count) 页").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("下一页") { cursors.append(next); load() }.disabled(next == nil || busy)
                }.buttonStyle(.borderless)
            }
        }
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                HStack {
                    Text("已选 \(selected.count) 项").font(.subheadline)
                    Spacer()
                    if busy { ProgressView() }
                    Button("删除所选文件", role: .destructive) { confirming = true }
                        .buttonStyle(.borderedProminent).tint(.red).disabled(selected.isEmpty || busy || library.importing)
                        .accessibilityIdentifier("storage.deleteFiles")
                }
                Text("仅删除本机文件及对应的本机阅读记录，不影响远程文件。")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(16).background(.regularMaterial)
        }
        .task { load() }
        .confirmationDialog("删除选中的 \(selected.count) 项？", isPresented: $confirming, titleVisibility: .visible) {
            Button("确认删除本机文件", role: .destructive) {
                busy = true
                Task {
                    await Task.yield()
                    do {
                        let root = try library.remoteEntry("folder|webdav-offline")?.relativePath
                        for id in selected {
                            guard let item = try library.entry(id), item.parentID == folderID,
                                  canManage(item, root: root) else {
                                throw ComicError.remote("文件位置已变化，请重新选择。离线漫画请在“已入库的离线漫画”中管理。")
                            }
                        }
                        try library.deleteLocalFiles(Array(selected))
                    }
                    catch { message = error.localizedDescription }
                    load()
                    busy = false
                }
            }
            Button("取消", role: .cancel) {}
        } message: { Text("文件夹包含的章节也会删除，对应的本机阅读记录与书签会移除。此操作无法撤销。云端文件不受影响。") }
        .alert("文件管理", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) { message = nil }
        } message: { Text(message ?? "") }
    }
    private func fileLabel(_ item: LibraryEntry) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.displayName).lineLimit(2)
            if !canManage(item, root: downloadRoot) {
                Text("含离线漫画，请进入文件夹分项管理").font(.caption).foregroundStyle(.secondary)
            }
            Text(sizes[item.id].map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "计算中…")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func load() {
        do {
            let offline = try library.remoteEntry("folder|webdav-offline")
            downloadRoot = offline?.relativePath
            let page = try library.storageItems(folderID, after: cursors.last ?? nil, excludingID: downloads ? nil : offline?.id)
            items = page.items; next = page.next; selected.removeAll()
            let retained = Set(items.map(\.id))
            sizes = sizes.filter { retained.contains($0.key) }
        } catch { message = error.localizedDescription }
    }
}

struct ProgressDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else { throw ComicError.missingFile }
        data = contents
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

enum ImageSourceSupport {
    static func thumbnail(data: Data, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return try? ComicPages.thumbnail(from: source, maxPixel: maxPixel)
    }
}

struct ShelfBookActions: ViewModifier {
    var ebook: EbookItem? = nil
    var comic: LibraryEntry? = nil
    var direct: (() -> Void)? = nil
    @Environment(EbookStore.self) private var books
    @Environment(LibraryStore.self) private var library
    @State private var dialog: Edit?
    @State private var title = ""
    @State private var author = ""
    @State private var intro = ""
    @State private var tags = ""
    @State private var group = ""
    @State private var deleting = false
    @State private var pickingCover = false
    @State private var error: String?
    @State private var rank: ReadingRank?
    @State private var state = 0
    @State private var rating = 0

    enum Edit: String, Identifiable {
        case title = "重命名", move = "移动", tags = "标签", detail = "编辑", stats = "阅读统计", score = "评分"
        var id: String { rawValue }
    }
    private var name: String { ebook?.title ?? comic?.displayName ?? "" }
    private var hidden: Bool { ebook?.hidden ?? comic?.shelfHidden ?? false }
    private var pinned: Bool { (ebook?.pinOrder ?? comic?.pinOrder ?? 0) < 0 }
    private var states: [String] { ["未读", "在读", "读完"] }
    private var file: URL? {
        if let ebook { return ebook.url }
        if let comic {
            let url = library.reference(comic).url
            if url.isFileURL { return url }
        }
        return nil
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topTrailing) {
                if pinned {
                    Image(systemName: "pin.fill").font(.caption2.bold())
                        .padding(6).background(.thinMaterial, in: Circle()).padding(5)
                        .accessibilityLabel("已置顶").allowsHitTesting(false)
                }
            }
            .contextMenu { actions }
            .onAppear { refresh() }
            .sheet(item: $dialog, onDismiss: refresh) { item in
                NavigationStack { editor(item) }
            }
            .fileImporter(isPresented: $pickingCover, allowedContentTypes: [.image]) { result in
                do { try cover(try result.get()) }
                catch { self.error = error.localizedDescription }
            }
            .alert("删除《\(name)》？", isPresented: $deleting) {
                Button("取消", role: .cancel) {}
                Button("确认删除", role: .destructive) {
                    run {
                        if let ebook { try books.removeCopy(ebook) }
                        else if let comic { try library.deleteLocalFiles([comic.id]) }
                    }
                }
            } message: {
                Text(ebook == nil ? "将删除本机文件、目录中的漫画和书签，无法撤销。" :
                        "将删除书库内的副本、书签和进度。导入前的原文件不受影响。")
            }
            .alert("操作失败", isPresented: Binding(get: { error != nil && dialog == nil }, set: { if !$0 { error = nil } })) {
                Button("好", role: .cancel) { self.error = nil }
            } message: { Text(error ?? "") }
    }

    @ViewBuilder private var actions: some View {
        ControlGroup {
            Button("重命名", systemImage: "pencil") { edit(.title) }
            Button("移动", systemImage: "folder") { edit(.move) }
            Button("标签", systemImage: "tag") { edit(.tags) }
        }
        Section {
            Button(pinned ? "取消置顶" : "置顶", systemImage: pinned ? "pin.slash" : "pin") {
                let value = pinned ? 0 : -1
                run {
                    ebook?.pinOrder = value
                    comic?.pinOrder = value
                    try save()
                }
            }.accessibilityIdentifier("shelf.action.pin")
            Button(rating == 0 ? "评分" : "评分 · \(rating) 星", systemImage: "star") { edit(.score) }
            Button("编辑", systemImage: "square.and.pencil") { edit(.detail) }
            Menu {
                Button("选择图片", systemImage: "photo") { pickingCover = true }
                Button("恢复原封面", systemImage: "arrow.counterclockwise") {
                    run { try cover(nil) }
                }.disabled(ebook?.customCover == nil && comic?.customCover == nil)
            } label: { Label("封面", systemImage: "photo") }
            if let file { ShareLink(item: file) { Label("分享", systemImage: "square.and.arrow.up") } }
        }
        Section {
            Button("阅读统计", systemImage: "chart.bar") { edit(.stats) }
            Menu {
                ForEach(0..<3, id: \.self) { index in
                    Button {
                        run {
                            let key = try subject()
                            try ReadingStatisticsStore.shared.choose(book: key.id, entryID: key.entryID, state: index)
                            state = index
                        }
                    } label: {
                        if state == index { Label(states[index], systemImage: "checkmark") }
                        else { Text(states[index]) }
                    }
                }
            } label: { Label(states[state], systemImage: "book") }
            if let comic {
                if comic.kind == .folder {
                    NavigationLink(value: LocalRoute.folder(comic.id)) { Label("在目录中查看", systemImage: "folder") }
                } else if let direct { Button("直接阅读", systemImage: "play") { direct() } }
            }
        }
        Section {
            Button(hidden ? "取消隐藏" : "隐藏", systemImage: hidden ? "eye" : "eye.slash") {
                run {
                    if let ebook { try books.setHidden(!hidden, for: ebook) }
                    else if let comic { try library.setShelfVisible(comic, visible: hidden) }
                }
            }
            if file != nil && comic?.kind != .images {
                Button("删除", systemImage: "trash", role: .destructive) { deleting = true }
            }
        }
    }

    @ViewBuilder private func editor(_ item: Edit) -> some View {
        if item == .move, let comic {
            MovePicker(item: comic, folder: nil, finished: { dialog = nil })
                .navigationDestination(for: LocalRoute.self) { route in
                    if case .folder(let id) = route {
                        MovePicker(item: comic, folder: try? library.entry(id), finished: { dialog = nil })
                    }
                }
        } else if item == .stats || item == .score, let rank {
            ReadingBookView(rank: rank, fallback: name, focusRating: item == .score)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dialog = nil } } }
        } else {
            Form {
                if item == .title || item == .detail {
                    Section("名称") { TextField("名称", text: $title) }
                }
                if item == .detail {
                    Section("作者") { TextField("作者", text: $author) }
                    Section("简介") { TextField("添加简介", text: $intro, axis: .vertical).lineLimit(3...8) }
                }
                if item == .tags || item == .detail {
                    Section("标签") {
                        TextField("用逗号分隔多个标签", text: $tags)
                        Text("可在书架搜索标签。").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if item == .move {
                    Section("移动到图书分组") {
                        TextField("输入分组名，留空移回未分组", text: $group)
                        ForEach(books.groups, id: \.self) { g in
                            Button { group = g } label: {
                                HStack { Label(g, systemImage: "folder"); Spacer(); if group == g { Image(systemName: "checkmark") } }
                            }
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle(item.rawValue).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dialog = nil; error = nil } }
                ToolbarItem(placement: .confirmationAction) { Button("保存") { commit(item) } }
            }
        }
    }

    private func subject() throws -> ReadingRank {
        if let ebook { return ebook.reference.summaryRank }
        guard let comic else { throw ComicError.missingFile }
        let target = try library.shelfResume(comic) ?? library.firstChapter(in: comic) ?? comic
        return library.reference(target).subject.summaryRank
    }

    private func refresh() {
        guard let key = try? subject(), let values = try? ReadingStatisticsStore.shared.bookSummary(key.id) else { return }
        state = min(2, max(0, values.state))
        rating = values.rating
    }

    private func edit(_ item: Edit) {
        if item == .stats || item == .score {
            do { rank = try subject() } catch { self.error = error.localizedDescription; return }
        }
        title = name
        author = ebook?.author ?? comic?.shelfAuthor ?? ""
        intro = ebook?.shelfIntro ?? comic?.shelfIntro ?? ""
        tags = ebook?.shelfTags ?? comic?.shelfTags ?? ""
        group = ebook?.groupName ?? ""
        dialog = item
    }

    private func commit(_ item: Edit) {
        let newTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let grouping = String(group.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        let labels = tags.components(separatedBy: CharacterSet(charactersIn: ",，、"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            .prefix(16).map { String($0.prefix(32)) }.joined(separator: "，")
        do {
            guard !newTitle.isEmpty, newTitle.count <= 256 else { throw ComicError.remote("请填写 1 到 256 字的名称。") }
            if let ebook {
                ebook.title = newTitle
                ebook.author = String(author.prefix(120))
                ebook.shelfIntro = String(intro.prefix(3000))
                ebook.shelfTags = labels
                ebook.groupName = grouping
            } else if let comic {
                if newTitle != comic.displayName { try library.move(comic, to: comic.parentID, name: newTitle) }
                comic.shelfAuthor = String(author.prefix(120))
                comic.shelfIntro = String(intro.prefix(3000))
                comic.shelfTags = labels
            }
            try save()
            error = nil
            dialog = nil
        } catch { self.error = error.localizedDescription }
    }

    private func save() throws {
        if let ebook { try books.updateShelf(ebook) }
        else { try library.updateShelfMetadata() }
    }

    private func cover(_ url: URL?) throws {
        var data: Data?
        if let url {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: 720]
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
                  let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.88) else {
                throw ComicError.remote("无法读取封面图片。")
            }
            data = jpeg
        }
        ebook?.customCover = data
        comic?.customCover = data
        try save()
    }

    private func run(_ work: () throws -> Void) {
        do { try work() } catch { self.error = error.localizedDescription }
    }
}
