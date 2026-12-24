import Foundation

enum AudioKind: String, CaseIterable, Identifiable, Sendable {
    case music = "音乐", book = "听书"
    var id: String { rawValue }
    var unit: String { self == .music ? "首" : "章" }
    var icon: String { self == .music ? "music.note" : "headphones" }
    static let extensions = ImportTarget.audioExtensions
    static let byteLimit: Int64 = 1024 * 1024 * 1024
}

struct AudioTrack: Identifiable, Hashable, Sendable {
    let id: String
    let kind: AudioKind
    let album: String
    let title: String
    let artist: String
    let url: URL
    let duration: Double
    let position: Double
    /// For WebDAV references only. Credentials stay with the connection.
    var sourceID: UUID? = nil
}

struct AudioAlbum: Identifiable, Hashable, Sendable {
    var id: String { title }
    let title: String
    let count: Int
    let sample: URL
    let artist: String
    var hasOnline: Bool = false
}

struct AudioPlaylist: Identifiable, Hashable, Sendable {
    let id: String
    let kind: AudioKind
    let name: String
    let count: Int
}

struct AudioPage<Item> {
    let items: [Item]
    let next: Int?
}

/// Walk only confirmed selections. DAVListing supplies one bounded, naturally
/// sorted level at a time. Consume each audio file before fetching more levels.
@MainActor enum DAVAudioImport {
    static func extract(_ selected: [DAVItem], album: String,
                        list: (URL) async throws -> [DAVItem],
                        file: (DAVItem, String) async -> Void,
                        failed: (DAVItem, Error) -> Void) async {
        func visit(_ item: DAVItem, name: String, depth: Int) async {
            guard !Task.isCancelled else { return }
            if !item.folder {
                if AudioKind.extensions.contains(item.url.pathExtension.lowercased()) {
                    await file(item, name)
                }
                return
            }
            do {
                // Bound alias loops even if a server exposes a new path at every level.
                guard depth < 32 else { throw ComicError.remote("子目录超过 32 层，请进入后分批导入。") }
                let children = try await list(item.url)
                try Task.checkCancellation()
                for child in children {
                    try Task.checkCancellation()
                    // A redirect may stay on this server but leave the chosen folder.
                    guard DAVAddress.permits(child.url, under: item.url),
                          child.url.deletingLastPathComponent().standardized.path == item.url.standardized.path,
                          child.url.standardized.path != item.url.standardized.path else {
                        throw ComicError.remote("目录返回了所选文件夹以外的内容。")
                    }
                    await visit(child, name: name, depth: depth + 1)
                }
            } catch {
                if !Task.isCancelled { failed(item, error) }
            }
        }

        let override = album.trimmingCharacters(in: .whitespacesAndNewlines)
        for item in selected {
            guard !Task.isCancelled else { return }
            let name = override.isEmpty && item.folder ? item.name : override
            await visit(item, name: name, depth: 0)
        }
    }
}
