import SwiftData
import SwiftUI
import UIKit
#if targetEnvironment(simulator)
import ZIPFoundation
#endif

@main @MainActor
struct MangaReaderApp: App {
    @UIApplicationDelegateAdaptor(ReaderAppDelegate.self) private var appDelegate
    @State private var library: LibraryStore?
    @State private var sources = DAVSettings()
    @State private var books = EbookStore()
    @State private var launchError: String?
    @AppStorage("mangareader.appearance") private var appearance = "dark"

    var body: some Scene {
        WindowGroup {
            Group {
                if let library {
                    MangaRoot()
                        .environment(library)
                        .environment(sources)
                        .environment(books)
                } else if let launchError {
                    ContentUnavailableView {
                        Label("无法打开书库", systemImage: "externaldrive.badge.exclamationmark")
                    } description: {
                        Text(launchError)
                    } actions: {
                        Button("重试", action: openLibrary)
                    }
                } else {
                    ProgressView("正在打开书库…")
                }
            }
            .tint(Palette.accent)
            .preferredColorScheme(appearance == "dark" ? .dark : (appearance == "light" ? .light : nil))
            .task { if library == nil, launchError == nil { openLibrary() } }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                EPUBSession.discardParked()
                EbookReadingCache.shared.discardMemory()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                EPUBSession.discardParked()
            }
        }
    }

    private func openLibrary() {
        launchError = nil
        do {
            #if targetEnvironment(simulator)
            if ReaderUICheck.storage {
                let system = URL(fileURLWithPath: NSHomeDirectory()).appending(path: "SystemData")
                if !FileManager.default.fileExists(atPath: system.path) {
                    try FileManager.default.createDirectory(at: system, withIntermediateDirectories: true)
                    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: system.path)
                }
            }
            if ReaderUICheck.enabled { try ReaderUICheck.seed() }
            let environment = ProcessInfo.processInfo.environment
            if let filename = environment["MANGA_CHECK_INBOX_PDF"] ?? environment["MANGA_CHECK_PICKER_PDF"] {
                try ReaderUICheck.seedInboxPDF(filename)
            }
            #endif
            #if targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("--enhancement-reset") {
                UserDefaults.standard.set(2, forKey: "mangareader.enhancementScale")
            }
            #endif
            #if targetEnvironment(simulator)
            if ReaderUICheck.enabled, ProcessInfo.processInfo.arguments.contains("--page-curl-reset") {
                let initialStyle: ReadingStyle = ReaderUICheck.defaultStrip || ReaderUICheck.pdfDisplayBudget ? .vertical : .leftToRight
                UserDefaults.standard.set(initialStyle.rawValue, forKey: "comic.readingStyle")
                UserDefaults.standard.removeObject(forKey: "comic.orientation")
                UserDefaults.standard.removeObject(forKey: "comic.decodeWidth")
                if ReaderUICheck.nativeCheck {
                    UserDefaults.standard.set(ComicResolution.original.rawValue, forKey: "comic.decodeWidth")
                }
                if ReaderUICheck.smoothingCheck || ReaderUICheck.pdfDisplayBudget {
                    UserDefaults.standard.removeObject(forKey: "mangareader.smoothing")
                    UserDefaults.standard.removeObject(forKey: "mangareader.protectText")
                }
                else { UserDefaults.standard.set(SmoothingLevel.off.rawValue, forKey: "mangareader.smoothing") }
            }
            #endif
            // Before 0.3 the preference named 书库 meant the comic shelf.
            let defaults = UserDefaults.standard
            if !defaults.bool(forKey: "mangareader.separateShelves") {
                if defaults.string(forKey: "mangareader.startPage") == "书库" {
                    defaults.set("漫画", forKey: "mangareader.startPage")
                }
                defaults.set(true, forKey: "mangareader.separateShelves")
            }
            let container = try ModelContainer(for: LibraryEntry.self)
            let store = try LibraryStore(container: container)
            #if targetEnvironment(simulator)
            if ReaderUICheck.storage {
                let fixture = store.cache.appending(path: "storage-cleanup-test.bin")
                if ProcessInfo.processInfo.arguments.contains("--page-curl-reset") {
                    try Data(repeating: 0x5A, count: 128 * 1024).write(to: fixture)
                } else if FileManager.default.fileExists(atPath: fixture.path) {
                    throw ComicError.remote("测试缓存仍在，清理没有生效。")
                }
            }
            #endif
            store.onBookmarkChange = { [weak store] chapter, marks in
                do { try ReadingStatisticsStore.shared.syncNotes(chapter: chapter, bookmarks: marks) }
                catch { store?.failure = error.localizedDescription }
            }
            #if targetEnvironment(simulator)
            if ReaderUICheck.enabled, ProcessInfo.processInfo.arguments.contains("--page-curl-reset"),
               let item = try store.children(LibraryStore.rootID).items.first(where: { $0.name == ReaderUICheck.name }),
               let chapter = try store.firstChapter(in: item) {
                if ReaderUICheck.volumeContents {
                    let count = try store.chapterCount(item)
                    guard count == 16, chapter.parentID == item.id else {
                        throw ComicError.remote("目录检查需要 16 卷，索引得到 \(count) 卷")
                    }
                }
                if ReaderUICheck.management { _ = try store.clearAllHistory() }
                if ReaderUICheck.pdfDisplayBudget {
                    try store.updateProgress(chapter, record: ReadingRecord(style: .vertical))
                } else if !ReaderUICheck.defaultStrip {
                    try store.updateProgress(chapter, record: ReadingRecord(style: .leftToRight))
                }
            }
            #endif
            library = store
        } catch {
            launchError = error.localizedDescription
        }
    }
}

enum Palette {
    static let accent = Color(light: (0.12, 0.32, 0.69), dark: (0.63, 0.77, 1.0))
    static let background = Color(light: (0.957, 0.961, 0.969), dark: (0.035, 0.037, 0.045))
    static let panel = Color(uiColor: .secondarySystemGroupedBackground)
    static let hero = Color(red: 0.11, green: 0.18, blue: 0.32)
    static let heroText = Color(red: 0.79, green: 0.86, blue: 1)
}

private extension Color {
    init(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) {
        self.init(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        })
    }
}

enum LocalRoute: Hashable {
    case folder(String)
}

struct MangaRoot: View {
    private enum Tab: Hashable { case shelf, sources, statistics, profile }
    @State private var importPath = NavigationPath()
    @State private var shelfPath = NavigationPath()
    @State private var homeGesture = DAVHomeGesture()

    private func returnToShelf() {
        homeGesture = DAVHomeGesture()
        shelfRoute = nil
        showComicGroups = false
        shelfPath = NavigationPath()
        importPath = NavigationPath()
        selection = .shelf
    }

    private func davSwipe(_ delta: CGSize) {
        if homeGesture.finish(delta, at: ProcessInfo.processInfo.systemUptime) {
            returnToShelf()
        }
    }

    private var tabSelection: Binding<Tab> {
        Binding(get: { selection }, set: { value in
            if selection == .sources && value == .sources { showImportCenter(); return }
            if selection == .sources && value == .shelf { returnToShelf(); return }
            tapped($selection).wrappedValue = value
        })
    }
    private func showImportCenter() {
        homeGesture = DAVHomeGesture()
        importPath = NavigationPath()
        selection = .sources
    }
    @State private var mode = ImportTarget(rawValue: UserDefaults.standard.string(forKey: "mangareader.startPage") ?? "") ?? .comics
    #if targetEnvironment(simulator)
    @State private var audio = AudioCatalog(root: audioCheckRoot())
    #else
    @State private var audio = AudioCatalog()
    #endif
    @State private var player = AudioPlayer()
    @State private var downloads = DownloadCenter()
    @AppStorage("mangareader.navigationHaptics") private var navigationHaptics = true

    // Only direct navigation selections generate feedback. Launch, restore,
    // programmatic redirects and scrolling don't pass through these bindings.
    private func tapped<T: Equatable>(_ binding: Binding<T>) -> Binding<T> {
        Binding(get: { binding.wrappedValue }, set: { value in
            guard binding.wrappedValue != value else { return }
            if navigationHaptics { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            binding.wrappedValue = value
        })
    }

    private enum ShelfRoute: Hashable { case downloads, wifi, bookGroups, audioGroups(AudioKind) }
    @State private var shelfRoute: ShelfRoute?
    @State private var creatingGroup = false
    @State private var bookImport: LibraryImportRequest?
    @State private var comicImport: LibraryImportRequest?
    @State private var audioImport: AudioKind?
    @State private var searchRequest = 0

    private var addMenu: some View {
        Menu {
            Button("iCloud 导入", systemImage: "folder") {
                switch mode {
                case .books: bookImport = .files
                case .comics: comicImport = .files
                case .music: audioImport = .music
                case .listening: audioImport = .book
                }
            }.disabled(library.importing)
            Button("WiFi 传书", systemImage: "wifi") { shelfRoute = .wifi }
            Button("我的下载", systemImage: "arrow.down.circle") { shelfRoute = .downloads }
            Divider()
            Menu("网盘和连接") {
                Button("管理连接", systemImage: "externaldrive") { showImportCenter() }
                ForEach(settings.sources) { source in
                    Button(source.name, systemImage: "network") {
                        showImportCenter()
                        importPath.append(RemoteRoute(sourceID: source.id, url: source.root, title: source.name))
                    }
                }
            }
            Divider()
            Button("新建分组", systemImage: "folder.badge.plus") { creatingGroup = true }
            Button("分组管理", systemImage: "folder.badge.gearshape") {
                switch mode {
                case .books: shelfRoute = .bookGroups
                case .comics: showComicGroups = true
                case .music: shelfRoute = .audioGroups(.music)
                case .listening: shelfRoute = .audioGroups(.book)
                }
            }
        } label: { Label("添加", systemImage: "plus") }
        .accessibilityIdentifier("library.import")
    }

    @State private var showComicGroups = false

    private var shelfRoot: some View {
        Group {
            switch mode {
            case .books: EbookShelf(connect: { showImportCenter() }, searchRequest: searchRequest)
            case .comics: Bookshelf(open: open, chooseSource: { showImportCenter() }, searchRequest: searchRequest)
            case .music: AudioShelf(kind: .music, showImports: { showImportCenter() }, searchRequest: searchRequest)
            case .listening: AudioShelf(kind: .book, showImports: { showImportCenter() }, searchRequest: searchRequest)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("搜索", systemImage: "magnifyingglass") { searchRequest &+= 1 }
                    .accessibilityIdentifier("library.search")
                addMenu
            }
            ToolbarItem(placement: .principal) {
                Picker("书库分类", selection: tapped($mode)) {
                    ForEach(ImportTarget.allCases) { section in
                        Text(section.rawValue).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("library.sections")
                .frame(minWidth: 154, idealWidth: 206, maxWidth: 250)
            }
        }
        .modifier(LibraryImporter(parentID: LibraryStore.rootID, request: $comicImport, open: open))
        .modifier(EbookLocalImporter(request: $bookImport))
        .sheet(item: $audioImport) { AudioImportSheet(kind: $0, source: .local) }
        .fullScreenCover(isPresented: $creatingGroup) {
            NewShelfGroup(options: ImportTarget.allCases, target: mode) { choice, _, _ in mode = choice }
        }
        .navigationDestination(item: $shelfRoute) { route in
            switch route {
            case .downloads: DownloadList()
            case .wifi: WirelessTransferView()
            case .bookGroups: BookGroupManager()
            case .audioGroups(let kind): AudioPlaylistDirectory(kind: kind)
            }
        }
        .navigationDestination(isPresented: $showComicGroups) {
            DirectoryScreen(folderID: LibraryStore.rootID, open: open)
        }
        .navigationDestination(for: LocalRoute.self, destination: directory)
    }
    @Environment(EbookStore.self) private var ebooks

    @Environment(LibraryStore.self) private var library
    @Environment(DAVSettings.self) private var settings
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("mangareader.coverInSwitcher") private var coverInSwitcher = false
    @State private var selection: Tab = {
        switch UserDefaults.standard.string(forKey: "mangareader.startPage") {
        case "连接": return .sources
        case "统计": return .statistics
        case "我的": return .profile
        default: return .shelf
        }
    }()
    @State private var reader: ChapterReference?

    var body: some View {
        @Bindable var library = library
        @Bindable var ebooks = ebooks
        TabView(selection: tabSelection) {
            NavigationStack(path: $shelfPath) { shelfRoot.safeAreaInset(edge: .bottom, spacing: 0) { ShelfPlaybackBar() } }
                .tabItem { Label("书库", systemImage: "book") }
                .tag(Tab.shelf)
            NavigationStack(path: $importPath) {
                SourcesScreen()
                    .navigationDestination(for: LocalRoute.self, destination: directory)
                    .navigationDestination(for: RemoteRoute.self) { route in
                        DAVDirectory(route: route, connections: showImportCenter, home: returnToShelf,
                                     didDrag: davSwipe)
                    }
            }
            .tabItem { Label("连接", systemImage: "externaldrive") }
            .tag(Tab.sources)
            NavigationStack { ReadingStatisticsView() }
                .tabItem { Label("统计", systemImage: "chart.bar") }
                .tag(Tab.statistics)
            NavigationStack {
                ReaderProfile(open: open)
                    .navigationDestination(for: LocalRoute.self, destination: directory)
            }
            .tabItem { Label("我的", systemImage: "gearshape") }
            .tag(Tab.profile)
        }
        .background(SwitcherShield(enabled: coverInSwitcher && scenePhase != .active))
        .fullScreenCover(item: $ebooks.opened) { book in
            // Two rapid opens must never reuse another publication's task, page cache or panel state.
            EbookReader(book: book).id(book.id)
        }
        .fullScreenCover(item: $reader, onDismiss: library.refreshShelf) { reference in
            ReaderFlow(reference: reference)
        }
        .environment(audio)
        .environment(player)
        .environment(downloads)
        .onChange(of: audio.revision) { _, _ in player.refreshQueue() }
        .task(id: scenePhase) {
            guard scenePhase == .active else { player.persist(); return }
            do { try await library.refreshLocalFiles() }
            catch is CancellationError { }
            catch { library.failure = error.localizedDescription }
        }
        .task {
            #if targetEnvironment(simulator)
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("--audio-check") {
                do { try await seedAudioCheck(audio) }
                catch { library.failure = error.localizedDescription }
            }
            if arguments.contains("--novel-check") {
                let novel = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".epub")
                defer { try? FileManager.default.removeItem(at: novel) }
                do {
                    try writeEbookCheckEPUB(novel, plain: true)
                    _ = try await ebooks.add(novel)
                } catch { library.failure = error.localizedDescription }
            }
            if arguments.contains("--ebook-check") {
                do { try await seedEbookCheck(ebooks) }
                catch { library.failure = error.localizedDescription }
            }
            if let flag = arguments.firstIndex(where: { $0 == "--dav-download-check" || $0 == "--local-pdf-check" }),
               arguments.indices.contains(flag + 1), let url = URL(string: arguments[flag + 1]) {
                do {
                    let source = DAVSource(id: UUID(uuidString: "4C721C49-01D8-4680-8C85-73B82F8C0080")!,
                                           name: "下载检查", root: url.deletingLastPathComponent(), username: "reader")
                    if arguments[flag] == "--dav-download-check" {
                        try settings.save(source, password: "local-test")
                        selection = .sources
                    } else if let entry = try library.remoteEntry(source.key(url)) {
                        open(entry)
                    } else {
                        let client = DAVClient(source: source, password: "local-test")
                        let item = DAVItem(url: url, name: url.lastPathComponent, folder: false, bytes: nil)
                        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".pdf")
                        defer { try? FileManager.default.removeItem(at: file) }
                        try await client.download(item, to: file, limit: DAVClient.maxArchive)
                        if let entry = try await library.importURL(file, remoteKey: source.key(url), asName: item.name) {
                            open(entry)
                        }
                    }
                } catch { library.failure = error.localizedDescription }
            } else if ReaderUICheck.enabled,
               let item = try? library.children(LibraryStore.rootID).items.first(where: { $0.name == ReaderUICheck.name }),
               let chapter = try? library.firstChapter(in: item) {
                reader = library.reference(chapter)
            }
            #endif
        }
        .alert("操作未完成", isPresented: Binding(get: { library.failure != nil }, set: {
            if !$0 { library.failure = nil }
        })) {
            Button("好", role: .cancel) { library.failure = nil }
        } message: {
            Text(library.failure ?? "")
        }
    }

    private func open(_ item: LibraryEntry) {
        let chapter = library.reference(item)
        guard chapter.url.isFileURL, !chapter.isRemote else {
            library.failure = "请先到「连接」下载并导入这部漫画。"
            return
        }
        reader = chapter
    }

    private func directory(_ route: LocalRoute) -> some View {
        switch route {
        case .folder(let id): DirectoryScreen(folderID: id, open: open)
        }
    }
}


#if targetEnvironment(simulator)
import ZIPFoundation

/// Synthetic books only. Exercise the production importer with three independent files.
@MainActor
func seedEbookCheck(_ store: EbookStore) async throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: folder) }

    let text = folder.appending(path: "书库验收.txt")
    try """
    第一章 晨光

    清晨，海面上只有一条白色的帆影。邮局的窗刚打开，信使已经走到了桥头。

    第二章 远航

    船离岸时，第一缕阳光落在了那封蓝色的信上。

    \(String(repeating: "海风吹动桅杆上的旗子，岸边的灯塔渐渐隐入雾中。船长翻开日志，记下清晨的航向。\n", count: 80))
    """.write(to: text, atomically: true, encoding: .utf8)
    let pdf = folder.appending(path: "书库文档.pdf")
    let bounds = CGRect(x: 0, y: 0, width: 320, height: 460)
    try UIGraphicsPDFRenderer(bounds: bounds).writePDF(to: pdf) { context in
        for page in 1...2 {
            context.beginPage()
            ("航海日志  ·  第 \(page) 页" as NSString).draw(at: CGPoint(x: 24, y: 44),
                withAttributes: [.font: UIFont.systemFont(ofSize: 20), .foregroundColor: UIColor.black])
        }
    }
    let epub = folder.appending(path: "书库样书.epub")
    try writeEbookCheckEPUB(epub)
    for url in [text, pdf, epub] { _ = try await store.add(url) }
}

private func writeEbookCheckEPUB(_ url: URL, plain: Bool = false) throws {
    let archive = try Archive(url: url, accessMode: .create)
    func add(_ path: String, _ contents: String) throws {
        try addBinary(path, Data(contents.utf8))
    }
    func addBinary(_ path: String, _ bytes: Data) throws {
        try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count)) { offset, size in
            let start = Int(offset)
            return bytes.subdata(in: start..<min(bytes.count, start + size))
        }
    }
    try add("mimetype", "application/epub+zip")
    try add("META-INF/container.xml", """
    <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
      <rootfiles><rootfile full-path="OPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
    </container>
    """)
    try add("OPS/content.opf", """
    <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
      <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        <dc:title>\(plain ? "原生小说验收" : "书库样书")</dc:title><dc:creator>海岸邮局</dc:creator><dc:language>zh</dc:language>
        <dc:identifier id="uid">urn:uuid:2c9a4ae3-699d-47df-a0bb-614366630348</dc:identifier>
        <meta property="dcterms:modified">2026-12-12T00:00:00Z</meta>
      </metadata>
      <manifest>
        <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        <item id="styles" href="style/book.css" media-type="text/css"/>
        <item id="ornament" href="ornament.png" media-type="image/png"/>
        <item id="b" href="b.xhtml" media-type="application/xhtml+xml"/>
        <item id="a" href="a.xhtml" media-type="application/xhtml+xml"/>
      </manifest>
      <spine><itemref idref="a"/><itemref idref="b"/></spine>
    </package>
    """)
    try add("OPS/nav.xhtml", """
    <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
      <head><title>目录</title></head><body><nav epub:type="toc"><h1>目录</h1><ol>
        <li><a href="a.xhtml">灯塔</a></li><li><a href="b.xhtml">归航</a></li>
      </ol></nav></body>
    </html>
    """)
    if plain {
        try add("OPS/style/book.css", "p { text-indent: 2em; }")
        let rows = (1...600).map { "<p>航行第\($0)天，海风吹动桅杆上的旗子。船长翻开日志，记下清晨的航向。</p>" }.joined()
        for (id, content) in [("a", "第一章 灯塔"), ("b", "第二章 归航" + rows)] {
            try add("OPS/\(id).xhtml", """
            <html xmlns="http://www.w3.org/1999/xhtml">
            <head><title>航行</title><link rel="stylesheet" type="text/css" href="style/book.css"/></head>
            <body><p>灯塔</p>\(content)</body></html>
            """)
        }
        try addBinary("OPS/ornament.png", Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!)
        return
    }
    try add("OPS/style/book.css", """
    #volume { writing-mode: vertical-rl; width: 1.5em; height: 9em; margin: 12vh auto 0;
              font-size: 1.6rem; line-height: 1.5; text-align: center; }
    #banner { display: block; width: 100%; height: auto; margin: 0; }
    h1, h2 { text-align: center; font-size: 1.1rem; margin: 2em 0 0.4em; }
    h2 { color: #ac302e; margin: 0 0 1.8em; }
    p { text-indent: 2em; line-height: 1.7; margin: 0 0 0.5em; }
    """)
    let illustration = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 208)).pngData { context in
        UIColor(red: 0.39, green: 0.59, blue: 0.67, alpha: 1).setFill()
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 208))
        UIColor.systemYellow.setFill()
        context.cgContext.fillEllipse(in: CGRect(x: 435, y: 84, width: 84, height: 84))
        UIColor(red: 0.12, green: 0.29, blue: 0.38, alpha: 1).setFill()
        context.fill(CGRect(x: 0, y: 140, width: 640, height: 68))
        UIImage(systemName: "sailboat.fill")?.withTintColor(.white, renderingMode: .alwaysOriginal)
            .draw(in: CGRect(x: 128, y: 44, width: 120, height: 120))
    }
    try addBinary("OPS/ornament.png", illustration)
    let volume = "<h1 id='volume'>第一卷　灯塔</h1>"
    let log = (1...40).map { day in
        "<p>航行第\(day)天，海风吹动桅杆上的旗子，岸边的灯塔渐渐隐入雾中。船长翻开日志，记下清晨的航向。</p>"
    }.joined(separator: "\n")
    let chapter = """
    <img id="banner" src="ornament.png" alt="归航的帆船"/>
    <h1>第一章</h1><h2 id="subtitle">归航</h2>
    <p id="intro">传来一声悠长的汽笛。码头上，等候许久的人们纷纷望向了海面。</p>
    <p>黄昏，海岬上的灯亮了。</p>
    \(log)
    """
    for (id, name, body) in [("a", "灯塔", volume), ("b", "归航", chapter)] {
        try add("OPS/\(id).xhtml", """
        <html xmlns="http://www.w3.org/1999/xhtml" xml:lang="zh">
          <head><title>\(name)</title><link rel="stylesheet" type="text/css" href="style/book.css"/></head>
          <body>\(body)</body>
        </html>
        """)
    }
}

/// Check the rendered chapter, including the external stylesheet and the decoded image.
let ebookLayoutProbe = """
(() => {
    const volume = document.getElementById("volume");
    if (volume) {
        const box = volume.getBoundingClientRect();
        const mode = getComputedStyle(volume).writingMode;
        return mode === "vertical-rl" && box.height > box.width && box.width > 0
            ? "vertical" : "volume writing mode " + mode;
    }
    const banner = document.getElementById("banner");
    const subtitle = document.getElementById("subtitle");
    const intro = document.getElementById("intro");
    if (!banner || !subtitle || !intro || !banner.complete || !banner.naturalWidth) return "pending";
    const image = banner.getBoundingClientRect();
    const column = intro.getBoundingClientRect();
    if (image.height <= 0 || column.width < innerWidth * 0.65 || Math.abs(image.width - column.width) > 2 ||
        Math.abs(image.left - column.left) > 2 || Math.abs(image.width / image.height - 640 / 208) > 0.05)
        return "banner " + image.width + "x" + image.height + ", column " + column.width;
    const heading = getComputedStyle(subtitle);
    if (heading.color !== "rgb(172, 48, 46)" || heading.textAlign !== "center")
        return "subtitle " + heading.color + " " + heading.textAlign;
    const body = getComputedStyle(intro);
    if (!(Math.abs(parseFloat(body.textIndent) - 2 * parseFloat(body.fontSize)) < 1))
        return "indent " + body.textIndent + ", font " + body.fontSize;
    return "illustrated";
})()
"""

/// Generated, private simulator fixture. It is not compiled into device IPAs.
@MainActor private enum ReaderUICheck {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("--page-curl-check") }
    static var pdf: Bool { ProcessInfo.processInfo.arguments.contains("--page-curl-pdf") }
    static var enhancement: Bool { ProcessInfo.processInfo.arguments.contains("--enhancement-check") }
    static var defaultStrip: Bool { ProcessInfo.processInfo.arguments.contains("--default-strip-check") }
    static var pdfDisplayBudget: Bool { ProcessInfo.processInfo.arguments.contains("--strip-pdf-budget-check") }
    static var smoothingCheck: Bool { ProcessInfo.processInfo.arguments.contains("--smoothing-check") }
    static var storage: Bool { ProcessInfo.processInfo.arguments.contains("--storage-check") }
    static var management: Bool { ProcessInfo.processInfo.arguments.contains("--management-check") }
    static var nativeCheck: Bool { ProcessInfo.processInfo.arguments.contains("--native-check") }
    static var reverseStrip: Bool { ProcessInfo.processInfo.arguments.contains("--reverse-strip-check") }
    static var stripChapters: Bool { ProcessInfo.processInfo.arguments.contains("--strip-chapters-check") }
    static var volumeContents: Bool { ProcessInfo.processInfo.arguments.contains("--volume-contents-check") }
    static var name: String {
        if ProcessInfo.processInfo.arguments.contains("--resolution-second-title") { return "漫画全局设置检查" }
        if nativeCheck { return "原画检查.cbz" }
        if reverseStrip { return "双向分卷检查" }
        if stripChapters { return "连续分卷检查" }
        if volumeContents { return "章节目录检查" }
        if pdfDisplayBudget { return "高清卷轴检查.pdf" }
        return smoothingCheck ? (pdf ? "平滑PDF检查.pdf" : "平滑检查") : storage ? "存储管理检查" : defaultStrip ? "默认卷轴检查" : enhancement ? (pdf ? "增强PDF检查.pdf" : "增强检查") : management ? "管理检查" : pdf ? "卷页PDF检查.pdf" : "卷页检查"
    }

    static func seedInboxPDF(_ filename: String) throws {
        let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
        let page = CGRect(x: 0, y: 0, width: 320, height: 480)
        try UIGraphicsPDFRenderer(bounds: page).writePDF(to: documents.appending(path: filename)) { context in
            context.beginPage()
            UIColor.gray.setFill()
            context.fill(page)
        }
    }

    static func seed() throws {
        let files = FileManager.default
        let documents = try files.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let root = documents.appending(path: "漫画", directoryHint: .isDirectory)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let target = root.appending(path: name)
        if nativeCheck {
            guard !files.fileExists(atPath: target.path) else { return }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            format.preferredRange = .standard
            let size = CGSize(width: 6400, height: 10160)
            let fixture = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
                UIColor.white.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                UIColor.systemIndigo.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: 1200))
                for row in 0..<16 {
                    let y = CGFloat(1300 + row * 550)
                    "原画分块  6400 × 10160  第\(row + 1)行".draw(at: CGPoint(x: 450, y: y),
                        withAttributes: [.font: UIFont.systemFont(ofSize: 268), .foregroundColor: UIColor.black])
                    UIColor.darkGray.setFill()
                    for n in 0..<600 {
                        ctx.fill(CGRect(x: CGFloat(500 + n * 9), y: y + 350, width: 3, height: 80))
                    }
                }
            }
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let image = fixture.cgImage?.copy(colorSpace: space),
                  let bytes = UIImage(cgImage: image).jpegData(compressionQuality: 0.95) else {
                throw ComicError.invalidImage
            }
            let zip = try ZIPFoundation.Archive(url: target, accessMode: .create)
            for page in ["001.jpg", "002.jpg", "003.jpg"] {
                try zip.addEntry(with: page, type: .file, uncompressedSize: Int64(bytes.count),
                                 compressionMethod: .none) { offset, count in
                    bytes.subdata(in: Int(offset)..<(Int(offset) + count))
                }
            }
            return
        }
        if stripChapters || reverseStrip {
            let names = reverseStrip ? ["第197话 远行", "第198话 归港", "第199话 海风"]
                                     : ["第073话 远行", "第074话 归港", "第075话 海风"]
            for (index, title) in names.enumerated() {
                let volume = reverseStrip ? (index == 0 ? "CBZ 第101-197话" : "CBZ 第198-200话")
                                          : (index == 0 ? "CBZ 第001-073话" : "CBZ 第074-100话")
                let folder = target.appending(path: volume, directoryHint: .isDirectory)
                    .appending(path: title, directoryHint: .isDirectory)
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
                let size = CGSize(width: 360, height: 720)
                let data = UIGraphicsImageRenderer(size: size).pngData { context in
                    [UIColor.systemIndigo, UIColor.systemTeal, UIColor.systemOrange][index].setFill()
                    context.fill(CGRect(origin: .zero, size: size))
                    title.draw(at: CGPoint(x: 34, y: 90),
                        withAttributes: [.font: UIFont.boldSystemFont(ofSize: 42), .foregroundColor: UIColor.white])
                }
                if reverseStrip && index == 0 {
                    for page in 101...108 { try data.write(to: folder.appending(path: "\(page).png"), options: .atomic) }
                }
                try data.write(to: folder.appending(path: String(index + (reverseStrip ? 197 : 73)) + ".png"), options: .atomic)
            }
            return
        }
        if volumeContents {
            // Sixteen local files cross the twelve-row boundary. A high-contrast
            // backdrop makes accidental transparency apparent in both themes.
            let folder = root.appending(path: name, directoryHint: .isDirectory)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let page = CGRect(x: 0, y: 0, width: 320, height: 480)
            let pdf = UIGraphicsPDFRenderer(bounds: page).pdfData { context in
                for _ in 1...2 {
                    context.beginPage()
                    for row in 0..<6 {
                        (row.isMultiple(of: 2) ? UIColor.systemIndigo : UIColor.systemOrange).setFill()
                        context.fill(CGRect(x: 8, y: CGFloat(row * 80 + 4), width: 304, height: 72))
                    }
                }
            }
            // Give each volume a separate destination and check the fixture before indexing.
            for i in 0..<16 {
                let start = i * 50 + 1
                let filename = String(format: "%03d-%03d.pdf", Int32(start), Int32(start + 49))
                let file = folder.appending(path: filename, directoryHint: .notDirectory)
                try pdf.write(to: file, options: .atomic)
                guard files.fileExists(atPath: file.path) else { throw ComicError.missingFile }
            }
            return
        }
        if files.fileExists(atPath: target.path) { return }
        if pdfDisplayBudget {
            let size = CGSize(width: 3200, height: 5080)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                UIColor.black.setFill()
                context.fill(CGRect(x: 200, y: 400, width: 2400, height: 120))
                context.fill(CGRect(x: 200, y: 4200, width: 1800, height: 120))
            }
            let page = CGRect(x: 0, y: 0, width: 800, height: 1270)
            try UIGraphicsPDFRenderer(bounds: page).writePDF(to: target) { context in
                for _ in 0..<3 { context.beginPage(); image.draw(in: page) }
            }
            return
        }
        if smoothingCheck {
            let width = 160, height = 240
            var bytes = Data(count: width * height * 4)
            for y in 0..<height { for x in 0..<width {
                let offset = (y * width + x) * 4
                let value: UInt8 = x == 80 ? 0 : UInt8(185 + ((x * 73 + y * 31) % 17))
                for c in 0..<3 { bytes[offset + c] = value };bytes[offset + 3] = 255
            }}
            let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue).union(.byteOrder32Big),
                provider: CGDataProvider(data: bytes as CFData)!, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
            let picture = UIImage(cgImage: image)
            if pdf {
                let bounds = CGRect(x: 0, y: 0, width: width, height: height)
                try UIGraphicsPDFRenderer(bounds: bounds).writePDF(to: target) { context in
                    for _ in 0..<3 { context.beginPage();picture.draw(in: bounds) }
                }
            } else {
                try files.createDirectory(at: target, withIntermediateDirectories: false)
                for page in 1...8 { try picture.pngData()!.write(to: target.appending(path: String(format: "%03d.png", page))) }
            }
            return
        }
        let size = enhancement ? (pdf ? CGSize(width: 25, height: 900) : CGSize(width: 120, height: 180)) : CGSize(width: 600, height: 900)
        func draw(_ number: Int) {
            UIColor(white: 0.96, alpha: 1).setFill()
            UIBezierPath(rect: CGRect(origin: .zero, size: size)).fill()
            if enhancement {
                UIColor.darkGray.setFill()
                UIBezierPath(rect: CGRect(x: size.width / 3, y: size.height / 5, width: size.width / 3, height: size.height / 2)).fill()
                return
            }
            let title = "第 \(number) 页"
            title.draw(at: CGPoint(x: 90, y: 90), withAttributes: [.font: UIFont.systemFont(ofSize: 58, weight: .bold), .foregroundColor: UIColor.black])
            for row in 0..<5 {
                UIColor(white: 0.85 - CGFloat(row) * 0.06, alpha: 1).setFill()
                UIBezierPath(roundedRect: CGRect(x: 60, y: 220 + CGFloat(row) * 110, width: 480, height: 85), cornerRadius: 8).fill()
            }
        }
        if pdf {
            let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: size))
            try renderer.writePDF(to: target) { context in
                for page in 1...3 { context.beginPage(); draw(page) }
            }
        } else {
            try files.createDirectory(at: target, withIntermediateDirectories: false)
            for page in 1...8 {
                let format = UIGraphicsImageRendererFormat()
                if enhancement { format.scale = 1 }
                let data = UIGraphicsImageRenderer(size: size, format: format).pngData { _ in draw(page) }
                try data.write(to: target.appending(path: String(format: "%03d.png", page)))
            }
        }
    }
}
#endif
