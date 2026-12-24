import SwiftUI
import Combine

struct ReadingTrendChart: View {
    let period: ReadingPeriod
    let points: [TrendPoint]
    @State private var selectedKey: Int?
    @ScaledMetric(relativeTo: .caption) private var tickSize: CGFloat = 11

    private struct Scale {
        let limit: Double
        let top: String
        let middle: String

        init(maximum: Int) {
            let unit: Double
            let suffix: String
            switch maximum {
            case 1..<60_000: (unit, suffix) = (1_000, "s")
            case 7_200_000...: (unit, suffix) = (3_600_000, "h")
            default: (unit, suffix) = (60_000, "m")
            }
            let half = max(1, Int(ceil(Double(maximum) / (2 * unit))))
            limit = Double(half * 2) * unit
            top = "\(half * 2)\(suffix)"
            middle = "\(half)\(suffix)"
        }
    }

    private var plotHeight: CGFloat { period == .all ? 210 : 270 }
    private var axisWidth: CGFloat { tickSize * 3.2 }
    private var labelHeight: CGFloat { tickSize * 1.9 }

    var body: some View {
        let scale = Scale(maximum: points.map(\.milliseconds).max() ?? 0)
        GeometryReader { proxy in
            let available = max(1, proxy.size.width - axisWidth)
            ZStack(alignment: .top) {
                grid(scale: scale, width: available)
                columns(scale: scale, available: available)
                    .padding(.leading, axisWidth)
                if let point = points.first(where: { $0.key == selectedKey }) {
                    Text("\(caption(point)) · \(duration(point.milliseconds))")
                        .font(.footnote.weight(.medium)).monospacedDigit()
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 8).allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(height: plotHeight + labelHeight)
        .padding(.top, tickSize + 8).padding(.bottom, 8).padding(.trailing, 6)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 23, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("statistics.trend")
    }

    private func grid(scale: Scale, width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            Path { path in
                for y in [CGFloat.zero, plotHeight / 2, plotHeight] {
                    path.move(to: CGPoint(x: axisWidth, y: y))
                    path.addLine(to: CGPoint(x: axisWidth + width, y: y))
                }
            }
            .stroke(Color.secondary.opacity(0.24), style: StrokeStyle(lineWidth: 0.7, dash: [2, 2]))
            Text(scale.top).position(x: axisWidth / 2, y: 0)
            Text(scale.middle).position(x: axisWidth / 2, y: plotHeight / 2)
            Text("0").position(x: axisWidth / 2, y: plotHeight)
        }
        .font(.system(size: tickSize)).foregroundStyle(.secondary)
        .accessibilityHidden(true)
    }

    private func columns(scale: Scale, available: CGFloat) -> some View {
        let slots = period == .all ? max(7, points.count) : max(1, points.count)
        let minimum = tickSize * (period == .all ? 4.2 : 2.1)
        let width = max(minimum, available / CGFloat(slots))
        let focus = points.last(where: { $0.milliseconds > 0 })?.key ?? points.first?.key
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .bottom, spacing: 0) {
                    ForEach(points, id: \.key) { point in
                        column(point, scale: scale, width: width).id(point.key)
                    }
                }
            }
            .onChange(of: points.first?.key, initial: true) { _, _ in
                selectedKey = nil
                if let focus { proxy.scrollTo(focus, anchor: .center) }
            }
            .onChange(of: period) { _, _ in
                selectedKey = nil
                if let focus { proxy.scrollTo(focus, anchor: .center) }
            }
        }
    }

    private func column(_ point: TrendPoint, scale: Scale, width: CGFloat) -> some View {
        let selected = selectedKey == point.key
        let height = plotHeight * CGFloat(Double(point.milliseconds) / scale.limit)
        let barWidth = min(34, width * (period == .month ? 0.46 : 0.64))
        return Button {
            selectedKey = selected ? nil : point.key
        } label: {
            VStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(LinearGradient(colors: [Color.blue, .cyan.opacity(0.55)],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(width: barWidth, height: point.milliseconds > 0 ? max(3, height) : 0)
                    .opacity(selectedKey == nil || selected ? 1 : 0.52)
                    .frame(height: plotHeight, alignment: .bottom)
                Text(point.label)
                    .font(.system(size: tickSize, weight: selected ? .semibold : .regular))
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .foregroundStyle(selected ? Color.blue : Color.secondary)
                    .frame(height: labelHeight)
            }
            .frame(width: width)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(caption(point)))
        .accessibilityValue(Text(duration(point.milliseconds)))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("statistics.trend.\(point.key)")
    }

    private func caption(_ point: TrendPoint) -> String {
        guard Int(point.label) != nil else { return point.label }
        switch period {
        case .month: return point.label + "日"
        case .year: return point.label + "月"
        case .all: return point.label + "年"
        default: return point.label
        }
    }

    private func duration(_ ms: Int) -> String {
        if ms > 0 && ms < 1000 { return "不足 1 秒" }
        let seconds = ms / 1000
        let hours = seconds / 3600
        let minutes = seconds / 60 % 60
        return (hours > 0 ? "\(hours) 小时 " : "") +
            (minutes > 0 ? "\(minutes) 分 " : "") + "\(seconds % 60) 秒"
    }
}
