import SwiftUI
import Combine

@MainActor
struct ReadingStatisticsView: View {
    @Environment(\.scenePhase) private var phase
    @Environment(LibraryStore.self) private var library
    @State private var period: ReadingPeriod = .day
    @State private var selection: Date?
    @State private var now = Date()
    @State private var showingGoal = false
    @State private var goalDraft = ""
    @State private var enableAfterGoal = false
    @ScaledMetric(relativeTo: .largeTitle) private var clockSize: CGFloat = 48
    @AppStorage(ReadingGoal.pendingDayKey) private var pendingDay = 0
    @AppStorage(ReadingGoal.durationKey) private var minutes = 0
    @AppStorage(ReadingGoal.reminderKey) private var reminders = false
    @State private var summary = ReadingTotals()
    @State private var points: [TrendPoint] = []
    @State private var intervals: [ReadingInterval] = []
    @State private var hasMoreIntervals = false
    @State private var ranks: [ReadingRank] = []
    @State private var errorMessage: String?
    @State private var resolvedHistory = false
    @State private var showingCalendar = false
    @State private var rankingRange: Range<Int>?
    @State private var rankingTitle = ""

    private var selected: Date { selection ?? now }
    private var calendar: Calendar { ReadingPeriod.calendar }
    private var days: Range<Int> { period.days(selected) }
    private var canAdvance: Bool { !days.contains(ReadingPeriod.key(now)) }
    private var goalValue: Int? {
        guard let n = Int(goalDraft), (0...240).contains(n) else { return nil }
        return n
    }

    private func dayText(_ key: Int) -> String {
        "\(key / 10000)年\(key / 100 % 100)月\(key % 100)日"
    }

    private var dateTitle: String {
        let d = calendar.dateComponents([.year, .month, .day], from: selected)
        switch period {
        case .day: return dayText(ReadingPeriod.key(selected))
        case .month: return String(format: "%04d/%02d", d.year ?? 0, d.month ?? 0)
        case .year: return "\(d.year ?? 0)年"
        case .all: return "全部时间"
        case .week:
            guard let span = calendar.dateInterval(of: .weekOfYear, for: selected) else { return "" }
            return dayText(days.lowerBound) + " - " + dayText(ReadingPeriod.key(span.end.addingTimeInterval(-1)))
        }
    }

    private var daysText: String {
        let from = period == .all && summary.firstDay > 0 ? dayText(summary.firstDay) + "至今，" : ""
        return from + "累计阅读 \(summary.dayCount) 天"
    }

    private var shareText: String {
        let subtitle = period == .day ? "" : "\n\(daysText)"
        return "\(dateTitle)\(subtitle)\n阅读 \(summary.minutes) 分钟 \(summary.seconds % 60) 秒\n" +
            "在读 \(summary.active) 本，读完 \(summary.finished) 本，阅读 \(summary.visits) 次，笔记 \(summary.notes) 条。"
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("统计范围", selection: $period) {
                ForEach(ReadingPeriod.allCases, id: \.self) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("statistics.period")
            .padding(.horizontal, 20).padding(.top, 12)
            ScrollView {
                if let errorMessage {
                    ContentUnavailableView {
                        Label("统计暂时不可用", systemImage: "chart.bar")
                    } description: { Text(errorMessage) } actions: {
                        Button("重试", action: refresh)
                    }
                } else {
                    VStack(spacing: 0) {
                        overview
                        if period == .day {
                            goalCard
                            timeLog
                        } else {
                            ReadingTrendChart(period: period, points: points)
                                .id(days.lowerBound)
                        }
                        if !ranks.isEmpty { rankingPreview }
                    }
                    .padding(.horizontal, 20).padding(.bottom, 32)
                }
            }
            .id(period)
        }
        .frame(maxWidth: 640).frame(maxWidth: .infinity)
        .background(Palette.background)
        .navigationTitle("统计")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                NavigationLink { FavoriteReadingList() } label: {
                    Label("我的收藏", systemImage: "heart")
                }.accessibilityIdentifier("statistics.favorites")
                Button("阅读日历", systemImage: "calendar") { showingCalendar = true }
                    .accessibilityIdentifier("statistics.calendar")
                ShareLink(item: shareText) { Label("分享统计", systemImage: "square.and.arrow.up") }
                    .disabled(errorMessage != nil)
            }
        }
        .navigationDestination(isPresented: $showingCalendar) {
            ReadingHeatCalendar(initial: selected) { date in
                period = .day
                selection = calendar.isDateInToday(date) ? nil : date
                refresh()
            }
            .toolbar(.hidden, for: .tabBar)
        }
        .navigationDestination(item: $rankingRange) { range in
            ReadingRankingView(days: range, periodName: rankingTitle, didChange: refresh)
        }
        .alert("调整目标", isPresented: $showingGoal) {
            TextField("请输入分钟", text: $goalDraft).keyboardType(.numberPad)
            Button("取消", role: .cancel) {}
            Button("确定") {
                guard let target = goalValue else { return }
                pendingDay = 0
                minutes = target
                reminders = target > 0 && (enableAfterGoal || reminders)
            }.disabled(goalValue == nil)
        } message: {
            Text("每日 1 到 240 分钟，输入 0 关闭目标。")
        }
        .onAppear(perform: refresh)
        .onChange(of: period) { _, _ in refresh() }
        .onChange(of: phase) { _, state in if state == .active { refresh() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in refresh() }
        .task { await resolveHistory() }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(summary.amount).font(.system(.title, design: .rounded, weight: .medium)).monospacedDigit()
                Text(summary.unit).font(.headline.weight(.regular))
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("statistics.minutes")
            #if targetEnvironment(simulator)
            .accessibilityValue(Text(verbatim: String(summary.milliseconds)))
            #endif
            .padding(.top, 19)
            if period != .day {
                Text(daysText).font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityIdentifier("statistics.days").padding(.top, 5)
            }
            if period != .all {
                HStack(spacing: 0) {
                    Text(dateTitle).font(.headline).foregroundStyle(.secondary)
                        .lineLimit(2).minimumScaleFactor(0.78)
                        .accessibilityIdentifier("statistics.date")
                    Button { shift(-1) } label: { arrow("chevron.left") }.accessibilityLabel("上一时段")
                    Button { shift(1) } label: { arrow("chevron.right") }
                        .accessibilityLabel("下一时段").disabled(!canAdvance)
                }
                .padding(.top, 4)
            }
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 8) {
                    metric("在读", summary.active, "本", "statistics.active")
                    metric("阅读次数", summary.visits, "次", "statistics.visits")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 8) {
                    metric("读完", summary.finished, "本", "statistics.finished")
                    metric("笔记", summary.notes, "", "statistics.notes")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.top, period == .all ? 29 : 22)
        }
        .padding(.horizontal, 16).padding(.bottom, 31)
    }

    private func arrow(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.caption).foregroundStyle(.secondary)
            .frame(width: 22, height: 22).background(.quaternary, in: Circle())
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }

    private func metric(_ label: String, _ value: Int, _ unit: String, _ identifier: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
            Text(String(value)).font(.title2).monospacedDigit().accessibilityIdentifier(identifier)
            if !unit.isEmpty { Text(unit) }
        }
        .font(.footnote).minimumScaleFactor(0.8)
    }

    private func editTarget(enablingReminder: Bool) {
        goalDraft = minutes > 0 ? String(minutes) : ""
        enableAfterGoal = enablingReminder
        showingGoal = true
    }

    private var goalCard: some View {
        VStack(spacing: 0) {
            Text("阅读目标").font(.title3.weight(.medium))
            Text("坚持每天阅读，养成阅读习惯，以激励您读完更多图书。")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.top, 9)
            Button { editTarget(enablingReminder: false) } label: {
                VStack(spacing: 9) {
                    Text(selection == nil ? "今日阅读进度" : "当日阅读进度").font(.subheadline.weight(.medium))
                    Text(summary.clock).font(.system(size: clockSize).monospacedDigit())
                        .minimumScaleFactor(0.55).lineLimit(1)
                    HStack(spacing: 5) {
                        Text("目标 \(minutes) 分钟").font(.footnote.weight(.medium))
                        Image(systemName: "chevron.right").font(.caption.bold())
                    }
                }
                .padding(.top, 27).padding(.bottom, 4).padding(.horizontal, 24)
                .frame(maxWidth: 280, minHeight: 130)
                .background {
                    let progress = minutes > 0 ? min(1, Double(summary.milliseconds) / (Double(minutes) * 60_000)) : 0
                    GoalArc().stroke(Color(uiColor: .systemGroupedBackground), style: StrokeStyle(lineWidth: 8, lineCap: .round))
                    if progress > 0 {
                        GoalArc().trim(from: 0, to: CGFloat(progress))
                            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).padding(.top, 21)
            .accessibilityIdentifier("statistics.goal")
            Button {
                if minutes == 0 { editTarget(enablingReminder: true) }
                else { reminders.toggle(); pendingDay = 0 }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: reminders && minutes > 0 ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(Color.accentColor)
                    Text("达成目标是否弹窗提醒").font(.footnote).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
            .accessibilityValue(reminders && minutes > 0 ? "已开启" : "已关闭")
            .accessibilityIdentifier("statistics.reminder")
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 15).padding(.top, 22).padding(.bottom, 3)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 26))
    }

    @ViewBuilder private var timeLog: some View {
        if !intervals.isEmpty {
            VStack(spacing: 0) {
                ForEach(intervals) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(item.start.isEmpty ? "早期记录 · 未记起止时间" : "\(item.start) - \(item.end)")
                            .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        ReadingMinuteLabel(milliseconds: item.milliseconds).layoutPriority(1)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 5).frame(minHeight: 36)
                    .background {
                        ReadingDurationBar(milliseconds: item.milliseconds, maximum: summary.milliseconds)
                    }
                    .accessibilityElement(children: .combine)
                }
                if hasMoreIntervals {
                    Button("查看更多阅读时段") { loadNextIntervals() }
                        .font(.footnote).frame(minHeight: 44)
                }
            }
            .background(Palette.panel)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .padding(.top, 16)
        }
    }

    private func showRanking() {
        rankingTitle = dateTitle
        rankingRange = days
    }

    private var rankingPreview: some View {
        VStack(spacing: 0) {
            HStack {
                Text("阅读时长排行").font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button(action: showRanking) {
                    HStack(spacing: 5) {
                        Text("查看更多")
                        Image(systemName: "chevron.right").font(.caption)
                    }
                    .font(.footnote.weight(.medium)).foregroundStyle(.secondary).frame(minHeight: 44)
                }.accessibilityIdentifier("statistics.moreRanks")
            }.padding(.horizontal, 2)
            VStack(spacing: 12) {
                ForEach(ranks) { rank in
                    NavigationLink {
                        ReadingBookView(rank: rank)
                    } label: {
                        RankingRow(rank: rank, maximum: ranks.first?.milliseconds ?? 0, preview: true)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            .padding(12)
            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .accessibilityIdentifier("statistics.ranking.preview")
        }.padding(.top, 8)
    }

    private func shift(_ n: Int) {
        selection = period.shifted(selected, by: n, today: now)
        refresh()
    }

    private func refresh() {
        now = Date()
        if let selection, selection >= now || calendar.isDateInToday(selection) {
            self.selection = nil
        }
        do {
            let store = ReadingStatisticsStore.shared
            summary = try store.totals(days)
            ranks = try store.ranking(days).items
            intervals = []
            hasMoreIntervals = false
            points = []
            if period == .day {
                try fetchIntervals()
            } else {
                points = period.points(selected, values: try store.buckets(days, divisor: period.divisor))
            }
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }

    private func fetchIntervals() throws {
        let page = try ReadingStatisticsStore.shared.intervals(day: days.lowerBound, after: intervals.last)
        intervals += page.items
        hasMoreIntervals = page.more
    }

    private func loadNextIntervals() {
        do { try fetchIntervals() }
        catch { errorMessage = error.localizedDescription }
    }

    private func resolveHistory() async {
        guard !resolvedHistory else { return }
        do {
            let changed = try await ReadingStatisticsStore.shared.resolveOldLinks(in: library)
            try Task.checkCancellation()
            resolvedHistory = true
            if changed { refresh() }
        } catch is CancellationError { return }
        catch { errorMessage = error.localizedDescription }
    }
}

private struct GoalArc: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addArc(center: CGPoint(x: rect.midX, y: rect.maxY), radius: min(rect.width / 2, rect.height),
                    startAngle: .degrees(180), endAngle: .degrees(360), clockwise: false)
        return path
    }
}
