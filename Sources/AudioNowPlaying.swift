import AVFoundation
import ImageIO
import SwiftUI

/// Read embedded artwork when present. Decode only a thumbnail, never the full cover.
private func audioArtwork(_ file: URL, size: Int) async -> CGImage? {
    let asset = AVURLAsset(url: file)
    guard let tags = try? await asset.load(.commonMetadata),
          let item = tags.first(where: { $0.commonKey == .commonKeyArtwork }),
          let bytes = try? await item.load(.dataValue), bytes.count <= 12 * 1024 * 1024,
          !Task.isCancelled, let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil }
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                    kCGImageSourceCreateThumbnailWithTransform: true,
                                    kCGImageSourceThumbnailMaxPixelSize: size]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
}

struct AudioArtwork: View {
    let kind: AudioKind
    let title: String
    var file: URL? = nil
    var pixels = 360
    @State private var cover: CGImage?

    private var color: Color {
        let colors: [Color] = [Color(red: 0.22, green: 0.41, blue: 0.52), Color(red: 0.55, green: 0.26, blue: 0.20),
                               Color(red: 0.22, green: 0.42, blue: 0.36), Color(red: 0.40, green: 0.31, blue: 0.55),
                               Color(red: 0.69, green: 0.44, blue: 0.20), Color(red: 0.16, green: 0.32, blue: 0.54)]
        return colors[title.utf8.reduce(0) { ($0 + Int($1)) % colors.count }]
    }

    var body: some View {
        Color.clear.aspectRatio(kind == .book ? 0.79 : 1, contentMode: .fit)
            .overlay {
                GeometryReader { geometry in
                    let w = geometry.size.width
                    ZStack {
                        Rectangle().fill(color.gradient)
                        if let cover {
                            Image(decorative: cover, scale: 1).resizable().scaledToFill()
                                .frame(width: w, height: geometry.size.height).clipped()
                        } else if kind == .music {
                            ZStack {
                                Circle().fill(.black.opacity(0.74))
                                ForEach(0..<7, id: \.self) { i in
                                    Circle().stroke(.white.opacity(0.09), lineWidth: max(0.5, w * 0.005))
                                        .padding(w * CGFloat(i + 1) * 0.03)
                                }
                                Circle().fill(color).frame(width: w * 0.25)
                                Circle().fill(.white.opacity(0.88)).frame(width: w * 0.055)
                            }.padding(w * 0.11)
                        } else {
                            VStack(alignment: .leading, spacing: w * 0.07) {
                                Image(systemName: "headphones").font(.system(size: w * 0.17))
                                Spacer(minLength: 0)
                                Text(title).font(.system(size: w * 0.185, weight: .semibold, design: .serif))
                                    .lineLimit(3).minimumScaleFactor(0.68)
                                Rectangle().frame(height: 1).opacity(0.75)
                            }
                            .padding(w * 0.12).foregroundStyle(.white)
                            .overlay(alignment: .leading) {
                                Rectangle().fill(.black.opacity(0.18)).frame(width: w * 0.054)
                            }
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: kind == .book ? 6 : 12))
            .shadow(color: .black.opacity(0.15), radius: 3, y: 2)
            .accessibilityHidden(true)
            .task(id: file) {
                cover = nil
                guard let file, file.isFileURL, FileManager.default.fileExists(atPath: file.path) else { return }
                let thumbnail = await audioArtwork(file, size: pixels)
                if !Task.isCancelled { cover = thumbnail }
            }
    }
}

struct AudioNowPlaying: View {
    @Environment(AudioPlayer.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var dragging: Double?
    @State private var showQueue = false
    @State private var adding: AudioTrack?
    private var music: Bool { player.current?.kind == .music }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                ScrollView {
                    if let track = player.current {
                        VStack(spacing: 16) {
                            artwork(track, size: geometry.size)
                            if player.preparing {
                                ProgressView("正在准备播放…").font(.caption)
                            }
                            timeline
                            transport
                            queueControls(track)
                            options
                            if let failure = player.failure {
                                Text(failure).font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: 480)
                        .padding(.horizontal, 25).padding(.vertical, 22)
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                    }
                }
            }
            .background(Palette.background)
            .navigationTitle(music ? "音乐" : "听书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("收起播放器", systemImage: "chevron.down") { dismiss() }
                        .accessibilityIdentifier("audio.close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("停止播放", systemImage: "stop") { player.stop() }
                    } label: { Label("更多", systemImage: "ellipsis") }
                }
            }
            .navigationDestination(isPresented: $showQueue) {
                if let current = player.current {
                    AudioQueueView(current: current, playlist: player.playlist)
                }
            }
            .sheet(item: $adding) { track in
                NavigationStack { AudioPlaylistDirectory(kind: track.kind, adding: .track(track)) }
            }
        }
        .onChange(of: player.current?.id) { _, current in
            dragging = nil
            if current == nil { dismiss() }
        }
        .presentationDragIndicator(.visible)
    }

    private func artwork(_ track: AudioTrack, size: CGSize) -> some View {
        VStack(spacing: 8) {
            AudioArtwork(kind: track.kind, title: track.album, file: track.url, pixels: 900)
                .frame(width: min(size.width * (music ? 0.69 : 0.54),
                                  max(130, min(330, size.height * (music ? 0.36 : 0.29)))))
                .padding(.bottom, 8)
            HStack(spacing: 6) {
                Text(track.title).font(.title2.bold()).lineLimit(2)
                    .accessibilityIdentifier("audio.title")
                if track.sourceID != nil { OnlineAudioIcon().accessibilityIdentifier("audio.online") }
            }
            Text([track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " · "))
                .foregroundStyle(.secondary).lineLimit(2)
        }
        .multilineTextAlignment(.center)
    }

    private var timeline: some View {
        VStack(spacing: 0) {
            let duration = player.duration.isFinite && player.duration > 0 ? player.duration : 0
            Slider(value: Binding(get: { min(duration, max(0, dragging ?? player.position)) }, set: { dragging = $0 }),
                   in: 0...max(0.01, duration)) { editing in
                if !editing, let value = dragging { player.seek(to: value); dragging = nil }
            }
            .disabled(duration == 0)
            .accessibilityLabel("播放进度")
            HStack {
                Text(audioClock(dragging ?? player.position))
                    .accessibilityIdentifier("audio.elapsed")
                    .accessibilityValue(Text(verbatim: String(Int(player.position))))
                Spacer()
                Text(duration > 0 ? audioClock(duration) : "--:--")
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private var transport: some View {
        HStack(spacing: 2) {
            if music {
                control(player.mode == .shuffle ? "关闭随机播放" : "开启随机播放",
                        player.mode == .shuffle ? "shuffle.circle.fill" : "shuffle", "shuffle") {
                    player.mode = player.mode == .shuffle ? .repeatAll : .shuffle
                }
            } else {
                control("后退 15 秒", "gobackward.15", "back") { player.seek(to: player.position - 15) }
            }
            Spacer(minLength: 0)
            control(music ? "上一首" : "上一章", "backward.end.fill", "previous", player.previous)
            Spacer(minLength: 0)
            Button(action: player.toggle) {
                Image(systemName: player.playing ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 62)).frame(width: 66, height: 68)
            }
            .accessibilityIdentifier("audio.toggle")
            .accessibilityLabel(player.preparing ? "取消加载" : player.playing ? "暂停" : "播放")
            Spacer(minLength: 0)
            control(music ? "下一首" : "下一章", "forward.end.fill", "next", player.next)
            Spacer(minLength: 0)
            if music {
                control(player.mode == .repeatOne ? "切换到列表循环" : "切换到单曲循环",
                        player.mode == .repeatOne ? "repeat.1.circle.fill" : "repeat", "repeat") {
                    player.mode = player.mode == .repeatOne ? .repeatAll : .repeatOne
                }
            } else {
                control("快进 15 秒", "goforward.15", "forward") { player.seek(to: player.position + 15) }
            }
        }
    }

    private func queueControls(_ track: AudioTrack) -> some View {
        HStack(spacing: 8) {
            modeMenu(track.kind)
            Spacer(minLength: 0)
            Button { showQueue = true } label: {
                Label("播放队列", systemImage: "list.bullet").frame(minHeight: 44)
            }
            .accessibilityIdentifier("audio.queue")
            Spacer(minLength: 0)
            Button { adding = track } label: {
                Image(systemName: "text.badge.plus").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("加入" + track.kind.playlistTitle)
            .accessibilityIdentifier("audio.playlist.addCurrent")
        }
        .font(.subheadline.weight(.medium))
        .padding(.leading, 14).padding(.trailing, 4)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 14))
    }

    private func modeMenu(_ kind: AudioKind) -> some View {
        Menu {
            ForEach(AudioPlaybackMode.allCases) { mode in
                Button { player.mode = mode } label: {
                    Label(mode.title(kind), systemImage: player.mode == mode ? "checkmark" : mode.symbol)
                }
                .accessibilityIdentifier("audio.mode.option." + mode.rawValue)
            }
        } label: {
            Label(player.mode.title(kind), systemImage: player.mode.symbol).frame(minHeight: 44)
        }
        .accessibilityIdentifier("audio.mode")
        .accessibilityLabel(player.mode.title(kind))
        .accessibilityHint("选择播放模式")
    }

    private func control(_ title: String, _ icon: String, _ id: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.title2).frame(width: 44, height: 46).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(title).accessibilityIdentifier("audio." + id)
    }

    private var options: some View {
        HStack(spacing: 24) {
            if !music {
                Menu {
                    Picker("倍速", selection: Binding(get: { player.rate }, set: { player.setRate($0) })) {
                        ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2], id: \.self) { rate in
                            Text(String(format: "%g×", rate)).tag(rate)
                        }
                    }
                } label: {
                    Label(String(format: "%g×", player.rate), systemImage: "speedometer").frame(minHeight: 44)
                }
            }
            Menu {
                ForEach([10, 15, 30, 45, 60], id: \.self) { minutes in
                    Button("\(minutes) 分钟") { player.setTimer(minutes: minutes) }
                }
                if player.sleepUntil != nil { Button("取消定时") { player.setTimer(minutes: 0) } }
            } label: {
                Label {
                    if let end = player.sleepUntil {
                        Text(end, style: .timer).monospacedDigit()
                    } else { Text("定时关闭") }
                } icon: { Image(systemName: "moon.zzz") }.frame(minHeight: 44)
            }
        }.font(.subheadline.weight(.medium))
    }
}

/// One player is shared across the four library sections, including when
/// switching from the current album to a different type of media.
struct ShelfPlaybackBar: View {
    @Environment(AudioPlayer.self) private var player
    @State private var expanded = false

    var body: some View {
        if let track = player.current {
            HStack(spacing: 4) {
                Button { expanded = true } label: {
                    HStack(spacing: 10) {
                        Image(systemName: track.kind.icon).frame(width: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(track.title).font(.subheadline.weight(.medium)).lineLimit(1)
                                if track.sourceID != nil { OnlineAudioIcon() }
                            }
                            Text(track.kind.rawValue + " · " + audioClock(player.position) + " / " + (player.duration > 0 ? audioClock(player.duration) : "--:--"))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }.frame(minHeight: 48).contentShape(Rectangle())
                }.accessibilityIdentifier("audio.mini.open")
                Button { player.toggle() } label: {
                    Image(systemName: player.playing || player.preparing ? "pause.fill" : "play.fill")
                        .frame(width: 44, height: 44)
                }.accessibilityLabel(player.playing ? "暂停播放" : "继续播放")
                Button { player.next() } label: {
                    Image(systemName: "forward.end.fill").frame(width: 44, height: 44)
                }.accessibilityLabel(track.kind == .book ? "下一章" : "下一首")
                Button { player.stop() } label: {
                    Image(systemName: "xmark").frame(width: 36, height: 44)
                }.accessibilityLabel("关闭播放器")
            }
            .buttonStyle(.plain).padding(.horizontal, 12).padding(.vertical, 4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
            .padding(.horizontal, 12).padding(.bottom, 4)
            .sheet(isPresented: $expanded) { AudioNowPlaying() }
        }
    }
}
