import SwiftUI
import Combine

@MainActor
struct ReadingHeatCalendar: View {
    let initial: Date
    let onSelect: (Date) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var cursor: Date
    @State private var yearMode = false
    @State private var today = Date()
    @State private var jumpDate = Date()
    @State private var showingJump = false
    @State private var amounts: [Int: Int] = [:]
    @State private var peak = 1
    @State private var loadedYear: Int?
    @State private var loadError: String?

    init(initial: Date, onSelect: @escaping (Date) -> Void) {
        self.initial = initial
        self.onSelect = onSelect
        _cursor = State(initialValue: min(initial, Date()))
    }

    private var calendar: Calendar { ReadingPeriod.calendar }
    private var year: Int { calendar.component(.year, from: cursor) }
    private var month: Int { calendar.component(.month, from: cursor) }
    private var unit: Calendar.Component { yearMode ? .year : .month }
    private var isCurrent: Bool { calendar.isDate(cursor, equalTo: today, toGranularity: unit) }
    private var heading: String { yearMode ? "阅读天数" : "阅读天数 · \(year)/\(month)" }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    headingButton.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 6)
                    modes.frame(width: 150)
                }
                VStack(alignment: .leading, spacing: 8) { headingButton; modes }
            }
            .padding(.top, 8)
            if !yearMode {
                HStack(spacing: 0) {
                    ForEach(["一", "二", "三", "四", "五", "六", "日"], id: \.self) { name in
                        Text(name).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                    }
                }
                .padding(.vertical, 12)
            }
            if let loadError {
                ContentUnavailableView {
                    Label("暂时无法读取日历", systemImage: "calendar")
                } description: { Text(loadError) } actions: { Button("重试", action: loadYear) }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        summary
                        if yearMode { yearGrid }
                        else { dayGrid(cursor, compact: false) }
                    }
                    .padding(.top, yearMode ? 20 : 10).padding(.bottom, 32)
                }
                .scrollIndicators(.hidden)
            }
        }
        .frame(maxWidth: 640).padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.background)
        .navigationTitle("阅读日历")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("今天") { today = Date(); cursor = today; yearMode = false }
                    .accessibilityIdentifier("statistics.calendarToday")
            }
        }
        .sheet(isPresented: $showingJump) {
            NavigationStack {
                DatePicker("定位日期", selection: $jumpDate, in: ...Date(), displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .environment(\.calendar, calendar)
                    .padding()
                    .navigationTitle("定位月份").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showingJump = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("前往") { cursor = min(jumpDate, Date()); yearMode = false; showingJump = false }
                        }
                    }
            }
            .presentationDetents([.height(500), .large])
        }
        .onAppear { today = Date(); loadYear() }
        .onChange(of: year) { _, _ in loadYear() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            today = Date()
            if cursor > today { cursor = today }
        }
    }

    private var headingButton: some View {
        Button {
            jumpDate = cursor
            showingJump = true
        } label: {
            HStack(spacing: 5) {
                Text(heading).font(.title3.bold())
                Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
            }
            .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .accessibilityHint("选择要查看的月份")
    }

    private var modes: some View {
        Picker("日历视图", selection: $yearMode) {
            Text("月").tag(false)
            Text("年").tag(true)
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("statistics.calendarMode")
    }

    private var summary: some View {
        let period: ReadingPeriod = yearMode ? .year : .month
        let keys = period.days(cursor)
        let days = amounts.filter { keys.contains($0.key) && $0.value > 0 }
        let total = days.values.reduce(0, +)
        let name = yearMode ? "\(year)年" : "\(month)月"
        return HStack(alignment: .center, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(name) · 累计阅读 \(days.count) 天").font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Text("累计阅读 \(duration(total))").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            step(-1)
            step(1)
        }
    }

    private func step(_ delta: Int) -> some View {
        let label = delta < 0 ? (yearMode ? "上一年" : "上个月") : (yearMode ? "下一年" : "下个月")
        return Button {
            guard let start = calendar.dateInterval(of: unit, for: cursor)?.start,
                  let next = calendar.date(byAdding: unit, value: delta, to: start) else { return }
            cursor = min(next, today)
        } label: {
            Image(systemName: delta < 0 ? "chevron.left" : "chevron.right")
                .font(.subheadline.weight(.medium)).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .disabled(delta > 0 ? isCurrent : year == 1 && (yearMode || month == 1))
        .accessibilityLabel(label)
    }

    private var yearGrid: some View {
        let count = typeSize.isAccessibilitySize ? 2 : 3
        let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 16), count: count)
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
            ForEach(1...12, id: \.self) { number in
                if let date = calendar.date(from: DateComponents(year: year, month: number, day: 1)) {
                    VStack(alignment: .leading, spacing: 5) {
                        Button {
                            cursor = date
                            yearMode = false
                        } label: {
                            Text("\(number)月").font(.caption.bold())
                                .foregroundStyle(calendar.isDate(date, equalTo: today, toGranularity: .month)
                                                 ? Color.blue : Color.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(date > today)
                        .accessibilityHint("查看该月的阅读日历")
                        dayGrid(date, compact: true)
                    }
                }
            }
        }
    }

    private func dayGrid(_ date: Date, compact: Bool) -> some View {
        let start = calendar.dateInterval(of: .month, for: date)?.start ?? date
        let offset = (calendar.component(.weekday, from: start) - calendar.firstWeekday + 7) % 7
        let count = calendar.range(of: .day, in: .month, for: start)?.count ?? 0
        let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: compact ? 2 : 0), count: 7)
        return LazyVGrid(columns: columns, spacing: compact ? 2 : 10) {
            ForEach(0..<(compact ? 42 : count + offset), id: \.self) { index in
                if (offset..<(offset + count)).contains(index),
                   let day = calendar.date(byAdding: .day, value: index - offset, to: start) {
                    dayButton(day, compact: compact)
                } else {
                    Color.clear.aspectRatio(1, contentMode: .fit).accessibilityHidden(true)
                }
            }
        }
    }

    private func dayButton(_ date: Date, compact: Bool) -> some View {
        let key = ReadingPeriod.key(date)
        let amount = amounts[key, default: 0]
        let future = date > today
        let selected = calendar.isDate(date, inSameDayAs: initial)
        return Button {
            guard !future else { return }
            onSelect(date)
            dismiss()
        } label: {
            VStack(spacing: 5) {
                if !compact {
                    Text("\(key % 100)").font(.caption2).monospacedDigit()
                        .foregroundStyle(selected ? Color.blue : Color.secondary)
                        .lineLimit(1).minimumScaleFactor(0.6)
                }
                RoundedRectangle(cornerRadius: compact ? 2 : 7, style: .continuous)
                    .fill(tile(amount))
                    .aspectRatio(1, contentMode: .fit)
                    .padding(.horizontal, compact ? 0 : 6)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .opacity(future ? 0.32 : 1)
        }
        .buttonStyle(.plain)
        .disabled(future)
        .accessibilityLabel("\(date.formatted(date: .long, time: .omitted))，阅读 \(duration(amount))")
        .accessibilityIdentifier("statistics.calendarDay.\(key)")
    }

    private func tile(_ milliseconds: Int) -> Color {
        guard milliseconds > 0 else { return Color(uiColor: .systemFill) }
        // Both views share the year's scale, including years with only short visits.
        let intensity = log1p(Double(milliseconds) / 60_000) / log1p(Double(peak) / 60_000)
        return Color.blue.opacity(0.22 + 0.78 * intensity)
    }

    private func duration(_ milliseconds: Int) -> String {
        if milliseconds == 0 { return "0 分钟" }
        if milliseconds < 1000 { return "不足 1 秒" }
        if milliseconds < 60_000 { return "\(milliseconds / 1000) 秒" }
        let minutes = milliseconds / 60_000
        if minutes < 60 { return "\(minutes) 分钟" }
        return minutes % 60 == 0 ? "\(minutes / 60) 小时" : "\(minutes / 60) 小时 \(minutes % 60) 分钟"
    }

    private func loadYear() {
        guard loadedYear != year else { return }
        do {
            amounts = try ReadingStatisticsStore.shared.buckets(ReadingPeriod.year.days(cursor), divisor: 1)
            peak = max(1, amounts.values.max() ?? 0)
            loadedYear = year
            loadError = nil
        } catch {
            amounts = [:]
            loadedYear = nil
            loadError = error.localizedDescription
        }
    }
}
