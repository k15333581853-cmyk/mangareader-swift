import SwiftUI
import UIKit

struct EbookCover: View {
    let book: EbookItem
    private var tint: Color {
        let colors: [Color] = [
            Color(red: 0.14, green: 0.29, blue: 0.36),
            Color(red: 0.51, green: 0.23, blue: 0.18),
            Color(red: 0.20, green: 0.35, blue: 0.29),
            Color(red: 0.29, green: 0.25, blue: 0.42)
        ]
        return colors[Int(book.digest.utf8.first ?? 0) % colors.count]
    }
    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack {
                if let data = book.customCover ?? book.thumbnail, let cover = UIImage(data: data) {
                    Color.white
                    Image(uiImage: cover).resizable().scaledToFill()
                        .frame(width: width, height: geometry.size.height)
                        .clipped()
                } else {
                    LinearGradient(colors: [tint, tint.opacity(0.84)], startPoint: .bottomLeading, endPoint: .topTrailing)
                    VStack(alignment: .leading, spacing: width * 0.07) {
                        Rectangle().frame(height: 1).opacity(0.6)
                        Text(book.title).font(.system(size: width * 0.175, weight: .semibold, design: .serif))
                            .minimumScaleFactor(0.67).lineLimit(4)
                        Spacer(minLength: 0)
                        Text(book.format.uppercased()).font(.system(size: width * 0.09, weight: .medium, design: .serif))
                            .tracking(1.4)
                    }
                    .foregroundStyle(.white)
                    .padding(.vertical, width * 0.15)
                    .padding(.leading, width * 0.15)
                    .padding(.trailing, width * 0.10)
                }
            }
            .frame(width: width, height: geometry.size.height)
            .overlay(alignment: .leading) {
                LinearGradient(colors: [.black.opacity(0.20), .white.opacity(0.12), .black.opacity(0.09), .clear],
                               startPoint: .leading, endPoint: .trailing).frame(width: width * 0.08)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .shadow(color: .black.opacity(0.13), radius: 3, y: 2)
        .accessibilityHidden(true)
    }
}

struct EbookShelf: View {
    @Environment(EbookStore.self) private var store
    @Environment(\.dynamicTypeSize) private var size
    let connect: () -> Void
    var searchRequest = 0
    @State private var items: [EbookItem] = []
    @State private var recent: EbookItem?
    @State private var cursor: String?
    @State private var searching = false
    @State private var query = ""
    @State private var group = ""
    @State private var hidden = false
    @State private var failure: String?
    @AppStorage("ebooks.byName") private var byName = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !hidden, group.isEmpty, query.isEmpty, let recent {
                    resume(recent)
                }
                if !items.isEmpty {
                    HStack {
                        Text(hidden ? "已隐藏" : (group.isEmpty ? "我的图书" : group)).font(.title2.bold())
                        Spacer()
                        Button { byName.toggle() } label: {
                            Label(byName ? "按书名" : "最近添加", systemImage: "arrow.up.arrow.down")
                                .font(.subheadline).frame(minHeight: 44)
                        }
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: size.isAccessibilitySize ? 145 : 100, maximum: 190),
                                                 spacing: 15, alignment: .top)], spacing: 22) {
                        ForEach(items) { tile($0) }
                    }
                    if cursor != nil {
                        Button("加载更多图书") { reload(more: true) }
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                } else if !query.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else if hidden {
                    ContentUnavailableView("没有隐藏的图书", systemImage: "books.vertical")
                } else if !group.isEmpty {
                    Button("返回全部图书") { group = "" }
                } else {
                    empty
                }
            }
            .frame(maxWidth: 930)
            .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
        .background(Palette.background)
        .navigationTitle(hidden ? "已隐藏" : "书库")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: searchRequest) { _, _ in searching = true }
        .searchable(text: $query, isPresented: $searching, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "搜索书名、作者或标签")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if hidden {
                    Button("完成") { hidden = false; query = "" }
                } else {
                    Menu {
                        Button("查看已隐藏的图书", systemImage: "eye.slash") { hidden = true; query = ""; group = "" }
                        if !store.groups.isEmpty {
                            Picker("图书分组", selection: $group) {
                                Text("全部图书").tag("")
                                ForEach(store.groups, id: \.self) { Text($0).tag($0) }
                            }.pickerStyle(.menu)
                        }

                    } label: { Label("书库选项", systemImage: "ellipsis") }
                }
            }
        }
        .alert("书库", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好", role: .cancel) { failure = nil }
        } message: { Text(failure ?? "") }
        .onAppear { reload() }
        .onChange(of: store.groups) { _, groups in
            if !groups.contains(group) { group = "" }
        }
        .onChange(of: group) { _, _ in reload() }
        .onChange(of: store.revision) { _, _ in
            if store.opened == nil { reload() }
        }
        .onChange(of: store.opened?.id) { _, id in
            if id == nil { reload() }
        }
        .onChange(of: query) { _, _ in reload() }
        .onChange(of: byName) { _, _ in reload() }
        .onChange(of: hidden) { _, _ in reload() }
    }

    private var empty: some View {
        VStack(spacing: 16) {
            Image(systemName: "books.vertical").font(.system(size: 60, weight: .light))
                .symbolRenderingMode(.hierarchical).foregroundStyle(Palette.accent)
                .padding(.bottom, 6)
            Text("添加第一本书").font(.title2.bold())
            Text("支持 EPUB、TXT、PDF、CBZ、ZIP 和未加密的 MOBI / AZW").font(.subheadline).foregroundStyle(.secondary)
            Button("前往导入", systemImage: "square.and.arrow.down", action: connect)
                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        }
        .frame(maxWidth: .infinity).padding(.top, 74)
        .multilineTextAlignment(.center)
    }

    private func resume(_ book: EbookItem) -> some View {
        Button { store.opened = book } label: {
            HStack(spacing: 17) {
                EbookCover(book: book).frame(width: 75, height: 106)
                VStack(alignment: .leading, spacing: 7) {
                    Text("继续阅读").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    Text(book.title).font(.headline).lineLimit(2)
                    Text(book.position).font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                }.multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "chevron.right").font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(16).background(Palette.panel, in: RoundedRectangle(cornerRadius: 19))
        }.buttonStyle(.plain).accessibilityIdentifier("ebook.resume")
    }

    private func tile(_ book: EbookItem) -> some View {
        Button { store.opened = book } label: {
            VStack(alignment: .leading, spacing: 5) {
                EbookCover(book: book).aspectRatio(0.70, contentMode: .fit).padding(.bottom, 3)
                Text(book.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                if !book.author.isEmpty { Text(book.author).font(.caption).lineLimit(1).foregroundStyle(.secondary) }
                if !book.shelfTags.isEmpty { Text(book.shelfTags).font(.caption2).foregroundStyle(.tint).lineLimit(1) }
                Text(book.format.uppercased() + " · " + book.position).font(.caption2)
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.78).foregroundStyle(.secondary)
            }.multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityIdentifier("ebook.open." + book.format)
        .modifier(ShelfBookActions(ebook: book))
    }

    private func reload(more: Bool = false) {
        do {
            let page = try store.page(after: more ? cursor : nil, query: query, byName: byName, hidden: hidden, group: group)
            if more { items.append(contentsOf: page.items) }
            else { items = page.items; recent = try store.recent() }
            cursor = page.next
        } catch { failure = error.localizedDescription }
    }

}

struct EbookLocalImporter: ViewModifier {
    @Environment(EbookStore.self) private var store
    @Binding var request: LibraryImportRequest?
    @State private var status: String?
    @State private var importing = false
    @State private var work: Task<Void, Never>?
    @State private var failure: String?

    func body(content: Content) -> some View {
        content
        .disabled(importing)
        .safeAreaInset(edge: .bottom) {
            if let status {
                HStack(spacing: 12) {
                    if importing { ProgressView() }
                    Text(status).lineLimit(2).font(.subheadline)
                    Spacer()
                    Button(importing ? "取消" : "完成") {
                        if importing { work?.cancel() } else { self.status = nil }
                    }
                }.padding().background(.regularMaterial)
            }
        }
        .sheet(item: $request) { mode in
            LibraryDocumentPicker(mode: mode, forBooks: true) { urls in
                request = nil
                if !urls.isEmpty { start(urls, folder: mode == .folder) }
            }
        }
        .alert("图书导入", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好", role: .cancel) { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func start(_ urls: [URL], folder: Bool) {
        guard !importing else { return }
        importing = true
        work = Task { @MainActor in
            defer { importing = false; work = nil }
            var count = 0, failed = 0
            var problem: String?
            @MainActor func add(_ url: URL) async throws {
                try Task.checkCancellation()
                status = "已处理 \(count + failed) 本 · \(url.lastPathComponent)"
                do {
                    try await store.add(url)
                    count += 1
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    failed += 1
                    if problem == nil { problem = url.lastPathComponent + " · " + error.localizedDescription }
                }
            }
            do {
                for url in urls {
                    if folder {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        let cursor = try ImportFolderCursor(url, extensions: ["pdf", "epub", "txt", "mobi", "azw"])
                        while let page = try await cursor.next() {
                            for file in page { try await add(file) }
                        }
                    } else { try await add(url) }
                }
            } catch {
                status = "已停止，已加入书库 \(count) 本，失败 \(failed) 本"
                if !Task.isCancelled { failure = error.localizedDescription }
                return
            }
            if count == 0 && failed == 0 { status = "未找到支持的图书文件。"; return }
            status = "已加入书库 \(count) 本"
            if let problem { failure = "\(failed) 个文件无法导入。\n" + problem }
        }
    }
}

struct BookGroupManager: View {
    @Environment(EbookStore.self) private var store
    @State private var editing: String?
    @State private var name = ""
    @State private var removing: String?
    @State private var failure: String?
    @State private var creating = false

    var body: some View {
        List {
            ForEach(store.groups, id: \.self) { group in
                HStack {
                    Label(group, systemImage: "folder")
                    Spacer()
                    Menu {
                        Button("重命名", systemImage: "pencil") { name = group; editing = group }
                        Button("删除分组", systemImage: "trash", role: .destructive) { removing = group }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            Button("新建分组", systemImage: "folder.badge.plus") { creating = true }
            if let failure { Text(failure).foregroundStyle(.red) }
        }
        .navigationTitle("分组管理").navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $creating) { NewShelfGroup(options: [.books], target: .books) }
        .alert("重命名分组", isPresented: Binding(get: { editing != nil }, set: {
            if !$0 { editing = nil }
        }), presenting: editing) { old in
            TextField("分组名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") { change(old, to: name.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 100)
        }
        .alert("删除分组？", isPresented: Binding(get: { removing != nil }, set: {
            if !$0 { removing = nil }
        }), presenting: removing) { old in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { change(old, to: "") }
        } message: { _ in Text("分组中的图书将回到未分组，文件和阅读进度会保留。") }
    }

    private func change(_ old: String, to new: String) {
        do { try store.changeGroup(old, to: new); failure = nil }
        catch { failure = error.localizedDescription }
    }
}
