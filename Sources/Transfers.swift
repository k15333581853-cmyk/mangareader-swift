import Foundation
#if os(iOS) && !TRANSFER_CHECK
import Darwin
import Network
import SwiftUI
import UIKit
#endif

private enum TransferProblem: Error {
    case invalid, notFound, large, busy, format, storage, interrupted, noWiFi

    var status: String {
        switch self {
        case .notFound: return "404 Not Found"
        case .large: return "413 Content Too Large"
        case .busy: return "409 Conflict"
        case .format: return "415 Unsupported Media Type"
        case .storage: return "500 Internal Server Error"
        case .interrupted: return "408 Request Timeout"
        case .noWiFi, .invalid: return "400 Bad Request"
        }
    }

    var message: String {
        switch self {
        case .noWiFi: return "请先连接可用的 Wi-Fi 局域网。"
        case .notFound: return "地址无效，请使用手机上显示的最新地址。"
        case .large: return "每次只可传入一个不超过 512 MiB 的文件。"
        case .busy: return "已有文件正在接收，请稍后再试。"
        case .format: return "请检查文件名和内容，仅支持 PDF、CBZ、ZIP。"
        case .invalid: return "请求无效，请重新打开传书页面。"
        case .storage: return "保存或导入失败，请在手机上检查文件和存储空间。"
        case .interrupted: return "传输中断，请保持两台设备连接同一 Wi-Fi。"
        }
    }
}

// This is deliberately not a file browser. The only two accepted requests
// are the temporary HTML page and one fixed-length binary upload to that page.
private enum TransferRequest: Equatable {
    static let limit = 512 * 1024 * 1024
    static let maxHeader = 16 * 1024
    case page
    case file(name: String, count: Int)

    static func parse(_ header: Data, authority: String, path: String) throws -> TransferRequest {
        guard header.count <= maxHeader, let text = String(data: header, encoding: .ascii) else {
            throw TransferProblem.invalid
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let line = lines.first else { throw TransferProblem.invalid }
        let request = line.split(separator: " ", omittingEmptySubsequences: false)
        guard request.count == 3, request[2] == "HTTP/1.1" else { throw TransferProblem.invalid }
        guard request[1] == path else { throw TransferProblem.notFound }
        var fields: [String: String] = [:]
        for field in lines.dropFirst() {
            guard let colon = field.firstIndex(of: ":"), colon != field.startIndex else { throw TransferProblem.invalid }
            let key = field[..<colon].lowercased()
            let value = field[field.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard key.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  value.rangeOfCharacter(from: .controlCharacters) == nil, fields[key] == nil else {
                throw TransferProblem.invalid
            }
            fields[key] = value
        }
        guard fields["host"] == authority, fields["transfer-encoding"] == nil,
              fields["expect"] == nil, fields["content-encoding"] == nil else { throw TransferProblem.invalid }
        if request[0] == "GET" {
            guard (fields["content-length"] ?? "0") == "0" else { throw TransferProblem.invalid }
            return .page
        }
        guard request[0] == "POST", fields["origin"] == "http://" + authority,
              fields["content-type"]?.lowercased() == "application/octet-stream",
              let length = fields["content-length"], length.utf8.allSatisfy({ (48...57).contains($0) }),
              let count = Int(length), count > 0 else { throw TransferProblem.invalid }
        guard count <= limit else { throw TransferProblem.large }
        guard let name = fields["x-book-name"]?.removingPercentEncoding,
              name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              validFileName(name), ComicKind.file(name) != nil else { throw TransferProblem.format }
        return .file(name: name, count: count)
    }

    static func checkPrefix(_ prefix: Data, name: String) throws {
        switch ComicKind.file(name) {
        case .pdf:
            guard prefix.range(of: Data("%PDF-".utf8)) != nil else { throw TransferProblem.format }
        case .archive:
            guard prefix.starts(with: [0x50, 0x4b, 3, 4]) else { throw TransferProblem.format }
        default: throw TransferProblem.format
        }
    }
}

private struct TransferHeader {
    private var pending = Data()

    mutating func append(_ bytes: Data, authority: String, path: String) throws -> (TransferRequest, Data)? {
        pending.append(bytes)
        guard let separator = pending.range(of: Data([13, 10, 13, 10])) else {
            guard pending.count <= TransferRequest.maxHeader + 3 else { throw TransferProblem.invalid }
            return nil
        }
        let request = try TransferRequest.parse(pending.prefix(upTo: separator.lowerBound), authority: authority, path: path)
        let body = Data(pending.suffix(from: separator.upperBound))
        pending = Data()
        if request == .page && !body.isEmpty { throw TransferProblem.invalid }
        return (request, body)
    }
}

#if TRANSFER_CHECK
@main
private enum TransferCheck {
    static func main() throws {
        let host = "192.168.2.2:4444", path = "/temporary/"
        let page = "GET \(path) HTTP/1.1\r\nHost: \(host)"
        let body = Data("%PDF-1.5".utf8)
        let post = "POST \(path) HTTP/1.1\r\nHost: \(host)\r\nOrigin: http://\(host)\r\nContent-Type: application/octet-stream\r\nContent-Length: 8\r\nX-Book-Name: %E6%98%9F%20A.PDF"
        func parse(_ text: String) throws -> TransferRequest {
            try TransferRequest.parse(Data(text.utf8), authority: host, path: path)
        }
        let get = try parse(page)
        precondition(get == .page)
        var header = TransferHeader()
        let half = try header.append(Data((post + "\r\n\r").utf8), authority: host, path: path)
        precondition(half == nil)
        let complete = try header.append(Data([10]) + body, authority: host, path: path)
        precondition(complete?.0 == .file(name: "星 A.PDF", count: 8) && complete?.1 == body)
        for invalid in [post + "\r\nContent-Length: 8", post + "\r\nTransfer-Encoding: chunked",
                        post.replacingOccurrences(of: "Length: 8", with: "Length: 536870913"),
                        post.replacingOccurrences(of: "Origin: http:", with: "Origin: https:"),
                        post.replacingOccurrences(of: path, with: "/"),
                        post.replacingOccurrences(of: "A.PDF", with: "%2Fother.zip"),
                        post.replacingOccurrences(of: "A.PDF", with: "a.txt"),
                        post.replacingOccurrences(of: "A.PDF", with: "%00a.pdf"),
                        post + "\r\nX-Pad: " + String(repeating: "x", count: 16384)] {
            precondition((try? parse(invalid)) == nil)
        }
        try TransferRequest.checkPrefix(body, name: "Example.pdf")
        try TransferRequest.checkPrefix(Data([80, 75, 3, 4]), name: "Example.cbz")
        precondition((try? TransferRequest.checkPrefix(body, name: "a.zip")) == nil)
        print("PASS: Wi-Fi transfer request framing, URL, name, type, size, origin and file signatures")
    }
}
#endif

#if os(iOS) && !TRANSFER_CHECK
private enum TransferEvent: Sendable {
    case ready(String)
    case progress(String, Double)
    case imported(String)
    case problem(String)
    case stopped(String)
}

private func wirelessAddress() -> String? {
    var interfaces: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
    defer { freeifaddrs(interfaces) }
    var item: UnsafeMutablePointer<ifaddrs>? = first
    while let current = item {
        let details = current.pointee
        item = details.ifa_next
        guard String(cString: details.ifa_name) == "en0", let address = details.ifa_addr,
              Int32(address.pointee.sa_family) == AF_INET else { continue }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(NI_MAXHOST),
                          nil, 0, NI_NUMERICHOST) == 0 else { continue }
        let value = String(cString: buffer)
        let octets = value.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4 else { continue }
        if octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1])) ||
            (octets[0] == 192 && octets[1] == 168) || (octets[0] == 169 && octets[1] == 254) {
            return value
        }
    }
    return nil
}

// Only the transfer queue owns the connection table, headers and file handles.
// Importing a completed file is the single hand-off to the main actor.
private final class WirelessServer: @unchecked Sendable {
    private final class Client: @unchecked Sendable {
        let socket: NWConnection
        var header = TransferHeader()
        var file: URL?
        var output: FileHandle?
        var expected = 0
        var received = 0
        var lastPercent = -1
        var lastActivity = Date()
        var responding = false
        var importing: Task<Void, Never>?

        init(_ socket: NWConnection) { self.socket = socket }
        func cleanUp() {
            importing?.cancel()
            try? output?.close()
            output = nil
            if let file { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            file = nil
            socket.cancel()
        }
    }

    private let queue = DispatchQueue(label: "io.mangareader.wifi-transfer", qos: .userInitiated)
    private let listener: NWListener
    private let ip: String
    private let path = "/" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + "/"
    private let emit: @MainActor @Sendable (TransferEvent) -> Void
    private let save: @MainActor @Sendable (URL) async throws -> String
    private var authority = ""
    private var clients: [ObjectIdentifier: Client] = [:]
    private var active: Client?
    private var stopped = false
    private var timer: DispatchSourceTimer?

    init(emit: @escaping @MainActor @Sendable (TransferEvent) -> Void,
         save: @escaping @MainActor @Sendable (URL) async throws -> String) throws {
        guard let ip = wirelessAddress(), let address = IPv4Address(ip) else { throw TransferProblem.noWiFi }
        self.ip = ip
        self.emit = emit
        self.save = save
        let options = NWParameters.tcp
        options.requiredInterfaceType = .wifi
        options.includePeerToPeer = false
        options.requiredLocalEndpoint = .hostPort(host: .ipv4(address), port: .any)
        listener = try NWListener(using: options)
    }

    func start() {
        listener.newConnectionHandler = { [weak self] socket in
            guard let self else { socket.cancel(); return }
            self.accept(socket)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, !self.stopped else { return }
            switch state {
            case .ready:
                guard let port = self.listener.port else { self.shutdown("无法分配传书端口。"); return }
                self.authority = "\(self.ip):\(port.rawValue)"
                self.notify(.ready("http://" + self.authority + self.path))
            case .failed, .waiting:
                self.shutdown("无法开启传书，请检查 Wi-Fi 和系统的本地网络权限。")
            default: break
            }
        }
        let sweep = DispatchSource.makeTimerSource(queue: queue)
        sweep.schedule(deadline: .now() + 5, repeating: 5)
        sweep.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            guard self.ip == wirelessAddress() else { self.shutdown("Wi-Fi 地址已变化，请重新开启传书。"); return }
            for client in Array(self.clients.values) where client.importing == nil && Date().timeIntervalSince(client.lastActivity) > 30 {
                self.close(client)
            }
        }
        timer = sweep
        sweep.resume()
        listener.start(queue: queue)
    }

    func stop() {
        listener.cancel()
        queue.async { self.shutdown(nil) }
    }

    private func shutdown(_ error: String?) {
        guard !stopped else { return }
        stopped = true
        listener.cancel()
        timer?.cancel()
        timer = nil
        for client in Array(clients.values) { close(client) }
        if let error { notify(.stopped(error)) }
    }

    private func notify(_ event: TransferEvent) {
        let emit = emit
        DispatchQueue.main.async { emit(event) }
    }

    private func accept(_ socket: NWConnection) {
        guard !stopped, !authority.isEmpty, clients.count < 8 else { socket.cancel(); return }
        let client = Client(socket)
        clients[ObjectIdentifier(client)] = client
        socket.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .ready: self.receive(client)
            case .failed, .cancelled: self.close(client)
            default: break
            }
        }
        socket.start(queue: queue)
    }

    private func close(_ client: Client) {
        guard clients.removeValue(forKey: ObjectIdentifier(client)) != nil else { return }
        if active === client {
            active = nil
            if !stopped, !client.responding { notify(.problem(TransferProblem.interrupted.message)) }
        }
        client.cleanUp()
    }

    private func receive(_ client: Client) {
        client.socket.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self, weak client] data, _, ended, error in
            guard let self, let client, !self.stopped, !client.responding else { return }
            guard error == nil, let data, !data.isEmpty else { self.close(client); return }
            client.lastActivity = Date()
            do {
                try self.consume(data, from: client)
                guard !client.responding, client.importing == nil else { return }
                if ended { self.close(client) } else { self.receive(client) }
            } catch {
                self.reject(client, error as? TransferProblem ?? .storage)
            }
        }
    }

    private func consume(_ data: Data, from client: Client) throws {
        var body = data
        if client.file == nil {
            guard let (request, remainder) = try client.header.append(data, authority: authority, path: path) else { return }
            switch request {
            case .page:
                respond(client, text: Self.webPage, html: true)
                return
            case .file(let name, let count):
                guard active == nil else { throw TransferProblem.busy }
                active = client
                let files = FileManager.default
                let folder = files.temporaryDirectory.appending(path: "WiFi-" + UUID().uuidString, directoryHint: .isDirectory)
                try files.createDirectory(at: folder, withIntermediateDirectories: false)
                let url = folder.appendingPathComponent(name, isDirectory: false)
                client.file = url
                guard files.createFile(atPath: url.path, contents: nil) else { throw TransferProblem.storage }
                client.output = try FileHandle(forWritingTo: url)
                client.expected = count
                body = remainder
            }
        }
        guard let file = client.file, let output = client.output,
              body.count <= client.expected - client.received else { throw TransferProblem.invalid }
        try output.write(contentsOf: body)
        client.received += body.count
        let percent = client.received * 100 / client.expected
        if percent != client.lastPercent {
            client.lastPercent = percent
            notify(.progress(file.lastPathComponent, Double(client.received) / Double(client.expected)))
        }
        guard client.received == client.expected else { return }
        try output.close()
        client.output = nil
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        try TransferRequest.checkPrefix(try input.read(upToCount: 1024) ?? Data(), name: file.lastPathComponent)
        // The import task now owns the temporary directory, including cancellation.
        client.file = nil
        let save = save
        client.importing = Task { @MainActor [weak self, weak client] in
            defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            let imported: String?
            do {
                try Task.checkCancellation()
                imported = try await save(file)
            } catch { imported = nil }
            guard !Task.isCancelled, let self, let client else { return }
            self.queue.async { [weak self, weak client] in
                guard let self, let client, !self.stopped, self.active === client else { return }
                client.importing = nil
                if let imported {
                    self.notify(.imported(imported))
                    self.respond(client, text: "已导入手机书库。")
                } else { self.reject(client, .storage) }
            }
        }
    }

    private func reject(_ client: Client, _ reason: TransferProblem) {
        if active === client { notify(.problem(reason.message)) }
        respond(client, status: reason.status, text: reason.message)
    }

    private func respond(_ client: Client, status: String = "200 OK", text: String, html: Bool = false) {
        client.responding = true
        let body = Data(text.utf8)
        var response = Data([
            "HTTP/1.1 " + status, "Content-Type: text/\(html ? "html" : "plain"); charset=utf-8",
            "Content-Length: \(body.count)", "Connection: close", "Cache-Control: no-store",
            "Referrer-Policy: no-referrer", "X-Content-Type-Options: nosniff",
            "Content-Security-Policy: default-src 'none'; connect-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-ancestors 'none'",
            "", ""
        ].joined(separator: "\r\n").utf8)
        response.append(body)
        client.socket.send(content: response, contentContext: .finalMessage, isComplete: true,
                           completion: .contentProcessed { [weak self, weak client] _ in
            if let client { self?.close(client) }
        })
    }

    private static let webPage = """
    <!doctype html><html lang="zh-Hans"><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <title>漫画书库 · Wi-Fi 传书</title>
    <style>
    :root{color-scheme:light dark;font:16px system-ui,sans-serif}
    body{max-width:30rem;margin:14vh auto;padding:0 24px}h1{font-size:25px}
    p{line-height:1.6;opacity:.78}input,progress,button{width:100%;margin:12px 0;box-sizing:border-box}
    button{border:0;border-radius:14px;padding:14px;background:#235cb8;color:white;font:inherit}
    button:disabled{opacity:.45}output{display:block;overflow-wrap:anywhere}
    </style><h1>发送到漫画书库</h1>
    <p>请选择一个 PDF、CBZ 或 ZIP，最大 512 MiB。传输时请保持手机停留在传书页面。</p>
    <input aria-label="选择漫画" type="file" accept=".pdf,.cbz,.zip">
    <button disabled>发送到手机</button><progress hidden max="1" value="0"></progress>
    <output aria-live="polite"></output>
    <script>
    const input=document.querySelector('input'), send=document.querySelector('button'),
          statusText=document.querySelector('output'), bar=document.querySelector('progress');
    input.onchange=()=>{send.disabled=!input.files.length;statusText.textContent='';bar.hidden=true};
    send.onclick=()=>{
      const file=input.files[0]; if(!file) return;
      if(file.size<1||file.size>536870912){statusText.textContent='文件为空或超过 512 MiB。';return}
      const xhr=new XMLHttpRequest();
      xhr.open('POST',location.pathname);
      xhr.setRequestHeader('Content-Type','application/octet-stream');
      xhr.setRequestHeader('X-Book-Name',encodeURIComponent(file.name));
      send.disabled=input.disabled=true;bar.value=0;bar.hidden=false;statusText.textContent='正在发送…';
      xhr.upload.onprogress=e=>{if(e.lengthComputable)bar.value=e.loaded/e.total};
      xhr.upload.onload=()=>{statusText.textContent='手机正在导入…'};
      xhr.onload=()=>{statusText.textContent=xhr.responseText;if(xhr.status===200)input.value=''};
      xhr.onerror=()=>{statusText.textContent='连接中断，请先查看手机书库，确认传输结果。'};
      xhr.onloadend=()=>{input.disabled=false;send.disabled=!input.files.length};
      xhr.send(file);
    };
    </script></html>
    """
}

@MainActor
private final class TransferController: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var address: String?
    @Published private(set) var progress: Double?
    @Published private(set) var status: String?
    @Published private(set) var failure: String?
    private var server: WirelessServer?
    private var generation = UUID()

    func start(library: LibraryStore) {
        guard !running else { return }
        let generation = UUID()
        self.generation = generation
        failure = nil
        status = nil
        do {
            let server = try WirelessServer { [weak self] event in
                guard let self, self.generation == generation else { return }
                switch event {
                case .ready(let address): self.address = address
                case .progress(let name, let fraction):
                    self.progress = fraction
                    self.status = (fraction == 1 ? "正在导入 " : "正在接收 ") + name
                    self.failure = nil
                case .imported(let name):
                    self.status = "已加入书库 · " + name
                    self.progress = nil
                case .problem(let message):
                    self.status = nil
                    self.progress = nil
                    self.failure = message
                case .stopped(let message):
                    self.stop()
                    self.failure = message
                }
            } save: { [weak self] url in
                guard self?.generation == generation else { throw CancellationError() }
                guard let entry = try await library.importURL(url, parent: LibraryStore.rootID, keepBoth: true) else {
                    throw ComicError.emptyImport
                }
                return entry.name
            }
            self.server = server
            running = true
            server.start()
        } catch {
            failure = (error as? TransferProblem)?.message ?? "无法开启传书，请检查 Wi-Fi 和本地网络权限。"
        }
    }

    func stop() {
        generation = UUID()
        server?.stop()
        server = nil
        running = false
        progress = nil
        address = nil
        status = nil
        failure = nil
    }

    deinit { server?.stop() }
}

struct WirelessTransferView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.scenePhase) private var phase
    @StateObject private var controller = TransferController()
    @State private var copied = false

    var body: some View {
        List {
            Section {
                Label("连接同一个 Wi-Fi", systemImage: "wifi")
                Text("在电脑浏览器输入下方的临时地址，选择文件并发送。传输期间请保持此页面打开。")
                    .font(.subheadline).foregroundStyle(.secondary)
            } footer: {
                Text("仅支持局域网 IPv4。一次传入一个 PDF、CBZ 或 ZIP，单个文件最大 512 MiB。同名文件会保留两份。")
            }
            Section {
                if let address = controller.address {
                    Text(address).font(.body.monospaced()).textSelection(.enabled)
                        .accessibilityIdentifier("wifi.address")
                    Button(copied ? "已拷贝地址" : "拷贝地址", systemImage: "doc.on.doc") {
                        UIPasteboard.general.setItems([["public.utf8-plain-text": address]],
                                                      options: [.expirationDate: Date().addingTimeInterval(600)])
                        copied = true
                    }
                } else if controller.running { ProgressView("正在开启传书…") }
                if let progress = controller.progress { ProgressView(value: progress) }
                if let status = controller.status { Text(status).font(.subheadline) }
                if let failure = controller.failure {
                    Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                }
                if controller.running {
                    Button("停止传书", role: .destructive) { controller.stop() }
                        .accessibilityIdentifier("wifi.stop")
                } else {
                    Button("开启 Wi-Fi 传书", systemImage: "antenna.radiowaves.left.and.right") {
                        copied = false
                        controller.start(library: library)
                    }
                    .disabled(phase != .active || library.importing)
                    .accessibilityIdentifier("wifi.start")
                }
            } footer: {
                Text("请仅在可信的 Wi-Fi 下使用。网页通过 HTTP 明文传输，知道临时地址的设备可向书库添加文件。离开页面或切到后台会自动关闭。")
            }
        }
        .navigationTitle("WiFi 传书")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: phase) { _, state in if state == .background { controller.stop() } }
        .onDisappear { controller.stop() }
    }
}
#endif
