import Foundation

enum AudioPlaybackMode: String, CaseIterable, Identifiable {
    case sequential, repeatAll, repeatOne, shuffle
    var id: Self { self }

    var symbol: String {
        switch self {
        case .sequential: return "arrow.right.to.line"
        case .repeatAll: return "repeat"
        case .repeatOne: return "repeat.1"
        case .shuffle: return "shuffle"
        }
    }

    func title(_ kind: AudioKind) -> String {
        switch self {
        case .sequential: return "顺序播放"
        case .repeatAll: return "列表循环"
        case .repeatOne: return kind == .music ? "单曲循环" : "单章循环"
        case .shuffle: return "随机播放"
        }
    }

    static func stored(for kind: AudioKind, defaults: UserDefaults = .standard) -> Self {
        if let raw = defaults.string(forKey: "audio.mode." + kind.rawValue), let saved = Self(rawValue: raw) {
            return saved
        }
        if kind == .book { return .sequential }
        if defaults.bool(forKey: "music.repeatOne") { return .repeatOne }
        if defaults.bool(forKey: "music.shuffle") { return .shuffle }
        return .repeatAll
    }
}

/// Paths in a shuffled queue are track IDs, not indexes into a visible page.
/// Manual Previous goes back along the actual path, Next retraces it.
@MainActor struct AudioQueue {
    enum Action {
        case play(AudioTrack), restart, stop, rewind, stay
    }

    private(set) var playlist: AudioPlaylist?
    private var back = [String]()
    private var ahead = [String]()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    mutating func select(_ list: AudioPlaylist?) {
        playlist = list
        resetHistory()
    }

    mutating func resetHistory() {
        back.removeAll()
        ahead.removeAll()
    }

    mutating func refresh(in catalog: AudioCatalog) {
        // Retain a removed list's ID until the next explicit selection:
        // playback must never silently escape back into the source album.
        if let playlist, let updated = try? catalog.playlist(id: playlist.id) {
            self.playlist = updated
        }
    }

    func remember(_ track: AudioTrack) {
        let key = "audio.queue." + track.kind.rawValue
        if let playlist {
            defaults.set([track.id, playlist.id], forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    func restore(for track: AudioTrack, catalog: AudioCatalog) throws -> AudioPlaylist? {
        guard let ids = defaults.stringArray(forKey: "audio.queue." + track.kind.rawValue),
              ids.count == 2, ids[0] == track.id,
              let list = try catalog.playlist(id: ids[1]), list.kind == track.kind,
              try catalog.contains(track, in: list) else { return nil }
        return list
    }

    mutating func advance(from track: AudioTrack, in catalog: AudioCatalog, mode: AudioPlaybackMode,
                          forward: Bool, completed: Bool) throws -> Action {
        if let playlist, try !catalog.contains(track, in: playlist) { return completed ? .stop : .stay }
        if completed && mode == .repeatOne { return .restart }
        if mode == .shuffle {
            while let id = forward ? ahead.popLast() : back.popLast() {
                guard let previous = try catalog.track(id: id), previous.kind == track.kind else { continue }
                if let playlist {
                    guard try catalog.contains(previous, in: playlist) else { continue }
                } else if previous.album != track.album { continue }
                if forward { back.append(track.id) } else { ahead.append(track.id) }
                return .play(previous)
            }
            if !forward { return .rewind }
        }
        let wrap = mode != .sequential
        if let next = try catalog.neighbor(of: track, forward: forward, shuffle: mode == .shuffle,
                                           wrap: wrap, playlist: playlist) {
            if next.id == track.id { return .restart }
            if mode == .shuffle {
                back.append(track.id)
                if back.count > 256 { back.removeFirst() }
            }
            return .play(next)
        }
        if completed { return .stop }
        return forward ? .stay : .rewind
    }
}
