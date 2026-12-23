import SwiftUI

enum HomeFormat {
    static func duration(_ seconds: Double) -> String {
        if seconds <= 0 { return L("0 分钟", "0 min") }
        let totalMinutes = Int((seconds / 60).rounded())
        if totalMinutes < 1 { return L("< 1 分钟", "< 1 min") }
        if totalMinutes < 60 { return L("\(totalMinutes) 分钟", "\(totalMinutes) min") }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        return minutes == 0
            ? L("\(hours) 小时", "\(hours) hr")
            : L("\(hours) 小时 \(minutes) 分", "\(hours) hr \(minutes) min")
    }

    static func number(_ value: Int) -> String {
        value.formatted(.number.grouping(.automatic))
    }
}

private func homeCardTitle(_ title: String) -> some View {
    Text(title)
        .font(.system(size: 16, weight: .bold))
        .foregroundStyle(TF.settingsText)
        .lineLimit(1)
}

private func homeCardTitle(_ title: String, subtitle: String) -> some View {
    HStack(alignment: .firstTextBaseline) {
        homeCardTitle(title)
        Spacer(minLength: 8)
        Text(subtitle)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(TF.settingsTextTertiary)
            .lineLimit(1)
    }
}

// MARK: - Growth

/// Cumulative characters over the chosen range, with milestones on the curve,
/// above the lifetime totals, which do not follow the range.
struct HomeGrowthCard: View {
    let summary: HomeGrowthSummary
    @Binding var range: HomeGrowthRange
    let activity: HomeActivitySummary
    let totalCharacters: Int
    let totalDuration: Double
    let savedDuration: Double
    let averageSpeed: Double

    private let labelSpace: CGFloat = 17
    private let axisSpace: CGFloat = 18
    /// The plot grows with the card when the window is taller than the minimum.
    private let minPlotHeight: CGFloat = 63

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            curve
            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    tile(L("总字数", "Characters"), HomeFormat.number(totalCharacters))
                        .settingsTooltip(String(format: L("平均输入速度 %.0f 字/分", "Average speed %.0f chars/min"), averageSpeed))
                    tile(L("输入总时间", "Input time"), HomeFormat.duration(totalDuration))
                }
                GridRow {
                    tile(L("估算节约", "Time saved"), HomeFormat.duration(savedDuration))
                    tile(
                        L("活跃 / 连续", "Active / streak"),
                        L("\(activity.activeDays) 天 · \(activity.currentStreak) 天", "\(activity.activeDays) d · \(activity.currentStreak) d")
                    )
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(16)
        .dashboardCard()
    }

    /// The English title leaves less room for the ranges.
    private static var rangePadding: CGFloat { AppLanguage.current == .zh ? 6 : 4 }

    @ViewBuilder
    var header: some View {
        let title = L("累计字数", "Total characters")
        if summary.availableRanges.count > 1 {
            HStack(spacing: 0) {
                homeCardTitle(title)
                Spacer(minLength: 8)
                LiquidGlassTabPicker(
                    items: summary.availableRanges,
                    selection: summary.range,
                    spacing: 0,
                    onSelectionChange: { range = $0 }
                ) { item, isSelected, _ in
                    Text(item.title)
                        .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? TF.settingsText : TF.settingsTextSecondary)
                        .padding(.horizontal, Self.rangePadding)
                        .frame(height: 18)
                        .accessibilityLabel(item.longTitle)
                }
                .fixedSize()
                .accessibilityElement(children: .contain)
                .accessibilityLabel(L("时间段", "Time range"))
            }
            // The picker is taller than the title; the card keeps its height.
            .frame(height: 19)
        } else {
            homeCardTitle(title, subtitle: L("使用以来", "Since you started"))
        }
    }

    @ViewBuilder
    private var curve: some View {
        if let startDate = summary.startDate {
            GeometryReader { proxy in
                let geometry = CurveGeometry(
                    baseline: summary.baseline,
                    cumulative: summary.cumulative,
                    width: proxy.size.width,
                    top: labelSpace,
                    bottom: proxy.size.height - axisSpace
                )
                // Only a chart that starts at zero gets the solid fill and
                // baseline. Otherwise both fade out, and the start is labeled.
                let startsAtZero = summary.baseline == 0
                ZStack(alignment: .topLeading) {
                    geometry.area()
                        .fill(LinearGradient(
                            colors: [
                                TF.settingsAccentBlue.opacity(0.12),
                                TF.settingsAccentBlue.opacity(startsAtZero ? 0.12 : 0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ))
                    geometry.line()
                        .stroke(TF.settingsAccentBlue, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: geometry.bottom + 0.5))
                        path.addLine(to: CGPoint(x: geometry.width, y: geometry.bottom + 0.5))
                    }
                    .stroke(
                        startsAtZero ? TF.settingsCardAlt : TF.settingsTextTertiary.opacity(0.5),
                        style: StrokeStyle(lineWidth: 1, dash: startsAtZero ? [] : [3, 3])
                    )

                    milestoneMarks(geometry: geometry)

                    axisLabel(startLabel(startDate))
                        .offset(y: geometry.bottom + 5)
                    axisLabel(endLabel)
                        .frame(width: geometry.width, alignment: .trailing)
                        .offset(y: geometry.bottom + 5)
                }
            }
            .frame(minHeight: labelSpace + minPlotHeight + axisSpace, maxHeight: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L("累计字数图，\(summary.range.longTitle)", "Total characters chart, \(summary.range.longTitle)"))
            .accessibilityValue(chartDescription(from: startDate))
        } else {
            Text(L("说出第一句话后，这里会画出你的累计字数。", "Your running total appears here after your first dictation."))
                .font(.system(size: 12))
                .foregroundStyle(TF.settingsTextTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: labelSpace + minPlotHeight + axisSpace, maxHeight: .infinity)
        }
    }

    func startLabel(_ date: Date) -> String {
        let day = summary.shortDate(date)
        return summary.range == .all
            ? L("\(day) 开始", "Since \(day)")
            : "\(day) · \(Self.compactNumber(summary.baseline, maxFractionDigits: 1))"
    }

    /// Names the range, because "Today +109k" reads as one day's count.
    var endLabel: String {
        summary.range == .all
            ? L("今天", "Today")
            : "\(summary.range.longTitle) +\(Self.compactNumber(summary.added, maxFractionDigits: 1))"
    }

    func chartDescription(from startDate: Date) -> String {
        let start = summary.shortDate(startDate)
        let from = HomeFormat.number(summary.baseline)
        let to = HomeFormat.number(summary.total)
        let milestones = summary.milestones.map(milestoneText)
        return ([L("\(start) 到今天，从 \(from) 字到 \(to) 字", "\(start) to today, from \(from) to \(to)")] + milestones)
            .joined(separator: L("；", "; "))
    }

    private func milestoneText(_ milestone: HomeGrowthSummary.Milestone) -> String {
        "\(Self.compactNumber(milestone.value)) · \(summary.shortDate(milestone.date))"
    }

    private func milestoneMarks(geometry: CurveGeometry) -> some View {
        let marks = summary.milestones.map { milestone in
            (milestone: milestone, short: Self.compactNumber(milestone.value), full: milestoneText(milestone))
        }
        let labels = HomeMilestoneLayout.labels(
            for: marks.map {
                .init(
                    point: geometry.point(reaching: $0.milestone.value, onDay: $0.milestone.dayIndex),
                    fullSize: Self.milestoneTextSize($0.full),
                    shortSize: Self.milestoneTextSize($0.short)
                )
            },
            in: CGRect(x: 0, y: 0, width: geometry.width, height: geometry.bottom)
        )
        return ZStack(alignment: .topLeading) {
            ForEach(Array(marks.enumerated()), id: \.element.milestone.value) { index, mark in
                let point = geometry.point(reaching: mark.milestone.value, onDay: mark.milestone.dayIndex)
                Circle()
                    .fill(TF.settingsAccentBlue)
                    .overlay(Circle().stroke(TF.settingsCard, lineWidth: 1.5))
                    .frame(width: 7, height: 7)
                    .offset(x: point.x - 3.5, y: point.y - 3.5)
                if let label = labels[index] {
                    Text(label.isShort ? mark.short : mark.full)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(TF.settingsAccentBlue)
                        .fixedSize()
                        .offset(x: label.frame.minX, y: label.frame.minY)
                }
            }
        }
    }

    static func milestoneTextSize(_ text: String) -> CGSize {
        let size = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 10, weight: .semibold)])
        return CGSize(width: ceil(size.width), height: ceil(size.height))
    }

    private func axisLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(TF.settingsTextTertiary)
            .fixedSize()
    }

    /// "36.5 万" / "365k". Milestones are round, so three digits show them exactly.
    static func compactNumber(_ value: Int, maxFractionDigits: Int = 3) -> String {
        func scaled(_ unit: Int) -> String {
            (Double(value) / Double(unit)).formatted(.number.precision(.fractionLength(0...maxFractionDigits)))
        }
        let english: String
        switch value {
        case 1_000_000...: english = "\(scaled(1_000_000))M"
        case 1_000...: english = "\(scaled(1_000))k"
        default: english = HomeFormat.number(value)
        }
        return L(value >= 10_000 ? "\(scaled(10_000)) 万" : HomeFormat.number(value), english)
    }

    /// Maps day totals to points: day `i` ends at `position(ofDay: i)` across
    /// the width, and the curve starts from the baseline at the left edge.
    struct CurveGeometry {
        let baseline: Int
        let cumulative: [Int]
        let width: CGFloat
        let top: CGFloat
        let bottom: CGFloat

        private func y(_ value: Int) -> CGFloat {
            let total = cumulative.last ?? baseline
            // A few hundred characters on a large total must not fill the chart.
            let span = max(total - baseline, total / 100, 1)
            return bottom - (bottom - top) * CGFloat(value - baseline) / CGFloat(span)
        }

        private func x(ofDay index: Int) -> CGFloat {
            width * CGFloat(HomeGrowthSummary.position(ofDay: index, dayCount: cumulative.count))
        }

        func line() -> Path {
            Path { path in
                path.move(to: CGPoint(x: 0, y: bottom))
                for (index, value) in cumulative.enumerated() {
                    path.addLine(to: CGPoint(x: x(ofDay: index), y: y(value)))
                }
            }
        }

        func area() -> Path {
            var path = line()
            path.addLine(to: CGPoint(x: width, y: bottom))
            path.closeSubpath()
            return path
        }

        /// Where the curve crosses `value` within `day`.
        func point(reaching value: Int, onDay day: Int) -> CGPoint {
            let before = day > 0 ? cumulative[day - 1] : baseline
            let after = cumulative[day]
            let startX = day > 0 ? x(ofDay: day - 1) : 0
            let fraction = after > before ? CGFloat(value - before) / CGFloat(after - before) : 1
            return CGPoint(x: startX + (x(ofDay: day) - startX) * fraction, y: y(value))
        }
    }

    private func tile(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(TF.settingsTextTertiary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .foregroundStyle(TF.settingsText)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(TF.settingsBg)
        )
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Ranked lists

/// A ranked side card: title row, up to four label / bar / value rows in a
/// fixed-height list, and a footnote. Fixed row geometry keeps the card's
/// height stable as data arrives.
struct HomeRankedCard: View {
    struct Row: Identifiable {
        let id: String
        let label: AnyView
        let value: String
        let ratio: Double
        var tooltip: String? = nil
    }

    static let maxRows = 4
    private static let rowHeight: CGFloat = 30
    private static let labelWidth: CGFloat = 90

    let title: String
    let subtitle: String
    let rows: [Row]
    let barTint: Color
    let emptyText: String
    let footnote: String

    static func valueColumnWidth(for values: [String]) -> CGFloat {
        let maxChars = values.prefix(maxRows).map(\.count).max() ?? 0
        if maxChars <= 3 { return 34 }
        if maxChars <= 4 { return 40 }
        if maxChars <= 5 { return 46 }
        if maxChars <= 6 { return 52 }
        if maxChars <= 7 { return 60 }
        return 68
    }

    private var valueColumnWidth: CGFloat {
        Self.valueColumnWidth(for: rows.map(\.value))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            homeCardTitle(title, subtitle: subtitle)

            Group {
                if rows.isEmpty {
                    Text(emptyText)
                        .font(.system(size: 12))
                        .foregroundStyle(TF.settingsTextTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                        .multilineTextAlignment(.center)
                } else {
                    VStack(spacing: 0) {
                        ForEach(rows.prefix(Self.maxRows)) { row in
                            rowView(row)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            .frame(height: Self.rowHeight * CGFloat(Self.maxRows))

            Text(footnote)
                .font(.system(size: 10.5))
                .foregroundStyle(TF.settingsTextTertiary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .dashboardCard()
    }

    @ViewBuilder
    private func rowView(_ row: Row) -> some View {
        let rowContent = HStack(spacing: 8) {
            row.label
                .frame(width: Self.labelWidth, alignment: .leading)
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(TF.settingsCardAlt)
                    if row.ratio > 0 {
                        Capsule()
                            .fill(barTint)
                            .frame(width: min(proxy.size.width, max(6, proxy.size.width * row.ratio)))
                    }
                }
            }
            .frame(height: 6)
            Text(row.value)
                .font(.system(size: 11.5, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(TF.settingsTextSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: valueColumnWidth, alignment: .trailing)
        }
        .frame(height: Self.rowHeight)
        .contentShape(Rectangle())

        if let tooltip = row.tooltip {
            rowContent.settingsTooltip(tooltip)
        } else {
            rowContent
        }
    }
}

struct HomeAppsCard: View {
    let apps: [HistoryStore.AppUsage]

    var body: some View {
        let peak = Double(max(apps.map(\.characterCount).max() ?? 0, 1))
        HomeRankedCard(
            title: L("话说到了哪里", "Where it went"),
            subtitle: L("累计", "All time"),
            rows: apps.map { app in
                let displayName = app.appName ?? app.bundleId.flatMap(HomeAppIconCache.name(for:)) ?? app.key
                let formattedCount = HomeFormat.number(app.characterCount)
                return HomeRankedCard.Row(
                    id: app.key,
                    label: AnyView(
                        HStack(spacing: 6) {
                            HomeAppIcon(bundleId: app.bundleId, size: 16)
                            Text(displayName)
                                .font(.system(size: 13))
                                .foregroundStyle(TF.settingsText)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    ),
                    value: formattedCount,
                    ratio: Double(app.characterCount) / peak,
                    tooltip: L("\(displayName)：\(formattedCount) 字", "\(displayName): \(formattedCount) chars")
                )
            },
            barTint: TF.settingsText,
            emptyText: L("说几句话后，这里会显示文字写进了哪个 App。",
                         "Dictate a few times to see which apps your text goes to."),
            footnote: L("按字数统计；旧记录只有经过智能感知的能找回 App",
                        "By characters. Older records only know the app if Intelli Sense handled them")
        )
    }
}
