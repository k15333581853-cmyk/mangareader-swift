import SwiftUI

extension AudioKind {
    var collection: String { self == .music ? "专辑" : "有声书" }
    var itemName: String { self == .music ? "歌曲" : "章节" }
    var playlistTitle: String { self == .music ? "歌单" : "听书清单" }
    var prompt: String { self == .music ? "搜索歌曲、歌手或专辑" : "搜索书名、章节或演播者" }
}

func audioClock(_ time: Double) -> String {
    let value = time.isFinite ? Int(min(max(time, 0), 360_000_000)) : 0
    if value < 3600 { return String(format: "%d:%02d", value / 60, value % 60) }
    return String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
}

private enum AudioRemoval {
    case album(AudioAlbum, revision: Int)
    case track(AudioTrack)

    func title(_ kind: AudioKind) -> String {
        switch self {
        case .album: return "删除\(kind.collection)？"
        case .track: return "删除\(kind.itemName)？"
        }
    }

    func message(_ kind: AudioKind) -> String {
        let scope: String
        switch self {
        case .album(let album, _):
            let items = kind == .music ? "首歌曲" : "个章节"
            let data = album.hasOnline ? "旧版远程记录、本机副本和播放进度" : "本机副本和播放进度"
            scope = "将从资料库和所有\(kind.playlistTitle)中移除《\(album.title)》的全部 \(album.count) \(items)，并删除相关\(data)。"
        case .track(let track):
            let data = track.sourceID == nil ? "本机副本" : "旧版远程记录"
            scope = "将删除《\(track.album)》中“\(track.title)”的\(data)和播放进度，并从所有\(kind.playlistTitle)中移出。"
        }
        return scope + "此操作无法撤销。导入前的原文件和 WebDAV 文件不受影响。"
    }

    func includes(_ current: AudioTrack?, kind: AudioKind) -> Bool {
        guard let current, current.kind == kind else { return false }
        switch self {
        case .album(let album, _): return current.album == album.title
        case .track(let track): return current.id == track.id
        }
    }
}

private struct AudioRemovalDialog: ViewModifier {
    let kind: AudioKind
    @Binding var selection: AudioRemoval?
    @Environment(AudioPlayer.self) private var player
    @Environment(AudioCatalog.self) private var catalog
    @State private var busy = false
    @State private var failure: String?

    func body(content: Content) -> some View {
        content
            .disabled(busy)
            .overlay {
                if busy {
                    ProgressView("正在删除…").padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .alert(selection?.title(kind) ?? "删除音频？", isPresented: Binding(
                get: { selection != nil }, set: { if !$0 { selection = nil } }
            ), presenting: selection) { target in
                Button("取消", role: .cancel) {}
                Button("确认删除", role: .destructive) {
                    guard !busy else { return }
                    busy = true
                    Task { await remove(target) }
                }
            } message: { target in Text(target.message(kind)) }
            .alert("删除失败", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) { Button("好", role: .cancel) {} } message: { Text(failure ?? "") }
    }

    @MainActor private func remove(_ target: AudioRemoval) async {
        defer { busy = false }
        do {
            switch target {
            case .album(let album, let revision):
                try await catalog.remove(album, kind: kind, expectedRevision: revision)
            case .track(let track):
                try catalog.remove(track)
            }
        } catch { failure = error.localizedDescription }
        // File cleanup may finish after the database commits. Recheck the exact
        // track, so an unrelated player or a freshly re-imported file keeps playing.
        if let current = player.current, target.includes(current, kind: kind) {
            do {
                if try catalog.track(id: current.id) == nil { player.stop() }
            } catch { failure = error.localizedDescription }
        }
    }
}

struct AudioShelf: View {
    let kind: AudioKind
    var showImports: (() -> Void)? = nil
    var searchRequest = 0
    @Environment(AudioCatalog.self) private var catalog
    @Environment(AudioPlayer.self) private var player
    @Environment(\.dynamicTypeSize) private var size
    @State private var albums = [AudioAlbum]()
    @State private var more: Int?
    @State private var recent: AudioTrack?
    @State private var query = ""
    @State private var searching = false
    @State private var opened: AudioAlbum?
    @State private var showPlaylists = false
    @State private var addingAlbum: AudioAlbum?
    @State private var removal: AudioRemoval?
    @State private var expanded = false
    @State private var issue: String?
    private var resume: AudioTrack? { player.current?.kind == kind ? player.current : recent }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if query.isEmpty, let track = resume {
                    AudioResume(track: track) { continueListening(track) }
                }
                if query.isEmpty { playlistEntry }
                albumSection
                if let failure = player.failure ?? catalog.failure ?? issue {
                    Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 930, alignment: .leading)
            .padding(.horizontal, 20).padding(.vertical, 16)
            .frame(maxWidth: .infinity)
        }
        .background(Palette.background)
        .navigationTitle(kind.rawValue)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: searchRequest) { _, _ in searching = true }
        .searchable(text: $query, isPresented: $searching,
                    placement: .navigationBarDrawer(displayMode: .automatic), prompt: Text(kind.prompt))
        .toolbar { shelfActions }
        .onAppear { reload(0) }
        .onChange(of: catalog.revision) { _, _ in reload(0) }
        .onChange(of: query) { _, _ in reload(0) }
        .onChange(of: player.current?.id) { _, _ in
            do { recent = try catalog.recent(kind: kind) }
            catch { issue = error.localizedDescription }
        }
        .navigationDestination(item: $opened) { album in
            AudioTrackList(album: album, kind: kind, initialSearch: query)
        }
        .navigationDestination(isPresented: $showPlaylists) { AudioPlaylistDirectory(kind: kind) }
        .sheet(item: $addingAlbum) { album in
            NavigationStack { AudioPlaylistDirectory(kind: kind, adding: .album(album)) }
        }
        .sheet(isPresented: $expanded) { AudioNowPlaying() }
        .modifier(AudioRemovalDialog(kind: kind, selection: $removal))
    }

    private func continueListening(_ track: AudioTrack) {
        // Opening an active session preserves its shuffle history and queue.
        if player.current?.id == track.id {
            if !player.playing && !player.preparing { player.toggle() }
        } else {
            player.playRecent(track, catalog: catalog)
        }
        expanded = player.current?.id == track.id
    }

    @ViewBuilder private var albumSection: some View {
        if !albums.isEmpty {
            Text(kind == .music ? "我的专辑" : "我的有声书").font(.title2.bold())
            if kind == .music {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: size.isAccessibilitySize ? 200 : 138, maximum: 245),
                                             spacing: 16, alignment: .top)], spacing: 23) {
                    ForEach(albums) { album in entry(album) }
                }
            } else {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(albums) { album in entry(album) }
                }
            }
            if let more {
                Button("加载更多" + kind.collection) { reload(more) }
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        } else if !query.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            empty
        }
    }

    @ToolbarContentBuilder private var shelfActions: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Menu {
                Button("搜索", systemImage: "magnifyingglass") { searching = true }
                if let track = resume {
                    Button("继续播放", systemImage: "play") { continueListening(track) }
                }
            } label: { Label(kind.rawValue + "选项", systemImage: "ellipsis") }
        }
    }

    private var playlistEntry: some View {
        Button { showPlaylists = true } label: {
            HStack(spacing: 12) {
                Image(systemName: kind == .music ? "music.note.list" : "list.bullet.rectangle")
                    .font(.title3).foregroundStyle(Palette.accent).frame(width: 28)
                Text("我的" + kind.playlistTitle).font(.headline)
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16).frame(minHeight: 54)
            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("audio.playlists")
    }

    private func reload(_ offset: Int) {
        do {
            let page = try catalog.albums(kind: kind, query: query, offset: offset)
            if offset == 0 { albums = page.items; recent = try catalog.recent(kind: kind) }
            else { albums.append(contentsOf: page.items) }
            more = page.next
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    @ViewBuilder private func entry(_ album: AudioAlbum) -> some View {
        let more = Menu {
            albumActions(album)
        } label: {
            Image(systemName: "ellipsis").font(.body.weight(.semibold))
                .frame(width: 30, height: 30)
                .background(.regularMaterial, in: Circle())
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("《\(album.title)》更多选项")
        .accessibilityIdentifier("audio.album.more." + album.title)

        let open = Button { opened = album } label: {
            if kind == .music {
                VStack(alignment: .leading, spacing: 10) {
                    AudioArtwork(kind: kind, title: album.title, file: album.sample)
                    details(album)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            } else {
                HStack(spacing: 16) {
                    AudioArtwork(kind: kind, title: album.title, file: album.sample).frame(width: 80)
                    details(album)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.tertiary)
                }.contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .contextMenu { albumActions(album) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(album.title)，\(album.count) \(kind.unit)，\(album.artist)" + (album.hasOnline ? "，含旧版远程记录" : ""))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("audio.album." + album.title)

        // Keep playback navigation and the destructive menu separate in the
        // accessibility hierarchy as well as in the touch hit-test regions.
        if kind == .music {
            ZStack(alignment: .topTrailing) {
                open
                more
            }
            .accessibilityElement(children: .contain)
        } else {
            HStack(spacing: 4) {
                open
                more
            }
            .accessibilityElement(children: .contain)
        }
    }

    @ViewBuilder private func albumActions(_ album: AudioAlbum) -> some View {
        Button(kind == .music ? "整张专辑加入歌单" : "整本加入听书清单", systemImage: "text.badge.plus") {
            addingAlbum = album
        }
        .accessibilityIdentifier("audio.album.add." + album.title)
        Button("删除" + kind.collection, systemImage: "trash", role: .destructive) {
            removal = .album(album, revision: catalog.revision)
        }
    }

    private func details(_ album: AudioAlbum) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Text(album.title).font(.headline).lineLimit(2)
                if album.hasOnline { OnlineAudioIcon() }
            }
            Text([album.artist, "\(album.count) " + kind.unit].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
        }
        .multilineTextAlignment(.leading)
    }

    private var empty: some View {
        VStack(spacing: 16) {
            Image(systemName: kind.icon).font(.system(size: 46, weight: .light)).foregroundStyle(Palette.accent)
            Text(kind == .music ? "还没有音乐" : "还没有有声书").font(.title2.bold())
            Text(kind == .music ? "从「我的下载」中导入音乐。" : "导入音频文件夹，或选择多章音频并填写同一个书名。")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if let showImports {
                Button("前往导入", systemImage: "square.and.arrow.down", action: showImports)
                    .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
            } else {
                Text("可在底部「连接」中添加音频。").foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity).padding(.top, 78)
    }
}

private struct AudioResume: View {
    let track: AudioTrack
    let play: () -> Void
    @Environment(AudioPlayer.self) private var player
    private var current: Bool { player.current?.id == track.id }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: play) {
                HStack(spacing: 15) {
                    AudioArtwork(kind: track.kind, title: track.album, file: track.url).frame(width: 68)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(current && player.playing ? "正在播放" : "继续播放")
                            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        HStack(spacing: 5) {
                            Text(track.title).font(.headline).lineLimit(2)
                            if track.sourceID != nil { OnlineAudioIcon() }
                        }
                        Text(track.album + " · " + audioClock(current ? player.position : track.position))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityIdentifier("audio.resume")
            Button {
                if current { player.toggle() } else { play() }
            } label: {
                Image(systemName: current && player.playing ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 36)).frame(width: 44, height: 48)
            }.accessibilityLabel(current && player.playing ? "暂停" : "播放")
        }
        .padding(14).background(Palette.panel, in: RoundedRectangle(cornerRadius: 20))
    }
}

private struct AudioTrackList: View {
    let album: AudioAlbum
    let kind: AudioKind
    @Environment(AudioPlayer.self) private var player
    @Environment(AudioCatalog.self) private var catalog
    @Environment(\.dismiss) private var dismiss
    @State private var tracks = [AudioTrack]()
    @State private var addingTrack: AudioTrack?
    @State private var filter: String

    init(album: AudioAlbum, kind: AudioKind, initialSearch: String) {
        self.album = album
        self.kind = kind
        _filter = State(initialValue: initialSearch)
    }

    @State private var next: Int?
    @State private var expanded = false
    @State private var removal: AudioRemoval?
    @State private var issue: String?

    var body: some View {
        List {
            if let failure = issue ?? player.failure { Text(failure).foregroundStyle(.secondary) }
            if !filter.isEmpty {
                Button("显示全部" + (kind == .music ? "歌曲" : "章节")) { filter = "" }
            }
            ForEach(tracks) { track in
                HStack(spacing: 4) {
                    Button {
                        player.play(track, catalog: catalog)
                        expanded = player.current?.id == track.id
                    } label: { AudioTrackLabel(track: track) }
                    .buttonStyle(.plain).accessibilityIdentifier("audio.track." + track.title)
                    Button { addingTrack = track } label: {
                        Image(systemName: "plus.circle").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("将“\(track.title)”加入" + kind.playlistTitle)
                    .accessibilityIdentifier("audio.track.add." + track.title)
                    Button(role: .destructive) { removal = .track(track) } label: {
                        Image(systemName: "trash").font(.body)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless).tint(.red)
                    .accessibilityLabel("删除\(kind.itemName)“\(track.title)”")
                    .accessibilityIdentifier("audio.track.delete." + track.title)
                }
                .swipeActions(allowsFullSwipe: false) {
                    Button("删除", systemImage: "trash", role: .destructive) { removal = .track(track) }
                }
            }
            if let next { Button("加载更多") { load(next) } }
        }
        .navigationTitle(album.title).navigationBarTitleDisplayMode(.inline)
        .searchable(text: $filter, placement: .navigationBarDrawer(displayMode: .automatic),
                    prompt: kind == .music ? "搜索歌曲或歌手" : "搜索章节或演播者")
        .onChange(of: filter) { _, _ in load(0) }
        .onChange(of: catalog.revision) { _, _ in
            // The last search result is not necessarily the last track.
            do {
                guard try catalog.album(kind: kind, title: album.title) != nil else { dismiss(); return }
                load(0)
                if tracks.isEmpty && !filter.isEmpty && issue == nil { filter = "" }
            } catch { issue = error.localizedDescription }
        }
        .onChange(of: player.current?.id) { oldID, _ in
            guard let oldID, let index = tracks.firstIndex(where: { $0.id == oldID }) else { return }
            do {
                if let saved = try catalog.track(id: oldID) { tracks[index] = saved }
            } catch { issue = error.localizedDescription }
        }
        .onAppear { load(0) }
        .sheet(item: $addingTrack) { track in
            NavigationStack { AudioPlaylistDirectory(kind: kind, adding: .track(track)) }
        }
        .sheet(isPresented: $expanded) { AudioNowPlaying() }
        .modifier(AudioRemovalDialog(kind: kind, selection: $removal))
    }

    private func load(_ offset: Int) {
        do {
            let page = try catalog.tracks(kind: kind, album: album.title, offset: offset, query: filter)
            if offset == 0 { tracks = page.items } else { tracks.append(contentsOf: page.items) }
            next = page.next
            issue = nil
        } catch { issue = error.localizedDescription }
    }
}

struct OnlineAudioIcon: View {
    var body: some View {
        Image(systemName: "icloud")
            .font(.subheadline.weight(.medium)).foregroundStyle(Palette.accent)
            .accessibilityLabel("旧版记录，需下载导入")
    }
}

private struct AudioTrackLabel: View {
    let track: AudioTrack
    var showAlbum = false
    @Environment(AudioPlayer.self) private var player

    var body: some View {
        let active = track.id == player.current?.id
        let elapsed = active ? player.position : track.position
        let length = active ? player.duration : track.duration
        let subtitle = showAlbum ? track.album : track.artist
        HStack(spacing: 10) {
            Image(systemName: active && player.playing ? "waveform" : "play.circle")
                .font(.title2).foregroundStyle(Palette.accent).frame(width: 26)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(track.title).lineLimit(2)
                    if track.sourceID != nil { OnlineAudioIcon() }
                }
                if !subtitle.isEmpty { Text(subtitle).lineLimit(1).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 2)
            VStack(alignment: .trailing, spacing: 4) {
                Text(length > 0 ? audioClock(length) : "--:--").foregroundStyle(.secondary)
                if elapsed > 0 {
                    Text(length > 0 && elapsed >= length - 0.1 ? "已听完" : "听至 " + audioClock(elapsed))
                        .foregroundStyle(Palette.accent)
                }
            }
            .font(.caption.monospacedDigit()).lineLimit(1)
        }
        .padding(.vertical, 5).frame(minHeight: 48).contentShape(Rectangle())
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private extension View {
    func playlistIssue(_ issue: Binding<String?>) -> some View {
        alert("清单提示", isPresented: Binding(
            get: { issue.wrappedValue != nil }, set: { if !$0 { issue.wrappedValue = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: { Text(issue.wrappedValue ?? "") }
    }
}

private struct PlaylistNameForm: View {
    let kind: AudioKind
    let editing: Bool
    let save: (String) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var issue: String?
    @FocusState private var focused: Bool

    init(kind: AudioKind, name: String? = nil, save: @escaping (String) throws -> Void) {
        self.kind = kind
        editing = name != nil
        self.save = save
        _name = State(initialValue: name ?? "")
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                TextField(kind.playlistTitle + "名称", text: $name)
                    .focused($focused).submitLabel(.done).onSubmit(commit)
                    .accessibilityIdentifier("audio.playlist.name")
            }
            .navigationTitle((editing ? "重命名" : "新建") + kind.playlistTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: commit).disabled(trimmed.isEmpty)
                        .accessibilityIdentifier("audio.playlist.save")
                }
            }
            .onAppear { focused = true }
            .playlistIssue($issue)
        }
        .presentationDetents([.medium, .large])
    }

    private func commit() {
        guard !trimmed.isEmpty else { return }
        do { try save(trimmed); dismiss() }
        catch { issue = error.localizedDescription }
    }
}

enum PlaylistAddition {
    case track(AudioTrack)
    case album(AudioAlbum)

    var name: String {
        switch self {
        case .track(let track): track.title
        case .album(let album): album.title
        }
    }
}

/// A destination for browsing playlists and a picker when adding from a track or album.
struct AudioPlaylistDirectory: View {
    let kind: AudioKind
    var adding: PlaylistAddition? = nil
    @Environment(AudioCatalog.self) private var catalog
    @Environment(\.dismiss) private var dismiss
    @State private var lists: [AudioPlaylist] = []
    @State private var next: Int?
    @State private var opened: AudioPlaylist?
    @State private var creating = false
    @State private var created: AudioPlaylist?
    @State private var busy = false
    @State private var issue: String?

    var body: some View {
        List {
            Section {
                Button("新建" + kind.playlistTitle, systemImage: "plus.circle.fill") { creating = true }
                    .accessibilityIdentifier("audio.playlist.new")
            } header: {
                if let adding { Text("将《\(adding.name)》加入") }
            }
            if !lists.isEmpty {
                Section {
                    ForEach(lists) { list in listRow(list) }
                    if let next { Button("加载更多" + kind.playlistTitle) { fetch(next) } }
                }
            }
        }
        .navigationTitle((adding == nil ? "我的" : "加入") + kind.playlistTitle)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $opened) { AudioQueueView(playlist: $0) }
        .toolbar {
            if adding != nil {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
        }
        .sheet(isPresented: $creating, onDismiss: finishCreation) {
            PlaylistNameForm(kind: kind) { name in
                created = try catalog.createPlaylist(kind: kind, name: name)
            }
        }
        .onAppear { fetch(0) }
        .onChange(of: catalog.revision) { _, _ in fetch(0) }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .overlay {
            if busy {
                ProgressView("正在加入…").padding(18)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .playlistIssue($issue)
    }

    private func listRow(_ list: AudioPlaylist) -> some View {
        Button { choose(list) } label: {
            HStack(spacing: 12) {
                Image(systemName: kind.icon).foregroundStyle(Palette.accent).frame(width: 24)
                Text(list.name).font(.headline).lineLimit(2)
                Spacer()
                Text("\(list.count) " + kind.unit).foregroundStyle(.secondary).font(.subheadline)
                Image(systemName: adding == nil ? "chevron.right" : "plus")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier((adding == nil ? "audio.playlist.open." : "audio.playlist.add.") + list.name)
    }

    private func fetch(_ offset: Int) {
        do {
            let page = try catalog.playlists(kind: kind, offset: offset)
            if offset == 0 { lists = page.items } else { lists.append(contentsOf: page.items) }
            next = page.next
        } catch { issue = error.localizedDescription }
    }

    private func finishCreation() {
        guard let list = created else { return }
        created = nil
        if adding != nil { choose(list) }
    }

    private func choose(_ list: AudioPlaylist) {
        guard let adding else { opened = list; return }
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                let added: Bool
                switch adding {
                case .track(let track): added = try catalog.add(track, to: list)
                case .album(let album): added = try await catalog.addAlbum(album, to: list) > 0
                }
                if added { dismiss() }
                else { issue = "《\(adding.name)》已在《\(list.name)》中。" }
            } catch { issue = error.localizedDescription }
        }
    }
}

/// Playlist management and the now-playing queue share the same catalog order.
/// A move at a page boundary follows the moved item to its new page.
struct AudioQueueView: View {
    private let kind: AudioKind
    private let album: String?
    private var choosing: Bool { album != nil }
    @Environment(AudioCatalog.self) private var catalog
    @Environment(AudioPlayer.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var playlist: AudioPlaylist?
    @State private var tracks: [AudioTrack] = []
    @State private var offset = 0
    @State private var previous: [Int] = []
    @State private var next: Int?
    @State private var expanded = false
    @State private var adding = false
    @State private var renaming = false
    @State private var deleting = false
    @State private var removing: AudioTrack?
    @State private var issue: String?

    init(playlist: AudioPlaylist) {
        kind = playlist.kind
        album = nil
        _playlist = State(initialValue: playlist)
    }

    init(current: AudioTrack, playlist: AudioPlaylist?) {
        kind = current.kind
        album = current.album
        _playlist = State(initialValue: playlist)
    }

    private var title: String { playlist?.name ?? album ?? kind.playlistTitle }

    private var queueScreen: some View {
        content
            .navigationTitle(choosing ? "播放队列" : title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !choosing, let playlist {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button("添加" + kind.itemName, systemImage: "plus") { adding = true }
                            .accessibilityIdentifier("audio.playlist.insert")
                        playlistMenu(playlist)
                    }
                }
            }
            .onAppear { fetch() }
            .onChange(of: catalog.revision) { _, _ in fetch() }
            .onChange(of: player.current?.id) { old, _ in
                guard let old, let index = tracks.firstIndex(where: { $0.id == old }) else { return }
                do { if let saved = try catalog.track(id: old) { tracks[index] = saved } }
                catch { issue = error.localizedDescription }
            }
            .sheet(isPresented: $expanded) { AudioNowPlaying() }
            .sheet(isPresented: $adding, onDismiss: fetch) {
                if let playlist { PlaylistLibrary(list: playlist) }
            }
            .sheet(isPresented: $renaming) {
                if let playlist {
                    PlaylistNameForm(kind: kind, name: playlist.name) { name in
                        try catalog.renamePlaylist(playlist, name: name)
                    }
                }
            }
    }

    var body: some View {
        queueScreen
            .alert("删除\(kind.playlistTitle)？", isPresented: $deleting) {
                Button("取消", role: .cancel) {}
                Button("确认删除", role: .destructive) { deletePlaylist() }
            } message: {
                Text("仅删除《\(title)》这份\(kind.playlistTitle)，资料库中的音频和播放进度都会保留。" + playbackNotice())
            }
            .alert("移出\(kind.playlistTitle)？", isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }
            ), presenting: removing) { track in
                Button("取消", role: .cancel) {}
                Button("确认移出", role: .destructive) { remove(track) }
            } message: { track in
                Text("将“\(track.title)”从《\(title)》移出，音频和播放进度都会保留。" + playbackNotice(track))
            }
            .playlistIssue($issue)
    }

    @ViewBuilder private var content: some View {
        if tracks.isEmpty {
            if choosing {
                ContentUnavailableView("队列为空", systemImage: "list.bullet")
            } else {
                ContentUnavailableView {
                    Label("还没有" + kind.itemName, systemImage: kind.icon)
                } description: {
                    Text("从不同" + kind.collection + "中挑选" + kind.itemName + "，按喜欢的顺序播放。")
                } actions: {
                    Button("从资料库添加") { adding = true }.buttonStyle(.borderedProminent)
                }
            }
        } else {
            List {
                if choosing {
                    Section {
                        Label(title, systemImage: playlist == nil ? kind.icon : "list.bullet")
                        if let current = player.current, !tracks.contains(where: { $0.id == current.id }) {
                            Label("当前播放 · " + current.title, systemImage: "waveform")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                } else if let playlist {
                    Button("播放全部（\(playlist.count) \(kind.unit)）", systemImage: "play.fill") {
                        playFirst(playlist)
                    }
                    .accessibilityIdentifier("audio.playlist.play")
                }
                ForEach(tracks) { track in
                    HStack(spacing: 4) {
                        Button { play(track) } label: { AudioTrackLabel(track: track, showAlbum: playlist != nil) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier((choosing ? "audio.queue.track." : "audio.playlist.track.") + track.title)
                        if !choosing { trackMenu(track) }
                    }
                }
                if next != nil || !previous.isEmpty { pagination }
            }
            .id(offset)
        }
    }

    private var pagination: some View {
        HStack {
            Button("上一页") { turnPage(forward: false) }.disabled(previous.isEmpty)
            Spacer()
            Text("\(offset + 1)–\(offset + tracks.count)").monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            Button("下一页") { turnPage(forward: true) }.disabled(next == nil)
        }
        .buttonStyle(.borderless)
    }

    private func playlistMenu(_ list: AudioPlaylist) -> some View {
        Menu {
            Button("重命名", systemImage: "pencil") { renaming = true }
            Button("删除" + list.kind.playlistTitle, systemImage: "trash", role: .destructive) { deleting = true }
        } label: { Label("更多选项", systemImage: "ellipsis.circle") }
        .accessibilityIdentifier("audio.playlist.more")
    }

    private func trackMenu(_ track: AudioTrack) -> some View {
        Menu {
            Button("上移", systemImage: "arrow.up") { move(track, forward: false) }
                .disabled(previous.isEmpty && tracks.first?.id == track.id)
            Button("下移", systemImage: "arrow.down") { move(track, forward: true) }
                .disabled(next == nil && tracks.last?.id == track.id)
            Button("移出" + kind.playlistTitle, systemImage: "minus.circle", role: .destructive) { removing = track }
        } label: {
            Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("“\(track.title)”更多选项")
        .accessibilityIdentifier("audio.playlist.item.more." + track.title)
    }

    private func playbackNotice(_ track: AudioTrack? = nil) -> String {
        guard let playlist, player.playlist?.id == playlist.id,
              track == nil || player.current?.id == track?.id else { return "" }
        return "当前\(kind.itemName)播完后停止。"
    }

    private func play(_ track: AudioTrack) {
        player.play(track, catalog: catalog, playlist: playlist)
        if player.current?.id == track.id {
            if choosing { dismiss() } else { expanded = true }
        } else { issue = player.failure }
    }

    private func playFirst(_ list: AudioPlaylist) {
        do {
            if let first = try catalog.tracks(in: list).items.first { play(first) }
        } catch { issue = error.localizedDescription }
    }

    private func fetch() {
        do {
            let page: AudioPage<AudioTrack>
            if let list = playlist {
                guard let fresh = try catalog.playlist(id: list.id) else {
                    tracks = []
                    if !choosing { dismiss() }
                    return
                }
                playlist = fresh
                page = try catalog.tracks(in: fresh, offset: offset)
            } else if let album {
                page = try catalog.tracks(kind: kind, album: album, offset: offset)
            } else { return }
            if page.items.isEmpty, offset > 0 {
                // A deletion can invalidate the last page. Return to a known
                // valid offset without walking through the preceding pages.
                if let count = playlist?.count, count > 0,
                   let index = previous.lastIndex(where: { $0 < count }) {
                    offset = previous[index]
                    previous.removeSubrange(index...)
                } else {
                    offset = 0
                    previous.removeAll()
                }
                fetch()
                return
            }
            tracks = page.items
            next = page.next
        } catch { issue = error.localizedDescription }
    }

    private func turnPage(forward: Bool) {
        if forward {
            guard let next else { return }
            previous.append(offset)
            offset = next
        } else {
            guard let last = previous.popLast() else { return }
            offset = last
        }
        fetch()
    }

    private func move(_ track: AudioTrack, forward: Bool) {
        guard let playlist else { return }
        do {
            let edge = forward ? tracks.last : tracks.first
            try catalog.move(track, in: playlist, forward: forward)
            if edge?.id == track.id { turnPage(forward: forward) }
        } catch { issue = error.localizedDescription }
    }

    private func remove(_ track: AudioTrack) {
        guard let playlist else { return }
        do { try catalog.remove(track, from: playlist) }
        catch { issue = error.localizedDescription }
    }

    private func deletePlaylist() {
        guard let playlist else { return }
        do {
            try catalog.deletePlaylist(playlist)
            self.playlist = nil
            dismiss()
        }
        catch { issue = error.localizedDescription }
    }
}

/// Adding from inside an empty or existing playlist can span multiple albums.
private struct PlaylistLibrary: View {
    let list: AudioPlaylist
    @Environment(AudioCatalog.self) private var catalog
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var tracks: [AudioTrack] = []
    @State private var next: Int?
    @State private var selected: Set<String> = []
    @State private var issue: String?

    var body: some View {
        NavigationStack {
            List {
                ForEach(tracks) { track in
                    Button { add(track) } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(track.title).lineLimit(2)
                                    if track.sourceID != nil { OnlineAudioIcon() }
                                }
                                Text(track.album).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: selected.contains(track.id) ? "checkmark.circle.fill" : "plus.circle")
                                .font(.title2).foregroundStyle(Palette.accent)
                        }
                        .frame(minHeight: 48).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(selected.contains(track.id))
                    .accessibilityIdentifier("audio.playlist.insert." + track.title)
                    .accessibilityValue(selected.contains(track.id) ? "已添加" : "未添加")
                    .onAppear { checkMembership(track) }
                }
                if let next { Button("加载更多" + list.kind.itemName) { fetch(next) } }
            }
            .overlay {
                if tracks.isEmpty { ContentUnavailableView("没有可添加的" + list.kind.itemName, systemImage: list.kind.icon) }
            }
            .navigationTitle("加入《\(list.name)》")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: Text(list.kind.prompt))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("audio.playlist.insert.done")
                }
            }
            .onAppear { fetch(0) }
            .onChange(of: query) { _, _ in fetch(0) }
            .playlistIssue($issue)
        }
    }

    private func checkMembership(_ track: AudioTrack) {
        guard !selected.contains(track.id) else { return }
        do { if try catalog.contains(track, in: list) { selected.insert(track.id) } }
        catch { issue = error.localizedDescription }
    }

    private func add(_ track: AudioTrack) {
        do {
            _ = try catalog.add(track, to: list)
            selected.insert(track.id)
        } catch { issue = error.localizedDescription }
    }

    private func fetch(_ offset: Int) {
        do {
            let page = try catalog.tracks(kind: list.kind, offset: offset, query: query)
            if offset == 0 { tracks = page.items } else { tracks.append(contentsOf: page.items) }
            next = page.next
        } catch { issue = error.localizedDescription }
    }
}
