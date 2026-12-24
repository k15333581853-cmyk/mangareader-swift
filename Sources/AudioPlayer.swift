import AVFoundation
import Foundation
import MediaPlayer
import Observation

/// Both shelves use the same audio session. Only the playing file is open.
@Observable @MainActor
final class AudioPlayer: NSObject {
    private(set) var current: AudioTrack?
    private(set) var playing = false
    private(set) var preparing = false
    private(set) var position = 0.0
    private(set) var duration = 0.0
    private(set) var rate: Float = 1
    private(set) var sleepUntil: Date?
    var failure: String?
    private var queue = AudioQueue()
    var playlist: AudioPlaylist? { queue.playlist }
    var mode = AudioPlaybackMode.sequential {
        didSet {
            guard let current, oldValue != mode else { return }
            UserDefaults.standard.set(mode.rawValue, forKey: "audio.mode." + current.kind.rawValue)
            queue.resetHistory()
        }
    }

    @ObservationIgnored private var catalog: AudioCatalog?
    @ObservationIgnored private let output = AudioOutput()
    @ObservationIgnored private var request = UUID()
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var ticks = 0
    @ObservationIgnored private var sleepTask: Task<Void, Never>?
    @ObservationIgnored private var resumeAfterInterruption = false
    @ObservationIgnored private var commands: [(MPRemoteCommand, Any)] = []

    deinit {
        timeout?.cancel()
        output.stop()
        sleepTask?.cancel()
        for (command, token) in commands { command.removeTarget(token) }
    }

    func refreshQueue() {
        if let catalog { queue.refresh(in: catalog) }
    }

    func playRecent(_ track: AudioTrack, catalog: AudioCatalog) {
        do {
            let list = try queue.restore(for: track, catalog: catalog)
            play(track, catalog: catalog, playlist: list)
        } catch { failure = error.localizedDescription }
    }

    func play(_ track: AudioTrack, catalog: AudioCatalog, playlist: AudioPlaylist? = nil) {
        do {
            guard let fresh = try catalog.track(id: track.id) else {
                failure = "这份音频已移除，请重新添加。"
                return
            }
            guard fresh.sourceID == nil, fresh.url.isFileURL else {
                failure = "这是旧版远程记录，请先在「连接」下载并导入音频。"
                return
            }
            if let playlist, try !catalog.contains(fresh, in: playlist) {
                failure = "这份音频已移出播放列表。"
                return
            }
            // A track can belong to multiple lists. Re-selecting the playing
            // item changes its queue without interrupting the audio.
            queue.select(playlist)
            if current?.id == fresh.id {
                queue.remember(fresh)
                if !playing { resume() }
                return
            }
            load(fresh, catalog: catalog, offset: fresh.position)
        } catch { failure = error.localizedDescription }
    }

    private func load(_ track: AudioTrack, catalog: AudioCatalog, offset: Double) {
        if current?.kind != track.kind { setTimer(minutes: 0) }
        if playing { persist() }
        cancelRequest()
        self.catalog = catalog
        let changedKind = current?.kind != track.kind
        current = track
        if changedKind { mode = AudioPlaybackMode.stored(for: track.kind) }
        duration = track.duration
        position = offset.isFinite && (duration == 0 || offset < duration - 0.1) ? max(0, offset) : 0
        let saved = UserDefaults.standard.float(forKey: "audiobook.rate")
        rate = track.kind == .book && (0.5...2.0).contains(saved) ? saved : 1
        resume()
    }

    func toggle() {
        if playing || preparing { pause() } else { resume() }
    }

    private func cancelRequest() {
        request = UUID()
        timeout?.cancel()
        timeout = nil
        preparing = false
        playing = false
        resumeAfterInterruption = false
    }

    private func resume() {
        guard !playing, !preparing, let current else { return }
        if duration > 0 && position >= duration - 0.05 { position = 0 }
        failure = nil
        preparing = true
        resumeAfterInterruption = false
        request = UUID()
        let token = request
        guard current.sourceID == nil, current.url.isFileURL else {
            receive(.failed("这是旧版远程记录，请先在「连接」下载并导入音频。"))
            return
        }
        timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            guard let self, self.request == token, self.preparing else { return }
            self.cancelRequest()
            self.output.stop()
            self.releaseControls()
            self.failure = "启动播放超时，请检查声音输出设备后重试。"
        }
        let deliver: @MainActor @Sendable (AudioOutput.Event) -> Void = { [weak self] event in
            guard let self, self.request == token else { return }
            self.receive(event)
        }
        output.play(current, offset: position, rate: rate, deliver: deliver)
    }

    private func receive(_ event: AudioOutput.Event) {
        switch event {
        case let .started(seconds, total):
            timeout?.cancel()
            preparing = false
            playing = true
            position = seconds
            duration = total
            if let current {
                queue.remember(current)
            }
            ticks = 0
            installControls()
            publish()
            persist()
        case let .position(seconds):
            guard playing else { return }
            position = seconds
            ticks += 1
            if ticks >= 10 { persist(); ticks = 0 }
        case .ended:
            finish()
        case let .failed(message):
            if playing { persist() }
            cancelRequest()
            output.stop()
            releaseControls()
            failure = message
        }
    }

    private func pause(releaseSession: Bool = true) {
        let wasPlaying = playing
        cancelRequest()
        let token = request
        if wasPlaying { persist() }
        publish()
        output.pause(releaseSession: releaseSession) { [weak self] seconds in
            guard let self, wasPlaying, self.request == token else { return }
            self.position = seconds
            self.persist()
            self.publish()
        }
    }

    func stop() {
        if playing { persist() }
        cancelRequest()
        queue.select(nil)
        output.stop()
        setTimer(minutes: 0)
        catalog = nil
        current = nil
        position = 0
        duration = 0
        rate = 1
        releaseControls()
    }

    func persist() {
        guard let catalog, let current else { return }
        do { try catalog.save(current, position: position) }
        catch { failure = "保存播放进度失败。\(error.localizedDescription)" }
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite, duration > 0, current != nil else { return }
        if playing, seconds >= duration {
            finish()
            return
        }
        position = min(duration, max(0, seconds))
        if playing || preparing {
            output.seek(position)
        }
        persist()
        publish()
    }

    func setRate(_ value: Float) {
        guard value.isFinite, current?.kind == .book else { return }
        rate = min(2, max(0.5, value))
        UserDefaults.standard.set(rate, forKey: "audiobook.rate")
        if playing || preparing {
            output.setRate(rate)
        }
        publish()
    }

    func setTimer(minutes: Int) {
        sleepTask?.cancel()
        sleepTask = nil
        sleepUntil = nil
        guard minutes > 0 else { return }
        let seconds = min(24 * 60, minutes) * 60
        sleepUntil = Date().addingTimeInterval(Double(seconds))
        sleepTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.sleepUntil = nil
            self.pause()
        }
    }

    func next() { advance(forward: true) }
    func previous() { advance(forward: false) }

    private func advance(forward: Bool, completed: Bool = false) {
        guard let catalog, let current else { return }
        do {
            switch try queue.advance(from: current, in: catalog, mode: mode,
                                     forward: forward, completed: completed) {
            case .play(let target):
                load(target, catalog: catalog, offset: completed || current.kind == .music ? 0 : target.position)
            case .restart:
                position = 0
                if playing || preparing { seek(to: 0) } else { resume() }
            case .rewind: seek(to: 0)
            case .stay: break
            case .stop: endQueue()
            }
        } catch {
            if completed { endQueue() }
            failure = error.localizedDescription
        }
    }

    private func endQueue() {
        setTimer(minutes: 0)
        pause()
    }

    private func finish() {
        // A very short track may end before its first clock callback.
        // The request token already excludes ended events from paused or replaced items.
        guard current != nil, playing || preparing else { return }
        cancelRequest()
        output.pause(releaseSession: false) { _ in }
        position = duration
        persist()
        advance(forward: true, completed: true)
    }

    // Remote events can arrive off the main thread. Extract scalar values
    // here and serialize all player mutations on the same actor as the UI.
    private func bind(_ command: MPRemoteCommand,
                      _ action: @escaping @MainActor (AudioPlayer, Double?) -> Void) {
        command.isEnabled = true
        let token = command.addTarget { [weak self] event in
            let seconds = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
            Task { @MainActor [weak self] in
                guard let self, self.current != nil else { return }
                action(self, seconds)
            }
            return .success
        }
        commands.append((command, token))
    }

    private func installControls() {
        #if !targetEnvironment(simulator)
        let center = MPRemoteCommandCenter.shared()
        if commands.isEmpty {
            bind(center.playCommand) { player, _ in player.resume() }
            bind(center.pauseCommand) { player, _ in player.pause() }
            bind(center.togglePlayPauseCommand) { player, _ in player.toggle() }
            bind(center.nextTrackCommand) { player, _ in player.next() }
            bind(center.previousTrackCommand) { player, _ in player.previous() }
            bind(center.changePlaybackPositionCommand) { player, seconds in
                if let seconds { player.seek(to: seconds) }
            }
            center.skipBackwardCommand.preferredIntervals = [15]
            center.skipForwardCommand.preferredIntervals = [15]
            bind(center.skipBackwardCommand) { player, _ in player.seek(to: player.position - 15) }
            bind(center.skipForwardCommand) { player, _ in player.seek(to: player.position + 15) }
        }
        let book = current?.kind == .book
        center.skipBackwardCommand.isEnabled = book
        center.skipForwardCommand.isEnabled = book
        center.nextTrackCommand.isEnabled = !book
        center.previousTrackCommand.isEnabled = !book
        #endif
        if !listening {
            listening = true
            let notifications = NotificationCenter.default
            notifications.addObserver(self, selector: #selector(interruption(_:)),
                                      name: AVAudioSession.interruptionNotification, object: nil)
            notifications.addObserver(self, selector: #selector(routeChanged(_:)),
                                      name: AVAudioSession.routeChangeNotification, object: nil)
        }
    }

    @ObservationIgnored private var listening = false
    private func publish() {
        #if !targetEnvironment(simulator)
        guard let current else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: current.title,
            MPMediaItemPropertyAlbumTitle: current.album,
            MPMediaItemPropertyArtist: current.artist.isEmpty ? current.album : current.artist,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? rate : Float.zero,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: rate
        ]
        #endif
    }

    private func releaseControls() {
        NotificationCenter.default.removeObserver(self)
        listening = false
        #if !targetEnvironment(simulator)
        for (command, token) in commands { command.removeTarget(token) }
        commands.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #endif
    }

    @objc nonisolated private func interruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
        let flags = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        Task { @MainActor [weak self] in
            guard let self else { return }
            if raw == AVAudioSession.InterruptionType.began.rawValue, self.playing || self.preparing {
                self.pause(releaseSession: false)
                self.resumeAfterInterruption = true
            } else if raw == AVAudioSession.InterruptionType.ended.rawValue, self.resumeAfterInterruption {
                self.resumeAfterInterruption = false
                if AVAudioSession.InterruptionOptions(rawValue: flags).contains(.shouldResume) { self.resume() }
            }
        }
    }

    @objc nonisolated private func routeChanged(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
        Task { @MainActor [weak self] in self?.pause() }
    }
}

/// A single queue owns both the playback graph and its file. Switching tracks
/// invalidates the preceding segment before delivering any new player events.
final class AudioOutput: @unchecked Sendable {
    enum Event: Sendable {
        case started(Double, Double), position(Double), ended, failed(String)
    }

    private let queue = DispatchQueue(label: "io.mangareader.audio.output", qos: .userInitiated)
    private var graph: PlaybackGraph?
    private var timer: DispatchSourceTimer?
    private var deliver: (@MainActor @Sendable (Event) -> Void)?
    private var starting = false

    func play(_ track: AudioTrack, offset: Double, rate: Float,
              deliver: @escaping @MainActor @Sendable (Event) -> Void) {
        queue.async { [self] in
            clear()
            self.deliver = deliver
            do {
                #if !targetEnvironment(simulator)
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: track.kind == .book ? .spokenAudio : .default)
                try session.setActive(true)
                #endif
                let active = try PlaybackGraph(track: track, rate: rate)
                graph = active
                starting = true
                try active.start(at: offset)
                let clock = DispatchSource.makeTimerSource(queue: queue)
                clock.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
                clock.setEventHandler { [weak self, weak active] in
                    guard let self, let active, self.graph === active else { return }
                    do {
                        guard let seconds = try active.readPosition() else { return }
                        if self.starting {
                            self.starting = false
                            self.send(.started(seconds, active.duration))
                        } else if seconds >= active.duration {
                            self.send(.ended)
                            self.clear()
                        } else if seconds >= active.lastPublished + 0.5 {
                            self.send(.position(seconds))
                        } else { return }
                        active.lastPublished = seconds
                    } catch { self.fail(error) }
                }
                timer = clock
                clock.resume()
            } catch { fail(error) }
        }
    }

    private func send(_ event: Event) {
        guard let deliver else { return }
        DispatchQueue.main.async { deliver(event) }
    }

    private func fail(_ error: Error) {
        send(.failed(error.localizedDescription))
        clear()
        deactivate()
    }

    func seek(_ seconds: Double) {
        queue.async { [self] in
            do { try graph?.start(at: seconds) }
            catch { fail(error) }
        }
    }

    func setRate(_ rate: Float) {
        queue.async { [self] in graph?.rate = rate }
    }

    func pause(releaseSession: Bool, report: @escaping @MainActor @Sendable (Double) -> Void) {
        queue.async { [self] in
            if let seconds = graph?.position { DispatchQueue.main.async { report(seconds) } }
            clear()
            if releaseSession { deactivate() }
        }
    }

    func stop() {
        queue.async { [self] in clear(); deactivate() }
    }

    private func clear() {
        timer?.cancel()
        timer = nil
        deliver = nil
        graph?.stop()
        graph = nil
    }

    private func deactivate() {
        #if !targetEnvironment(simulator)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

/// One playback controller owns loading, interruption handling, transport,
/// queue advancement and persistence. Only the final audio sink varies.
private final class PlaybackGraph {
    private let speaker: AVAudioPlayer?
    private(set) var position = 0.0
    var lastPublished = 0.0
    let duration: Double
    var rate: Float {
        didSet { if speaker?.enableRate == true { speaker?.rate = rate } }
    }
    #if targetEnvironment(simulator)
    private var capture: AudioFrameCapture?
    #endif

    init(track: AudioTrack, rate: Float) throws {
        self.rate = rate
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--audio-check") {
            let sink = try AudioFrameCapture(url: track.url)
            capture = sink
            speaker = nil
            duration = sink.duration
            return
        }
        #endif
        let device = try AVAudioPlayer(contentsOf: track.url)
        guard device.duration.isFinite, device.duration > 0 else {
            throw ComicError.remote("无法读取这份音频的时长。")
        }
        speaker = device
        duration = device.duration
        device.enableRate = track.kind == .book
        if device.enableRate { device.rate = rate }
    }

    func start(at seconds: Double) throws {
        position = seconds < duration ? max(0, seconds) : 0
        lastPublished = position
        #if targetEnvironment(simulator)
        if let capture { capture.seek(position); return }
        #endif
        guard let speaker else { throw ComicError.remote("没有可用的声音输出设备。") }
        speaker.currentTime = position
        if !speaker.isPlaying {
            guard speaker.prepareToPlay(), speaker.play() else {
                throw ComicError.remote("无法启动播放，请检查音频文件和输出设备。")
            }
        }
    }

    func readPosition() throws -> Double? {
        #if targetEnvironment(simulator)
        if let capture {
            guard let seconds = try capture.read(rate: rate) else { return nil }
            position = seconds
            return seconds
        }
        #endif
        guard let speaker else { return nil }
        if speaker.isPlaying {
            guard speaker.currentTime > position else { return nil }
            position = speaker.currentTime
        } else if max(position, speaker.currentTime) >= duration - 0.35 {
            position = duration
        } else {
            throw ComicError.remote("音频播放意外中止，请重试。")
        }
        return position
    }

    func stop() { speaker?.stop() }
}

#if targetEnvironment(simulator)
/// A headless Mac may have no usable output route. Decode the imported
/// recording into a bounded PCM buffer. Progress comes from file.framePosition,
/// never the wall clock. Silent or truncated tone fixtures must fail the test.
private final class AudioFrameCapture {
    private let file: AVAudioFile
    private let samples: AVAudioPCMBuffer
    private let sampleRate: Double
    private var hasSignal = false
    var duration: Double { Double(file.length) / sampleRate }

    init(url: URL) throws {
        let source = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let hz = source.processingFormat.sampleRate
        guard source.length > 0, hz.isFinite, (1...384000).contains(hz),
              let pcm = AVAudioPCMBuffer(pcmFormat: source.processingFormat,
                                        frameCapacity: AVAudioFrameCount(ceil(hz / 5))) else {
            throw ComicError.remote("无法解码测试音轨。")
        }
        file = source
        sampleRate = hz
        samples = pcm
    }

    func seek(_ seconds: Double) {
        file.framePosition = AVAudioFramePosition(seconds * sampleRate)
        hasSignal = false
    }

    func read(rate: Float) throws -> Double? {
        if file.framePosition < file.length {
            let count = AVAudioFrameCount(max(1, (sampleRate * Double(rate) / 10).rounded()))
            let before = file.framePosition
            try file.read(into: samples, frameCount: min(count, samples.frameCapacity))
            guard samples.frameLength > 0, file.framePosition > before, let pcm = samples.floatChannelData else {
                throw ComicError.remote("解码音轨没有产生可用的采样。")
            }
            if !hasSignal {
                let data = UnsafeBufferPointer(start: pcm[0], count: Int(samples.frameLength))
                hasSignal = data.contains { $0.isFinite && abs($0) > 0.000001 }
            }
        }
        guard hasSignal else { return nil }
        return Double(file.framePosition) / sampleRate
    }
}
#endif
