import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Use a view on the scene's window so a presented reader, sheet, or alert is
/// covered as well. Never install it on another window or another scene.
struct SwitcherShield: UIViewRepresentable {
    let enabled: Bool

    final class Anchor: UIView {
        private let shield = UIView()
        var active = false { didSet { refresh() } }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            refresh()
        }
        func refresh() {
            guard active, let window else { shield.removeFromSuperview(); return }
            shield.backgroundColor = .systemBackground
            shield.frame = window.bounds
            shield.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            shield.isUserInteractionEnabled = false
            if shield.superview !== window { window.addSubview(shield) }
            window.bringSubviewToFront(shield)
        }
    }

    func makeUIView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.isUserInteractionEnabled = false
        return anchor
    }
    func updateUIView(_ view: Anchor, context: Context) { view.active = enabled }
    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.active = false }
}

struct MenuRow<Icon: View>: View {
    let title: String
    let icon: Icon
    var detail: String? = nil
    var color: Color = .primary
    var chevron = true

    init(_ title: String, _ symbol: String, detail: String? = nil, color: Color = .primary,
         chevron: Bool = true) where Icon == Image {
        self.title = title
        self.icon = Image(systemName: symbol)
        self.detail = detail
        self.color = color
        self.chevron = chevron
    }

    init(_ title: String, @ViewBuilder icon: () -> Icon) {
        self.title = title
        self.icon = icon()
    }

    var body: some View {
        HStack(spacing: 16) {
            icon.font(.system(size: 18, weight: .regular))
                .foregroundStyle(color).frame(width: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body).foregroundStyle(.primary)
                if let detail {
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            if chevron {
                Image(systemName: "chevron.right").font(.footnote.bold())
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 19).padding(.vertical, detail == nil ? 10 : 12)
        .frame(minHeight: 51).contentShape(Rectangle())
    }
}

struct MenuGroup<Content: View>: View {
    let title: String?
    let content: Content
    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title).font(.subheadline).foregroundStyle(.secondary).padding(.leading, 7)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) { content }
                .buttonStyle(.plain)
                .background(Palette.panel, in: RoundedRectangle(cornerRadius: 25, style: .continuous))
        }
    }
}

struct MenuSeparator: View {
    var body: some View { Divider().padding(.leading, 59).padding(.trailing, 16) }
}

struct ReaderProfile: View {
    let open: (LibraryEntry) -> Void
    @State private var historySelection: LibraryEntry?
    @AppStorage("mangareader.motto") private var motto = "让阅读成为一种习惯"
    @AppStorage("mangareader.avatar") private var avatar = "person.crop.square.fill"
    @AppStorage("mangareader.appearance") private var theme = "dark"
    @AppStorage("mangareader.coverInSwitcher") private var hidePreview = false
    @AppStorage("mangareader.startPage") private var startPage = "漫画"
    @State private var settings = false
    @State private var history = false
    @State private var editing = false
    @State private var draft = ""
    @State private var draftAvatar = ""
    private let avatars = ["person.crop.square.fill", "cat.fill", "dog.fill", "moon.stars.fill", "book.fill", "leaf.fill"]

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Button {
                    draft = motto
                    draftAvatar = avatar
                    editing = true
                } label: {
                    VStack(spacing: 13) {
                        Image(systemName: avatar).font(.system(size: 49))
                            .foregroundStyle(.secondary).frame(width: 74, height: 74)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                        HStack(spacing: 6) {
                            Text(motto).font(.subheadline)
                            Image(systemName: "square.and.pencil").font(.footnote)
                        }
                    }.multilineTextAlignment(.center)
                }
                .buttonStyle(.plain).accessibilityLabel("编辑头像和签名，\(motto)")
                .padding(.top, 36).padding(.bottom, 13)
                MenuGroup {
                    Button { history = true } label: { MenuRow("阅读历史", "clock.arrow.circlepath") }
                }
                MenuGroup {
                    Button { settings = true } label: { MenuRow("设置", "gearshape") }
                    MenuSeparator()
                    NavigationLink {
                        Form {
                            Picker("外观", selection: $theme) {
                                Text("跟随系统").tag("system")
                                Text("浅色").tag("light")
                                Text("深色").tag("dark")
                            }.pickerStyle(.inline)
                        }.navigationTitle("外观")
                    } label: { MenuRow("外观", "paintbrush") }
                    MenuSeparator()
                    NavigationLink {
                        Form {
                            Picker("启动时打开", selection: $startPage) {
                                ForEach(["书库", "漫画", "音乐", "听书", "连接", "统计", "我的"], id: \.self) { Text($0).tag($0) }
                            }.pickerStyle(.inline)
                            Section("快捷入口") {
                                NavigationLink("漫画目录", value: LocalRoute.folder(LibraryStore.rootID))
                                Button("阅读历史") { history = true }
                            }
                        }.navigationTitle("菜单")
                    } label: { MenuRow("菜单", "line.3.horizontal.decrease") }
                }
                MenuGroup {
                    NavigationLink { ReadingBackupScreen() } label: { MenuRow("数据备份", "externaldrive") }
                    MenuSeparator()
                    NavigationLink {
                        Form {
                            Section {
                                Toggle("隐藏多任务预览", isOn: $hidePreview)
                            } footer: {
                                Text("离开应用时遮住书库和阅读画面。设备截图和录屏不受此设置影响。")
                            }
                            Section("本机数据") {
                                Text("签名、书签、笔记和统计保存在设备上。导出的阅读记录包含笔记，请妥善保管。")
                            }
                        }.navigationTitle("隐私安全")
                    } label: { MenuRow("隐私安全", "lock.circle") }
                    MenuSeparator()
                    NavigationLink { StorageManagement() } label: { MenuRow("空间整理", "internaldrive") }
                }
                MenuGroup {
                    NavigationLink { ReadingGuide() } label: { MenuRow("使用指南", "questionmark.circle") }
                    MenuSeparator()
                    MenuRow("漫画书库", "info.circle", detail: "版本 \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")（\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "")）", chevron: false)
                }
            }.frame(maxWidth: 680).padding(.horizontal, 20).padding(.bottom, 28).frame(maxWidth: .infinity)
        }
        .background(Palette.background)
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $history, onDismiss: {
            if let item = historySelection { historySelection = nil; open(item) }
        }) {
            ReadingHistory { item in historySelection = item; history = false }
        }
        .sheet(isPresented: $settings) { LibrarySettings() }
        .sheet(isPresented: $editing) {
            NavigationStack {
                Form {
                    Section("头像") {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 55))]) {
                            ForEach(avatars, id: \.self) { icon in
                                Button { draftAvatar = icon } label: {
                                    Image(systemName: icon).font(.title).frame(width: 50, height: 50)
                                        .foregroundStyle(icon == draftAvatar ? Palette.accent : Color.secondary)
                                        .background(Palette.accent.opacity(icon == draftAvatar ? 0.14 : 0), in: Circle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                    TextField("签名", text: $draft, axis: .vertical).lineLimit(1...3)
                        .onChange(of: draft) { _, value in draft = String(value.prefix(40)) }
                }
                .navigationTitle("头像和签名").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { editing = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") {
                            let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                            motto = text.isEmpty ? "让阅读成为一种习惯" : text
                            avatar = draftAvatar
                            editing = false
                        }
                    }
                }
            }.presentationDetents([.medium, .large])
        }
    }
}

private struct ReadingBackupScreen: View {
    @Environment(LibraryStore.self) private var library
    @State private var backup: ProgressDocument?
    @State private var exporting = false
    @State private var importing = false
    @State private var message: String?
    var body: some View {
        Form {
            Section {
                Button("导出阅读记录", systemImage: "square.and.arrow.up") {
                    do {
                        backup = ProgressDocument(data: try library.readingBackup())
                        exporting = true
                    } catch { message = error.localizedDescription }
                }
                Button("恢复阅读记录", systemImage: "arrow.down.doc") { importing = true }
            } footer: {
                Text("仅包含本地漫画的阅读进度、书签和笔记。书库的图书记录暂未包含在内。可在系统文件选择器中选择 iCloud 云盘保存。漫画文件、阅读统计和账号信息不包含在备份中。")
            }
        }
        .navigationTitle("数据备份")
        .fileExporter(isPresented: $exporting, document: backup, contentType: .json,
                      defaultFilename: "漫画阅读记录") { result in
            if case .failure(let error) = result { message = error.localizedDescription }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let outcome = try library.restoreReadingBackup(Data(contentsOf: url))
                message = "已恢复 \(outcome.restored) 个章节，\(outcome.skipped) 个章节未找到匹配文件。"
            } catch { message = error.localizedDescription }
        }
        .alert("阅读记录", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(message ?? "") }
    }
}

private struct ReadingGuide: View {
    var body: some View {
        List {
            Section("书库") {
                Text("在顶部选择「书库」或「漫画」。图书可从文件或 WebDAV 导入 EPUB、TXT、PDF 和未加密的 MOBI / AZW。阅读时可以从目录跳章、调整文字排版，或在当前位置写笔记。长按图书可以移出书架，左上角菜单可找回。")
                Text("图书和漫画独立保存。PDF 可以分别导入，已有漫画不会自动移入书库。")
            }
            Section("漫画") {
                Text("用右上角的加号导入 PDF、CBZ、ZIP 或整个漫画文件夹。左上角的目录可整理原文件，长按可以改名、移动或删除。")
                Text("点封面进入作品详情。点继续阅读回到上次进度，支持直接选择话数区间。")
            }
            Section("阅读") {
                Text("轻点画面显示或隐藏菜单。通过进度调整页码，点书签保存当前页面。阅读设置中可以调整方向、翻页方式、平滑和画质增强。")
            }
            Section("连接") {
                Text("在 WebDAV 中选择文件或文件夹下载，再从「我的下载」导入书库、漫画、音乐或听书。也可以用 WiFi 传书接收漫画。")
            }
            Section("空间整理") {
                Text("在「我的」打开空间整理，点书库电子书右侧的「详情」查看各格式占用。下拉可重新统计。")
                Text("清理缓存会保留正在阅读的 PDF、书库原件和离线下载。要删除本机漫画，请单独进入「本地漫画」或「我的下载」管理。")
            }
            Section("统计") {
                Text("书库和漫画共用阅读统计。一本图书的所有章节合并统计，漫画按可独立打开的文件或章节统计。")
            }
        }.navigationTitle("使用指南")
    }
}
