import SwiftUI
import UIKit

@MainActor final class ReaderAppDelegate: NSObject, UIApplicationDelegate {
    static let automaticOrientation: UIInterfaceOrientationMask = UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    static var orientation: UIInterfaceOrientationMask = automaticOrientation
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientation
    }
}

@MainActor enum ReaderDevice {
    static func orient(_ value: String, failure: @escaping (String) -> Void) {
        let mask: UIInterfaceOrientationMask = value == "portrait" ? .portrait : value == "landscape" ? .landscape : ReaderAppDelegate.automaticOrientation
        ReaderAppDelegate.orientation = mask
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        var controller = scene.windows.first(where: \.isKeyWindow)?.rootViewController
        while let presented = controller?.presentedViewController { controller = presented }
        controller?.setNeedsUpdateOfSupportedInterfaceOrientations()
        if value != "auto" {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
                DispatchQueue.main.async { failure(error.localizedDescription) }
            }
        }
    }
}

struct DanmakuPreferences: DynamicProperty {
    @AppStorage("comic.danmaku.opacity") var opacity = 100
    @AppStorage("comic.danmaku.size") var size = 2
    @AppStorage("comic.danmaku.rows") var rows = 7
    @AppStorage("comic.danmaku.speed") var speed = 2
}

private struct DanmakuSettingsView: View {
    private var options = DanmakuPreferences()
    private let sizes = ["很小", "小", "标准", "大", "很大"]
    @ScaledMetric(relativeTo: .body) private var labelWidth: CGFloat = 76
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                slider("透明度", "opacity", options.$opacity, 0...100, "\(options.opacity)%")
                slider("字体大小", "size", options.$size, 0...4, sizes[min(4, max(0, options.size))])
                slider("显示行数", "rows", options.$rows, 1...7, "\(options.rows) 行")
                slider("速度", "speed", options.$speed, 0...4,
                       String(format: options.speed.isMultiple(of: 2) ? "%.1f×" : "%.2f×", DanmakuPlan.multiplier(options.speed)))
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
        }
    }

    private func slider(_ title: String, _ id: String, _ value: Binding<Int>,
                        _ range: ClosedRange<Int>, _ display: String) -> some View {
        let wideText = typeSize.isAccessibilitySize
        let binding = Binding<Double>(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Int($0.rounded()) })
        return VStack(spacing: 0) {
            if wideText {
                HStack { Text(title); Spacer(); Text(display) }.accessibilityHidden(true)
            }
            HStack(spacing: 10) {
                if !wideText { Text(title).frame(width: labelWidth, alignment: .leading).accessibilityHidden(true) }
                Slider(value: binding, in: Double(range.lowerBound)...Double(range.upperBound), step: 1)
                    .accessibilityLabel(Text(title)).accessibilityValue(Text(display))
                    .accessibilityIdentifier("danmaku." + id)
                if !wideText {
                    Text(display).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                        .frame(width: labelWidth * 0.74, alignment: .trailing).accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
        }
    }
}

// Both entry points use one preference set while in comic mode.
struct ComicPreferences: DynamicProperty {
    @AppStorage("comic.readingStyle") var style = ReadingStyle.vertical
    @AppStorage("comic.orientation") var orientation = "auto"
    @AppStorage("comic.decodeWidth") var decodeWidth = ComicResolution.automatic
}

extension ComicResolution {
    @MainActor static var screenPixels: Int {
        let screen = UIScreen.main
        let size = screen.nativeBounds.size
        return max(1, Int(screen.bounds.width > screen.bounds.height
                          ? max(size.width, size.height) : min(size.width, size.height)))
    }
}

struct ComicResolutionPicker: View {
    let decodeWidth: Binding<ComicResolution>
    var presetsOnly = false

    private var selected: ComicResolution {
        let current = decodeWidth.wrappedValue
        return presetsOnly && !current.isPreset ? .automatic : current
    }
    private var detail: String {
        switch selected {
        case .automatic: "根据阅读区域和可用内存自动调整。"
        case .screen: "按当前屏幕的物理像素宽度显示，小图保持原尺寸。"
        case .original: "支持的 JPEG 按原尺寸分块解码，放大时读取原图细节。其他格式按可用内存读取。"
        default: "按宽度 \(selected.label) 像素等比解码，不放大小图。"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("清晰度").font(.body)
            Picker("清晰度", selection: Binding(get: {
                selected.isPreset ? selected : .w1440
            }, set: { decodeWidth.wrappedValue = $0 })) {
                Text("自动").tag(ComicResolution.automatic)
                Text("清晰").tag(ComicResolution.screen)
                Text("原画").tag(ComicResolution.original)
                if !presetsOnly { Text("自定义").tag(ComicResolution.w1440) }
            }
            .pickerStyle(.segmented).accessibilityIdentifier("reader.quality")
            if !selected.isPreset {
                Picker("解码分辨率", selection: decodeWidth) {
                    ForEach(ComicResolution.allCases.filter { !$0.isPreset }, id: \.rawValue) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented).accessibilityIdentifier("reader.decodeWidth")
            }
            Text(detail).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct ReaderSettingsPanel: View {
    let comicMode: Bool
    let danmakuAvailable: Bool
    let danmakuBound: Bool
    let decodeWidth: Binding<ComicResolution>?
    @Binding var showDanmaku: Bool
    @State private var editingDanmaku = false
    private let coral = Color(red: 1.0, green: 0.37, blue: 0.26)
    @Binding var style: ReadingStyle
    @Binding var brightness: Double
    @Binding var orientation: String
    @Binding var automatic: Bool
    @Binding var seconds: Double
    @Binding var protectText: Bool
    @Binding var smoothing: String
    @Binding var enhancementScale: Int
    let processing: Bool
    let enhanced: Bool
    let enhance: () -> Void
    let cancelEnhancement: () -> Void
    let done: () -> Void
    @Environment(\.colorScheme) private var scheme
    private var accent: Color {
        scheme == .dark ? Color(red: 0.68, green: 0.81, blue: 1) : Color(red: 0.15, green: 0.36, blue: 0.65)
    }
    private var enhancementEnabled: Bool { enhancementScale != 0 }

    private var enhancementStatus: String {
        if !enhancementEnabled { return "已关闭" }
        if processing { return "正在增强当前页…" }
        if enhanced { return "\(enhancementScale)× 增强" }
        let level = SmoothingLevel(rawValue: smoothing) ?? .gentle
        return level == .off ? "原画" : "\(level.label)平滑"
    }

    var body: some View {
        Group {
            if editingDanmaku {
                VStack(spacing: 0) {
                    ZStack {
                        Text("弹幕设置").font(.headline)
                        HStack {
                            Button { editingDanmaku = false } label: {
                                Image(systemName: "chevron.left").frame(width: 44, height: 44)
                            }
                            .accessibilityLabel("返回阅读设置")
                            Spacer()
                            Button("完成", action: done).frame(minHeight: 44)
                        }
                    }
                    .padding(.leading, 6).padding(.trailing, 20).padding(.top, 8)
                    DanmakuSettingsView()
                }
                .tint(coral)
                .presentationDetents([.height(310), .large])
            } else {
                readingControls.presentationDetents([.fraction(0.58), .large])
            }
        }
    }

    private var readingControls: some View {
        VStack(spacing: 0) {
            HStack {
                Text("阅读设置").font(.headline)
                if comicMode {
                    Text("适用于所有漫画").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("完成", action: done)
            }.padding(.horizontal, 20).padding(.vertical, 14)
            ScrollView {
                VStack(spacing: 24) {
                    HStack(spacing: 16) {
                        Text("亮度调节").frame(width: 76, alignment: .leading)
                        Image(systemName: "sun.min").foregroundStyle(.secondary)
                        Slider(value: $brightness, in: 0.05...1).accessibilityLabel("阅读亮度")
                        Image(systemName: "sun.max").foregroundStyle(.secondary)
                    }
                    HStack(alignment: .center, spacing: 12) {
                        Text("阅读模式").frame(width: 76, alignment: .leading)
                        choice("普通模式", icon: "chevron.right.circle", selected: style == .leftToRight) { style = .leftToRight }
                        choice("日漫模式", icon: "chevron.left.circle", selected: style == .rightToLeft) { style = .rightToLeft }
                        choice("卷轴模式", icon: "chevron.down.circle", selected: style == .vertical) { style = .vertical }
                        choice("横屏对页", icon: "book.pages", selected: style == .spreads) { style = .spreads }
                    }
                    HStack(spacing: 12) {
                        Text("横竖屏").frame(width: 76, alignment: .leading)
                        choice("竖屏", icon: "iphone", selected: orientation == "portrait") { orientation = "portrait" }
                        choice("横屏", icon: "iphone.gen3.landscape", selected: orientation == "landscape") { orientation = "landscape" }
                        choice("跟随设备", icon: "rotate.right", selected: orientation == "auto") { orientation = "auto" }
                    }
                    if let decodeWidth {
                        ComicResolutionPicker(decodeWidth: decodeWidth, presetsOnly: !danmakuAvailable)
                    }
                    if danmakuAvailable {
                        VStack(spacing: 6) {
                            if !danmakuBound {
                                Text("在「我的下载」选中弹幕文件，点「加入」并选择这部漫画。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Toggle("显示弹幕", isOn: $showDanmaku)
                                .disabled(!danmakuBound)
                                .tint(coral).frame(minHeight: 44)
                                .accessibilityIdentifier("reader.showDanmaku")
                            Button { editingDanmaku = true } label: {
                                HStack {
                                    Text("弹幕设置")
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                                }
                                .frame(minHeight: 44).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("reader.danmakuSettings")
                        }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("平滑去噪").frame(maxWidth: .infinity, alignment: .leading)
                        Picker("平滑去噪", selection: $smoothing) {
                            ForEach(SmoothingLevel.allCases, id: \.rawValue) { level in
                                Text(level.label).tag(level.rawValue)
                            }
                        }.pickerStyle(.segmented).accessibilityIdentifier("reader.smoothing")
                        Toggle("对白文字保护", isOn: $protectText).accessibilityIdentifier("reader.protectText")
                        Text("自动处理阅读页，减少背景与肤色颗粒。较强会柔化网点和细节，关闭可恢复原画；超大页保留原画以节省内存。")
                            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 12) {
                            Text("画质增强").frame(width: 76, alignment: .leading)
                            choice("关闭", icon: "nosign", selected: !enhancementEnabled) { enhancementScale = 0 }
                                .accessibilityIdentifier("reader.enhancementOff")
                            choice("2×", icon: "sparkles", selected: enhancementScale == 2) { enhancementScale = 2 }
                                .disabled(processing)
                            choice("4×", icon: "sparkles", selected: enhancementScale == 4) { enhancementScale = 4 }
                                .disabled(processing)
                        }
                        HStack {
                            if enhancementEnabled && processing { ProgressView().controlSize(.small) }
                            Text(enhancementStatus)
                                .font(.subheadline).foregroundStyle(.secondary)
                                .accessibilityIdentifier("reader.enhancementStatus")
                            Spacer()
                            if enhancementEnabled {
                                Button(processing ? "取消增强" : enhanced ? "恢复原画" : "增强当前页") {
                                    if processing { cancelEnhancement() } else { enhance() }
                                }
                                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                                .accessibilityIdentifier("reader.enhance")
                            }
                        }
                        if enhancementEnabled {
                            Text((EnhancementScale(rawValue: enhancementScale) ?? .two).limitDescription + " 仅处理当前页，保留原文件；放大不能保证恢复原本不存在的细节。")
                                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Toggle("开启自动阅读", isOn: $automatic)
                    if automatic {
                        VStack(alignment: .leading, spacing: 12) {
                            Stepper("每页停留 \(Int(seconds)) 秒", value: $seconds, in: 2...120, step: 1)
                                .accessibilityIdentifier("reader.autoInterval")
                            ScrollView(.horizontal) {
                                HStack {
                                    ForEach([2, 5, 10, 15, 30], id: \.self) { value in
                                        Button("\(value) 秒") { seconds = Double(value) }
                                            .buttonStyle(.bordered).accessibilityLabel("每页 \(value) 秒")
                                    }
                                }
                            }.scrollIndicators(.hidden)
                            Text(style == .vertical ? "卷轴模式连续滚动，手指滑动时暂停；关闭面板后开始。" : "普通与日漫模式按间隔翻页；关闭面板后开始。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 28)
            }.accessibilityIdentifier("reader.settingsScroll")
        }
        .tint(accent)
    }

    private func choice(_ title: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 18, weight: .medium, design: .rounded))
                Text(title).font(.caption).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(selected ? accent : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 62)
            .background(selected ? accent.opacity(0.08) : Color.secondary.opacity(0.035), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(selected ? accent : Color.secondary.opacity(0.25), lineWidth: selected ? 2 : 1) }
        }.buttonStyle(.plain).accessibilityLabel(title).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A native scroll driver inside the strip. It observes the existing scroll
/// view without replacing SwiftUI's delegate, and only runs while requested.
struct ReaderStripPageMarker: UIViewRepresentable {
    let pageID: String
    func makeUIView(context: Context) -> Marker { Marker() }
    func updateUIView(_ view: Marker, context: Context) { view.pageID = pageID }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Marker, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 1, height: proposal.height ?? 1)
    }
    final class Marker: UIView { var pageID = "" }
}

struct ReaderStripPosition {
    let id = UUID()
    let pageID: String
    let fraction: CGFloat
}

/// A viewport step keeps some context visible and never skips the lower part
/// of a tall comic image. Use the actual scroll view, including adjusted insets.
@MainActor final class ReaderScreenStep {
    weak var scroll: UIScrollView?
    var beforeMove: (() -> Void)?

    @discardableResult func move(_ direction: Int) -> Bool {
        guard let scroll, scroll.window != nil, !scroll.isDragging else { return true }
        let inset = scroll.adjustedContentInset
        let height = scroll.bounds.height - inset.top - inset.bottom
        guard height > 0, scroll.contentSize.height > 0 else { return true }
        let minimum = -inset.top
        let maximum = max(minimum, scroll.contentSize.height - scroll.bounds.height + inset.bottom)
        let y = scroll.contentOffset.y
        let target = min(maximum, max(minimum, y + CGFloat(direction) * height * 0.90))
        guard abs(target - y) > 0.5 else { return false }
        beforeMove?()
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: target), animated: false)
        return true
    }
}

struct ReaderAutoScroll: UIViewRepresentable {
    let screenStep: ReaderScreenStep
    let enabled: Bool
    let position: ReaderStripPosition?
    let positionReady: Bool
    let positionConsumed: () -> Void
    let pointsPerSecond: Double
    let canFinish: Bool
    let chapterEndID: String?
    let lastPageID: String?
    let atEnd: (Bool) -> Void
    let draggedToStart: () -> Void
    let draggedToEnd: () -> Void
    let visible: (String, CGFloat, CGFloat) -> Void
    let finished: () -> Void

    func makeUIView(context: Context) -> Driver { Driver() }
    func updateUIView(_ view: Driver, context: Context) {
        view.screenStep = screenStep
        view.enabled = enabled
        view.position = position
        view.positionReady = positionReady
        view.positionConsumed = positionConsumed
        view.speed = pointsPerSecond
        view.canFinish = canFinish
        view.chapterEndID = chapterEndID
        view.lastPageID = lastPageID
        view.atEnd = atEnd
        view.draggedToStart = draggedToStart
        view.draggedToEnd = draggedToEnd
        view.visible = visible
        view.finished = finished
        view.connect()
    }
    static func dismantleUIView(_ view: Driver, coordinator: ()) { view.stop() }

    final class Driver: UIView {
        var enabled = false
        weak var screenStep: ReaderScreenStep?
        var position: ReaderStripPosition?
        var positionReady = false
        var positionConsumed: (() -> Void)?
        private var positionID: UUID?
        private var positionActive = false
        var speed = 40.0
        var canFinish = false
        var chapterEndID: String?
        var lastPageID: String?
        var atEnd: ((Bool) -> Void)?
        var draggedToStart: (() -> Void)?
        var draggedToEnd: (() -> Void)?
        var visible: ((String, CGFloat, CGFloat) -> Void)?
        var finished: (() -> Void)?
        private weak var scrolling: UIScrollView?
        private var link: CADisplayLink?
        private var previous: CFTimeInterval?
        private var retries = 0
        private var offsetObservation: NSKeyValueObservation?
        private var sizeObservation: NSKeyValueObservation?
        private var reportPending = false

        override func didMoveToWindow() { super.didMoveToWindow(); connect() }
        func connect() {
            var candidate: UIScrollView?
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView { candidate = scroll; break }
                ancestor = view.superview
            }
            guard window != nil, let candidate else {
                stop()
                if window != nil, retries < 10 {
                    retries += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.connect() }
                }
                return
            }
            retries = 0
            if position?.id != positionID {
                positionID = position?.id
                positionActive = position != nil
            }
            if enabled { consumePosition() }
            if scrolling !== candidate || offsetObservation == nil {
                offsetObservation?.invalidate()
                sizeObservation?.invalidate()
                scrolling?.panGestureRecognizer.removeTarget(self, action: #selector(didDrag(_:)))
                scrolling = candidate
                candidate.panGestureRecognizer.addTarget(self, action: #selector(didDrag(_:)))
                screenStep?.scroll = candidate
                screenStep?.beforeMove = { [weak self] in self?.consumePosition() }
                offsetObservation = candidate.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                    self?.scheduleReport()
                }
                sizeObservation = candidate.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
                    self?.scheduleReport()
                }
            }
            scheduleReport()
            if enabled {
                if link == nil {
                    let display = CADisplayLink(target: self, selector: #selector(tick(_:)))
                    display.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
                    display.add(to: .main, forMode: .common)
                    link = display
                }
            } else { pause() }
        }
        private func pause() { link?.invalidate(); link = nil; previous = nil }
        func stop() {
            pause()
            offsetObservation?.invalidate(); offsetObservation = nil
            sizeObservation?.invalidate(); sizeObservation = nil
            scrolling?.panGestureRecognizer.removeTarget(self, action: #selector(didDrag(_:)))
            scrolling = nil
        }

        @objc private func didDrag(_ pan: UIPanGestureRecognizer) {
            guard pan.state == .ended, let scroll = scrolling, window != nil else { return }
            let delta = pan.translation(in: scroll)
            let end = max(-scroll.adjustedContentInset.top,
                          scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            if StripContinuation.pulledPastStart(dx: delta.x, dy: delta.y, offset: scroll.contentOffset.y,
                                                  start: -scroll.adjustedContentInset.top, restoring: positionActive) {
                draggedToStart?()
                return
            }
            guard StripContinuation.pulledPastEnd(dx: delta.x, dy: delta.y, offset: scroll.contentOffset.y,
                                                  end: end, loaded: canFinish, restoring: positionActive) else { return }
            reportPosition()
            draggedToEnd?()
        }

        private func scheduleReport() {
            guard !reportPending else { return }
            reportPending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reportPending = false
                self.reportPosition()
            }
        }
        private func consumePosition() {
            guard positionActive else { return }
            positionActive = false
            DispatchQueue.main.async { [weak self] in self?.positionConsumed?() }
        }
        private func reportPosition() {
            guard let scroll = scrolling, window != nil else { return }
            if scroll.isDragging || scroll.isDecelerating { consumePosition() }
            let top = max(0, scroll.adjustedContentInset.top)
            let bottom = scroll.bounds.height - max(0, scroll.adjustedContentInset.bottom)
            var first: (ReaderStripPageMarker.Marker, CGRect, CGFloat)?
            var last: (ReaderStripPageMarker.Marker, CGRect, CGFloat)?
            var chapterEndVisible = false
            var requestedFrame: CGRect?
            func visit(_ view: UIView) {
                if let marker = view as? ReaderStripPageMarker.Marker, !marker.pageID.isEmpty {
                    let frame = marker.convert(marker.bounds, to: scroll)
                        .offsetBy(dx: -scroll.bounds.minX, dy: -scroll.bounds.minY)
                    if marker.pageID == position?.pageID { requestedFrame = frame }
                    let visibleHeight = max(0, min(bottom, frame.maxY) - max(top, frame.minY))
                    if frame.height > 0, visibleHeight > 0 {
                        if first == nil || visibleHeight > first!.2 { first = (marker, frame, visibleHeight) }
                        if marker.pageID == chapterEndID { chapterEndVisible = frame.maxY <= bottom + 1 }
                        if marker.pageID == lastPageID { last = (marker, frame, visibleHeight) }
                    }
                    return
                }
                for child in view.subviews { visit(child) }
            }
            visit(scroll)
            if positionActive, positionReady, let position, let frame = requestedFrame, frame.height > 0 {
                let end = max(-scroll.adjustedContentInset.top,
                              scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                let target = min(end, max(-scroll.adjustedContentInset.top,
                    scroll.contentOffset.y + frame.minY - top + position.fraction * frame.height))
                if abs(target - scroll.contentOffset.y) > 0.5 {
                    scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: target), animated: false)
                    scheduleReport()
                    return
                }
            }
            // Completion belongs to the current chapter. Only the end of
            // the whole mounted strip may stop automatic scrolling.
            atEnd?(chapterEndVisible)
            // Mounting the next chapter must never move the saved position.
            if positionActive { return }

            let end = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
            // A short final image may occupy less space than the previous one.
            // At the actual lower bound, display and record the last visible page.
            let reachedEnd = last != nil && scroll.contentOffset.y >= end - 1 &&
                (end > -scroll.adjustedContentInset.top + 1 || scroll.contentOffset.y > -scroll.adjustedContentInset.top + 4)
            if let (marker, frame, _) = reachedEnd ? last : first {
                visible?(marker.pageID, min(1, max(0, (top - frame.minY) / frame.height)), frame.height)
            }
        }

        @objc private func tick(_ link: CADisplayLink) {
            guard let scroll = scrolling, enabled else { stop(); return }
            let elapsed = min(0.1, previous.map { link.timestamp - $0 } ?? 0)
            previous = link.timestamp
            guard !scroll.isDragging, !scroll.isDecelerating, elapsed > 0 else { return }
            let end = max(-scroll.adjustedContentInset.top,
                          scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            let y = min(end, scroll.contentOffset.y + max(4, min(600, speed)) * elapsed)
            if y > scroll.contentOffset.y { scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: y), animated: false) }
            else if canFinish {
                pause()
                DispatchQueue.main.async { [weak self] in self?.finished?() }
            }
        }
    }
}


/// Decode only the current thumbnail. Scrubbing never moves the reader or writes a progress record.
struct ReaderPageThumbnail: View {
    let source: ComicPages
    let page: ComicPage
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else if failed {
                Image(systemName: "photo").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .accessibilityHidden(true)
        .task(id: page.id) {
            image = nil
            failed = false
            do {
                try await Task.sleep(for: .milliseconds(150))
                let thumbnail = try await source.image(page, maxPixel: 320)
                try Task.checkCancellation()
                image = thumbnail
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

struct ReaderPageSlider: View {
    let source: ComicPages
    let pages: [ComicPage]
    let index: Int
    let previous: () -> Void
    let next: () -> Void
    let jump: (Int) -> Void
    @State private var candidate: Int?
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        let target = candidate ?? index
        VStack(spacing: 8) {
            if pages.indices.contains(target) {
                ReaderPageThumbnail(source: source, page: pages[target])
                    .frame(height: verticalSizeClass == .compact ? 60 : 106)
                    .frame(maxWidth: .infinity)
            }
            Text("第 \(target + 1) 页，共 \(pages.count) 页")
                .font(.subheadline.monospacedDigit())
            HStack(spacing: 8) {
                Button("上一页", systemImage: "chevron.backward", action: previous)
                    .labelStyle(.iconOnly).frame(width: 44, height: 44).disabled(index == 0)
                Slider(value: Binding(
                    get: { Double(candidate ?? index) },
                    set: { candidate = min(pages.count - 1, max(0, Int($0.rounded()))) }
                ), in: 0...Double(max(1, pages.count - 1)), step: 1, onEditingChanged: { editing in
                    guard !editing, let page = candidate else { return }
                    candidate = nil
                    jump(page)
                })
                .accessibilityLabel("页码")
                .accessibilityValue("第 \(target + 1) 页，共 \(pages.count) 页")
                .accessibilityAdjustableAction { direction in
                    candidate = nil
                    switch direction {
                    case .increment: jump(min(index + 1, pages.count - 1))
                    case .decrement: jump(max(0, index - 1))
                    @unknown default: break
                    }
                }
                .disabled(pages.count <= 1)
                Button("下一页", systemImage: "chevron.forward", action: next)
                    .labelStyle(.iconOnly).frame(width: 44, height: 44).disabled(index >= pages.count - 1)
            }
        }
    }
}

struct ReaderNoteEditor: View {
    let page: Int
    let initial: String
    let save: (String) throws -> Void
    let close: () -> Void
    @State private var draft: String
    @State private var problem: String?
    @FocusState private var editing: Bool

    init(page: Int, initial: String, save: @escaping (String) throws -> Void, close: @escaping () -> Void) {
        self.page = page
        self.initial = initial
        self.save = save
        self.close = close
        _draft = State(initialValue: initial)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $draft)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .frame(minHeight: 150)
                        .focused($editing)
                        .accessibilityLabel("笔记内容")
                        .accessibilityIdentifier("reader.noteText")
                } footer: {
                    Text("保存后可从本话的书签中查看。清空文字再保存可保留书签。")
                }
                if let problem { Text(problem).foregroundStyle(.red) }
            }
            .navigationTitle("第 \(page + 1) 页笔记")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: close) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do { try save(draft); close() }
                        catch { problem = error.localizedDescription }
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines) == initial)
                    .accessibilityIdentifier("reader.saveNote")
                }
            }
            .interactiveDismissDisabled(draft != initial)
            .onAppear { editing = true }
        }
    }
}
