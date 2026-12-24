#if targetEnvironment(simulator)
import Foundation
import AVFoundation

// Share each run's scratch library across its relaunches. Destructive UI
// checks must never open an existing simulator library, even on retry.
func audioCheckRoot() -> URL? {
    let info = ProcessInfo.processInfo
    let id = info.environment["MANGAREADER_AUDIO_FIXTURE"].flatMap { UUID(uuidString: $0) }
    guard id != nil || info.arguments.contains("--audio-check") else { return nil }
    return FileManager.default.temporaryDirectory
        .appendingPathComponent("AudioCheck-" + (id ?? UUID()).uuidString, isDirectory: true)
}

// Use the normal importer and player with quiet, synthetic, byte-stable files.
// The same fixture on relaunch exercises deduplication without resetting progress.
@MainActor
func seedAudioCheck(_ audio: AudioCatalog) async throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: folder) }
    let samples: [(AudioKind, String, String, Double)] = [
        (.music, "海岸留声", "01 晨风", 220),
        (.music, "海岸留声", "02 暮潮", 330),
        (.book, "灯塔来信", "01 启航", 440)
    ]
    for (kind, album, title, frequency) in samples {
        let url = folder.appending(path: title + ".wav")
        try sampleTone(frequency).write(to: url)
        _ = try await AudioImporter.importLocal(url, kind: kind, album: album, catalog: audio)
    }
    // Import one chapter through the same authenticated DAV path as the sheet.
    let root = URL(string: "http://127.0.0.1:19187/audio/")!
    let source = DAVSource(name: "音频检查", root: root, username: "reader")
    let client = DAVClient(source: source, password: "local-test")
    let listing = try await client.listing(root)
    guard listing.count == 1, let item = listing.first, item.name == "02 归港.wav" else {
        throw ComicError.remote("没有找到 WebDAV 音频测试章节。")
    }
    let local = folder.appendingPathComponent(item.name)
    try await client.download(item, to: local, limit: AudioKind.byteLimit)
    let imported = try await AudioImporter.importLocal(local, kind: .book, album: "灯塔来信", catalog: audio)
    guard (59...61).contains(imported.duration) else { throw ComicError.remote("音频时长异常。") }
}

private func sampleTone(_ frequency: Double) -> Data {
    // One second of mono PCM repeated for a minute, less than 1 MB per track.
    let rate = 8_000, seconds = 60
    let bytes = rate * seconds * 2
    var wav = Data(capacity: 44 + bytes)
    func write<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) }
    }
    wav.append(contentsOf: "RIFF".utf8)
    write(UInt32(36 + bytes))
    wav.append(contentsOf: "WAVEfmt ".utf8)
    write(UInt32(16))
    write(UInt16(1)) // PCM
    write(UInt16(1)) // mono
    write(UInt32(rate))
    write(UInt32(rate * 2))
    write(UInt16(2))
    write(UInt16(16))
    wav.append(contentsOf: "data".utf8)
    write(UInt32(bytes))
    let step = 2 * Double.pi * frequency / Double(rate)
    let samples = (0..<rate).map { Int16(128 * sin(Double($0) * step)).littleEndian }
    samples.withUnsafeBytes { buffer in
        for _ in 0..<seconds { wav.append(contentsOf: buffer) }
    }
    return wav
}
#endif
