import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Observation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif

struct DAVSource: Identifiable, Codable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var root: URL
    var username: String

    func key(_ url: URL) -> String { id.uuidString + "|" + url.absoluteString }
}

// Only completed, distinctly horizontal right swipes count. A scroll
// between the two swipes breaks the sequence.
struct DAVHomeGesture {
    private var first: TimeInterval?

    mutating func finish(_ delta: CGSize, at time: TimeInterval) -> Bool {
        guard delta.width >= 80, delta.width > abs(delta.height) * 2 else {
            first = nil
            return false
        }
        if let previous = first, time > previous, time - previous <= 1.1 {
            first = nil
            return true
        }
        first = time
        return false
    }
}

// Use the same comparison for directory entries, live transfers and the
// SwiftData predicate on completed downloads, including filename extensions.
struct DownloadSearch: Equatable {
    let term: String
    let key: String

    static func normalize(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.lowercased()
    }

    init(_ query: String) {
        term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        key = Self.normalize(term)
    }

    func matches(_ name: String) -> Bool {
        key.isEmpty || Self.normalize(name).contains(key)
    }
}

// PROPFIND Depth:1 is the existing bounded source unit (500 children).
// Follow only direct descendants. A stack keeps the next page deterministic
// without requesting Depth:infinity or materializing the entire tree.
struct DAVSearchCursor {
    private let root: URL
    private var pending: [(url: URL, depth: Int)] = []
    private var visited = Set<String>()
    private(set) var scanned = 0
    private(set) var skipped = 0
    var hasMore: Bool { !pending.isEmpty }

    init(root: URL, entries: [DAVItem]) {
        self.root = root
        enqueue(entries, parent: root, depth: 1)
    }

    private mutating func enqueue(_ entries: [DAVItem], parent: URL, depth: Int) {
        for entry in entries.reversed() where entry.folder {
            guard DAVAddress.permits(entry.url, under: root),
                  entry.url.deletingLastPathComponent().standardized.path == parent.standardized.path,
                  visited.insert(entry.url.standardized.path).inserted else { continue }
            guard depth <= 24 else { skipped += 1; continue }
            pending.append((entry.url, depth))
        }
    }

    mutating func next(matching search: DownloadSearch,
                       list: (URL) async throws -> [DAVItem]) async throws -> [DAVItem] {
        try Task.checkCancellation()
        guard let folder = pending.last, !search.key.isEmpty else { return [] }
        let children: [DAVItem]
        do {
            children = try await list(folder.url)
            try Task.checkCancellation()
        } catch {
            try Task.checkCancellation()
            skipped += 1
            pending.removeLast()
            return []
        }
        pending.removeLast()
        scanned += 1
        enqueue(children, parent: folder.url, depth: folder.depth + 1)
        return children.filter { search.matches($0.name) && DAVAddress.permits($0.url, under: root)
            && $0.url.deletingLastPathComponent().standardized.path == folder.url.standardized.path }
    }
}

struct DAVItem: Identifiable, Hashable, Sendable {
    let url: URL
    let name: String
    let folder: Bool
    let bytes: Int64?
    var modified: Date? = nil

    var id: URL { url }
}

enum DAVDownloadFilter: String, CaseIterable {
    case all = "全部", missing = "未下载", downloaded = "已下载"

    func includes(_ item: DAVItem, completed: Set<URL>) -> Bool {
        if item.folder { return true }
        switch self {
        case .all: return true
        case .missing: return !completed.contains(item.url)
        case .downloaded: return completed.contains(item.url)
        }
    }
}

enum DAVDirectorySort: String, CaseIterable {
    case name = "名称", modified = "修改时间", size = "文件大小"

    func ordered(_ items: [DAVItem], descending: Bool) -> [DAVItem] {
        let keys = Dictionary(items.map { ($0.url, naturalKey($0.name)) }, uniquingKeysWith: { a, _ in a })
        return items.sorted { precedes($0, $1, descending: descending, keys: keys) }
    }

    private func precedes(_ lhs: DAVItem, _ rhs: DAVItem, descending: Bool, keys: [URL: String]) -> Bool {
        if lhs.folder != rhs.folder { return lhs.folder }
        if !lhs.folder {
            switch self {
            case .modified where lhs.modified != rhs.modified:
                guard let a = lhs.modified, let b = rhs.modified else { return lhs.modified != nil }
                return descending ? a > b : a < b
            case .size where lhs.bytes != rhs.bytes:
                guard let a = lhs.bytes, let b = rhs.bytes else { return lhs.bytes != nil }
                return descending ? a > b : a < b
            default: break
            }
        }
        let a = keys[lhs.url] ?? "", b = keys[rhs.url] ?? ""
        if a == b { return lhs.url.absoluteString < rhs.url.absoluteString }
        return self == .name && descending ? a > b : a < b
    }
}

// Operate on the current directory / loaded search matches only. A pending
// folder job already owns the files below it, but not similarly named siblings.
struct DAVPendingDownloads {
    private var files = Set<String>()
    private var folders = Set<String>()

    init(_ items: [DAVItem]) {
        for item in items {
            let path = item.url.standardized.path
            if item.folder { folders.insert(path) } else { files.insert(path) }
        }
    }

    func contains(_ item: DAVItem) -> Bool {
        var path = item.url.standardized.path
        if files.contains(path) { return true }
        guard !folders.isEmpty else { return false }
        while path != "/" && !path.isEmpty {
            if folders.contains(path) { return true }
            path = (path as NSString).deletingLastPathComponent
        }
        return folders.contains("/")
    }
}

// A completed download can be a single item or a directory containing a
// subset of supported files. Only mark children that actually made it to disk.
struct DAVDownloadCopy: Sendable {
    let remotePath: String
    let local: URL
    let folder: Bool
    let modified: Date?

    func contains(_ item: DAVItem) -> Bool {
        let path = item.url.standardized.path
        let file: URL
        if remotePath.isEmpty {
            // Builds through 101 did not retain a source URL. Never guess by name alone.
            guard !folder, !item.folder, item.bytes != nil, item.name == local.lastPathComponent else { return false }
            file = local
        } else if path == remotePath {
            guard folder == item.folder else { return false }
            if !folder, let modified, let current = item.modified, current != modified { return false }
            file = local
        } else {
            guard folder, path.hasPrefix(remotePath + "/") else { return false }
            let relative = path.dropFirst(remotePath.count + 1).split(separator: "/")
            guard !relative.isEmpty, relative.allSatisfy({ validFileName(String($0)) }) else { return false }
            file = relative.reduce(local) { $0.appendingPathComponent(String($1)) }
        }
        guard let info = try? URL(fileURLWithPath: file.path).resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]),
              info.isSymbolicLink != true else { return false }
        if item.folder { return info.isDirectory == true }
        guard info.isRegularFile == true, let size = info.fileSize, size > 0 else { return false }
        return item.bytes == nil || item.bytes == Int64(size)
    }
}

enum ImportTarget: String, CaseIterable, Identifiable, Sendable {
    case books = "书库", comics = "漫画", music = "音乐", listening = "听书"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .books: "book.closed"
        case .comics: "rectangle.stack"
        case .music: "music.note"
        case .listening: "headphones"
        }
    }
}

// Enumerate incrementally while the caller holds the directory's security scope.
// No symlinks, hidden files or document packages are traversed.
actor ImportFolderCursor {
    private final class Failure { var error: Error? }
    private let failure: Failure
    private var stack: [FileManager.DirectoryEnumerator]
    private let rootPrefix: String
    private let extensions: Set<String>
    private static let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey]

    private static func children(of folder: URL, failure: Failure) throws -> FileManager.DirectoryEnumerator {
        guard let iterator = FileManager.default.enumerator(at: folder,
            includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants],
            errorHandler: { _, error in failure.error = error; return false }) else {
            throw ComicError.remote("无法打开所选文件夹。")
        }
        return iterator
    }

    init(_ folder: URL, extensions: Set<String>) throws {
        guard folder.isFileURL, !extensions.isEmpty else { throw ComicError.invalidName }
        let failure = Failure()
        self.failure = failure
        // Apple may spell the same directory /var/... or /private/var/...
        // Resolve the selected root and every candidate consistently.
        let canonical = folder.resolvingSymlinksInPath()
        let path = canonical.path
        rootPrefix = path.hasSuffix("/") ? path : path + "/"
        stack = [try Self.children(of: canonical, failure: failure)]
        self.extensions = extensions
    }

    func next(limit: Int = 24) throws -> [URL]? {
        let count = min(64, max(1, limit))
        var page = [URL]()
        for _ in 0..<count {
            try Task.checkCancellation()
            guard let iterator = stack.last else { return page.isEmpty ? nil : page }
            guard let file = iterator.nextObject() as? URL else {
                if let error = failure.error { throw error }
                stack.removeLast()
                continue
            }
            guard !file.lastPathComponent.hasPrefix(".") else { continue }
            let info = try file.resourceValues(forKeys: Set(Self.keys))
            guard info.isSymbolicLink != true, file.resolvingSymlinksInPath().path.hasPrefix(rootPrefix) else { continue }
            if info.isDirectory == true {
                guard info.isPackage != true else { continue }
                guard stack.count < 32 else { throw ComicError.remote("子目录超过 32 层，请分批选择。") }
                stack.append(try Self.children(of: file, failure: failure))
            } else if info.isRegularFile == true, extensions.contains(file.pathExtension.lowercased()) {
                page.append(file)
            }
        }
        return page
    }
}

extension ImportTarget {
    static let bookExtensions: Set<String> = ["pdf", "epub", "txt", "mobi", "azw", "cbz", "zip"]
    static let audioExtensions: Set<String> = ["mp3", "m4a", "m4b", "aac", "wav", "aiff", "aif", "caf", "flac"]

    static func destinations(_ name: String) -> [Self] {
        let ext = (name as NSString).pathExtension.lowercased()
        if ComicKind.file(name) != nil { return [.books, .comics] }
        if bookExtensions.contains(ext) { return [.books] }
        if ComicKind.isImage(name) { return [.comics] }
        if audioExtensions.contains(ext) { return [.music, .listening] }
        return []
    }
}

// Each selected item is one transaction. Only completed local trees may enter
// the inbox. A cancelled folder never leaves a partial chapter for the reader.
struct DownloadContents: Sendable {
    let directory: URL
    let count: Int
    let bytes: Int64
    let targets: Set<ImportTarget>

    static func stage(_ item: DAVItem, under root: URL, temporary: URL, allowOtherFile: Bool = false,
                      list: @Sendable (URL) async throws -> [DAVItem],
                      fetch: @Sendable (DAVItem, URL) async throws -> Void) async throws -> Self {
        let files = FileManager.default
        let directory = temporary.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        var keep = false
        defer { if !keep { try? files.removeItem(at: directory) } }

        var count = 0
        var bytes: Int64 = 0
        var targets = Set<ImportTarget>()
        func visit(_ child: DAVItem, parent: URL, local: URL, depth: Int) async throws {
            try Task.checkCancellation()
            guard depth < 24, validFileName(child.name), child.name == child.url.lastPathComponent,
                  DAVAddress.permits(child.url, under: parent),
                  child.url.deletingLastPathComponent().standardized.path == parent.standardized.path,
                  child.url.standardized.path != parent.standardized.path else {
                throw ComicError.remote("文件路径无效或目录超过 24 层，请分批选择。")
            }
            let dest = local.appendingPathComponent(child.name, isDirectory: child.folder)
            if child.folder {
                try files.createDirectory(at: dest, withIntermediateDirectories: false)
                let before = count
                for entry in try await list(child.url) {
                    try await visit(entry, parent: child.url, local: dest, depth: depth + 1)
                }
                if count == before { try files.removeItem(at: dest) }
            } else {
                let kinds = ImportTarget.destinations(child.name)
                guard !kinds.isEmpty || (allowOtherFile && depth == 0) else { return }
                try await fetch(child, dest)
                try Task.checkCancellation()
                let info = try dest.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize,
                      size > 0, child.bytes == nil || child.bytes == Int64(size) else {
                    throw ComicError.remote("下载文件不完整，请重试。")
                }
                count += 1
                bytes += Int64(size)
                targets.formUnion(kinds)
            }
        }
        guard DAVAddress.permits(item.url, under: root) else { throw ComicError.invalidName }
        try await visit(item, parent: item.url.deletingLastPathComponent(), local: directory, depth: 0)
        try Task.checkCancellation()
        guard count > 0 else { throw ComicError.remote("没有找到可导入的文件。") }
        keep = true
        return Self(directory: directory, count: count, bytes: bytes, targets: targets)
    }
}

enum DAVTransport: String, CaseIterable, Sendable {
    case https, http

    var port: Int { self == .https ? 443 : 80 }
}

struct DAVAddress {
    static func root(_ value: String, transport: DAVTransport = .https, path: String = "", port: String = "") throws -> URL {
        let input = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !input.hasPrefix("/") else {
            throw ComicError.remote("请输入 WebDAV 地址，例如 192.168.1.20。")
        }
        let hostInput = !input.hasPrefix("[") && ipv6Bytes(input) != nil ? "[" + input + "]" : input
        let fullAddress = input.contains("://") ? input : transport.rawValue + "://" + hostInput
        guard var parts = URLComponents(string: fullAddress),
              let scheme = parts.scheme.flatMap({ DAVTransport(rawValue: $0.lowercased()) }),
              let host = parts.host, !host.isEmpty, cleanEndpoint(parts) else {
            throw ComicError.remote("请输入服务器地址或以 http://、https:// 开头的完整地址。")
        }
        if scheme == .http, !localHost(host) {
            throw ComicError.remote("HTTP 用于局域网 WebDAV。访问公网服务器请选择 HTTPS。")
        }
        let enteredPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        if !enteredPort.isEmpty {
            guard enteredPort.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = Int(enteredPort), (1...65535).contains(number) else {
                throw ComicError.remote("请输入 1 到 65535 之间的端口。")
            }
            parts.port = number
        }
        guard validPort(parts.port) else { throw ComicError.remote("请输入有效的端口。") }
        let folder = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if !folder.isEmpty {
            let encoded = folder.lowercased()
            guard !encoded.contains("%2f"), !encoded.contains("%5c") else {
                throw ComicError.remote("请输入有效的 WebDAV 路径。")
            }
            let decoded = folder.removingPercentEncoding ?? folder
            parts.path = decoded.hasPrefix("/") ? decoded : "/" + decoded
        }
        parts.scheme = scheme.rawValue
        if !parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath += "/" }
        guard cleanPath(parts), let url = parts.url else { throw ComicError.remote("请输入有效的 WebDAV 路径。") }
        return url
    }

    static func permits(_ target: URL, under root: URL) -> Bool {
        guard let endpoint = URLComponents(url: target, resolvingAgainstBaseURL: true),
              let origin = URLComponents(url: root, resolvingAgainstBaseURL: true),
              let scheme = origin.scheme.flatMap({ DAVTransport(rawValue: $0.lowercased()) }),
              let host = origin.host, !host.isEmpty,
              endpoint.scheme?.lowercased() == scheme.rawValue, endpoint.host?.lowercased() == host.lowercased(),
              scheme == .https || localHost(host),
              validPort(endpoint.port), validPort(origin.port),
              (endpoint.port ?? scheme.port) == (origin.port ?? scheme.port),
              cleanEndpoint(endpoint), cleanPath(origin), cleanPath(endpoint) else { return false }
        let base = root.standardized.path
        let path = target.standardized.path
        return path == base || path.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    private static func cleanEndpoint(_ value: URLComponents) -> Bool {
        value.user == nil && value.password == nil && value.query == nil && value.fragment == nil
    }

    private static func validPort(_ port: Int?) -> Bool { port.map { (1...65535).contains($0) } ?? true }

    private static func cleanPath(_ value: URLComponents) -> Bool {
        let encoded = value.percentEncodedPath.lowercased()
        return !encoded.contains("%2f") && !encoded.contains("%5c") && !value.path.contains("\\")
            && !value.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
            && !value.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func localHost(_ host: String) -> Bool {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        var ipv4 = in_addr()
        if inet_pton(AF_INET, name, &ipv4) == 1 {
            let bytes = withUnsafeBytes(of: &ipv4) { Array($0) }
            let first = bytes[0]
            let second = bytes[1]
            return first == 10 || first == 127 || first == 192 && second == 168
                || first == 172 && (16...31).contains(second) || first == 169 && second == 254
        }
        if let bytes = ipv6Bytes(name) {
            let loopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
            return loopback || bytes[0] & 0xfe == 0xfc || bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80
        }
        if name.hasSuffix(".local") { return true }
        let letters: ClosedRange<UInt8> = 97...122
        return name.utf8.first.map { letters.contains($0) } == true
            && name.utf8.allSatisfy { letters.contains($0) || (48...57).contains($0) || $0 == 45 }
    }

    private static func ipv6Bytes(_ host: String) -> [UInt8]? {
        var address = in6_addr()
        let name = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard inet_pton(AF_INET6, name, &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }
}

final class DAVListing: NSObject, XMLParserDelegate {
    static let maximum = 500
    private var items: [DAVItem] = []
    private var tooMany = false
    private var parent: URL
    private var root: URL
    private var stack: [String] = []
    private var text = ""
    private var responseHref = ""
    private var properties = Properties()
    private var accepted = Properties()
    private var succeeded = false
    private var responseCount = 0

    private let dateParser: DateFormatter = {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        parser.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return parser
    }()

    private struct Properties {
        var folder = false
        var length: Int64?
        var modified: Date?
        var status = 0
    }

    init(parent: URL, root: URL) {
        self.parent = parent
        self.root = root
    }

    func decode(_ data: Data) throws -> [DAVItem] {
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        guard parser.parse(), !tooMany else {
            throw ComicError.remote(tooMany
                ? "此目录超过 500 项。请在服务器按作品或卷拆分目录，再打开对应子目录。"
                : "服务器没有返回可读取的 WebDAV 目录。")
        }
        let unique = Dictionary(items.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        return unique.values.sorted { left, right in
            if left.folder != right.folder { return left.folder }
            return (naturalKey(left.name), left.url.absoluteString) < (naturalKey(right.name), right.url.absoluteString)
        }
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        let element = namespaceURI == "DAV:" ? name : ""
        stack.append(element)
        text = ""
        if element == "response" {
            guard stack.dropLast().last == "multistatus" else { parser.abortParsing(); return }
            responseCount += 1
            if responseCount > Self.maximum + 1 {
                tooMany = true
                parser.abortParsing()
                return
            }
            responseHref = ""
            properties = Properties()
            accepted = Properties()
            succeeded = false
        }
        if element == "propstat" { properties = Properties() }
        if element == "collection", stack.dropLast().last == "resourcetype" { properties.folder = true }
    }

    func parser(_ parser: XMLParser, foundCharacters value: String) {
        text += value
        if text.utf8.count > 8192 { parser.abortParsing() }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let element = stack.popLast()
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch element {
        case "href" where stack.last == "response":
            responseHref = value
        case "status" where stack.last == "propstat":
            properties.status = value.split(whereSeparator: \.isWhitespace).dropFirst().first.flatMap { Int($0) } ?? 0
        case "getlastmodified" where stack.last == "prop":
            properties.modified = dateParser.date(from: value)
        case "getcontentlength" where stack.last == "prop":
            properties.length = Int64(value)
        case "propstat" where (200..<300).contains(properties.status):
            succeeded = true
            accepted.folder = accepted.folder || properties.folder
            if let modified = properties.modified { accepted.modified = modified }
            if let length = properties.length { accepted.length = length }
        case "response":
            append()
        default:
            break
        }
        text = ""
    }

    private func append() {
        guard succeeded, !responseHref.isEmpty,
              let url = URL(string: responseHref, relativeTo: parent)?.absoluteURL,
              DAVAddress.permits(url, under: root), DAVAddress.permits(url, under: parent),
              url.standardized.path != parent.standardized.path,
              url.deletingLastPathComponent().standardized.path == parent.standardized.path,
              validFileName(url.lastPathComponent) else { return }
        let normalized = accepted.folder && !url.absoluteString.hasSuffix("/")
            ? URL(string: url.absoluteString + "/") ?? url : url
        items.append(DAVItem(url: normalized, name: url.lastPathComponent, folder: accepted.folder, bytes: accepted.length, modified: accepted.modified))
    }
}

// A single selected file or folder owns one control across all its requests.
@MainActor @Observable
final class DAVTransferControl {
    private(set) var paused = false
    private(set) var pauseCount = 0
    @ObservationIgnored private weak var active: URLSessionTask?
    @ObservationIgnored private var waiter: CheckedContinuation<Void, Never>?

    @ObservationIgnored private var finishedBytes: Int64 = 0
    private(set) var received: Int64 = 0
    private(set) var expected: Int64?
    private(set) var speed: Int64 = 0
    @ObservationIgnored private var sampleTime = ProcessInfo.processInfo.systemUptime

    func begin(_ task: URLSessionTask) {
        active = task
        sampleTime = ProcessInfo.processInfo.systemUptime
        if paused || Task.isCancelled { task.cancel() } else { task.resume() }
    }

    func update(_ task: URLSessionTask, bytes count: Int64, time now: Double) {
        guard !paused, task === active, now > sampleTime else { return }
        let bytes = finishedBytes + count
        let elapsed = now - sampleTime
        if elapsed >= 0.15 {
            speed = Int64(Double(max(0, bytes - received)) / elapsed)
            sampleTime = now
        }
        received = bytes
        if expected == nil, task.countOfBytesExpectedToReceive > 0 { expected = task.countOfBytesExpectedToReceive }
    }

    func finishedFile(_ length: Int64) {
        finishedBytes += length
        active = nil
        received = finishedBytes
    }

    func pause() {
        guard !paused else { return }
        paused = true
        speed = 0
        pauseCount &+= 1
        active?.cancel()
    }

    func resume() {
        guard paused else { return }
        paused = false
        sampleTime = ProcessInfo.processInfo.systemUptime
        waiter?.resume()
        waiter = nil
    }

    func checkpoint() async throws {
        while paused {
            try Task.checkCancellation()
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiter = $0 }
            } onCancel: {
                Task { @MainActor in self.resume() }
            }
        }
        try Task.checkCancellation()
    }
}

#if canImport(Darwin)
private class DAVRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let root: URL

    init(root: URL) { self.root = root }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {}

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, DAVAddress.permits(url, under: root),
              request.httpMethod == task.originalRequest?.httpMethod else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

// One delegate per file, on URLSession's serial delegate queue. Bytes are
// written only to the private staging directory until validation succeeds.
private final class DAVFileSink: DAVRedirects, URLSessionDataDelegate, @unchecked Sendable {
    let output: FileHandle
    let limit: Int64
    let control: DAVTransferControl
    private var written: Int64 = 0
    private var validator: String?
    private var expectedTotal: Int64?
    private var lastUpdate = 0.0
    private var failure: Error?
    private var completion: CheckedContinuation<URLResponse, Error>?

    init(root: URL, output: FileHandle, limit: Int64, control: DAVTransferControl) {
        self.output = output
        self.limit = limit
        self.control = control
        super.init(root: root)
    }

    // Resume only if the server can identify the same representation. A 200
    // instead of 206 replaces the partial bytes instead of duplicating them.
    @MainActor func run(_ session: URLSession, request: URLRequest) async throws -> URLResponse {
        while true {
            try await control.checkpoint()
            let generation = control.pauseCount
            var next = request
            next.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if written > 0, let validator {
                next.setValue("bytes=\(written)-", forHTTPHeaderField: "Range")
                next.setValue(validator, forHTTPHeaderField: "If-Range")
            }
            let task = session.dataTask(with: next)
            do {
                let response: URLResponse = try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        completion = continuation
                        control.begin(task)
                    }
                } onCancel: {
                    Task { @MainActor in task.cancel() }
                }
                try Task.checkCancellation()
                if let expectedTotal, written != expectedTotal {
                    throw ComicError.remote("下载文件不完整，请重试。")
                }
                return response
            } catch {
                try Task.checkCancellation()
                guard control.pauseCount != generation, (error as? URLError)?.code == .cancelled else { throw error }
            }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse else { throw ComicError.remote("无效的下载响应。") }
            if http.statusCode == 206 {
                let range = http.value(forHTTPHeaderField: "Content-Range")
                guard written > 0, let validator, let total = expectedTotal,
                      dataTask.originalRequest?.value(forHTTPHeaderField: "If-Range") == validator,
                      range == "bytes \(written)-\(total - 1)/\(total)" else {
                    throw ComicError.remote("服务器返回的续传位置不正确。")
                }
            } else if http.statusCode == 200 {
                if written > 0 {
                    try output.truncate(atOffset: 0)
                    try output.seek(toOffset: 0)
                    written = 0
                }
                let etag = http.value(forHTTPHeaderField: "ETag")
                expectedTotal = response.expectedContentLength > 0 ? response.expectedContentLength : nil
                validator = expectedTotal == nil ? nil : (etag.flatMap { $0.hasPrefix("W/") ? nil : $0 }
                    ?? http.value(forHTTPHeaderField: "Last-Modified"))
            }
            guard response.expectedContentLength <= limit else { throw ComicError.remote("文件超过下载上限。") }
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            guard written + Int64(data.count) <= limit else { throw ComicError.remote("文件超过下载上限。") }
            try output.write(contentsOf: data)
            written += Int64(data.count)
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastUpdate >= 0.3 {
                lastUpdate = now
                let count = written
                Task { @MainActor in control.update(dataTask, bytes: count, time: now) }
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    override func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let callback = completion
        completion = nil
        if let issue = failure ?? error { callback?.resume(throwing: issue) }
        else if let response = task.response { callback?.resume(returning: response) }
        else { callback?.resume(throwing: ComicError.remote("服务器未返回文件。")) }
    }
}

struct DAVClient: Sendable {
    let source: DAVSource
    let password: String
    private static let maxXML = 2 * 1024 * 1024
    static let maxArchive: Int64 = 1024 * 1024 * 1024
    static let maxImage: Int64 = 48 * 1024 * 1024

    func listing(_ parent: URL, control: DAVTransferControl? = nil) async throws -> [DAVItem] {
        try await control?.checkpoint()
        let session = makeSession()
        defer { session.finishTasksAndInvalidate() }
        var request = try request(for: parent, method: "PROPFIND")
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/></d:prop></d:propfind>
            """.utf8)
        let (bytes, response) = try await session.bytes(for: request)
        try validate(response, code: 207)
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.maxXML else { throw ComicError.remote("目录响应过大，请缩小服务器目录范围。") }
            data.append(byte)
        }
        return try DAVListing(parent: response.url ?? parent, root: source.root).decode(data)
    }

    func download(_ item: DAVItem, to destination: URL, limit: Int64, control: DAVTransferControl? = nil) async throws {
        try await control?.checkpoint()
        if let bytes = item.bytes, bytes > limit { throw ComicError.remote("文件超过下载上限。") }
        let request = try request(for: item.url, method: "GET")
        let file: URL
        let response: URLResponse
        if let control {
            let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try Data().write(to: temporary, options: .withoutOverwriting)
            do {
                let output = try FileHandle(forWritingTo: temporary)
                defer { try? output.close() }
                let sink = DAVFileSink(root: source.root, output: output, limit: limit, control: control)
                let session = makeSession(delegate: sink)
                defer { session.finishTasksAndInvalidate() }
                response = try await sink.run(session, request: request)
                file = temporary
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                throw error
            }
        } else {
            let session = makeSession()
            defer { session.finishTasksAndInvalidate() }
            (file, response) = try await session.download(for: request)
        }
        defer { try? FileManager.default.removeItem(at: file) }
        let resumed = control != nil && (response as? HTTPURLResponse)?.statusCode == 206
        try validate(response, code: resumed ? 206 : 200)
        let length = Int64((try file.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0)
        guard length > 0, length <= limit else { throw ComicError.remote("文件为空或超过下载上限。") }
        if let bytes = item.bytes, bytes != length { throw ComicError.remote("文件长度发生变化，请刷新后重新下载。") }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: file, to: destination)
        await control?.finishedFile(length)
    }

    #if !os(iOS)
    /// Read only the requested bytes. A server ignoring Range is rejected before
    /// consuming its response body, so opening a PDF never silently downloads it.
    func range(_ url: URL, bytes: Range<Int64>, validator: String? = nil,
               session: URLSession) async throws -> DAVRangeChunk {
        guard bytes.lowerBound >= 0, bytes.count > 0, bytes.count <= 262144 else {
            throw ComicError.remote("在线读取范围无效。")
        }
        var request = try request(for: url, method: "GET")
        request.setValue("bytes=\(bytes.lowerBound)-\(bytes.upperBound - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let validator { request.setValue(validator, forHTTPHeaderField: "If-Match") }
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw ComicError.remote("服务器响应无效。") }
        if http.statusCode == 200 {
            throw ComicError.remote("这个服务器不支持 PDF 分段在线读取。请使用「下载离线」后阅读。")
        }
        if http.statusCode == 412 { throw ComicError.remote("远程 PDF 已更新，请关闭后重新打开。") }
        try validate(response, code: 206)
        let value = http.value(forHTTPHeaderField: "Content-Range") ?? ""
        let parts = value.replacingOccurrences(of: "bytes ", with: "").split(separator: "/")
        let ends = parts.first?.split(separator: "-") ?? []
        guard parts.count == 2, ends.count == 2,
              Int64(ends[0]) == bytes.lowerBound, Int64(ends[1]) == bytes.upperBound - 1,
              let total = Int64(parts[1]), total >= bytes.upperBound, total <= 4 * 1024 * 1024 * 1024,
              http.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true else {
            throw ComicError.remote("服务器返回的 PDF 分段数据无效。")
        }
        var data = Data()
        data.reserveCapacity(bytes.count)
        for try await byte in stream {
            try Task.checkCancellation()
            guard data.count < bytes.count else { throw ComicError.remote("PDF 分段响应超过请求范围。") }
            data.append(byte)
        }
        guard data.count == bytes.count else { throw ComicError.remote("PDF 分段数据不完整，请重试。") }
        let etag = http.value(forHTTPHeaderField: "ETag").flatMap { $0.hasPrefix("W/") ? nil : $0 }
        return DAVRangeChunk(data: data, total: total, etag: etag)
    }

    #endif

    func makeSession(delegate: URLSessionDelegate? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 180
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: delegate ?? DAVRedirects(root: source.root), delegateQueue: nil)
    }

    private func request(for url: URL, method: String) throws -> URLRequest {
        guard DAVAddress.permits(url, under: source.root) else {
            throw ComicError.remote("服务器返回了书库范围外的链接。")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if !source.username.isEmpty || !password.isEmpty {
            let auth = Data("\(source.username):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(auth)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func validate(_ response: URLResponse, code: Int) throws {
        guard let http = response as? HTTPURLResponse else { throw ComicError.remote("服务器响应无效。") }
        switch http.statusCode {
        case code: return
        case 401, 403: throw ComicError.remote("无法登录 WebDAV，请检查账号、密码和目录权限。")
        case 404: throw ComicError.remote("找不到这个远程目录或文件。")
        default: throw ComicError.remote("WebDAV 返回 HTTP \(http.statusCode)。")
        }
    }
}

struct DAVRangeChunk: Sendable {
    let data: Data
    let total: Int64
    let etag: String?
}
#endif
