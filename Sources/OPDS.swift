import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
#if os(iOS)
import SwiftUI
import CryptoKit
#endif

/// A single Atom feed page. Follow only explicit links on the selected server.
/// An acquisition URL often has no filename, so MIME takes precedence.
struct CatalogItem: Identifiable, Hashable {
    let url: URL
    let title: String
    let fileExtension: String?
    var id: URL { url }

    var filename: String {
        let stem = chapterDisplayName(title)
        let safe = stem.split(whereSeparator: { $0 == "/" || $0 == "\\" || $0.isNewline }).joined(separator: " ")
        let name = String(safe.unicodeScalars.prefix(54)) + "." + (fileExtension ?? "")
        return validFileName(name) ? name : "漫画." + (fileExtension ?? "cbz")
    }
}

struct CatalogPage {
    var items: [CatalogItem] = []
    var next: URL?
    var omitted = 0
}

enum CatalogAddress {
    static func origin(_ url: URL) throws -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.scheme != nil, parts.host != nil else { throw ComicError.remote("请填写完整的 OPDS 地址。") }
        parts.query = nil
        parts.path = "/"
        guard let base = parts.url, DAVAddress.permits(base, under: base),
              permits(url, origin: base) else {
            throw ComicError.remote("请使用 HTTPS 或局域网 HTTP 地址，账号和密码请单独填写。")
        }
        return base
    }

    static func permits(_ url: URL, origin: URL) -> Bool {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              parts.fragment == nil else { return false }
        parts.query = nil
        guard let resolved = parts.url else { return false }
        return DAVAddress.permits(resolved, under: origin)
    }
}

final class CatalogParser: NSObject, XMLParserDelegate {
    static let limit = 100
    private let page: URL
    private let origin: URL
    private var result = CatalogPage()
    private var depth = 0
    private var count = 0
    private var feed = false
    private var inEntry = false
    private var titleLevel = 0
    private var title = ""
    private var book: (URL, String)?
    private var section: URL?
    private var seen: Set<URL> = []

    init(page: URL, origin: URL) {
        self.page = page
        self.origin = origin
    }

    func decode(_ data: Data) throws -> CatalogPage {
        guard data.count <= 2_097_152, !data.contains(0),
              let text = String(data: data, encoding: .utf8),
              !text.localizedCaseInsensitiveContains("<!DOCTYPE") else {
            throw ComicError.remote("请使用 UTF-8 编码的 OPDS 1.x 目录，每页不超过 2 MB。")
        }
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        guard parser.parse(), feed else {
            throw ComicError.remote(count > Self.limit ? "请将服务端每页条数调整到 100 条以内。" : "未能读取 OPDS 1.x 目录。")
        }
        return result
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        depth += 1
        guard depth <= 32 else { parser.abortParsing(); return }
        guard namespaceURI == "http://www.w3.org/2005/Atom" else { return }
        if depth == 1 { feed = name == "feed" }
        if depth == 2, name == "entry" {
            count += 1
            if count > Self.limit { parser.abortParsing(); return }
            inEntry = true
            title = ""; book = nil; section = nil
        }
        if inEntry, depth == 3, name == "title" { titleLevel = depth }
        guard name == "link", let href = attributes["href"],
              let url = URL(string: href, relativeTo: page)?.absoluteURL,
              CatalogAddress.permits(url, origin: origin) else { return }
        let rel = attributes["rel"] ?? ""
        if depth == 2, rel == "next", url != page { result.next = url }
        guard inEntry, depth == 3 else { return }
        let type = attributes["type"]?.lowercased() ?? ""
        if type.hasPrefix("application/atom+xml") { section = section ?? url }
        if rel == "http://opds-spec.org/acquisition" || rel == "http://opds-spec.org/acquisition/open-access"
            || rel == "https://opds-spec.org/acquisition" || rel == "https://opds-spec.org/acquisition/open-access" {
            let ext: String?
            switch type.split(separator: ";").first.map(String.init) ?? "" {
            case "application/pdf": ext = "pdf"
            case "application/vnd.comicbook+zip", "application/x-cbz", "application/cbz": ext = "cbz"
            case "application/zip", "application/x-zip-compressed": ext = "zip"
            default: ext = ComicKind.file(url.lastPathComponent) != nil ? url.pathExtension.lowercased() : nil
            }
            if let ext, book == nil { book = (url, ext) }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters value: String) {
        if titleLevel > 0, title.utf8.count < 2048 { title += String(value.prefix(512)) }
    }
    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        self.parser(parser, foundCharacters: String(decoding: data.prefix(2048), as: UTF8.self))
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        defer { depth -= 1 }
        if titleLevel == depth { titleLevel = 0 }
        if depth == 2, name == "entry", inEntry {
            inEntry = false
            guard let link = book?.0 ?? section, seen.insert(link).inserted else { result.omitted += 1; return }
            let label = title.trimmingCharacters(in: .whitespacesAndNewlines)
            result.items.append(CatalogItem(url: link, title: label.isEmpty ? link.lastPathComponent : label,
                                            fileExtension: book?.1))
        }
    }
}

#if os(iOS)
private final class CatalogRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct CatalogClient: Sendable {
    let origin: URL
    let username: String
    let password: String

    private func request(_ url: URL) throws -> URLRequest {
        guard CatalogAddress.permits(url, origin: origin) else { throw ComicError.remote("链接不在当前 OPDS 服务器上。") }
        var request = URLRequest(url: url)
        if !username.isEmpty || !password.isEmpty {
            let basic = Data("\(username):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config, delegate: CatalogRedirects(), delegateQueue: nil)
    }

    private func validate(_ response: URLResponse, maximum: Int64) throws {
        guard let response = response as? HTTPURLResponse else { throw ComicError.remote("OPDS 响应无效。") }
        guard response.statusCode == 200 else {
            throw ComicError.remote("OPDS 返回 HTTP \(response.statusCode)，请核对目录直达地址和权限。")
        }
        guard response.expectedContentLength <= maximum else { throw ComicError.remote("内容超过接收上限。") }
    }

    func page(_ url: URL) async throws -> CatalogPage {
        let session = session()
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(for: request(url))
        try validate(response, maximum: 2_097_152)
        var data = Data()
        for try await byte in stream {
            guard data.count < 2_097_152 else { throw ComicError.remote("目录单页超过 2 MB。") }
            data.append(byte)
        }
        try Task.checkCancellation()
        return try CatalogParser(page: url, origin: origin).decode(data)
    }

    func download(_ item: CatalogItem, to file: URL) async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(for: request(item.url))
        try validate(response, maximum: DAVClient.maxArchive)
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw ComicError.missingFile }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        var total: Int64 = 0
        var chunk = Data()
        for try await byte in stream {
            guard total < DAVClient.maxArchive else { throw ComicError.remote("漫画超过下载上限。") }
            chunk.append(byte); total += 1
            if chunk.count == 64 * 1024 {
                try Task.checkCancellation()
                try output.write(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        guard total > 0, response.expectedContentLength < 0 || total == response.expectedContentLength else {
            throw ComicError.remote("下载内容不完整。")
        }
        if !chunk.isEmpty { try output.write(contentsOf: chunk) }
    }
}

struct OPDSBrowser: View {
    @Environment(LibraryStore.self) private var library
    let open: (LibraryEntry) -> Void
    @AppStorage("mangareader.opds.address") private var lastAddress = ""
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var client: CatalogClient?
    @State private var page: CatalogPage?
    @State private var path: [CatalogItem] = []
    @State private var work: Task<Void, Never>?
    @State private var error: String?

    var body: some View {
        List {
            if page == nil {
                Section("OPDS 1.x 目录") {
                    TextField("https://example.org/opds", text: $address)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    TextField("账号（可选）", text: $username)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("密码（可选）", text: $password)
                    Button("连接", action: connect)
                        .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || work != nil)
                }
                Text("支持 HTTPS 或局域网 HTTP，使用 Basic 认证。仅记住上次成功连接且不含查询参数的目录地址。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let error { Text(error).foregroundStyle(.red) }
            if work != nil {
                HStack {
                    ProgressView()
                    Text("正在接收…")
                    Spacer()
                    Button("取消") { work?.cancel() }
                }
            }
            if let page, let client {
                Section {
                    if path.count > 1 {
                        Button("返回上一层", systemImage: "chevron.left") { load(client, path: Array(path.dropLast())) }
                    }
                    ForEach(page.items) { item in
                        Button {
                            if item.fileExtension == nil { load(client, path: path + [item]) }
                            else { download(item, with: client) }
                        } label: {
                            Label(item.title, systemImage: item.fileExtension == nil ? "folder" : "arrow.down.circle")
                        }
                    }
                    if let next = page.next {
                        Button("下一页", systemImage: "chevron.right") {
                            load(client, path: path + [CatalogItem(url: next, title: path.last?.title ?? "OPDS", fileExtension: nil)])
                        }
                    }
                    if page.items.isEmpty { Text("此页没有可导入的漫画或子目录。").foregroundStyle(.secondary) }
                } footer: {
                    if page.omitted > 0 { Text("已略过 \(page.omitted) 项不支持、跨站或重复的链接。") }
                }.disabled(work != nil)
            }
        }
        .navigationTitle(path.last?.title ?? "OPDS").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if page != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("切换") { path = []; page = nil; client = nil; error = nil; password = "" }.disabled(work != nil)
                }
            }
        }
        .onAppear { if address.isEmpty { address = lastAddress } }
        .onDisappear { work?.cancel() }
    }

    private func connect() {
        do {
            guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw ComicError.remote("请输入有效的 OPDS 地址。")
            }
            let origin = try CatalogAddress.origin(url)
            let connection = CatalogClient(origin: origin, username: username, password: password)
            load(connection, path: [CatalogItem(url: url, title: origin.host() ?? "OPDS", fileExtension: nil)])
        } catch { self.error = error.localizedDescription }
    }

    private func load(_ client: CatalogClient, path: [CatalogItem]) {
        guard let target = path.last, work == nil else { return }
        error = nil
        work = Task {
            defer { work = nil }
            do {
                let fetched = try await client.page(target.url)
                try Task.checkCancellation()
                self.client = client
                self.path = path
                if path.count == 1, target.url.query == nil { lastAddress = target.url.absoluteString }
                page = fetched
            } catch is CancellationError { }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func download(_ item: CatalogItem, with client: CatalogClient) {
        guard work == nil else { return }
        error = nil
        work = Task {
            defer { work = nil }
            let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: temp) }
            do {
                let source = client.origin.absoluteString + "|" + client.username
                let key = "opds|" + digest(source + "|" + item.url.absoluteString)
                if let copy = try library.remoteEntry(key),
                   FileManager.default.fileExists(atPath: library.reference(copy).url.path) { open(copy); return }
                try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
                let file = temp.appending(path: item.filename)
                try await client.download(item, to: file)
                try Task.checkCancellation()
                let id = try library.offlineDirectory("OPDS · " + (client.origin.host() ?? "书库"),
                                                       remoteKey: "opds|" + digest(source))
                guard let entry = try await library.importURL(file, parent: id, remoteKey: key, keepBoth: true)
                    else { throw ComicError.emptyChapter }
                open(entry)
            } catch is CancellationError { }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
#endif
