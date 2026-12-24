import SwiftUI

struct ReadingBookView: View {
    let rank: ReadingRank
    var fallback = "历史阅读记录"
    var focusRating = false
    @Environment(LibraryStore.self) private var library
    @Environment(EbookStore.self) private var books
    @State private var ebook: EbookItem?
    @State private var comic: LibraryEntry?
    @State private var summary = BookReadingSummary()
    @State private var months: [BookReadingBucket] = []
    @State private var more = false
    @State private var openMonth: Int?
    @State private var daily: [BookReadingBucket] = []
    @State private var issue: String?
    private let store = ReadingStatisticsStore.shared

    @State private var metadata = ""
    private var name: String { ebook?.title ?? comic?.displayName ?? fallback }
    private func date(_ day: Int) -> String {
        day == 0 ? "暂无" : "\(day / 10000)年\(day / 100 % 100)月\(day % 100)日"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                overview
                statistics
            }.padding(16).frame(maxWidth: 660).frame(maxWidth: .infinity)
        }
        .background(Palette.background)
        .navigationTitle("阅读统计").navigationBarTitleDisplayMode(.inline)
        .task(id: rank.id) { loadBook() }
    }

    private var overview: some View {
        VStack(spacing: 15) {
            bookHeader
            Picker("阅读状态", selection: Binding<Int>(get: { summary.state }, set: { save(state: $0) })) {
                Text("未读").tag(0)
                Text("在读").tag(1)
                Text("读完").tag(2)
            }.pickerStyle(.segmented).accessibilityIdentifier("reading.state")
            rating
        }.padding(16).background(Palette.panel, in: RoundedRectangle(cornerRadius: 22))
    }

    private var bookHeader: some View {
        HStack(spacing: 14) {
            Group {
                if let ebook { EbookCover(book: ebook) }
                else if let comic { CoverArt(entry: comic, aspect: 0.7) }
                else { Image(systemName: "book.closed").font(.title) }
            }.frame(width: 66, height: 94)
            VStack(alignment: .leading, spacing: 6) {
                Text(name).font(.headline).lineLimit(2)
                if let ebook {
                    if !ebook.author.isEmpty { Text(ebook.author).font(.subheadline) }
                    Text(metadata).font(.caption).foregroundStyle(.secondary)
                    Text(ebook.position).font(.caption).foregroundStyle(.secondary)
                } else if let comic {
                    Text("漫画 · 第 \(comic.reading.page + 1) 页").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Button { save(favorite: !summary.favorite) } label: {
                Image(systemName: summary.favorite ? "heart.fill" : "heart")
                    .foregroundStyle(.pink).frame(width: 42, height: 44)
            }
            .accessibilityLabel(summary.favorite ? "取消收藏" : "收藏")
            .accessibilityIdentifier("reading.favorite")
        }
    }

    private var rating: some View {
        HStack(spacing: 2) {
            Text("书籍评分").font(.subheadline)
            Spacer()
            ForEach(1...5, id: \.self) { score in
                Button { save(rating: summary.rating == score ? 0 : score) } label: {
                    Image(systemName: summary.rating >= score ? "star.fill" : "star")
                        .foregroundStyle(.orange).frame(width: 34, height: 38)
                }
                .accessibilityLabel("\(score) 星")
                .accessibilityIdentifier("reading.rating.\(score)")
            }
        }.background(focusRating ? Color.orange.opacity(0.07) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
    }

    private var statistics: some View {
        VStack(spacing: 16) {
            metrics
            if !months.isEmpty { history }
            if more { Button("加载更早月份") { load(append: true) } }
            if let issue { Text(issue).font(.footnote).foregroundStyle(.secondary) }
        }.padding(16).background(Palette.panel, in: RoundedRectangle(cornerRadius: 22))
    }

    private var metrics: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 20) {
            GridRow {
                metric("累计时长", duration(summary.duration), summary.first == 0 ? "" : date(summary.first) + "开始阅读")
                metric("阅读天数", "\(summary.days) 天", summary.latest == 0 ? "" : "上次阅读 " + date(summary.latest))
            }
            GridRow {
                metric("单日最长", duration(summary.bestDuration), date(summary.bestDay))
                metric("笔记", "\(summary.notes) 条", "")
            }
        }
    }

    private func loadBook() {
        ebook = nil
        comic = nil
        metadata = ""
        if let id = rank.entryID {
            ebook = try? books.entry(id)
            if let ebook {
                let record = ebook.record
                let fraction = min(1.0, max(0.0, record.fraction))
                let current = Double(record.page) + fraction
                let percent = current * 100.0 / Double(max(1, ebook.length))
                let progress = Int(min(100.0, max(0.0, percent)))
                var parts = ["\(progress)%", ebook.format.uppercased()]
                if let bytes = try? ebook.url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                }
                let chars = UserDefaults.standard.integer(forKey: "ebook.characters." + id)
                if chars > 0 { parts.append(chars >= 10000 ? String(format: "%.2f 万字", Double(chars)/10000) : "\(chars) 字") }
                metadata = parts.joined(separator: " · ")
            } else { comic = try? library.entry(id) }
        }
        load(append: false)
    }

    private func duration(_ ms: Int) -> String {
        if ms > 0 && ms < 60000 { return "小于 1 分钟" }
        return "\(ms / 60000) 分钟"
    }

    private func metric(_ label: String, _ value: String, _ help: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.footnote).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
            if !help.isEmpty { Text(help).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var history: some View {
        LazyVStack(spacing: 6) {
            ForEach(months) { month in
                Button { expand(month.id) } label: {
                    HStack {
                        Text(String(format: "%04d-%02d", month.id / 100, month.id % 100))
                        Spacer()
                        Text(duration(month.milliseconds)).fontWeight(.medium)
                        Image(systemName: openMonth == month.id ? "chevron.up" : "chevron.down")
                    }.padding(.horizontal, 12).frame(minHeight: 44)
                    .background(Color.blue.opacity(openMonth == month.id ? 0.24 : 0.09),
                                in: RoundedRectangle(cornerRadius: 10))
                }.buttonStyle(.plain)
                if openMonth == month.id {
                    ForEach(daily) { day in
                        HStack {
                            Text(date(day.id)).font(.footnote)
                            Spacer()
                            Text(duration(day.milliseconds))
                        }.padding(.horizontal, 12).frame(minHeight: 38)
                            .background { ReadingDurationBar(milliseconds: day.milliseconds, maximum: month.milliseconds) }
                    }
                }
            }
        }
    }

    private func save(state: Int? = nil, favorite: Bool? = nil, rating: Int? = nil) {
        do {
            try store.choose(book: rank.id, entryID: rank.entryID, state: state, favorite: favorite, rating: rating)
            summary = try store.bookSummary(rank.id)
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    private func expand(_ id: Int) {
        if id == openMonth { openMonth = nil; return }
        do {
            daily = try store.bookPeriods(rank.id, month: id, limit: 31).items
            openMonth = id
        } catch { issue = error.localizedDescription }
    }

    private func load(append: Bool) {
        do {
            if !append { summary = try store.bookSummary(rank.id) }
            let result = try store.bookPeriods(rank.id, before: append ? months.last?.id ?? Int.max : Int.max)
            months = append ? months + result.items : result.items
            more = result.more
            if !append, let first = months.first { openMonth = nil; expand(first.id) }
        } catch { issue = error.localizedDescription }
    }
}

struct FavoriteReadingList: View {
    @State private var books: [ReadingRank] = []
    @State private var more = false
    @State private var issue: String?

    var body: some View {
        List {
            ForEach(books) { book in
                NavigationLink { ReadingBookView(rank: book) } label: {
                    RankingRow(rank: book, maximum: Int.max)
                }
            }
            if more { Button("加载更多") { read(append: true) } }
        }
        .overlay {
            if books.isEmpty { ContentUnavailableView(issue ?? "暂无收藏", systemImage: "heart") }
        }
        .navigationTitle("我的收藏")
        .onAppear { read(append: false) }
    }

    private func read(append: Bool) {
        do {
            let batch = try ReadingStatisticsStore.shared.favorites(after: append ? books.last?.id ?? "" : "")
            books = append ? books + batch.items : batch.items
            more = batch.more
        } catch { issue = error.localizedDescription }
    }
}

extension ReadingSubject {
    var summaryRank: ReadingRank { ReadingRank(id: statisticsKey, entryID: id, milliseconds: 0) }
}
