import ImageIO
import AVFoundation
import PDFKit
import SwiftUI

/// Speech uses small, successive ranges of the active chapter. A late callback
/// from a cancelled utterance must never advance the newly opened passage.
@MainActor @Observable
final class BookNarration: NSObject, AVSpeechSynthesizerDelegate {
    private(set) var active = false
    private(set) var paused = false
    private(set) var deadline: Date?
    var notice: String?
    @ObservationIgnored private var engine: AVSpeechSynthesizer?
    @ObservationIgnored private var current: AVSpeechUtterance?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var next: (() -> Void)?

    func read(_ text: String, speed: Double, finished: @escaping () -> Void) {
        if engine == nil {
            let speaker = AVSpeechSynthesizer()
            speaker.usesApplicationAudioSession = false
            speaker.delegate = self
            engine = speaker
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * Float(min(1.8, max(0.5, speed)))
        utterance.voice = AVSpeechSynthesisVoice(language:
            text.range(of: "[一-龥]", options: .regularExpression) == nil ? "en-US" : "zh-CN")
        next = finished
        current = utterance
        paused = false
        active = true
        engine?.speak(utterance)
    }

    func pauseOrResume() {
        guard let engine else { return }
        if paused { if engine.continueSpeaking() { paused = false } }
        else if engine.pauseSpeaking(at: .immediate) { paused = true }
    }

    func sleep(minutes: Int) {
        timer?.cancel()
        deadline = nil
        guard minutes > 0 else { return }
        deadline = Date().addingTimeInterval(Double(minutes * 60))
        timer = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(minutes * 60)) } catch { return }
            self?.stop()
        }
    }

    func stop() {
        next = nil
        current = nil
        active = false
        paused = false
        sleep(minutes: 0)
        engine?.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, let current = self.current, ObjectIdentifier(current) == id else { return }
            let follow = self.next
            self.next = nil
            self.current = nil
            follow?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, let current = self.current, ObjectIdentifier(current) == id else { return }
            self.stop()
        }
    }
}

struct BookSearchPanel: View {
    let chapters: [EbookChapter]
    let pdfURL: URL?
    let select: (Int, Int) -> Void
    @State private var query = ""
    @State private var hits: [ReadingSearchHit] = []
    @State private var cursor = ReadingSearchCursor()
    @State private var more = false
    @State private var loading = false
    @State private var issue: String?
    @State private var batch = 0

    var body: some View {
        List {
            ForEach(hits) { hit in
                Button { select(hit.unit, hit.offset) } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(hit.title).font(.subheadline.weight(.medium))
                        Text(hit.snippet).foregroundStyle(.primary).lineLimit(3)
                    }
                }
            }
            if loading { ProgressView().frame(maxWidth: .infinity) }
            else if more { Button("更多结果") { batch += 1 } }
        }
        .overlay {
            if !loading && hits.isEmpty {
                ContentUnavailableView(issue ?? (query.isEmpty ? "搜索书中内容" : "没有找到匹配的文字"),
                                       systemImage: "magnifyingglass",
                                       description: Text(pdfURL == nil ? "" : "仅搜索 PDF 中可选择的文字"))
            }
        }
        .navigationTitle("全文搜索")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "输入关键词")
        .onChange(of: query) { _, _ in batch = 0; hits = []; cursor = ReadingSearchCursor(); more = false }
        .task(id: "\(batch)|\(query)") {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            issue = nil
            guard !term.isEmpty else { loading = false; return }
            loading = true
            do {
                try await Task.sleep(for: .milliseconds(230))
                let start = batch == 0 ? ReadingSearchCursor() : cursor
                let source = chapters, url = pdfURL
                let task = Task.detached(priority: .userInitiated) {
                    let pdf = url.flatMap { PDFDocument(url: $0) }
                    if url != nil && pdf == nil { throw ComicError.unreadablePDF }
                    return try ReadingSearchCursor.search(term, from: start, count: pdf?.pageCount ?? source.count) { unit in
                        if let pdf { return ("第 \(unit + 1) 页", pdf.page(at: unit)?.string ?? "") }
                        return (source[unit].title, source[unit].text)
                    }
                }
                let result = try await withTaskCancellationHandler(operation: { try await task.value },
                                                                    onCancel: { task.cancel() })
                try Task.checkCancellation()
                hits = batch == 0 ? result.items : hits + result.items
                cursor = result.next ?? ReadingSearchCursor()
                more = result.next != nil
                loading = false
            } catch is CancellationError { return }
            catch { issue = error.localizedDescription; loading = false }
        }
    }
}

struct ReaderAudioLibrary: View {
    let kind: AudioKind
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            AudioShelf(kind: kind)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                }
        }
    }
}

struct BookArtworkPage: View {
    let source: EbookPictureSource
    let item: EbookPicture
    let resolution: ComicResolution
    let strip: Bool
    let zoom: (Bool) -> Void
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                if strip {
                    Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxWidth: .infinity)
                } else {
                    ZoomImage(image: image, background: .black, zoomChanged: zoom)
                }
            } else if failed {
                ContentUnavailableView("这张插图无法显示", systemImage: "photo")
                    .frame(minHeight: 200)
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: strip ? 360 : 80)
            }
        }
        .task(id: "\(resolution.rawValue)|\(resolution == .screen ? ComicResolution.screenPixels : 0)|\(item.path)") {
            failed = false
            image = nil
            do {
                let data = try await source.data(item.path)
                let target = resolution
                let pixels = target == .screen ? ComicResolution.screenPixels : nil
                let result = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                    guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                    return try? ComicPages.displayThumbnail(src, maximum: target == .automatic ? 3072 : (target == .original ? 16000 : 6000), displayWidth: pixels,
                                                           resolution: target)
                }.value
                try Task.checkCancellation()
                image = result
                failed = result == nil
            } catch is CancellationError { return }
            catch { failed = true }
        }
    }
}
