import SwiftUI
import SwiftData
import CryptoKit

struct RemoteRoute: Codable, Hashable {
    let sourceID: UUID
    let url: URL
    let title: String
}

struct SourcesScreen: View {
    @Environment(DAVSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @State private var editor: SourceEditorRequest?
    @State private var removing: DAVSource?
    @State private var failure: String?
    @State private var downloads: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                MenuGroup {
                    NavigationLink { WirelessTransferView() } label: { MenuRow("WiFi 传书", "wifi") }
                        .accessibilityIdentifier("sources.wifi")
                }
                MenuGroup {
                    NavigationLink { DownloadList() } label: { MenuRow("我的下载", "arrow.down.circle") }
                        .accessibilityIdentifier("sources.downloads")
                    if let downloads {
                        MenuSeparator()
                        NavigationLink(value: LocalRoute.folder(downloads)) { MenuRow("已入库的旧版漫画下载", "books.vertical") }
                    }
                }
                if !settings.sources.isEmpty {
                    MenuGroup("已保存") {
                        ForEach(settings.sources) { source in
                            NavigationLink(value: RemoteRoute(sourceID: source.id, url: source.root, title: source.name)) {
                                MenuRow(source.name) {
                                    Text("DAV").font(.caption.italic()).underline()
                                }
                                .accessibilityHint(source.root.host() ?? "WebDAV")
                            }
                            .contextMenu {
                                Button("编辑连接", systemImage: "pencil") { editor = SourceEditorRequest(source: source) }
                                Button("移除连接", systemImage: "minus.circle", role: .destructive) { removing = source }
                            }
                            if settings.sources.last?.id != source.id { MenuSeparator() }
                        }
                    }
                }
                if !settings.pins.isEmpty {
                    MenuGroup("常用下载目录") {
                        ForEach(settings.pins, id: \.self) { route in
                            NavigationLink(value: route) { MenuRow(route.title, "pin") }
                        }
                    }
                }
                MenuGroup("添加连接") {
                    Button { editor = SourceEditorRequest(source: nil) } label: {
                        MenuRow("WebDAV", "plus.circle", detail: "访问 WebDAV 存储空间")
                    }
                    .accessibilityLabel("添加 WebDAV")
                }
                if let failure { Text(failure).font(.footnote).foregroundStyle(.red) }
            }
            .frame(maxWidth: 680).padding(20).frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("网盘和连接")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: reloadDownloads)
        .onChange(of: library.revision) { _, _ in reloadDownloads() }
        .sheet(item: $editor) { request in
            SourceEditor(existing: request.source)
        }
        .alert("移除 WebDAV 连接？", isPresented: Binding(get: { removing != nil }, set: {
            if !$0 { removing = nil }
        })) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                do { if let removing { try settings.delete(removing) } }
                catch { failure = error.localizedDescription }
            }
        } message: { Text("已下载的文件保留在本机。") }
    }

    private func reloadDownloads() {
        do { downloads = try library.remoteEntry("folder|webdav-offline")?.id }
        catch { failure = error.localizedDescription }
    }
}

private struct SourceEditorRequest: Identifiable {
    let id = UUID()
    let source: DAVSource?
}

private struct SourceEditor: View {
    @Environment(DAVSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    let existing: DAVSource?
    @State private var name = ""
    @State private var address = ""
    @State private var transport = DAVTransport.https
    @State private var path = ""
    @State private var port = ""
    @State private var username = ""
    @State private var password = ""
    @State private var testing = false
    @State private var error: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent {
                        TextField("我的 WebDAV", text: $name)
                            .multilineTextAlignment(.trailing)
                    } label: { Text("名称") }
                    Picker("协议", selection: $transport) {
                        ForEach(DAVTransport.allCases, id: \.self) { value in
                            Text(value.rawValue.uppercased()).tag(value)
                        }
                    }
                    LabeledContent {
                        TextField("服务器地址", text: $address, prompt: Text("192.168.1.20"))
                            .keyboardType(.URL).textContentType(.URL)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                    } label: { Text("地址") }
                } header: {
                    Text("连接")
                } footer: {
                    Text("也可以粘贴完整地址，例如 http://192.168.1.20:5244/dav/。")
                }
                Section("认证") {
                    TextField("账号", text: $username)
                        .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("密码或应用专用密码", text: $password).textContentType(.password)
                }
                Section {
                    LabeledContent {
                        TextField("路径", text: $path, prompt: Text("/"))
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                    } label: { Text("路径") }
                    LabeledContent {
                        TextField("端口", text: $port, prompt: Text(String(transport.port)))
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    } label: { Text("端口") }
                } header: {
                    Text("路径与端口")
                } footer: {
                    Text("填写后会使用这里的路径和端口。HTTP 适用于局域网，外网使用 HTTPS。")
                }
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
                }
                if testing { ProgressView("正在连接…") }
            }
            .disabled(testing)
            .navigationTitle(existing == nil ? "添加 WebDAV" : "编辑 WebDAV")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { task?.cancel(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("连接并保存", action: connect).disabled(testing || address.isEmpty)
                }
            }
        }
        .onAppear {
            if let existing, let parts = URLComponents(url: existing.root, resolvingAgainstBaseURL: false) {
                name = existing.name
                address = parts.host ?? existing.root.absoluteString
                transport = DAVTransport(rawValue: parts.scheme?.lowercased() ?? "") ?? .https
                path = parts.percentEncodedPath == "/" ? "" : parts.percentEncodedPath
                port = parts.port.map { String($0) } ?? ""
                username = existing.username
                password = settings.password(existing)
            }
        }
        .onDisappear { task?.cancel() }
    }

    private func connect() {
        testing = true
        error = nil
        task = Task {
            defer { testing = false }
            do {
                let url = try DAVAddress.root(address, transport: transport, path: path, port: port)
                let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
                let source = DAVSource(id: existing?.id ?? UUID(), name: label.isEmpty ? (url.host() ?? "WebDAV") : label,
                                       root: url, username: username)
                let password = password
                _ = try await DAVClient(source: source, password: password).listing(url)
                try Task.checkCancellation()
                try settings.save(source, password: password)
                dismiss()
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct DAVDirectory: View {
    @Environment(DAVSettings.self) private var settings
    @Environment(DownloadCenter.self) private var center
    let route: RemoteRoute
    let connections: () -> Void
    let home: () -> Void
    let didDrag: (CGSize) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var selecting = false
    @State private var filter = DAVDownloadFilter.all
    @State private var sort = DAVDirectorySort.name
    @State private var descending = false
    @State private var statusUnavailable = false
    @State private var entries: [DAVItem] = []
    @State private var downloaded = Set<URL>()
    @State private var selected = Set<URL>()
    @State private var loading = true
    @State private var problem: String?
    @State private var query = ""
    @State private var recursive = false
    @State private var nested: [DAVItem] = []
    @State private var cursor: DAVSearchCursor?
    @State private var scanning = false
    @State private var scanID = UUID()
    private var search: DownloadSearch { DownloadSearch(query) }

    var body: some View {
        let match = search
        let matches = match.key.isEmpty ? entries : entries.filter { match.matches($0.name) } + nested
        let filtered = matches.filter { filter.includes($0, completed: downloaded) }
        let results = sort == .name && !descending && nested.isEmpty ? filtered : sort.ordered(filtered, descending: descending)
        let files = results.filter { !$0.folder }
        let pending = DAVPendingDownloads(center.jobs.filter { $0.client.source.id == route.sourceID }.map(\.item))
        let available = files.filter { !pending.contains($0) }
        let ids = Set(available.map(\.url))
        let missing = ids.subtracting(downloaded)
        let partial = scanning || cursor?.hasMore == true || (cursor?.skipped ?? 0) > 0
        let title = selecting ? (selected.isEmpty ? "选择项目" : "已选 \(selected.count) 项") : route.title
        List {
            if statusUnavailable {
                Label("下载状态读取失败，请下拉刷新", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if filter != .all {
                Button { filter = .all } label: {
                    Label(filter.rawValue, systemImage: "xmark.circle.fill").font(.subheadline)
                }.accessibilityLabel("清除下载状态筛选")
            }
            if !match.key.isEmpty {
                Picker("搜索范围", selection: $recursive) {
                    Text("当前目录").tag(false)
                    Text("包含子目录").tag(true)
                }.pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            }
            if loading { ProgressView("正在读取目录…") }
            else if let problem {
                Text(problem)
                Button("重试") { Task { await load() } }
            } else if results.isEmpty && !scanning && cursor?.hasMore != true && (cursor?.skipped ?? 0) == 0 {
                if filter != .all {
                    ContentUnavailableView("没有" + filter.rawValue + "的文件", systemImage: "line.3.horizontal.decrease.circle")
                } else if match.key.isEmpty { ContentUnavailableView("此目录为空", systemImage: "folder") }
                else { ContentUnavailableView.search(text: match.term) }
            } else {
                ForEach(results) { item in directoryRow(item, queued: pending.contains(item)) }
            }
            if let cursor, recursive, !match.key.isEmpty {
                if cursor.skipped > 0 {
                    Label("\(cursor.skipped) 个子目录未能搜索，结果可能不完整", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if scanning {
                    HStack { ProgressView(); Text("已搜索 \(cursor.scanned) 个子目录") }
                } else if cursor.hasMore {
                    Button("继续搜索子目录") { scanning = true; scanID = UUID() }
                }
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索文件或文件夹")
        .onChange(of: search) { _, value in
            if value.key.isEmpty { recursive = false }
            restartSearch()
        }
        .onChange(of: filter) { _, _ in finishSelection() }
        .onChange(of: ids) { _, valid in selected.formIntersection(valid) }
        .onChange(of: recursive) { _, _ in restartSearch() }
        .task(id: scanID) { await scan() }
        .listStyle(.insetGrouped)
        .frame(maxWidth: 900)
        .frame(maxWidth: .infinity)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .tabBar)
        .simultaneousGesture(DragGesture(minimumDistance: 32).onEnded { value in
            didDrag(value.translation)
        })
        .toolbar {
            ToolbarItem(placement: .principal) {
                Menu {
                    Button("回到书库首页", systemImage: "house", action: home)
                    Button("回到网盘和连接", systemImage: "externaldrive", action: connections)
                    Divider()
                    pinButton(route)
                } label: {
                    HStack(spacing: 4) {
                        Text(title)
                            .font(.headline).lineLimit(1)
                        Image(systemName: "chevron.down.circle.fill").font(.caption).foregroundStyle(.secondary)
                    }.foregroundStyle(.primary)
                }.accessibilityIdentifier("dav.location")
            }
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(selected == ids && !ids.isEmpty ? "取消全选" : (partial ? "全选已加载" : "全选")) {
                        selected = selected == ids ? [] : ids
                    }.disabled(ids.isEmpty).accessibilityIdentifier("dav.selectAll")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if selecting {
                    Button(action: finishSelection) { Image(systemName: "checkmark") }
                        .buttonStyle(.borderedProminent).buttonBorderShape(.circle).tint(.blue)
                        .accessibilityLabel("完成").accessibilityIdentifier("dav.done")
                } else {
                    options(missing: missing, partial: partial)
                }
            }
        }
        .navigationBarBackButtonHidden(selecting)
        .safeAreaInset(edge: .bottom) {
            if !selected.isEmpty || !center.jobs.isEmpty || showDownloads || !downloaded.isEmpty {
                HStack(spacing: 0) {
                    if !selected.isEmpty {
                        Button(action: finishSelection) { DownloadAction("取消", "xmark") }
                        Button { download(available.filter { selected.contains($0.url) }) } label: {
                            DownloadAction("下载", "arrow.down.to.line")
                        }.accessibilityIdentifier("dav.download")
                    }
                    NavigationLink { DownloadList(fromDirectory: true) } label: {
                        DownloadAction("我的下载", "arrow.down.circle")
                    }.accessibilityIdentifier("dav.downloads")
                }
                .tint(.primary).padding(.vertical, 4)
                .frame(maxWidth: 620)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                .padding(.horizontal, 12).padding(.bottom, 6)
            }
        }
        .task(id: route) { if loading { await load() } else { refreshDownloads() } }
        .refreshable { await load() }
        .onChange(of: center.revision) { _, _ in refreshDownloads() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshDownloads() }
        }
    }

    private func finishSelection() {
        selecting = false
        selected.removeAll()
    }

    private func options(missing: Set<URL>, partial: Bool) -> some View {
        Menu {
            Button("选择", systemImage: "checkmark.circle") { selecting = true }
                .accessibilityIdentifier("dav.select")
            Button(partial ? "选择已加载的未下载文件" : "选择全部未下载", systemImage: "arrow.down.circle") {
                selected = missing
                selecting = true
            }.disabled(missing.isEmpty || statusUnavailable).accessibilityIdentifier("dav.selectMissing")
            Section("下载状态") {
                ForEach(DAVDownloadFilter.allCases, id: \.self) { option in
                    Button { filter = option } label: {
                        if filter == option { Label(option.rawValue, systemImage: "checkmark") }
                        else { Text(option.rawValue) }
                    }.disabled(statusUnavailable && option != .all)
                    .accessibilityIdentifier("dav.filter." + option.rawValue)
                }
            }
            Section("排序方式") {
                ForEach(DAVDirectorySort.allCases, id: \.self) { field in
                    Button {
                        descending = sort == field ? !descending : field != .name
                        sort = field
                    } label: {
                        if sort == field {
                            Label(field.rawValue, systemImage: descending ? "arrow.down" : "arrow.up")
                        } else { Text(field.rawValue) }
                    }.accessibilityIdentifier("dav.sort." + field.rawValue)
                }
            }
        } label: {
            Image(systemName: "ellipsis").frame(minWidth: 28, minHeight: 28)
        }.menuOrder(.fixed).accessibilityLabel("目录选项").accessibilityIdentifier("dav.options")
    }

    @ViewBuilder private func directoryRow(_ item: DAVItem, queued: Bool) -> some View {
        if item.folder {
            NavigationLink(value: RemoteRoute(sourceID: route.sourceID, url: item.url, title: item.name)) {
                HStack(spacing: 12) {
                    Image(systemName: "folder.fill").font(.largeTitle)
                        .foregroundStyle(Color.blue.gradient)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name).lineLimit(2)
                        relativeFolder(item)
                    }
                    downloadedLabel(item)
                }.frame(minHeight: 44)
            }
            .accessibilityValue(downloaded.contains(item.url) ? "已下载" : "")
            .contextMenu {
                Button("下载文件夹中的支持文件", systemImage: "arrow.down.to.line") { download([item]) }
                pinButton(RemoteRoute(sourceID: route.sourceID, url: item.url, title: item.name))
            }
        } else {
            Button { toggle(item) } label: {
                HStack(spacing: 12) {
                    if selecting { SelectionCircle(checked: selected.contains(item.url)) }
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.url.deletingPathExtension().lastPathComponent).lineLimit(2)
                        relativeFolder(item)
                        HStack(spacing: 5) {
                            Text(item.url.pathExtension.lowercased()).foregroundStyle(.blue)
                            if let bytes = item.bytes { Text(downloadSize(bytes)) }
                            if let date = item.modified {
                                Text(date, format: .dateTime.year().month(.defaultDigits).day())
                            }
                            if queued { Text("已在任务列表").foregroundStyle(.secondary) }
                            else { downloadedLabel(item) }
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(queued).accessibilityIdentifier("dav.file." + item.name)
            .accessibilityValue(downloaded.contains(item.url) ? "已下载" : "")
            .accessibilityAddTraits(selected.contains(item.url) ? .isSelected : [])
        }
    }

    @ViewBuilder private func downloadedLabel(_ item: DAVItem) -> some View {
        if downloaded.contains(item.url) {
            Text("已下载").font(.caption.weight(.medium)).foregroundStyle(.green)
                .fixedSize().accessibilityHidden(true)
        }
    }

    private func refreshDownloads() {
        guard let source = settings.sources.first(where: { $0.id == route.sourceID }) else {
            downloaded = []
            return
        }
        do {
            downloaded = try center.downloaded(in: entries, source: source, directory: route.url)
            statusUnavailable = false
        } catch {
            statusUnavailable = true
            filter = .all
            finishSelection()
            return
        }
        markNested(nested, source: source)
    }

    private func markNested(_ results: [DAVItem], source: DAVSource) {
        // A folder download covers its descendants, so check their own ancestors.
        for (parent, children) in Dictionary(grouping: results, by: { $0.url.deletingLastPathComponent() }) {
            if let marked = try? center.downloaded(in: children, source: source, directory: parent) {
                downloaded.formUnion(marked)
            } else {
                statusUnavailable = true
                filter = .all
                finishSelection()
                return
            }
        }
    }

    @ViewBuilder private func relativeFolder(_ item: DAVItem) -> some View {
        if recursive && !search.key.isEmpty {
            let parts = item.url.deletingLastPathComponent().pathComponents.dropFirst(route.url.pathComponents.count)
            if !parts.isEmpty {
                Text(parts.joined(separator: " / ")).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
            }
        }
    }

    private func restartSearch() {
        finishSelection()
        downloaded.subtract(nested.map(\.url))
        nested.removeAll()
        cursor = recursive && !search.key.isEmpty ? DAVSearchCursor(root: route.url, entries: entries) : nil
        scanning = cursor?.hasMore == true
        scanID = UUID()
    }

    private func scan() async {
        guard scanning, var progress = cursor else { return }
        let token = scanID, match = search
        defer { if token == scanID && !Task.isCancelled { scanning = false } }
        do {
            if progress.scanned == 0 { try await Task.sleep(for: .milliseconds(300)) }
            let dav = try client()
            // Present matches after each directory, stop at a screenful or
            // twelve requests. Further pages require an explicit continuation.
            let start = nested.count
            for _ in 0..<12 {
                try Task.checkCancellation()
                guard token == scanID, progress.hasMore, nested.count - start < 24 else { break }
                let found = try await progress.next(matching: match) { try await dav.listing($0) }
                try Task.checkCancellation()
                guard token == scanID else { return }
                cursor = progress
                nested.append(contentsOf: found)
                markNested(found, source: dav.source)
            }
        } catch {
            if token == scanID && !Task.isCancelled { problem = error.localizedDescription }
        }
    }

    @State private var showDownloads = false

    private func pinButton(_ directory: RemoteRoute) -> some View {
        Button(settings.isPinned(directory) ? "取消固定" : "固定下载目录",
               systemImage: settings.isPinned(directory) ? "pin.slash" : "pin") {
            settings.togglePinned(directory)
        }
    }

    private func toggle(_ item: DAVItem) {
        selecting = true
        if !selected.insert(item.url).inserted { selected.remove(item.url) }
    }

    private func client() throws -> DAVClient {
        guard let source = settings.sources.first(where: { $0.id == route.sourceID }),
              DAVAddress.permits(route.url, under: source.root) else {
            throw ComicError.remote("连接已变更，请重新选择下载目录。")
        }
        return DAVClient(source: source, password: settings.password(source))
    }

    private func load() async {
        loading = true
        problem = nil
        defer { loading = Task.isCancelled }
        do {
            let page = try await client().listing(route.url)
            try Task.checkCancellation()
            entries = page
            restartSearch()
            refreshDownloads()
        } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }

    private func download(_ items: [DAVItem]) {
        do {
            center.download(items, client: try client())
            showDownloads = true
            finishSelection()
        } catch { problem = error.localizedDescription }
    }
}

// Keep downloads outside Documents. The automatic comic indexer watches Documents.
@Model
final class DownloadRecord {
    @Attribute(.unique) var id: String
    var created: Date
    var name: String
    var folder: Bool
    var count: Int
    var destinations: String
    var imported: String = ""
    var byteCount: Int64?
    var remoteScope: String = ""
    var remotePath: String = ""
    var remoteModified: Date?

    static func scope(_ source: DAVSource) -> String {
        // Do not persist account details or server addresses in the download database.
        let identity = [source.id.uuidString, source.root.absoluteString, source.username].joined(separator: "\0")
        return Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
    }

    // An empty key marks a pre-upgrade record until the first kind sort.
    var kindKey: String = ""
    var searchName: String = ""

    static func kind(name: String, folder: Bool) -> String {
        if folder { return "文件夹" }
        let ext = (name as NSString).pathExtension.uppercased()
        return ext.isEmpty ? "文件" : ext
    }

    var isDanmakuCandidate: Bool {
        !folder && UUID(uuidString: id) != nil && validFileName(name) &&
            ["json", "zip"].contains((name as NSString).pathExtension.lowercased())
    }

    var dedicatedDanmaku: Bool {
        isDanmakuCandidate && (name.lowercased().hasSuffix(".json") || name.lowercased().hasSuffix(".弹幕.zip"))
    }

    func supports(_ target: ImportTarget) -> Bool {
        folder ? destinations.contains(target.rawValue) : ImportTarget.destinations(name).contains(target)
    }

    init(item: DAVItem, contents: DownloadContents, id: String, source: DAVSource) {
        remoteScope = Self.scope(source)
        remotePath = item.url.standardized.path
        remoteModified = item.modified
        self.id = id
        created = Date()
        name = item.name
        folder = item.folder
        count = contents.count
        byteCount = contents.bytes
        kindKey = Self.kind(name: item.name, folder: item.folder)
        searchName = DownloadSearch.normalize(item.name)
        destinations = ImportTarget.allCases.filter { contents.targets.contains($0) }.map(\.rawValue).joined(separator: "、")
    }
    var directory: URL { Self.root.appendingPathComponent(id, isDirectory: true) }
    var file: URL { directory.appendingPathComponent(name, isDirectory: folder) }
    static var root: URL { URL.applicationSupportDirectory.appending(path: "DownloadInbox", directoryHint: .isDirectory) }
}

// Each entry owns its transfer, including all children of a selected directory.
// Selection IDs remain stable when a completed download moves to SwiftData.
@MainActor @Observable
final class DAVJob: Identifiable {
    let id = UUID().uuidString
    let item: DAVItem
    let client: DAVClient
    var control = DAVTransferControl()
    var worker: Task<Void, Never>?
    var wantsRun = true
    var failure: String?
    var running: Bool { worker != nil && !control.paused }

    init(item: DAVItem, client: DAVClient) {
        self.item = item
        self.client = client
    }
}

private enum DownloadSort: String, CaseIterable {
    case created = "下载顺序", name = "名称", kind = "种类", size = "大小"

    var defaultDescending: Bool { self == .created || self == .size }

    func descriptors(descending: Bool) -> [SortDescriptor<DownloadRecord>] {
        let order: SortOrder = descending ? .reverse : .forward
        let name = SortDescriptor(\DownloadRecord.name, comparator: .localizedStandard, order: order)
        let id = SortDescriptor(\DownloadRecord.id)
        switch self {
        case .created: return [SortDescriptor(\DownloadRecord.created, order: order), id]
        case .name: return [name, id]
        case .kind: return [SortDescriptor(\DownloadRecord.kindKey, order: order), name, id]
        case .size: return [SortDescriptor(\DownloadRecord.byteCount, order: order), name, id]
        }
    }
}

private enum DownloadFilter: String, CaseIterable {
    case all = "全部", imported = "已导入", unimported = "未导入"

    func predicate(matching search: DownloadSearch) -> Predicate<DownloadRecord>? {
        let term = search.key
        if !term.isEmpty {
            switch self {
            case .all: return #Predicate<DownloadRecord> { $0.searchName.contains(term) }
            case .imported: return #Predicate<DownloadRecord> { $0.imported != "" && $0.searchName.contains(term) }
            case .unimported: return #Predicate<DownloadRecord> { $0.imported == "" && $0.searchName.contains(term) }
            }
        }
        switch self {
        case .all: return nil
        case .imported: return #Predicate<DownloadRecord> { $0.imported != "" }
        case .unimported: return #Predicate<DownloadRecord> { $0.imported == "" }
        }
    }
}

@Observable @MainActor
final class DownloadCenter {
    private var db: ModelContext?
    private(set) var revision = 0
    private var work: Task<Void, Never>?
    private(set) var jobs: [DAVJob] = []

    func stop() {
        work?.cancel()
    }

    var message: String?
    var busy: Bool { work != nil }

    private func database() throws -> ModelContext {
        if let db { return db }
        let root = DownloadRecord.root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = ModelConfiguration("Downloads", url: root.appending(path: "Catalog.store"), cloudKitDatabase: .none)
        let container = try ModelContainer(for: DownloadRecord.self, configurations: config)
        let context = ModelContext(container)
        context.autosaveEnabled = false
        db = context
        return context
    }

    func downloaded(in entries: [DAVItem], source: DAVSource, directory: URL) throws -> Set<URL> {
        guard !entries.isEmpty else { return [] }
        let scope = DownloadRecord.scope(source)
        var ancestors: [String] = []
        var parent = directory.standardized
        // DownloadContents.stage permits up to 24 levels in a folder transfer.
        while ancestors.count < 24, parent.path != source.root.standardized.path, parent.path != "/" {
            ancestors.append(parent.path)
            parent.deleteLastPathComponent()
        }
        // One DAV listing is bounded to 500 children. Query only matching local
        // entries in small batches, including any downloaded ancestor directory.
        let paths = entries.map { $0.url.standardized.path } + ancestors
        let names = entries.filter { !$0.folder && $0.bytes != nil }.map(\.name)
        let byPath = Dictionary(grouping: entries) { $0.url.standardized.path }
        let byName = Dictionary(grouping: entries, by: \.name)
        let context = try database()
        var result = Set<URL>()
        let limit = 48
        // Keep each IN clause under the SQLite parameter limit, even for a full listing.
        for legacy in [false, true] {
            if legacy && names.isEmpty { continue }
            var cursor = ""
            while true {
                let last = cursor
                let predicate: Predicate<DownloadRecord>
                if legacy {
                    predicate = #Predicate { $0.id > last && $0.remoteScope == "" && names.contains($0.name) }
                } else {
                    predicate = #Predicate { $0.id > last && $0.remoteScope == scope && paths.contains($0.remotePath) }
                }
                var request = FetchDescriptor<DownloadRecord>(predicate: predicate, sortBy: [SortDescriptor(\DownloadRecord.id)])
                request.fetchLimit = limit
                let batch = try context.fetch(request)
                for record in batch where UUID(uuidString: record.id) != nil && validFileName(record.name) {
                    let copy = DAVDownloadCopy(remotePath: record.remotePath, local: record.file,
                                               folder: record.folder, modified: record.remoteModified)
                    let candidates: [DAVItem]
                    if legacy { candidates = byName[record.name] ?? [] }
                    else if record.folder && ancestors.contains(record.remotePath) { candidates = entries }
                    else { candidates = byPath[record.remotePath] ?? [] }
                    for item in candidates where !result.contains(item.url) && copy.contains(item) {
                        result.insert(item.url)
                    }
                }
                guard batch.count == limit, let next = batch.last?.id else { break }
                cursor = next
            }
        }
        return result
    }

    fileprivate static let pageSize = 24

    // Upgrade older records independently of the first page. Each saved
    // batch leaves the predicate so an interrupted migration can resume.
    func indexDownloadNames() async throws {
        let context = try database()
        var request = FetchDescriptor<DownloadRecord>(predicate: #Predicate { $0.searchName == "" },
                                                       sortBy: [SortDescriptor(\DownloadRecord.id)])
        request.fetchLimit = 64
        while true {
            try Task.checkCancellation()
            let batch = try context.fetch(request)
            guard !batch.isEmpty else { return }
            for item in batch {
                item.searchName = DownloadSearch.normalize(item.name.isEmpty ? item.id : item.name)
            }
            do { try context.save() }
            catch { context.rollback(); throw error }
            if batch.count < 64 { return }
            await Task.yield()
        }
    }

    private func indexLegacyKinds(_ context: ModelContext) throws {
        var request = FetchDescriptor<DownloadRecord>(predicate: #Predicate { $0.kindKey == "" },
                                                       sortBy: [SortDescriptor(\DownloadRecord.id)])
        let batchSize = 64
        request.fetchLimit = batchSize
        while true {
            let batch = try context.fetch(request)
            guard !batch.isEmpty else { return }
            for item in batch { item.kindKey = DownloadRecord.kind(name: item.name, folder: item.folder) }
            do { try context.save() }
            catch { context.rollback(); throw error }
            if batch.count < batchSize { return }
        }
    }

    fileprivate func page(offset: Int, sort: DownloadSort, descending: Bool,
                          filter: DownloadFilter, search: DownloadSearch) throws -> ([DownloadRecord], Bool) {
        let context = try database()
        if offset == 0 && sort == .kind { try indexLegacyKinds(context) }
        var request = FetchDescriptor<DownloadRecord>(predicate: filter.predicate(matching: search),
                                                       sortBy: sort.descriptors(descending: descending))
        request.fetchOffset = max(0, offset)
        request.fetchLimit = Self.pageSize + 1
        var page = try context.fetch(request)
        let more = page.count > Self.pageSize
        if more { page.removeLast() }
        return (page, more)
    }

    private func save(_ context: ModelContext) throws {
        do { try context.save(); revision &+= 1 }
        catch { context.rollback(); throw error }
    }

    // A running task can become a completed record while its confirmation
    // alert is open, even outside the currently displayed sort window.
    func completedRecord(id: String) throws -> DownloadRecord? {
        var request = FetchDescriptor<DownloadRecord>(predicate: #Predicate { $0.id == id })
        request.fetchLimit = 1
        return try database().fetch(request).first
    }

    func remove(_ record: DownloadRecord) throws {
        guard !busy, UUID(uuidString: record.id) != nil else { throw ComicError.invalidName }
        let context = try database()
        let files = FileManager.default
        let original = record.directory
        let trash = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let exists = files.fileExists(atPath: original.path)
        if exists { try files.moveItem(at: original, to: trash) }
        context.delete(record)
        do { try save(context) }
        catch {
            if exists { try files.moveItem(at: trash, to: original) }
            throw error
        }
        if exists { try? files.removeItem(at: trash) }
    }

    func download(_ items: [DAVItem], client: DAVClient) {
        var queued = Set(jobs.map { $0.client.source.key($0.item.url) })
        for item in items where queued.insert(client.source.key(item.url)).inserted {
            jobs.append(DAVJob(item: item, client: client))
        }
        schedule()
    }

    func pause(_ selection: [DAVJob]) {
        for job in selection where job.failure == nil {
            job.wantsRun = false
            job.control.pause()
        }
        schedule()
    }

    func start(_ selection: [DAVJob]) {
        for job in selection {
            if job.failure != nil {
                job.control = DAVTransferControl()
                job.failure = nil
            }
            job.wantsRun = true
        }
        schedule()
    }

    func cancel(_ ids: Set<String>) {
        for job in jobs where ids.contains(job.id) {
            job.worker?.cancel()
            job.control.resume()
        }
        jobs.removeAll { ids.contains($0.id) }
        schedule()
    }

    private func schedule() {
        var slots = 2 - jobs.filter(\.running).count
        for job in jobs where job.wantsRun && !job.running && job.failure == nil {
            guard slots > 0 else { break }
            slots -= 1
            job.control.resume()
            if job.worker == nil {
                job.worker = Task { await self.run(job) }
            }
        }
    }

    private func run(_ job: DAVJob) async {
        let client = job.client, control = job.control
        defer {
            job.worker = nil
            schedule()
        }
        do {
            try await control.checkpoint()
            let contents = try await DownloadContents.stage(job.item, under: client.source.root,
                temporary: FileManager.default.temporaryDirectory, allowOtherFile: true,
                list: { try await client.listing($0, control: control) },
                fetch: { file, url in
                    let bookLimit = EbookStore.byteLimit(file.url.pathExtension)
                    let limit = ComicKind.isImage(file.name) ? DAVClient.maxImage : (bookLimit > 0 ? bookLimit : DAVClient.maxArchive)
                    try await client.download(file, to: url, limit: limit, control: control)
                })
            defer { try? FileManager.default.removeItem(at: contents.directory) }
            try await control.checkpoint()
            let context = try database()
            let record = DownloadRecord(item: job.item, contents: contents, id: job.id, source: client.source)
            let directory = record.directory
            try FileManager.default.moveItem(at: contents.directory, to: directory)
            context.insert(record)
            do { try save(context) }
            catch { try? FileManager.default.removeItem(at: directory); throw error }
            jobs.removeAll { $0.id == job.id }
        } catch {
            if !Task.isCancelled {
                job.failure = error.localizedDescription
                job.wantsRun = false
            }
        }
    }

    func loadDanmaku(_ item: DownloadRecord, package: DanmakuPackage, owner: UUID, title: String) {
        guard !busy, !item.folder, validFileName(item.name), UUID(uuidString: item.id) != nil else { return }
        work = Task {
            defer { work = nil }
            message = "正在载入弹幕…"
            do {
                try await ComicDanmaku.shared.install(package, for: owner)
                var tags = item.imported.components(separatedBy: "、").filter { !$0.isEmpty && $0 != "弹幕" }
                if !tags.contains("作品弹幕") { tags.append("作品弹幕") }
                item.imported = tags.joined(separator: "、")
                do { try save(database()) }
                catch { message = "已加入「\(title)」，但下载记录没有更新。"; return }
                message = "已载入 \(package.chapters.count) 话弹幕 · \(title)"
            } catch is CancellationError {
                message = "已停止载入弹幕。"
            } catch { message = "无法保存弹幕，请检查文件内容和可用存储空间。" }
        }
    }

    func add(_ items: [DownloadRecord], to target: ImportTarget, group: String, books: EbookStore,
             library: LibraryStore, audio: AudioCatalog) {
        guard !busy, !items.isEmpty else { return }
        work = Task {
            defer { work = nil }
            var completed = 0, failed = 0
            var firstError: String?
            for item in items {
                if Task.isCancelled { break }
                message = "正在导入\(target.rawValue) · \(item.name)"
                do {
                    let context = try database()
                    guard item.supports(target), UUID(uuidString: item.id) != nil,
                          validFileName(item.name), FileManager.default.fileExists(atPath: item.file.path) else {
                        throw ComicError.missingFile
                    }
                    if target == .comics {
                        // Single image chapters also need a parent directory.
                        let image = !item.folder && ComicKind.isImage(item.name)
                        let url = image ? item.directory : item.file
                        let name = image ? item.file.deletingPathExtension().lastPathComponent : item.name
                        _ = try await library.importURL(url, parent: group, asName: name)
                    } else {
                        let extensions = target == .books ? ImportTarget.bookExtensions : AudioKind.extensions
                        var playlist: AudioPlaylist?
                        if let kind = target.audioKind, !group.isEmpty {
                            guard let list = try audio.playlist(id: group), list.kind == kind else {
                                throw ComicError.remote("分组已失效，请重新选择。")
                            }
                            playlist = list
                        }
                        @MainActor func insert(_ file: URL) async throws {
                            try Task.checkCancellation()
                            if target == .books { try await books.add(file, group: group) }
                            else if let kind = target.audioKind {
                                let album = item.folder ? file.deletingLastPathComponent().lastPathComponent : ""
                                let track = try await AudioImporter.importLocal(file, kind: kind, album: album, catalog: audio)
                                if let playlist { try audio.add(track, to: playlist) }
                            }
                        }
                        if item.folder {
                            let cursor = try ImportFolderCursor(item.file, extensions: extensions)
                            var found = false
                            while let page = try await cursor.next() {
                                for file in page { try await insert(file); found = true }
                            }
                            guard found else { throw ComicError.missingFile }
                        } else { try await insert(item.file) }
                    }
                    if !item.imported.contains(target.rawValue) {
                        item.imported += (item.imported.isEmpty ? "" : "、") + target.rawValue
                        try save(context)
                    }
                    completed += 1
                } catch {
                    if Task.isCancelled { break }
                    failed += 1
                    if firstError == nil { firstError = item.name + " · " + error.localizedDescription }
                }
            }
            message = (Task.isCancelled ? "已停止，已导入文件保留。" : "") + "已导入\(target.rawValue) \(completed) 项" +
                (firstError.map { "，未完成 \(failed) 项。\($0)" } ?? "")
        }
    }
}

private struct DownloadStatus: View {
    @Environment(DownloadCenter.self) private var center
    var body: some View {
        if let message = center.message {
            HStack {
                if center.busy { ProgressView() }
                Text(message).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                Button(center.busy ? "停止" : "完成") {
                    if center.busy { center.stop() } else { center.message = nil }
                }
            }
        }
    }
}

private func downloadSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private struct SelectionCircle: View {
    let checked: Bool
    var body: some View {
        Image(systemName: checked ? "checkmark.circle" : "circle")
            .font(.body).foregroundStyle(.blue).accessibilityHidden(true)
    }
}

private struct DownloadAction: View {
    let title: String
    let symbol: String
    init(_ title: String, _ symbol: String) { self.title = title; self.symbol = symbol }
    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.body)
            Text(title).font(.caption2)
        }
        .frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
    }
}

private struct DownloadJobRow: View {
    let job: DAVJob
    let selecting: Bool
    let checked: Bool
    private var status: String {
        if job.failure != nil { return "失败" }
        if !job.wantsRun { return "已暂停" }
        return job.running ? "下载中" : "等待中"
    }
    var body: some View {
        let control = job.control
        let total = job.item.folder ? nil : (job.item.bytes ?? control.expected)
        VStack(spacing: 9) {
            HStack(spacing: 12) {
                if selecting { SelectionCircle(checked: checked) }
                VStack(alignment: .leading, spacing: 7) {
                    Text(job.item.name).lineLimit(2)
                    HStack {
                        Text(downloadSize(control.received) + (total.map { "/" + downloadSize($0) } ?? ""))
                        Spacer()
                        if job.running { Text(downloadSize(control.speed) + "/s") }
                        Text(status)
                    }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    if let failure = job.failure { Text(failure).font(.caption).foregroundStyle(.red) }
                }
            }.padding(.horizontal, 16).padding(.top, 12)
            if let total, total > 0 {
                ProgressView(value: min(1, Double(control.received) / Double(total))).tint(.blue)
            } else if job.running {
                ProgressView().progressViewStyle(.linear).tint(.blue)
            } else { Divider() }
        }
        .contentShape(Rectangle())
    }
}

struct DownloadList: View {
    var fromDirectory = false
    @Environment(\.dismiss) private var dismiss
    @Environment(DownloadCenter.self) private var center
    @Environment(EbookStore.self) private var books
    @Environment(LibraryStore.self) private var library
    @Environment(AudioCatalog.self) private var audio
    @State private var items: [DownloadRecord] = []
    @State private var selecting = false
    @State private var query = ""
    private var search: DownloadSearch { DownloadSearch(query) }
    @State private var indexing = true
    @State private var filter = DownloadFilter.all
    @AppStorage("downloads.sort") private var sort = DownloadSort.created
    @AppStorage("downloads.descending") private var descending = true
    @State private var more = false
    @State private var selected = Set<String>()
    @State private var danmakuItem: DownloadRecord?
    private var singleCandidate: DownloadRecord? {
        let batch = chosen
        guard batch.count == 1, let item = batch.first, item.isDanmakuCandidate else { return nil }
        return item
    }
    @State private var picking = false
    @State private var removing = Set<String>()
    @State private var error: String?

    // Transfers stay pinned in the default view. Import filters apply to completed files.
    private var jobs: [DAVJob] {
        guard filter == .all else { return [] }
        let match = search
        return match.term.isEmpty ? center.jobs : center.jobs.filter { match.matches($0.item.name) }
    }
    private var selectedJobs: [DAVJob] { jobs.filter { selected.contains($0.id) } }
    private var available: Set<String> { Set(items.map(\.id)).union(jobs.map(\.id)) }
    private var chosen: [DownloadRecord] { items.filter { selected.contains($0.id) } }
    private var choices: [ImportTarget] {
        let batch = chosen
        guard !batch.isEmpty else { return [] }
        return ImportTarget.allCases.filter { target in batch.allSatisfy { $0.supports(target) } }
    }

    private var allSelected: Bool { !more && !selected.isEmpty && selected == available }
    private var title: String {
        if selecting { return selected.isEmpty ? "选择项目" : "已选 \(selected.count) 项" }
        return filter == .all ? "我的下载" : filter.rawValue
    }

    private var options: some View {
        Menu {
            Button("选择", systemImage: "checkmark.circle") { selecting = true }
                .accessibilityIdentifier("downloads.select")
            Section {
                ForEach(DownloadSort.allCases, id: \.self) { field in
                    Button {
                        descending = field == sort ? !descending : field.defaultDescending
                        sort = field
                        reload()
                    } label: {
                        if field == sort {
                            Text(field.rawValue)
                            Text(descending ? "降序" : "升序")
                            Image(systemName: "checkmark")
                        } else {
                            Text(field.rawValue)
                        }
                    }
                    .accessibilityIdentifier("downloads.sort." + field.rawValue)
                }
            }
            Section("导入状态") {
                ForEach(DownloadFilter.allCases, id: \.self) { option in
                    Button {
                        filter = option
                        reload()
                    } label: {
                        if filter == option { Label(option.rawValue, systemImage: "checkmark") }
                        else { Text(option.rawValue) }
                    }
                    .accessibilityIdentifier("downloads.filter." + option.rawValue)
                }
            }
        } label: {
            Image(systemName: "ellipsis").frame(minWidth: 28, minHeight: 28)
        }
        .menuOrder(.fixed)
        .accessibilityLabel("下载选项")
        .accessibilityIdentifier("downloads.options")
    }

    var body: some View {
        content
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden()
            .toolbar(.hidden, for: .tabBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if selecting {
                        Button(allSelected ? "取消全选" : "全选", action: selectAll)
                            .accessibilityIdentifier("downloads.selectAll")
                            .disabled(available.isEmpty || center.busy || (indexing && !search.term.isEmpty))
                    } else {
                        Button { dismiss() } label: { Image(systemName: fromDirectory ? "chevron.left" : "chevron.down") }
                            .foregroundStyle(.primary).accessibilityLabel("关闭我的下载")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if selecting {
                        Button { finishSelection() } label: { Image(systemName: "checkmark") }
                            .buttonStyle(.borderedProminent).buttonBorderShape(.circle).tint(.blue)
                            .accessibilityLabel("完成").accessibilityIdentifier("downloads.done")
                    } else {
                        options
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "搜索下载任务和文件")
            .onChange(of: search) { _, _ in
                selected.removeAll()
                reload()
            }
            .onAppear { reload(keepWindow: true) }
            .task {
                guard indexing else { return }
                do {
                    try await center.indexDownloadNames()
                    indexing = false
                    if !search.term.isEmpty { reload(keepWindow: true) }
                } catch is CancellationError { return }
                catch { indexing = false; self.error = error.localizedDescription }
            }
            .onChange(of: center.revision) { _, _ in reload(keepWindow: true) }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if selecting { actions }
                else { DownloadStatus().padding(.horizontal) }
            }
            .fullScreenCover(item: $danmakuItem) { item in
                NavigationStack {
                    DanmakuDestination(item: item, preview: nil) {
                        danmakuItem = nil
                        finishSelection()
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { danmakuItem = nil }
                        }
                    }
                }
            }
            .fullScreenCover(isPresented: $picking) {
                DownloadDestination(options: choices, archive: singleCandidate, imported: {
                    picking = false
                    finishSelection()
                }) { target, group in
                    center.add(chosen, to: target, group: group, books: books, library: library, audio: audio)
                    finishSelection()
                }
            }
            .alert("移除下载任务？", isPresented: Binding(get: { !removing.isEmpty }, set: {
                if !$0 { removing = [] }
            }), presenting: removing.isEmpty ? nil : removing) { ids in
                Button("取消", role: .cancel) {}
                Button("移除", role: .destructive) { remove(ids) }
            } message: { ids in
                Text("停止所选任务并移除 \(ids.count) 项下载副本。已加入的内容和服务器原文件会保留。")
            }
            .alert("操作未完成", isPresented: Binding(get: { error != nil }, set: {
                if !$0 { error = nil }
            })) {
                Button("好", role: .cancel) {}
            } message: { Text(error ?? "") }
    }

    @ViewBuilder private var content: some View {
        if indexing && !search.term.isEmpty {
            ProgressView("正在整理旧下载记录…")
        } else if available.isEmpty && !search.term.isEmpty {
            ContentUnavailableView.search(text: search.term)
        } else if available.isEmpty {
            VStack(spacing: 32) {
                EmptyDownloadsIllustration()
                if filter == .all {
                    Text("暂无下载任务")
                } else {
                    Text("暂无\(filter.rawValue)的文件")
                    Button("显示全部") { filter = .all; reload() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(jobs) { job in
                    Button { toggle(job.id) } label: {
                        DownloadJobRow(job: job, selecting: selecting, checked: selected.contains(job.id))
                    }
                    .buttonStyle(.plain).listRowInsets(EdgeInsets()).listRowSeparator(.hidden)
                    .accessibilityIdentifier("downloads.task." + job.item.name)
                    .accessibilityAddTraits(selected.contains(job.id) ? .isSelected : [])
                    .swipeActions(allowsFullSwipe: false) { deleteAction(job.id) }
                }
                ForEach(items) { item in
                    Button { toggle(item.id) } label: {
                        HStack(spacing: 12) {
                            if selecting { SelectionCircle(checked: selected.contains(item.id)) }
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.name).lineLimit(2)
                                Text(details(item)).font(.caption).foregroundStyle(.secondary)
                            }
                            if !selecting && item.name.lowercased().hasSuffix(".弹幕.zip") && item.isDanmakuCandidate {
                                Spacer()
                                Label("弹幕包", systemImage: "text.bubble").font(.caption).foregroundStyle(.blue)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(center.busy)
                    .accessibilityIdentifier("downloads.item." + item.name)
                    .accessibilityAddTraits(selected.contains(item.id) ? .isSelected : [])
                    .contextMenu {
                        if item.isDanmakuCandidate {
                            Button("载入弹幕", systemImage: "text.bubble") { danmakuItem = item }
                                .disabled(center.busy)
                        }
                    }
                    .swipeActions(allowsFullSwipe: false) { deleteAction(item.id) }
                }
                if more { Button("加载更多") { reload(append: true) } }
            }
        }
    }

    private var actions: some View {
        let batch = chosen
        let jobs = selectedJobs
        let unavailable = batch.isEmpty || !jobs.isEmpty || center.busy
        let direct = singleCandidate?.dedicatedDanmaku == true
        let canAdd = direct || (!choices.isEmpty && !batch.contains(where: { $0.dedicatedDanmaku }))
        return VStack(spacing: 8) {
            DownloadStatus()
            if !batch.isEmpty && !canAdd {
                Text(batch.contains(where: { $0.dedicatedDanmaku }) ? "请单独选择一个弹幕文件，再点「加入」。" : "所选文件没有共同的可用分类，请重新选择。").font(.footnote)
            }
            HStack(spacing: 0) {
                Button { center.pause(jobs) } label: { DownloadAction("暂停", "pause") }
                    .disabled(!jobs.contains(where: { $0.wantsRun }))
                    .accessibilityIdentifier("downloads.pause")
                Button { center.start(jobs) } label: { DownloadAction("开始", "play") }
                    .disabled(!jobs.contains(where: { !$0.wantsRun }))
                    .accessibilityIdentifier("downloads.start")
                Button {
                    if direct { danmakuItem = singleCandidate }
                    else { picking = true }
                } label: { DownloadAction("加入", "plus") }
                    .disabled(unavailable || !canAdd || library.importing)
                    .accessibilityIdentifier("downloads.import")
                ShareLink(items: batch.map(\.file), preview: { SharePreview($0.lastPathComponent) }) {
                    DownloadAction("分享", "square.and.arrow.up")
                }
                .disabled(unavailable)
                .accessibilityIdentifier("downloads.share")
                Button(role: .destructive) { removing = selected } label: {
                    Image(systemName: "trash").font(.title3).foregroundStyle(.red)
                        .frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
                }
                .accessibilityLabel("删除下载").accessibilityIdentifier("downloads.delete")
                .disabled(selected.isEmpty || center.busy)
            }
            .tint(.primary)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: .black.opacity(0.05), radius: 8, y: 2)
            .frame(maxWidth: 620)
        }
        .padding(.horizontal, 12).padding(.bottom, 6)
    }

    private func deleteAction(_ id: String) -> some View {
        Button("删除", systemImage: "trash", role: .destructive) { removing = [id] }
            .accessibilityIdentifier("downloads.swipeDelete")
            .disabled(center.busy)
    }

    private func details(_ item: DownloadRecord) -> String {
        let kind = item.folder ? "文件夹 · \(item.count) 个文件" : DownloadRecord.kind(name: item.name, folder: false)
        let imported = item.imported.components(separatedBy: "、").map { $0 == "弹幕" ? "旧版弹幕（待绑定）" : $0 }.joined(separator: "、")
        let status = imported.isEmpty ? "未导入" : "已导入" + imported
        return [kind, item.byteCount.map(downloadSize), status].compactMap { $0 }.joined(separator: " · ")
    }

    private func finishSelection() {
        selected.removeAll()
        selecting = false
    }

    private func selectAll() {
        if allSelected { selected.removeAll(); return }
        // Read beyond the displayed page only for an explicit bulk selection.
        do {
            while more { try appendPage() }
            selected = available
        } catch { self.error = error.localizedDescription }
    }

    private func toggle(_ id: String) {
        selecting = true
        if !selected.insert(id).inserted { selected.remove(id) }
    }

    private func remove(_ ids: Set<String>) {
        guard !center.busy else { error = "请等待当前导入或载入完成。"; return }
        let cancelled = Set(center.jobs.map(\.id)).intersection(ids)
        center.cancel(cancelled)
        selected.subtract(ids)
        let records = items.filter { ids.contains($0.id) }
        items.removeAll { ids.contains($0.id) }
        defer { reload(keepWindow: true) }
        var removed = cancelled.count
        do {
            let pending = ids.subtracting(cancelled).subtracting(records.map(\.id))
            for id in pending {
                if let finished = try center.completedRecord(id: id) {
                    try center.remove(finished)
                    removed += 1
                }
            }
            for item in records {
                try center.remove(item)
                removed += 1
            }
        } catch {
            self.error = "已移除 \(removed) 项。\(error.localizedDescription)"
        }
    }

    private func appendPage() throws {
        let page = try center.page(offset: items.count, sort: sort, descending: descending, filter: filter, search: search)
        items.append(contentsOf: page.0)
        more = page.1
    }

    private func reload(append: Bool = false, keepWindow: Bool = false) {
        do {
            if append { try appendPage(); return }
            // Mutations can insert anywhere in the active sort, or move a file out of a filter.
            let limit = keepWindow ? items.count : 0
            var fresh: [DownloadRecord] = []
            var hasMore: Bool
            repeat {
                let page = try center.page(offset: fresh.count, sort: sort, descending: descending, filter: filter, search: search)
                fresh.append(contentsOf: page.0)
                hasMore = page.1
            } while hasMore && fresh.count < limit
            items = fresh
            more = hasMore
            selected.formIntersection(available)
        } catch {
            if !append { items = []; selected.removeAll(); more = false }
            self.error = error.localizedDescription
        }
    }
}

// Vector artwork scales with the empty state and has no bitmap dependencies.
private struct EmptyDownloadsIllustration: View {
    var body: some View {
        ZStack {
            Ellipse().fill(.secondary.opacity(0.15)).frame(width: 19, height: 3).offset(y: 43)
            RoundedRectangle(cornerRadius: 4).fill(.brown.opacity(0.76))
                .frame(width: 15, height: 32).rotationEffect(.degrees(-45)).offset(x: 19, y: 25)
            Circle().fill(.white).frame(width: 48, height: 48)
                .overlay(Circle().strokeBorder(Color(red: 0.88, green: 0.72, blue: 0.57), lineWidth: 4.5))
                .overlay {
                    VStack(spacing: 4) {
                        HStack(spacing: 8) {
                            Capsule().frame(width: 3, height: 6)
                            Capsule().frame(width: 3, height: 6)
                        }
                        Capsule().frame(width: 6, height: 1.5)
                    }.foregroundStyle(.black)
                }
                .offset(x: -8, y: -7)
            Image(systemName: "drop.fill").foregroundStyle(.cyan.opacity(0.5)).offset(x: 14, y: -14)
            Circle().stroke(.secondary.opacity(0.32)).frame(width: 8).offset(x: -50, y: -38)
            Circle().stroke(.secondary.opacity(0.32)).frame(width: 5).offset(x: 36, y: -42)
            Circle().fill(.secondary.opacity(0.45)).frame(width: 5).offset(x: -67, y: -10)
            Circle().fill(.secondary.opacity(0.45)).frame(width: 5).offset(x: 63, y: 12)
        }
        .frame(width: 150, height: 96)
        .accessibilityHidden(true)
    }
}

private extension ImportTarget {
    var audioKind: AudioKind? {
        switch self {
        case .music: .music
        case .listening: .book
        case .books, .comics: nil
        }
    }
}

struct NewShelfGroup: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var library
    @Environment(EbookStore.self) private var books
    @Environment(AudioCatalog.self) private var audio
    let options: [ImportTarget]
    @State private var target: ImportTarget
    let created: (ImportTarget, String, String) -> Void
    @State private var name = ""
    @State private var failure: String?
    @FocusState private var editing: Bool

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    init(options: [ImportTarget], target: ImportTarget,
         created: @escaping (ImportTarget, String, String) -> Void = { _, _, _ in }) {
        self.options = options
        self._target = State(initialValue: target)
        self.created = created
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                HStack(spacing: 5) {
                    Label(target.rawValue, systemImage: "text.alignleft")
                    if options.count > 1 {
                        Menu("更换菜单") {
                            ForEach(options) { option in
                                Button(option.rawValue) {
                                    target = option
                                    failure = nil
                                    editing = true
                                }
                            }
                        }.accessibilityIdentifier("group.changeTarget")
                    }
                }.font(.footnote)
                VStack(alignment: .leading, spacing: 12) {
                    TextField("请输入分组名称，100 字以内。", text: $name)
                        .focused($editing).submitLabel(.done).onSubmit(save)
                        .accessibilityIdentifier("group.name")
                    Divider()
                    if trimmed.count > 100 { Text("名称不能超过 100 字。").foregroundStyle(.red) }
                    if let failure { Text(failure).foregroundStyle(.red) }
                }
                Spacer()
            }
            .padding(20).background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("新建分组").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "chevron.down") }.accessibilityLabel("取消")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确定", action: save).disabled(trimmed.isEmpty || trimmed.count > 100)
                }
            }
            .onAppear { editing = true }
        }
    }

    private func save() {
        guard !trimmed.isEmpty, trimmed.count <= 100 else { return }
        do {
            guard options.contains(target) else { throw ComicError.invalidName }
            if let kind = target.audioKind {
                let list = try audio.createPlaylist(kind: kind, name: trimmed)
                created(target, list.id, list.name)
            } else if target == .comics {
                guard validFileName(trimmed) else {
                    failure = "漫画分组也是文件夹，请缩短名称，且不要使用斜杠或以点开头。"
                    return
                }
                let folder = try library.createFolder(trimmed, parent: LibraryStore.rootID)
                created(target, folder.id, folder.name)
            } else {
                try books.createGroup(trimmed)
                created(target, trimmed, trimmed)
            }
            dismiss()
        } catch { failure = error.localizedDescription }
    }
}

private struct DanmakuDestination: View {
    @Environment(LibraryStore.self) private var library
    @Environment(DownloadCenter.self) private var center
    let item: DownloadRecord
    let preview: DanmakuPackage?
    let finished: () -> Void
    @State private var package: DanmakuPackage?
    @State private var query = ""
    @State private var items: [LibraryEntry] = []
    @State private var cursor: String?
    @State private var selected: LibraryEntry?
    @State private var failure: String?
    @State private var mismatch = false

    var body: some View {
        List {
            if let package {
                Section("弹幕预览") {
                    Text(package.comic ?? item.name).font(.headline)
                    Text("\(package.chapters.count) 话 · \(package.pageCount) 页 · \(package.lineCount) 条弹幕")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if package.comic == nil {
                        Text("文件没有标明作品名，请核对目标漫画。").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    ForEach(items) { entry in
                        let checked = selected?.id == entry.id
                        Button { selected = entry } label: {
                            HStack(spacing: 12) {
                                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.displayName).foregroundStyle(.primary)
                                    if !entry.parentID.isEmpty {
                                        Text(entry.relativePath).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Image(systemName: entry.kind.symbol).foregroundStyle(.secondary)
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("danmaku.target." + entry.relativePath)
                        .accessibilityAddTraits(checked ? .isSelected : [])
                    }
                    if cursor != nil { Button("加载更多漫画") { reload(append: true) } }
                    if items.isEmpty && failure == nil {
                        Text(query.isEmpty ? "请先把作品加入「漫画」，或搜索作品文件夹。" : "未找到同名漫画，可修改搜索词。")
                            .foregroundStyle(.secondary)
                    }
                } header: { Text("选择漫画") } footer: {
                    Text("选择作品文件夹可覆盖其中的分卷。请勿选择多部漫画共用的目录。相同章节只更新导入的页面。")
                }
            } else if failure == nil {
                ProgressView("正在识别弹幕…")
            }
            if let failure { Text(failure).foregroundStyle(.red) }
        }
        .navigationTitle("加入弹幕")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索漫画或文件夹")
        .onChange(of: query) { _, _ in if package != nil { reload() } }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") {
                    guard let selected, let package else { return }
                    if let comic = package.comic, selected.displayName.localizedCaseInsensitiveCompare(comic) != .orderedSame {
                        mismatch = true
                    } else { submit() }
                }
                .disabled(selected == nil || package == nil || center.busy || library.importing)
                .accessibilityIdentifier("danmaku.confirm")
            }
        }
        .alert("作品名不一致", isPresented: $mismatch) {
            Button("重新选择", role: .cancel) {}
            Button("确认是同一部漫画") { submit() }
        } message: {
            Text("弹幕标注为「\(package?.comic ?? "")」，你选择了「\(selected?.relativePath ?? "")」。请核实作品。")
        }
        .task {
            guard package == nil else { return }
            do {
                let decoded: DanmakuPackage
                if let preview { decoded = preview }
                else { decoded = try await DanmakuPackage.load(item.file) }
                try Task.checkCancellation()
                package = decoded
                let suggested = decoded.comic ?? ""
                if query == suggested { reload() }
                else { query = suggested }
            } catch is CancellationError {
            } catch ComicError.remote(let message) {
                failure = message
            } catch {
                failure = "没有识别到有效弹幕。请选择包含作品、章节和页码的弹幕 JSON、逐页弹幕 JSON 或弹幕 ZIP。"
            }
        }
    }

    private func reload(append: Bool = false) {
        if !append { items = []; selected = nil; cursor = nil }
        do {
            let page = try library.danmakuTargets(query: query, after: cursor)
            items += page.items
            cursor = page.next
            failure = nil
        } catch { failure = error.localizedDescription }
    }

    private func submit() {
        guard let package, let selected, !center.busy, !library.importing else { return }
        do {
            guard let target = try library.entry(selected.id), let owner = UUID(uuidString: target.id),
                  target.kind == .folder || target.kind == .archive, target.remoteKey != "folder|webdav-offline",
                  target.parentID != "online-history" else { throw ComicError.missingFile }
            center.loadDanmaku(item, package: package, owner: owner, title: target.displayName)
            finished()
        } catch { failure = "目标已经变更，请重新选择漫画。" }
    }
}

private struct DownloadDestination: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var library
    @Environment(EbookStore.self) private var books
    @Environment(AudioCatalog.self) private var audio
    let options: [ImportTarget]
    let archive: DownloadRecord?
    let imported: () -> Void
    @State private var preview: DanmakuPackage?
    let submit: (ImportTarget, String) -> Void
    @State private var target: ImportTarget
    @State private var group = ""
    @State private var creating = false
    @State private var folders: [LibraryEntry] = []
    @State private var cursor: String?
    @State private var lists: [AudioPlaylist] = []
    @State private var nextList: Int?
    @State private var createdGroup: (target: ImportTarget, id: String, name: String)?
    @State private var failure: String?
    @State private var rootCount: Int?

    init(options: [ImportTarget], archive: DownloadRecord?, imported: @escaping () -> Void,
         submit: @escaping (ImportTarget, String) -> Void) {
        self.archive = archive
        self.imported = imported
        self.options = options
        self.submit = submit
        _target = State(initialValue: options.first ?? .books)
    }

    var body: some View {
        NavigationStack {
            List {
                if let archive, let preview {
                    NavigationLink {
                        DanmakuDestination(item: archive, preview: preview, finished: imported)
                    } label: {
                        Label("加入弹幕（\(preview.chapters.count) 话）", systemImage: "text.bubble")
                    }
                }
                row(target.rawValue, id: "", count: rootCount)
                if target == .books {
                    ForEach(books.groups, id: \.self) { name in
                        row(name, id: name, count: try? books.groupCount(name))
                    }
                } else if target == .comics {
                    if let createdGroup, createdGroup.target == target,
                       !folders.contains(where: { $0.id == createdGroup.id }) {
                        row(createdGroup.name, id: createdGroup.id, count: 0)
                    }
                    ForEach(folders) { folder in
                        row(folder.name, id: folder.id, count: try? library.groupCount(folder.id))
                    }
                    if cursor != nil { Button("加载更多分组") { loadGroups(append: true) } }
                } else if let kind = target.audioKind {
                    if let createdGroup, createdGroup.target == target,
                       !lists.contains(where: { $0.id == createdGroup.id }) {
                        row(createdGroup.name, id: createdGroup.id, count: 0)
                    }
                    ForEach(lists) { list in
                        if list.kind == kind { row(list.name, id: list.id, count: list.count) }
                    }
                    if nextList != nil { Button("加载更多分组") { loadGroups(append: true) } }
                }
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "chevron.down") }.accessibilityLabel("取消")
                }
                ToolbarItem(placement: .principal) {
                    targetPicker
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { creating = true } label: { Image(systemName: "folder.badge.plus") }
                        .accessibilityLabel("新建分组").accessibilityIdentifier("downloads.newGroup")
                    Button("完成") { submit(target, group); dismiss() }
                        .disabled(!options.contains(target) || library.importing)
                        .accessibilityIdentifier("downloads.confirm")
                }
            }
            .task(id: archive?.id) {
                if let archive { preview = try? await DanmakuPackage.load(archive.file) }
            }
            .task(id: target) { loadGroups() }
            .fullScreenCover(isPresented: $creating) {
                NewShelfGroup(options: options, target: target) { choice, id, name in
                    let changed = target != choice
                    target = choice
                    group = id
                    createdGroup = (choice, id, name)
                    if !changed { loadGroups() }
                }
            }
        }
    }

    @State private var choosingTarget = false
    private func subtitle(_ choice: ImportTarget) -> String {
        switch choice {
        case .books: return "在书库中阅读图书，CBZ 和 ZIP 按图片顺序翻页。"
        case .comics: return "将漫画加入所选分组，支持 CBZ、ZIP、PDF 和图片。"
        case .music: return "加入音乐，可选择歌单分组。"
        case .listening: return "加入听书，可选择听书清单分组。"
        }
    }

    private var targetPicker: some View {
        Button { choosingTarget = true } label: {
            HStack(spacing: 4) {
                Text(target.rawValue)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(.subheadline).padding(.horizontal, 14).padding(.vertical, 6)
            .background(.quaternary, in: Capsule())
        }
        .accessibilityIdentifier("downloads.target")
        .popover(isPresented: $choosingTarget, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(options) { option in
                    Button {
                        if target != option { group = ""; target = option }
                        choosingTarget = false
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(option.rawValue)
                                Text(subtitle(option)).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                            if option == target {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.red)
                            }
                        }.padding(.vertical, 14).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel(option.rawValue)
                    .accessibilityIdentifier("downloads.target." + option.rawValue)
                    if option != options.last { Divider() }
                }
            }
            .padding(.horizontal, 18).frame(idealWidth: 290, maxWidth: 320)
            .presentationCompactAdaptation(.popover)
        }
    }

    private func row(_ title: String, id: String, count: Int? = nil) -> some View {
        Button { group = id } label: {
            HStack(spacing: 12) {
                Image(systemName: group == id ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(group == id ? Color.red : Color.secondary)
                Text(title).foregroundStyle(.primary)
                Spacer()
                if let count { Text("\(count)").font(.caption).foregroundStyle(.secondary) }
            }.frame(minHeight: 34).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(group == id ? .isSelected : [])
    }

    private func loadGroups(append: Bool = false) {
        do {
            if !append {
                folders = []; cursor = nil; rootCount = nil
                lists = []; nextList = nil
            }
            if let kind = target.audioKind {
                let page = try audio.playlists(kind: kind, offset: nextList ?? 0)
                lists += page.items
                nextList = page.next
                rootCount = try audio.trackCount(kind: kind)
            } else if target == .books {
                rootCount = try books.groupCount("")
            } else if target == .comics {
                let page = try library.comicGroups(after: cursor)
                folders += page.items
                cursor = page.next
                rootCount = try library.groupCount(LibraryStore.rootID)
            }
            failure = nil
        } catch { failure = error.localizedDescription }
    }
}
