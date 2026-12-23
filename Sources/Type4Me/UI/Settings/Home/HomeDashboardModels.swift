import Foundation

/// Maps history rows to the current modes. Rows written before mode IDs were
/// recorded only carry the mode's name at the time, in whatever language the
/// app used then; a name that matches no current mode is not counted.
enum HomeModeUsage {

    static func resolve(modeId: String?, modeName: String?, modes: [ProcessingMode]) -> UUID? {
        if let modeId {
            guard let uuid = UUID(uuidString: modeId), modes.contains(where: { $0.id == uuid }) else { return nil }
            return uuid
        }
        guard let modeName else {
            return modes.contains(where: { $0.id == ProcessingMode.directId }) ? ProcessingMode.directId : nil
        }
        return modes.first { mode in
            mode.name == modeName
                || AppLanguage.allCases.contains { mode.localizedDisplayName(for: $0) == modeName }
        }?.id
    }

    static func counts(rows: [HistoryStore.ModeUsageRow], modes: [ProcessingMode]) -> [UUID: Int] {
        var result: [UUID: Int] = [:]
        for row in rows {
            if let id = resolve(modeId: row.modeId, modeName: row.modeName, modes: modes) {
                result[id, default: 0] += row.count
            }
        }
        return result
    }
}

/// How much of the running total Home's chart shows.
enum HomeGrowthRange: String, CaseIterable, Identifiable {
    case oneMonth = "1m"
    case threeMonths = "3m"
    case sixMonths = "6m"
    case all

    var id: String { rawValue }

    var months: Int? {
        switch self {
        case .oneMonth: return 1
        case .threeMonths: return 3
        case .sixMonths: return 6
        case .all: return nil
        }
    }

    var title: String {
        guard let months else { return L("全部", "All") }
        return L("\(months) 个月", "\(months)M")
    }
}

/// Cumulative characters per day through today, with milestones on the curve.
/// Covering only the time actually used keeps a new user's chart from being
/// mostly empty: a range that reaches back past the first day is not offered.
struct HomeGrowthSummary: Equatable {

    struct Milestone: Equatable {
        let value: Int
        let date: Date
        /// Day the total reached `value`, as an index into `cumulative`.
        let dayIndex: Int
    }

    static let maxMilestones = 6

    /// The range actually shown; `.all` when the requested one is not offered.
    let range: HomeGrowthRange
    /// Ranges shorter than the time used, then `.all`.
    let availableRanges: [HomeGrowthRange]
    let startDate: Date?
    /// Total before `startDate`, where the curve begins.
    let baseline: Int
    /// Lifetime running total at the end of each shown day.
    let cumulative: [Int]
    let milestones: [Milestone]

    /// Characters added during the range.
    var added: Int { (cumulative.last ?? baseline) - baseline }

    init(
        activityDays: [HistoryStore.ActivityDay],
        range requestedRange: HomeGrowthRange = .all,
        today: Date = Date(),
        calendar inputCalendar: Calendar = .current
    ) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = inputCalendar.timeZone
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"

        let localToday = calendar.startOfDay(for: today)
        var perDay: [Date: Int] = [:]
        for day in activityDays where day.recordCount > 0 {
            guard let date = formatter.date(from: day.dayIdentifier).map(calendar.startOfDay(for:)),
                  date <= localToday else { continue }
            perDay[date, default: 0] += day.characterCount
        }
        guard let firstUse = perDay.keys.min() else {
            range = .all
            availableRanges = [.all]
            startDate = nil
            baseline = 0
            cumulative = []
            milestones = []
            return
        }

        func rangeStart(_ range: HomeGrowthRange) -> Date {
            guard let months = range.months,
                  let date = calendar.date(byAdding: .month, value: -months, to: localToday) else { return firstUse }
            return calendar.startOfDay(for: date)
        }
        let available = HomeGrowthRange.allCases.filter { $0 == .all || rangeStart($0) > firstUse }
        let shownRange = available.contains(requestedRange) ? requestedRange : .all
        let start = rangeStart(shownRange)
        let before = perDay.reduce(0) { $1.key < start ? $0 + $1.value : $0 }

        let dayCount = (calendar.dateComponents([.day], from: start, to: localToday).day ?? 0) + 1
        let dates = (0..<dayCount).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
        var running = before
        let totals = dates.map { date in
            running += perDay[date] ?? 0
            return running
        }

        range = shownRange
        availableRanges = available
        startDate = start
        baseline = before
        cumulative = totals
        milestones = Self.milestoneValues(after: before, through: running).compactMap { value in
            guard let index = totals.firstIndex(where: { $0 >= value }) else { return nil }
            return Milestone(value: value, date: dates[index], dayIndex: index)
        }
    }

    /// Round totals passed on the way from `start` to `end`: multiples of the
    /// smallest step (1, 2 or 5 times a power of ten) that gives at most
    /// `maxMilestones`. Steps are never finer than 1,000 or 1% of the total, so
    /// a quiet month has few milestones, or none, instead of trivial ones.
    static func milestoneValues(after start: Int, through end: Int) -> [Int] {
        guard end > start else { return [] }
        func count(_ step: Int) -> Int { end / step - start / step }
        let finest = max(1_000, end / 100)
        var unit = 1_000
        while true {
            for step in [unit, unit * 2, unit * 5] where step >= finest && count(step) <= maxMilestones {
                // From 2 to 5 is the widest jump and can leave only two marks.
                let halfStep = unit * 5 / 2
                let useHalf = step == unit * 5 && count(step) < 3
                    && halfStep >= finest && count(halfStep) <= maxMilestones
                let chosen = useHalf ? halfStep : step
                return (0..<count(chosen)).map { (start / chosen + 1 + $0) * chosen }
            }
            unit *= 10
        }
    }

    /// Day `i` ends at (i + 1) / dayCount, so the first day rises from the
    /// baseline instead of starting at the left edge.
    static func position(ofDay index: Int, dayCount: Int) -> Double {
        Double(index + 1) / Double(max(dayCount, 1))
    }
}

/// Places milestone labels next to their dots. The curve never falls, so the
/// space above-left and below-right of a dot is always clear of it; a label
/// goes to one of those two places or is shortened, then dropped.
enum HomeMilestoneLayout {
    struct Item: Equatable {
        let point: CGPoint
        let fullSize: CGSize
        let shortSize: CGSize
    }

    struct Label: Equatable {
        let frame: CGRect
        let isShort: Bool
    }

    static let gapX: CGFloat = 6
    static let gapY: CGFloat = 3
    private static let spacing: CGFloat = 3
    private static let dotRadius: CGFloat = 5

    /// One entry per item, nil where no label fits. Newest milestones first.
    static func labels(for items: [Item], in bounds: CGRect) -> [Label?] {
        var result = [Label?](repeating: nil, count: items.count)
        var taken: [CGRect] = []
        for index in items.indices.reversed() {
            let item = items[index]
            let dots = items.enumerated().filter { $0.offset != index }.map {
                CGRect(x: $0.element.point.x, y: $0.element.point.y, width: 0, height: 0)
                    .insetBy(dx: -dotRadius, dy: -dotRadius)
            }
            search: for (size, isShort) in [(item.fullSize, false), (item.shortSize, true)] {
                let aboveLeft = CGPoint(x: item.point.x - gapX - size.width, y: item.point.y - gapY - size.height)
                let belowRight = CGPoint(x: item.point.x + gapX, y: item.point.y + gapY)
                for origin in [aboveLeft, belowRight] {
                    let frame = CGRect(origin: origin, size: size)
                    let padded = frame.insetBy(dx: -spacing, dy: -spacing / 2)
                    guard bounds.contains(frame),
                          !taken.contains(where: padded.intersects),
                          !dots.contains(where: frame.intersects) else { continue }
                    result[index] = Label(frame: frame, isShort: isShort)
                    taken.append(frame)
                    break search
                }
            }
        }
        return result
    }
}
