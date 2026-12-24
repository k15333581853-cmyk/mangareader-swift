import AVFoundation
import Foundation
import UniformTypeIdentifiers

// All request offsets are byte positions within this one resource. AVFoundation can ask
// past EOF before it knows the file size, or ignore requestedLength and ask through EOF.
private struct DAVAudioResourceBounds {
    let length: Int64
    let etag: String?
    static let chunkSize: Int64 = 256 * 1024

    func window(offset: Int64, count: Int64, current: Int64, toEnd: Bool) throws -> Range<Int64> {
        guard offset >= 0, current >= 0, toEnd || count >= 0 else { throw DAVAudioIssue.invalidRange }
        let start = min(length, max(offset, current))
        let remaining = length - min(offset, length)
        let end = toEnd ? length : min(offset, length) + min(count, remaining)
        guard start <= end else { throw DAVAudioIssue.invalidRange }
        return start..<end
    }

    func validate(_ chunk: DAVRangeChunk, for bytes: Range<Int64>) throws {
        guard chunk.total == length, chunk.etag == etag else { throw DAVAudioIssue.changed }
        guard bytes.lowerBound >= 0, bytes.upperBound <= length, !bytes.isEmpty,
              bytes.count <= Self.chunkSize, chunk.data.count == bytes.count else { throw DAVAudioIssue.invalidRange }
    }
}

private enum DAVAudioIssue: LocalizedError {
    case invalidRange, changed, unavailable
    var errorDescription: String? { text }

    var text: String {
        switch self {
        case .invalidRange: return "服务器未返回有效的分段音频，请先导入本机播放。"
        case .changed: return "服务器上的音频已经变更，请重新打开。"
        case .unavailable: return "无法播放这段在线音频，请检查连接或导入本机播放。"
        }
    }

    static func message(_ error: Error) -> String {
        if let known = error as? Self { return known.text }
        // The shared range transport also serves PDFs. Translate only its known errors;
        // arbitrary URLSession/AVFoundation diagnostics can contain server URLs.
        if case let ComicError.remote(detail) = error {
            if detail.contains("不支持") || detail.contains("分段") { return Self.invalidRange.text }
            if detail.contains("已更新") { return Self.changed.text }
            if detail.contains("无法登录") { return "请检查 WebDAV 账号和目录权限。" }
            if detail.contains("找不到") { return "服务器上没有这段音频。" }
        }
        return Self.unavailable.text
    }
}

// This session authenticates only the selected URL via DAVClient.range. A redirect
// is never necessary for a single resource and must not carry that authorization.
private final class DAVAudioNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor private final class DAVAudioLoader: NSObject, @preconcurrency AVAssetResourceLoaderDelegate {
    let alias: URL
    private let url: URL
    private let client: DAVClient
    private let session: URLSession
    private let contentType: String
    private var bounds: DAVAudioResourceBounds?
    private var jobs: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var stopped = false
    private(set) var failure: String?

    init(url: URL, client: DAVClient) throws {
        let ext = url.pathExtension.lowercased()
        guard DAVAddress.permits(url, under: client.source.root), AudioKind.extensions.contains(ext),
              let alias = URL(string: "mangadav-audio://media/\(UUID().uuidString).\(ext)") else {
            throw DAVAudioIssue.unavailable
        }
        self.alias = alias
        self.url = url
        self.client = client
        contentType = UTType(filenameExtension: ext == "m4b" ? "m4a" : ext)?.identifier ?? UTType.audio.identifier
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 180
        config.httpMaximumConnectionsPerHost = 2
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        session = URLSession(configuration: config, delegate: DAVAudioNoRedirect(), delegateQueue: nil)
        super.init()
    }

    deinit { session.invalidateAndCancel() }

    func prepare() async throws {
        guard !stopped else { throw CancellationError() }
        if bounds != nil { return }
        let first = try await client.range(url, bytes: 0..<1, session: session)
        try Task.checkCancellation()
        guard first.total > 0 else { throw DAVAudioIssue.invalidRange }
        let verified = DAVAudioResourceBounds(length: first.total, etag: first.etag)
        try verified.validate(first, for: 0..<1)
        if first.total > 1 {
            let last = (first.total - 1)..<first.total
            let tail = try await client.range(url, bytes: last, validator: verified.etag, session: session)
            try verified.validate(tail, for: last)
        }
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        bounds = verified
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        for task in jobs.values { task.cancel() }
        jobs.removeAll()
        session.invalidateAndCancel()
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard !stopped, request.request.url == alias, let bounds else { return false }
        let id = ObjectIdentifier(request)
        if jobs[id] != nil { return true }
        jobs[id] = Task { [weak self, request] in
            guard let self else { return }
            defer { self.jobs.removeValue(forKey: id) }
            do {
                try Task.checkCancellation()
                if let info = request.contentInformationRequest {
                    info.contentType = self.contentType
                    info.contentLength = bounds.length
                    info.isByteRangeAccessSupported = true
                }
                if let data = request.dataRequest {
                    let bytes = try bounds.window(offset: data.requestedOffset, count: Int64(data.requestedLength),
                                                  current: data.currentOffset, toEnd: data.requestsAllDataToEndOfResource)
                    var cursor = bytes.lowerBound
                    while cursor < bytes.upperBound {
                        try Task.checkCancellation()
                        let end = cursor + min(DAVAudioResourceBounds.chunkSize, bytes.upperBound - cursor)
                        let slice = cursor..<end
                        let chunk = try await self.client.range(self.url, bytes: slice, validator: bounds.etag, session: self.session)
                        try Task.checkCancellation()
                        guard !request.isCancelled, !self.stopped else { return }
                        try bounds.validate(chunk, for: slice)
                        data.respond(with: chunk.data)
                        cursor = end
                    }
                }
                if !self.stopped && !request.isCancelled { request.finishLoading() }
            } catch {
                guard !self.stopped, !Task.isCancelled, !request.isCancelled else { return }
                let message = DAVAudioIssue.message(error)
                self.failure = message
                request.finishLoading(with: NSError(domain: "MangaReader.AudioStream", code: 1,
                                                     userInfo: [NSLocalizedDescriptionKey: message]))
            }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        jobs[ObjectIdentifier(request)]?.cancel()
    }
}

/// Keep this handle alive until all consumers have finished with the asset.
@MainActor final class DAVAudioAsset {
    private let loader: DAVAudioLoader
    private let asset: AVURLAsset
    var failure: String? { loader.failure }

    init(url: URL, client: DAVClient) throws {
        loader = try DAVAudioLoader(url: url, client: client)
        asset = AVURLAsset(url: loader.alias, options: [
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
        ])
        asset.resourceLoader.setDelegate(loader, queue: .main)
    }

    func prepare() async throws -> AVURLAsset {
        do {
            try await loader.prepare()
            return asset
        } catch {
            close()
            throw error
        }
    }

    func close() {
        loader.stop()
        asset.resourceLoader.setDelegate(nil, queue: nil)
        asset.cancelLoading()
    }
}

@MainActor final class DAVAudioStream {
    private var token: UUID?
    private var media: DAVAudioAsset?
    private var player: AVQueuePlayer?
    private var item: AVPlayerItem?
    private var asset: AVURLAsset?
    private var preparing: Task<Void, Never>?
    private var starting: Task<Void, Never>?
    private var status: NSKeyValueObservation?
    private var control: NSKeyValueObservation?
    private var notifications: [NSObjectProtocol] = []
    private var clock: Any?
    private var deliver: (@MainActor @Sendable (AudioOutput.Event) -> Void)?
    private var speed: Float = 1
    private var duration = 0.0
    private var startOffset = 0.0
    private var mayPlay = false
    private var started = false

    func play(_ track: AudioTrack, client: DAVClient, offset: Double, rate: Float,
              deliver: @escaping @MainActor @Sendable (AudioOutput.Event) -> Void) {
        stop()
        let generation = UUID()
        token = generation
        self.deliver = deliver
        speed = Self.validRate(rate)
        startOffset = offset.isFinite ? max(0, offset) : 0
        do {
            let source = try DAVAudioAsset(url: track.url, client: client)
            media = source
            preparing = Task { [weak self, source] in
                do {
                    let asset = try await source.prepare()
                    guard !Task.isCancelled, let self, self.token == generation else { return }
                    self.attach(asset, generation: generation)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.finish(.failed(DAVAudioIssue.message(error)), generation: generation)
                }
            }
        } catch { finish(.failed(DAVAudioIssue.message(error)), generation: generation) }
    }

    private func attach(_ asset: AVURLAsset, generation: UUID) {
        self.asset = asset
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 8
        self.item = item
        let queue = AVQueuePlayer()
        player = queue
        queue.actionAtItemEnd = .pause
        status = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.statusChanged(generation) }
        }
        control = queue.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.reportPlayback(generation, tick: false) }
        }
        let center = NotificationCenter.default
        notifications = [
            center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.finish(.ended, generation: generation) }
            },
            center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.failed(generation) }
            }
        ]
        clock = queue.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reportPlayback(generation, tick: true) }
        }
        queue.insert(item, after: nil)
    }

    private func statusChanged(_ generation: UUID) {
        guard token == generation, let item, let player, let asset else { return }
        if item.status == .failed { failed(generation); return }
        guard item.status == .readyToPlay, starting == nil else { return }
        let offset = startOffset
        starting = Task { [weak self, weak player] in
            do {
                var seconds = item.duration.seconds
                if !seconds.isFinite || seconds <= 0 { seconds = try await asset.load(.duration).seconds }
                guard seconds.isFinite, seconds > 0 else { throw DAVAudioIssue.unavailable }
                guard !Task.isCancelled, let player else { return }
                let target = offset < seconds - 0.05 ? offset : 0
                if target > 0 {
                    let time = CMTime(seconds: target, preferredTimescale: 600)
                    guard await player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) else {
                        throw DAVAudioIssue.unavailable
                    }
                }
                guard !Task.isCancelled, let self, self.token == generation else { return }
                self.duration = seconds
                self.mayPlay = true
                player.defaultRate = self.speed
                player.play()
            } catch {
                guard !Task.isCancelled else { return }
                self?.failed(generation)
            }
        }
    }

    private func reportPlayback(_ generation: UUID, tick: Bool) {
        guard token == generation, mayPlay, let player, player.timeControlStatus == .playing else { return }
        let position = player.currentTime().seconds
        guard position.isFinite, position >= 0 else { return }
        if !started {
            started = true
            deliver?(.started(position, duration))
        } else if tick {
            deliver?(.position(position))
        }
    }

    private func failed(_ generation: UUID) {
        finish(.failed(media?.failure ?? DAVAudioIssue.unavailable.text), generation: generation)
    }

    private func finish(_ event: AudioOutput.Event, generation: UUID) {
        guard token == generation else { return }
        let callback = deliver
        stop()
        callback?(event)
    }

    private static func validRate(_ rate: Float) -> Float { rate.isFinite ? min(2, max(0.5, rate)) : 1 }

    func setRate(_ rate: Float) {
        speed = Self.validRate(rate)
        player?.defaultRate = speed
        if mayPlay { player?.rate = speed }
    }

    func stop() {
        token = nil
        deliver = nil
        preparing?.cancel(); preparing = nil
        starting?.cancel(); starting = nil
        status?.invalidate(); status = nil
        control?.invalidate(); control = nil
        for observer in notifications { NotificationCenter.default.removeObserver(observer) }
        notifications.removeAll()
        if let clock { player?.removeTimeObserver(clock) }
        clock = nil
        media?.close()
        item?.cancelPendingSeeks()
        player?.pause()
        player?.removeAllItems()
        player = nil
        item = nil
        asset = nil
        media = nil
        mayPlay = false
        started = false
        duration = 0
    }
}
