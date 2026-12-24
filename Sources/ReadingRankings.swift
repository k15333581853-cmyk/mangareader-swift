import SwiftUI
import Combine

/// Short labels in the summary, exact elapsed time in the detailed ranking.
struct ReadingMinuteLabel: View {
    let milliseconds: Int

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            if milliseconds > 0 && milliseconds < 60_000 {
                Text("小于").font(.footnote)
            }
            Text(verbatim: String(milliseconds > 0 ? max(1, milliseconds / 60_000) : 0))
                .font(.headline.weight(.medium)).monospacedDigit()
            Text("分钟").font(.footnote)
        }
        .foregroundStyle(.primary)
        .accessibilityElement(children: .combine)
    }
}

struct ReadingDurationBar: View {
    let milliseconds: Int
    let maximum: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { proxy in
            let fraction = min(1, max(0, CGFloat(milliseconds) / CGFloat(max(1, maximum))))
            LinearGradient(colors: [Color.blue.opacity(0.035),
                                    Color.blue.opacity(scheme == .dark ? 0.22 : 0.13)],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: proxy.size.width * fraction)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct RankingRow: View {
    let rank: ReadingRank
    let maximum: Int
    @Environment(LibraryStore.self) private var library
    var preview = false
    @State private var entry: LibraryEntry?
    @Environment(EbookStore.self) private var books
    @State private var ebook: EbookItem?

    private var title: String {
        ebook?.title ?? entry?.displayName ?? (rank.entryID == nil ? "历史阅读记录" : "书籍已不可用")
    }

    private var duration: String {
        let seconds = rank.milliseconds / 1000
        if seconds == 0 && rank.milliseconds > 0 { return "不足 1 秒" }
        if seconds < 60 { return "\(seconds) 秒" }
        let minutes = seconds / 60
        let remainder = seconds % 60
        return "\(minutes) 分钟" + (remainder == 0 ? "" : " \(remainder) 秒")
    }

    var body: some View {
        HStack(spacing: preview ? 12 : 14) {
            Group {
                if let ebook {
                    EbookCover(book: ebook)
                } else if let entry {
                    CoverArt(entry: entry, aspect: 56.0 / 82.0)
                } else {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.secondary.opacity(0.09))
                        .overlay { Image(systemName: "book.closed").foregroundStyle(.secondary) }
                }
            }
            .frame(width: preview ? 52 : 56, height: preview ? 76 : 82)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.body).lineLimit(2)
                if preview { ReadingMinuteLabel(milliseconds: rank.milliseconds) }
                else { Text(duration).font(.subheadline).monospacedDigit() }
            }
            .padding(.vertical, 5)
            .multilineTextAlignment(.leading)
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background { ReadingDurationBar(milliseconds: rank.milliseconds, maximum: maximum) }
        .accessibilityElement(children: .combine)
        .task(id: "\(library.revision)-\(rank.entryID ?? "")") {
            guard let id = rank.entryID else { entry = nil; ebook = nil; return }
            entry = try? library.entry(id)
            ebook = entry == nil ? (try? books.entry(id)) : nil
        }
    }
}

struct ReadingRankingView: View {
    let days: Range<Int>
    let periodName: String
    let didChange: () -> Void

    @State private var ranks: [ReadingRank] = []
    @State private var cursor: ReadingRank?
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var pending: Removal?
    @State private var errorMessage: String?

    private struct Removal: Identifiable {
        let id = UUID()
        let days: Range<Int>
        let books: Set<String>
        let period: String
        let all: Bool
    }

    private var loadedSelected: Bool { !ranks.isEmpty && selected.count == ranks.count }
    private var selectionTitle: String {
        if !selecting { return "选择" }
        if loadedSelected { return "取消全选" }
        return cursor == nil ? "全选" : "全选已加载"
    }

    var body: some View {
        List {
            if !ranks.isEmpty {
                Section {
                    ForEach(ranks) { rank in
                        row(rank)
                            .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
                            .listRowBackground(Palette.panel)
                            .listRowSeparator(.hidden)
                    }
                } footer: {
                    if selecting { Text("\(periodName) · 已选 \(selected.count) 项") }
                }
            }
            if let errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    Text(errorMessage).font(.footnote).foregroundStyle(.secondary)
                    Button("重新加载") { load(reset: true) }
                }
            } else if cursor != nil {
                Button("加载更多") { load(reset: false) }
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("statistics.ranking.more")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Palette.background)
        .overlay {
            if ranks.isEmpty && errorMessage == nil {
                ContentUnavailableView("暂无阅读记录", systemImage: "chart.bar", description: Text(periodName))
            }
        }
        .navigationTitle("阅读时长排行")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(selectionTitle, action: toggleSelection)
                    .disabled(ranks.isEmpty)
                    .accessibilityIdentifier("statistics.ranking.select")
            }
        }
        .safeAreaInset(edge: .bottom) { if selecting { selectionBar } }
        .alert(item: $pending) { removal in
            let scope = removal.all ? "全部 \(removal.books.count) 项" : "选中的 \(removal.books.count) 项"
            return Alert(
                title: Text("删除阅读统计？"),
                message: Text("将删除「\(removal.period)」内\(scope)的阅读记录，无法撤销。保留图书和漫画文件、阅读进度、书签和笔记。"),
                primaryButton: .destructive(Text("删除统计")) { remove(removal) },
                secondaryButton: .cancel(Text("取消"))
            )
        }
        .onChange(of: days, initial: true) { _, _ in load(reset: true) }
    }

    @ViewBuilder private func row(_ rank: ReadingRank) -> some View {
        let maximum = ranks.first?.milliseconds ?? 0
        if selecting {
            let checked = selected.contains(rank.id)
            Button {
                if checked { selected.remove(rank.id) } else { selected.insert(rank.id) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                    RankingRow(rank: rank, maximum: maximum)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(checked ? .isSelected : [])
        } else {
            NavigationLink { ReadingBookView(rank: rank) } label: {
                RankingRow(rank: rank, maximum: maximum)
            }
        }
    }

    private var selectionBar: some View {
        ZStack {
            Button("取消", action: cancelSelection)
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .accessibilityIdentifier("statistics.ranking.cancel")
            HStack {
                Spacer()
                Button(role: .destructive) {
                    guard !selected.isEmpty else { return }
                    pending = Removal(days: days, books: selected, period: periodName,
                                      all: cursor == nil && loadedSelected)
                } label: {
                    Image(systemName: "trash").frame(width: 44, height: 44)
                        .foregroundStyle(.white).background(Color.red, in: Circle())
                }
                .disabled(selected.isEmpty)
                .opacity(selected.isEmpty ? 0.45 : 1)
                .accessibilityLabel("删除所选阅读统计")
                .accessibilityIdentifier("statistics.ranking.delete")
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 8)
        .background(.thinMaterial)
    }

    private func toggleSelection() {
        if !selecting { selecting = true }
        else if loadedSelected { selected.removeAll() }
        else { selected = Set(ranks.map(\.id)) }
    }

    private func cancelSelection() {
        selecting = false
        selected.removeAll()
        pending = nil
    }

    private func load(reset: Bool) {
        if reset {
            cancelSelection()
            ranks.removeAll()
            cursor = nil
        }
        do {
            let result = try ReadingStatisticsStore.shared.ranking(days, after: cursor, limit: 24)
            let known = Set(ranks.map(\.id))
            ranks.append(contentsOf: result.items.filter { !known.contains($0.id) })
            cursor = result.more ? result.items.last : nil
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }

    private func remove(_ request: Removal) {
        guard days == request.days, !request.books.isEmpty, request.books == selected else { return }
        do {
            // Delete only the IDs shown at confirmation, even if a new book
            // entered the period after the last page was loaded.
            try ReadingStatisticsStore.shared.removeVisits(request.days, books: request.books)
            load(reset: true)
            didChange()
        } catch { errorMessage = error.localizedDescription }
    }
}
