import CoreGraphics
import Foundation

/// Core Graphics asks for PDF objects through random-access callbacks. All PDF
/// parsing and network waits run on a dedicated queue, never the UI thread.
final class RemotePDF: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MangaReader.RemotePDF", qos: .userInitiated)
    private let client: DAVClient
    private let url: URL
    private var document: Document?

    init(client: DAVClient, url: URL) { self.client = client; self.url = url }

    func count() async throws -> Int {
        try await perform { document in
            document.bytes.readingPage = false
            // Owner/permission protection does not mean an opening password is
            // required. Use the actual unlocked state, like PDFKit's isLocked.
            if document.pdf.isEncrypted && !document.pdf.isUnlocked {
                _ = "".withCString { document.pdf.unlockWithPassword($0) }
            }
            guard document.pdf.isUnlocked else { throw ComicError.lockedPDF }
            let count = document.pdf.numberOfPages
            if let error = document.bytes.failure { throw error }
            guard count > 0 else { throw ComicError.unreadablePDF }
            guard count <= 20000 else {
                throw ComicError.remote("这本 PDF 超过 20000 页，请下载离线阅读。")
            }
            return count
        }
    }

    func page(_ index: Int) async throws -> URL {
        try await perform { document in try document.page(index) }
    }

    func pageData(_ index: Int) async throws -> Data {
        try await perform { document in try Data(contentsOf: document.page(index)) }
    }

    /// Release byte blocks under memory pressure without opening a new session.
    func trimMemory() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.document?.bytes.clearCache()
                continuation.resume()
            }
        }
    }

    private func perform<T: Sendable>(_ work: @escaping @Sendable (Document) throws -> T) async throws -> T {
        let cancellation = ReadCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    var activeDocument: Document?
                    do {
                        try cancellation.check()
                        let document: Document
                        if let current = self.document { document = current }
                        else {
                            document = try Document(client: self.client, url: self.url, cancellation: cancellation)
                            self.document = document
                        }
                        activeDocument = document
                        document.bytes.cancellation = cancellation
                        document.bytes.failure = nil
                        let value = try work(document)
                        if let error = document.bytes.failure { throw error }
                        try cancellation.check()
                        continuation.resume(returning: value)
                    } catch {
                        let failure = activeDocument?.bytes.failure ?? error
                        // A queued or already-completed request can be cancelled without disturbing the parser.
                        // A failed Core Graphics byte callback can leave partial PDF state behind.
                        if let activeDocument, !(error is CancellationError) || activeDocument.bytes.failure != nil {
                            self.document = nil
                        }
                        continuation.resume(throwing: failure)
                    }
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    private final class Document {
        let bytes: PDFBytes
        let pdf: CGPDFDocument
        private let workspace: OnlinePDFFolder
        private var pages: [(Int, URL, Int)] = []

        init(client: DAVClient, url: URL, cancellation: ReadCancellation) throws {
            let bytes = try PDFBytes(client: client, url: url, cancellation: cancellation)
            let retained = Unmanaged.passRetained(bytes)
            var callbacks = CGDataProviderDirectCallbacks(version: 0, getBytePointer: nil, releaseBytePointer: nil,
                getBytesAtPosition: { info, buffer, position, count in
                    guard let info else { return 0 }
                    let source = Unmanaged<PDFBytes>.fromOpaque(info).takeUnretainedValue()
                    do {
                        let data = try source.read(at: Int64(position), count: count)
                        data.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), count: data.count)
                        return data.count
                    } catch { source.failure = error; return 0 }
                }, releaseInfo: { info in
                    if let info { Unmanaged<PDFBytes>.fromOpaque(info).release() }
                })
            guard let provider = CGDataProvider(directInfo: retained.toOpaque(), size: off_t(bytes.length), callbacks: &callbacks) else {
                retained.release(); throw ComicError.unreadablePDF
            }
            guard let pdf = CGPDFDocument(provider) else { throw bytes.failure ?? ComicError.unreadablePDF }
            if let error = bytes.failure { throw error }
            self.bytes = bytes
            self.pdf = pdf
            workspace = try OnlinePDFFolder()
        }

        func page(_ index: Int) throws -> URL {
            try bytes.cancellation.check()
            bytes.readingPage = true
            if let existing = pages.firstIndex(where: { $0.0 == index }) {
                let value = pages.remove(at: existing); pages.append(value); return value.1
            }
            guard index >= 0, index < pdf.numberOfPages, let page = pdf.page(at: index + 1) else { throw ComicError.invalidImage }
            let sourceBox = page.getBoxRect(.cropBox)
            let rotated = abs(page.rotationAngle) % 180 == 90
            var box = CGRect(x: 0, y: 0, width: rotated ? sourceBox.height : sourceBox.width,
                             height: rotated ? sourceBox.width : sourceBox.height)
            guard box.width > 0, box.height > 0 else { throw ComicError.invalidImage }
            let target = workspace.url.appending(path: "\(index).pdf")
            guard let context = CGContext(target as CFURL, mediaBox: &box, nil) else { throw ComicError.invalidImage }
            context.beginPDFPage(nil)
            context.concatenate(page.getDrawingTransform(.cropBox, rect: box, rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(page)
            context.endPDFPage()
            context.closePDF()
            if let error = bytes.failure { try? FileManager.default.removeItem(at: target); throw error }
            let size = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= 64 * 1024 * 1024 else {
                try? FileManager.default.removeItem(at: target); throw ComicError.largeImage
            }
            pages.append((index, target, size))
            // Keep a larger nearby-page window, with a shared disk byte ceiling.
            while pages.count > 9 || pages.reduce(0, { $0 + $1.2 }) > 128 * 1024 * 1024 {
                try? FileManager.default.removeItem(at: pages.removeFirst().1)
            }
            return target
        }
    }
}

private final class ReadCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func check() throws {
        lock.lock(); let value = cancelled; lock.unlock()
        if value { throw CancellationError() }
    }
}

private final class RangeResult: @unchecked Sendable {
    let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var value: Result<DAVRangeChunk, Error>?
    func finish(_ result: Result<DAVRangeChunk, Error>) {
        lock.lock(); value = result; lock.unlock(); ready.signal()
    }
    func get() throws -> DAVRangeChunk {
        lock.lock(); let result = value!; lock.unlock(); return try result.get()
    }
}

/// A bounded 150 MiB LRU: 16 KiB for the PDF index, 256 KiB for page resources.
private final class PDFBytes {
    let client: DAVClient
    let url: URL
    let session: URLSession
    private(set) var length: Int64 = 0
    private var etag: String?
    var cancellation: ReadCancellation
    var failure: Error?
    private var blocks: [(Int64, Data)] = []
    var readingPage = false
    private var cachedBytes = 0

    init(client: DAVClient, url: URL, cancellation: ReadCancellation) throws {
        self.client = client; self.url = url; self.cancellation = cancellation
        session = client.makeSession()
        do {
            let probe = try fetch(0..<1)
            length = probe.total; etag = probe.etag
        } catch { session.invalidateAndCancel(); throw error }
    }

    deinit { session.invalidateAndCancel() }

    private func fetch(_ range: Range<Int64>) throws -> DAVRangeChunk {
        try cancellation.check()
        let result = RangeResult()
        let client = client, url = url, etag = etag, session = session
        let task = Task.detached {
            do { result.finish(.success(try await client.range(url, bytes: range, validator: etag, session: session))) }
            catch { result.finish(.failure(error)) }
        }
        do {
            while result.ready.wait(timeout: .now() + 0.1) == .timedOut { try cancellation.check() }
            return try result.get()
        } catch { task.cancel(); throw error }
    }

    func clearCache() { blocks.removeAll(); cachedBytes = 0 }

    func read(at position: Int64, count: Int) throws -> Data {
        try cancellation.check()
        guard position >= 0, position < length, count > 0 else { return Data() }
        var position = position
        let end = position + min(Int64(count), length - position)
        var data = Data()
        while position < end {
            try cancellation.check()
            let block: Data
            let start: Int64
            if let found = blocks.firstIndex(where: { position >= $0.0 && position < $0.0 + Int64($0.1.count) }) {
                let cached = blocks.remove(at: found); blocks.append(cached); start = cached.0; block = cached.1
            } else {
                let blockSize: Int64 = readingPage ? 262144 : 16384
                start = position / blockSize * blockSize
                let chunk = try fetch(start..<min(length, start + blockSize))
                guard chunk.total == length, etag == nil || chunk.etag == etag else {
                    throw ComicError.remote("远程 PDF 已更新，请关闭后重新打开。")
                }
                block = chunk.data; blocks.append((start, block)); cachedBytes += block.count
                while cachedBytes > 150 * 1024 * 1024 { cachedBytes -= blocks.removeFirst().1.count }
            }
            let offset = Int(position - start)
            let size = min(Int(end - position), block.count - offset)
            guard size > 0 else { throw ComicError.invalidArchive }
            data.append(block.subdata(in: offset..<offset + size))
            position += Int64(size)
        }
        return data
    }
}
