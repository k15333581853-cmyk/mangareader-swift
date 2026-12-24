import AVFoundation
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers
import UIKit

enum AudioImportSource: String, Identifiable {
    case local, folder
    var id: Self { self }
}

enum AudioImporter {
    @MainActor
    static func importLocal(_ url: URL, kind: AudioKind, album: String = "",
                            catalog: AudioCatalog) async throws -> AudioTrack {
        try Task.checkCancellation()
        let ext = url.pathExtension.lowercased()
        guard AudioKind.extensions.contains(ext) else { throw ComicError.remote("暂不支持此音频格式。") }
        let temp = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString).appendingPathExtension(ext)
        defer { try? FileManager.default.removeItem(at: temp) }

        let work = Task.detached(priority: .userInitiated) { () throws -> String in
            try copyFromProvider(url, to: temp)
        }
        let digest = try await withTaskCancellationHandler(operation: { try await work.value },
                                                           onCancel: { work.cancel() })
        try Task.checkCancellation()
        let asset = AVURLAsset(url: temp)
        let playable = try await asset.load(.isPlayable)
        let duration = try await asset.load(.duration).seconds
        guard playable, duration.isFinite, duration > 0,
              !(try await asset.loadTracks(withMediaType: .audio)).isEmpty else {
            throw ComicError.remote("音频损坏或无法播放。")
        }
        let tags = (try? await asset.load(.commonMetadata)) ?? []
        func tag(_ key: AVMetadataKey) async -> String {
            guard let item = tags.first(where: { $0.commonKey == key }),
                  let text = try? await item.load(.stringValue) else { return "" }
            return String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        }
        let title = await tag(.commonKeyTitle)
        let artist = await tag(.commonKeyArtist)
        var name = album.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = await tag(.commonKeyAlbumName) }
        let fallback = String(url.deletingPathExtension().lastPathComponent.prefix(200))
        if name.isEmpty { name = kind == .music ? "本地音乐" : fallback }
        try Task.checkCancellation()
        return try catalog.insert(file: temp, digest: digest, kind: kind, album: String(name.prefix(200)),
                                  title: title.isEmpty ? fallback : title, artist: artist, duration: duration)
    }

    // Keep the file-provider scope until all bytes have been copied. Never
    // store or move the original URL, even for files already on this iPhone.
    private static func copyFromProvider(_ source: URL, to target: URL) throws -> String {
        guard source.isFileURL else { throw ComicError.missingFile }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        var issue: NSError?
        var result: Result<String, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &issue) { local in
            result = Result { try hashAndCopy(local, to: target) }
        }
        if let issue { throw issue }
        guard let result else { throw ComicError.remote("无法读取文件，请先将音频下载到本机。") }
        return try result.get()
    }

    private static func hashAndCopy(_ source: URL, to target: URL?) throws -> String {
        let info = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw ComicError.missingFile }
        guard let size = info.fileSize, size > 0, Int64(size) <= AudioKind.byteLimit else {
            throw ComicError.remote("文件为空或超过 1 GB。")
        }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output: FileHandle?
        if let target {
            try Data().write(to: target, options: .withoutOverwriting)
            output = try FileHandle(forWritingTo: target)
        } else { output = nil }
        var hash = SHA256()
        var length: Int64 = 0
        while let chunk = try input.read(upToCount: 512 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            length += Int64(chunk.count)
            guard length <= AudioKind.byteLimit else { throw ComicError.remote("单个文件不能超过 1 GB。") }
            try output?.write(contentsOf: chunk)
            hash.update(data: chunk)
        }
        try output?.close()
        guard length == Int64(size) else { throw ComicError.remote("音频发生变化，请重新导入。") }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

private struct AudioFilePicker: UIViewControllerRepresentable {
    let folder: Bool
    let complete: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(complete) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = folder ? [.folder] : [.audio] + AudioKind.extensions.compactMap { UTType(filenameExtension: $0) }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: false)
        picker.allowsMultipleSelection = !folder
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private var complete: (([URL]) -> Void)?
        init(_ complete: @escaping ([URL]) -> Void) { self.complete = complete }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish([]) }

        private func finish(_ urls: [URL]) {
            let action = complete
            complete = nil
            action?(urls)
        }
    }
}

@MainActor struct AudioImportSheet: View {
    let kind: AudioKind
    let source: AudioImportSource
    @Environment(AudioCatalog.self) private var catalog
    @Environment(\.dismiss) private var dismiss
    @State private var picker = false
    @State private var asked = false
    @State private var files: [URL] = []
    @State private var issue: String?
    @State private var album = ""
    @State private var work: Task<Void, Never>?
    @State private var filename = ""
    @State private var done = 0
    @State private var report: String?
    @State private var errors: [String] = []

    private var count: Int { files.count }
    private var includesFolders: Bool { source == .folder }
    private var book: Bool { kind == .book }
    private var albumPrompt: String { book ? "书名" : "专辑名" }
    private var missingName: Bool {
        source == .local && count > 1 && book && album.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                if let report {
                    Section { Label(report, systemImage: errors.isEmpty ? "checkmark.circle" : "info.circle") }
                    if !errors.isEmpty {
                        Section("未导入") {
                            ForEach(errors.indices, id: \.self) { index in Text(errors[index]).font(.callout) }
                        }
                    }
                } else if work != nil {
                    Section {
                        if includesFolders {
                            ProgressView("已处理 \(done) 个音频文件")
                        } else {
                            ProgressView(value: Double(done), total: Double(max(count, 1)))
                            Text("已处理 \(done) / \(count)").monospacedDigit()
                        }
                        Text(filename).foregroundStyle(.secondary).lineLimit(2)
                    }
                } else {
                    if let issue { Text(issue).foregroundStyle(.red) }
                    if count > 0 { confirm }
                    localFiles
                }
            }
            .navigationTitle("导入" + (book ? "有声书" : "音乐"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(work != nil ? "停止" : report == nil ? "取消" : "完成") {
                        if let work { work.cancel() } else { dismiss() }
                    }
                }
                if count > 0 && work == nil && report == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("导入 (\(count))") { start() }
                            .disabled(missingName)
                            .accessibilityIdentifier("audio.import.confirm")
                    }
                }
            }
            .task {
                if !asked { asked = true; picker = true }
            }
            .sheet(isPresented: $picker) {
                AudioFilePicker(folder: source == .folder) { urls in
                    picker = false
                    guard !urls.isEmpty else { return }
                    guard urls.count <= 500 else {
                        issue = "一次最多选择 500 个文件，请分批导入。"
                        return
                    }
                    issue = nil
                    files = urls
                }
            }
        }
        .interactiveDismissDisabled(work != nil)
        .onDisappear { work?.cancel() }
    }

    private var confirm: some View {
        Section {
            TextField(missingName ? "请输入书名" : albumPrompt + "（可选）", text: $album)
                .accessibilityIdentifier("audio.import.album")
        } footer: {
            if missingName { Text("输入书名，把选中的文件作为同一本书的章节导入。") }
            else if includesFolders {
                Text("会提取所选文件夹及子目录中的音频并保存到本机。留空按所选文件夹分组，填写\(albumPrompt)可合并。单个文件上限 1 GB。")
            } else { Text("留空则优先使用音频中的专辑标签。文件将保存到本机，单个文件上限 1 GB。") }
        }
    }

    private var localFiles: some View {
        Section {
            Button(files.isEmpty ? (source == .folder ? "选择文件夹" : "从文件中选择") : "重新选择", systemImage: "folder") { picker = true }
                .accessibilityIdentifier("audio.import.files")
            ForEach(files, id: \.self) { url in Text(url.lastPathComponent).lineLimit(2) }
                .onDelete { files.remove(atOffsets: $0) }
        } footer: {
            Text("支持 MP3、M4A、M4B、AAC、WAV、AIFF、CAF、FLAC。可一次选择多个文件。")
        }
    }

    private func start() {
        guard work == nil, count > 0, !missingName else { return }
        work = Task { @MainActor in
            var added = 0
            var existing = 0
            @MainActor func importFile(_ item: URL, into name: String) async {
                filename = item.lastPathComponent
                do {
                    let revision = catalog.revision
                    _ = try await AudioImporter.importLocal(item, kind: kind, album: name, catalog: catalog)
                    if revision == catalog.revision { existing += 1 } else { added += 1 }
                } catch {
                    if Task.isCancelled { return }
                    errors.append(filename + " · " + error.localizedDescription)
                }
                done += 1
            }

            if source == .folder, let folder = files.first {
                let scoped = folder.startAccessingSecurityScopedResource()
                defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
                do {
                    let cursor = try ImportFolderCursor(folder, extensions: AudioKind.extensions)
                    while let page = try await cursor.next() {
                        for url in page {
                            try Task.checkCancellation()
                            let group = album.trimmingCharacters(in: .whitespacesAndNewlines)
                            await importFile(url, into: group.isEmpty ? url.deletingLastPathComponent().lastPathComponent : group)
                        }
                    }
                } catch { if !Task.isCancelled { errors.append(error.localizedDescription) } }
            } else {
                for url in files {
                    if Task.isCancelled { break }
                    await importFile(url, into: album)
                }
            }
            var result = "已导入 \(added) 个文件"
            if existing > 0 { result += "，已存在 \(existing) 个" }
            if !errors.isEmpty { result += "，失败 \(errors.count) 项" }
            if Task.isCancelled { result += "，已停止" }
            else if done == 0 && errors.isEmpty { result = "所选文件夹中没有支持的音频文件。" }
            report = result
            work = nil
        }
    }
}
