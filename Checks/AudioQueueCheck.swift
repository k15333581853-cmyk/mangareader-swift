import Foundation

@main enum AudioQueueCheck {
    @MainActor static func main() throws {
        let key = "audio-check-" + UUID().uuidString
        let prefs = UserDefaults(suiteName: key)!
        defer { prefs.removePersistentDomain(forName: key) }
        precondition(AudioPlaybackMode.stored(for: .music, defaults: prefs) == .repeatAll)
        prefs.set(true, forKey: "music.shuffle")
        precondition(AudioPlaybackMode.stored(for: .music, defaults: prefs) == .shuffle)
        precondition(AudioPlaybackMode.stored(for: .book, defaults: prefs) == .sequential)
        prefs.set("repeatOne", forKey: "audio.mode.音乐")
        prefs.set("repeatAll", forKey: "audio.mode.听书")
        precondition(AudioPlaybackMode.stored(for: .music, defaults: prefs) == .repeatOne)
        precondition(AudioPlaybackMode.stored(for: .book, defaults: prefs) == .repeatAll)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(key)
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = AudioCatalog(root: root)
        func makeTrack(_ title: String, album: String) throws -> AudioTrack {
            let local = FileManager.default.temporaryDirectory.appendingPathComponent(key + "-" + title)
            defer { try? FileManager.default.removeItem(at: local) }
            try Data(title.utf8).write(to: local)
            return try catalog.insert(file: local, digest: String(repeating: String(title.prefix(1)), count: 64),
                                      kind: .book, album: album, title: title, artist: "", duration: 60)
        }
        let a = try makeTrack("1.m4a", album: "第一卷")
        let b = try makeTrack("2.m4a", album: "第一卷")
        let c = try makeTrack("3.mp3", album: "第二卷")
        let list = try catalog.createPlaylist(kind: .book, name: "选集")
        _ = try catalog.add(a, to: list)
        _ = try catalog.add(c, to: list)
        var queue = AudioQueue(defaults: prefs)
        func step(_ track: AudioTrack, _ mode: AudioPlaybackMode, next: Bool = true, auto: Bool = true) throws -> AudioQueue.Action {
            try queue.advance(from: track, in: catalog, mode: mode, forward: next, completed: auto)
        }
        func expect(_ id: String, _ action: AudioQueue.Action) {
            guard case .play(let item) = action else { fatalError("Expected navigation") }
            precondition(item.id == id)
        }
        try expect(b.id, step(a, .sequential))
        guard case .stop = try step(b, .sequential) else { fatalError("Played past last chapter") }
        try expect(a.id, step(b, .repeatAll))
        guard case .restart = try step(b, .repeatOne) else { fatalError("Lost repeat setting") }
        try expect(b.id, step(a, .repeatOne, auto: false))
        queue.select(list)
        queue.remember(a)
        let restored = try AudioQueue(defaults: prefs).restore(for: a, catalog: catalog)
        precondition(restored?.id == list.id)
        try expect(c.id, step(a, .sequential))
        try expect(a.id, step(c, .repeatAll))
        try expect(c.id, step(a, .shuffle))
        try expect(a.id, step(c, .shuffle, next: false, auto: false))
        try expect(c.id, step(a, .shuffle, auto: false))
        try catalog.remove(c, from: list)
        for mode in AudioPlaybackMode.allCases {
            guard case .stop = try step(c, mode) else { fatalError("Escaped playlist scope") }
        }
        try catalog.deletePlaylist(list)
        let forgotten = try queue.restore(for: a, catalog: catalog)
        precondition(forgotten == nil)
        guard case .stop = try step(a, .repeatOne) else { fatalError("Referenced deleted playlist") }
        print("PASS: independent playback modes, sequential stop, loop, manual override, shuffle history, cross-album queue and removed lists")
    }
}
