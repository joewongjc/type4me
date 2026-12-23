import AppKit
import SwiftUI
import XCTest
@testable import Type4Me

final class HomeGrowthChartTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 60 * 60)!
        return calendar
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    private func summary(
        _ days: [String: Int], range: HomeGrowthRange = .all, today: Date
    ) -> HomeGrowthSummary {
        HomeGrowthSummary(
            history: HomeActivityHistory(
                activityDays: days.map { .init(dayIdentifier: $0.key, recordCount: 1, characterCount: $0.value) },
                today: today, calendar: calendar),
            range: range)
    }

    private func identifier(_ date: Date, in calendar: Calendar) -> String {
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", day.year!, day.month!, day.day!)
    }

    private func inBothLanguages(_ body: (String) throws -> Void) rethrows {
        let saved = UserDefaults.standard.string(forKey: "tf_language")
        defer { UserDefaults.standard.set(saved, forKey: "tf_language") }
        for language in ["zh", "en"] {
            UserDefaults.standard.set(language, forKey: "tf_language")
            try body(language)
        }
    }

    @MainActor
    private func card(_ summary: HomeGrowthSummary) -> HomeGrowthCard {
        HomeGrowthCard(
            summary: summary, range: .constant(summary.range), activity: HomeActivityHistory.empty.activity,
            totalCharacters: 0, totalDuration: 0, savedDuration: 0, averageSpeed: 0)
    }

    // MARK: - Ranges

    func testRangeStartsFromTheTotalReachedBeforeIt() {
        let days = ["2026-03-01": 10_000, "2026-07-21": 500, "2026-07-22": 30, "2026-08-22": 7]
        let result = summary(days, range: .oneMonth, today: date(2026, 8, 22))

        XCTAssertEqual(result.startDate, date(2026, 7, 22))
        XCTAssertEqual(result.baseline, 10_500, "the day before the range counts toward the start")
        XCTAssertEqual(result.cumulative.count, 32)
        XCTAssertEqual(result.cumulative.first, 10_530)
        XCTAssertEqual(result.cumulative.last, 10_537)
        XCTAssertEqual(result.added, 37)
    }

    func testEveryRangeEndsAtTheLifetimeTotal() {
        let days = ["2026-01-05": 4_000, "2026-04-10": 3_000, "2026-07-01": 2_000, "2026-08-20": 1_000]
        let starts: [HomeGrowthRange: Date] = [
            .oneMonth: date(2026, 7, 22), .threeMonths: date(2026, 5, 22),
            .sixMonths: date(2026, 2, 22), .all: date(2026, 1, 5),
        ]
        let baselines: [HomeGrowthRange: Int] = [.oneMonth: 9_000, .threeMonths: 7_000, .sixMonths: 4_000, .all: 0]
        for range in HomeGrowthRange.allCases {
            let result = summary(days, range: range, today: date(2026, 8, 22))
            XCTAssertEqual(result.range, range)
            XCTAssertEqual(result.startDate, starts[range], range.rawValue)
            XCTAssertEqual(result.baseline, baselines[range], range.rawValue)
            XCTAssertEqual(result.cumulative.last, 10_000, range.rawValue)
        }
    }

    func testRangeStartIsClampedInShortMonths() {
        let result = summary(["2025-01-01": 1], range: .oneMonth, today: date(2026, 3, 31))
        XCTAssertEqual(result.startDate, date(2026, 2, 28))
    }

    func testRangesLongerThanTheTimeUsedAreNotOffered() {
        let days = ["2026-06-22": 1_200]
        XCTAssertEqual(summary(days, today: date(2026, 7, 22)).availableRanges, [.all],
                       "exactly a month would look the same as All")
        XCTAssertEqual(summary(days, today: date(2026, 7, 23)).availableRanges, [.oneMonth, .all])
        XCTAssertEqual(summary(days, today: date(2026, 12, 23)).availableRanges, HomeGrowthRange.allCases)

        let remembered = summary(days, range: .sixMonths, today: date(2026, 7, 23))
        XCTAssertEqual(remembered.range, .all)
        XCTAssertEqual(remembered.baseline, 0)
        XCTAssertEqual(remembered.startDate, date(2026, 6, 22))
    }

    /// In these zones daylight saving time starts at midnight, so that day has
    /// none. Every start must still find all days after it, and streaks must
    /// run through it.
    func testDaysWithoutMidnight() throws {
        let cases: [(zone: String, day: (Int, Int, Int))] = [
            ("Africa/Cairo", (2026, 4, 24)), ("Asia/Beirut", (2026, 3, 29)),
            ("America/Santiago", (2026, 9, 6)), ("America/Havana", (2026, 3, 8)),
        ]
        for (zone, day) in cases {
            var local = Calendar(identifier: .gregorian)
            local.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            let skipped = local.date(from: DateComponents(year: day.0, month: day.1, day: day.2, hour: 12))!
            XCTAssertNotEqual(local.component(.hour, from: local.startOfDay(for: skipped)), 0, "\(zone) still has no midnight")

            for range in HomeGrowthRange.allCases {
                // For .all the first day of use is the one without midnight.
                let first = range == .all ? skipped : local.date(byAdding: .day, value: -40, to: skipped)!
                let today = local.date(byAdding: .month, value: range.months ?? 2, to: skipped)!
                var days: [HistoryStore.ActivityDay] = []
                var date = first
                while date <= today {
                    days.append(.init(dayIdentifier: identifier(date, in: local), recordCount: 1, characterCount: 100))
                    date = local.date(byAdding: .day, value: 1, to: date)!
                }
                let history = HomeActivityHistory(activityDays: days, today: today, calendar: local)
                let result = HomeGrowthSummary(history: history, range: range)
                let context = "\(zone) \(range)"
                XCTAssertEqual(result.range, range, context)
                XCTAssertEqual(result.startDate.map { identifier($0, in: local) }, identifier(skipped, in: local), context)
                XCTAssertEqual(result.baseline, range == .all ? 0 : 4_000, context)
                XCTAssertEqual(result.total, days.count * 100, context)
                XCTAssertEqual(result.today.map { identifier($0, in: local) }, identifier(today, in: local), context)
                XCTAssertEqual(history.activity.currentStreak, days.count, context)
                XCTAssertEqual(history.activity.longestStreak, days.count, context)
            }
        }
    }

    func testRangeWithoutDictationStaysFlat() {
        let result = summary(["2026-01-01": 50_000], range: .oneMonth, today: date(2026, 8, 22))
        XCTAssertEqual(Set(result.cumulative), [50_000])
        XCTAssertEqual(result.added, 0)
        XCTAssertTrue(result.milestones.isEmpty)
        let geometry = HomeGrowthCard.CurveGeometry(
            baseline: result.baseline, cumulative: result.cumulative, width: 268, top: 17, bottom: 100)
        XCTAssertEqual(geometry.line().boundingRect.height, 0)
    }

    func testQuietRangeDoesNotFillTheChart() {
        func rise(from baseline: Int, to total: Int) -> CGFloat {
            HomeGrowthCard.CurveGeometry(baseline: baseline, cumulative: [total], width: 268, top: 0, bottom: 100)
                .line().boundingRect.height
        }
        XCTAssertEqual(rise(from: 299_250, to: 300_000), 25, accuracy: 0.001)
        XCTAssertEqual(rise(from: 297_000, to: 300_000), 100, accuracy: 0.001)
        XCTAssertEqual(rise(from: 0, to: 40), 100, accuracy: 0.001)
    }

    // MARK: - Milestones

    func testMilestonesAtTypicalTotals() {
        let expected: [Int: [Int]] = [
            999: [],
            1_000: [1_000],
            2_500: [1_000, 2_000],
            50_000: [10_000, 20_000, 30_000, 40_000, 50_000],
            350_000: [100_000, 200_000, 300_000],
            1_200_000: [200_000, 400_000, 600_000, 800_000, 1_000_000, 1_200_000],
            10_000_000: [2_000_000, 4_000_000, 6_000_000, 8_000_000, 10_000_000],
        ]
        for (total, values) in expected {
            XCTAssertEqual(HomeGrowthSummary.milestoneValues(after: 0, through: total), values, "\(total)")
        }
    }

    func testStepGrowsOnlyWhenASeventhMilestoneWouldAppear() {
        XCTAssertEqual(HomeGrowthSummary.milestoneValues(after: 0, through: 69_999).last, 60_000)
        XCTAssertEqual(HomeGrowthSummary.milestoneValues(after: 0, through: 70_000), [20_000, 40_000, 60_000])
        XCTAssertEqual(HomeGrowthSummary.milestoneValues(after: 0, through: 140_000),
                       [25_000, 50_000, 75_000, 100_000, 125_000], "50,000 would leave two")
        XCTAssertEqual(HomeGrowthSummary.milestoneValues(after: 0, through: 150_000), [50_000, 100_000, 150_000])
    }

    func testThreeToSixMilestonesAtAnyTotal() {
        var total = 3_000
        while total < 100_000_000 {
            let values = HomeGrowthSummary.milestoneValues(after: 0, through: total)
            XCTAssertTrue((3...6).contains(values.count), "\(total): \(values)")
            XCTAssertLessThanOrEqual(values.last ?? 0, total)
            total += max(1, total / 97)
        }
    }

    func testMilestonesWithinARange() {
        XCTAssertEqual(HomeGrowthSummary.milestoneValues(after: 284_000, through: 372_000),
                       [300_000, 320_000, 340_000, 360_000])
        XCTAssertEqual(HomeGrowthSummary.milestoneValues(after: 300_000, through: 304_000), [],
                       "a total already reached before the range is not shown again")
        XCTAssertEqual(HomeGrowthSummary.milestoneValues(after: 371_000, through: 371_800), [],
                       "a quiet range has no trivial milestones")
    }

    func testMilestoneCarriesTheDayItWasReached() {
        let result = summary(["2026-08-01": 1_500, "2026-08-04": 2_600], today: date(2026, 8, 6))
        XCTAssertEqual(result.milestones, [
            .init(value: 1_000, date: date(2026, 8, 1), dayIndex: 0),
            .init(value: 2_000, date: date(2026, 8, 4), dayIndex: 3),
            .init(value: 3_000, date: date(2026, 8, 4), dayIndex: 3),
            .init(value: 4_000, date: date(2026, 8, 4), dayIndex: 3),
        ])
    }

    // MARK: - Labels

    @MainActor
    func testDatesShowTheYearWhenItIsNotThisYears() {
        let days = ["2024-11-03": 60_000, "2025-04-15": 60_000, "2026-01-01": 60_000, "2026-02-10": 60_000]
        let today = date(2026, 2, 22)
        inBothLanguages { language in
            let all = summary(days, today: today)
            XCTAssertEqual(all.milestones.map { all.shortDate($0.date) }, language == "zh"
                ? ["24/11/3", "25/4/15", "1/1", "2/10"] : ["11/3/24", "4/15/25", "1/1", "2/10"])
            XCTAssertEqual(card(all).startLabel(all.startDate!), language == "zh" ? "24/11/3 开始" : "Since 11/3/24")

            let threeMonths = summary(days, range: .threeMonths, today: today)
            XCTAssertEqual(card(threeMonths).startLabel(threeMonths.startDate!),
                           language == "zh" ? "25/11/22 · 12 万" : "11/22/25 · 120k")
        }
    }

    /// The number is for the whole range, so the label must not say "Today".
    @MainActor
    func testAddedCharactersNameTheRange() {
        let days = ["2025-01-01": 200_000, "2026-08-22": 109_400]
        inBothLanguages { language in
            let labels = HomeGrowthRange.allCases.map { card(summary(days, range: $0, today: date(2026, 8, 22))).endLabel }
            XCTAssertEqual(labels, language == "zh"
                ? ["近 1 个月 +10.9 万", "近 3 个月 +10.9 万", "近 6 个月 +10.9 万", "今天"]
                : ["Past month +109.4k", "Past 3 months +109.4k", "Past 6 months +109.4k", "Today"])
        }
    }

    @MainActor
    func testHeaderAndAxisLabelsFitTheCard() {
        // 300 pt side column minus the card's padding.
        let width: CGFloat = 268
        func textWidth(_ text: String) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 9.5, weight: .medium)]).width
        }
        inBothLanguages { language in
            let days = ["2020-01-01": 98_765_432, "2025-12-22": 12_345_678]
            for range in HomeGrowthRange.allCases {
                let result = card(summary(days, range: range, today: date(2026, 1, 21)))
                let header = NSHostingView(rootView: result.header.fixedSize()).fittingSize.width
                XCTAssertLessThanOrEqual(header, width, "\(language) \(range)")
                let axis = textWidth(result.startLabel(result.summary.startDate!)) + textWidth(result.endLabel)
                XCTAssertLessThanOrEqual(axis + 8, width, "\(language) \(range)")
            }
        }
    }

    /// Labels stay inside the plot and clear of each other, of the dots and of
    /// the curve: for early, late, steady and one-day growth, from zero and
    /// within a range, in both languages, with and without years.
    func testMilestoneLabelsNeverCollide() {
        let shapes: [String: (Double) -> Double] = [
            "steady": { $0 },
            "early": { pow($0, 0.15) },
            "late": { pow($0, 8) },
            "plateau": { $0 < 0.1 ? $0 * 5 : ($0 < 0.8 ? 0.5 : 0.5 + ($0 - 0.8) * 2.5) },
            "one day": { $0 < 0.5 ? 0 : 1 },
        ]
        let spans = [
            (0, 3_000), (0, 50_000), (0, 372_000), (0, 699_999), (0, 1_200_000), (0, 12_345_678),
            (262_300, 371_610), (180_000, 371_610), (365_000, 371_610), (9_500_000, 10_400_000),
        ]
        inBothLanguages { language in
            for (name, shape) in shapes {
                for (baseline, total) in spans {
                    for dayCount in [31, 200] {
                        let cumulative = (1...dayCount).map {
                            baseline + Int((shape(Double($0) / Double(dayCount)) * Double(total - baseline)).rounded())
                        }
                        let values = HomeGrowthSummary.milestoneValues(after: baseline, through: total)
                        for height in stride(from: CGFloat(63), through: 260, by: 28) {
                            for day in ["12/28", "25/12/28"] {
                                checkLabels(
                                    cumulative: cumulative, baseline: baseline, values: values, day: day, height: height,
                                    context: "\(language) \(name) \(baseline)-\(total) \(dayCount)d \(height) \(day)")
                            }
                        }
                    }
                }
            }
        }
    }

    private func checkLabels(
        cumulative: [Int], baseline: Int, values: [Int], day: String, height: CGFloat, context: String
    ) {
        let bounds = CGRect(x: 0, y: 0, width: 268, height: 17 + height)
        let geometry = HomeGrowthCard.CurveGeometry(
            baseline: baseline, cumulative: cumulative, width: bounds.width, top: 17, bottom: bounds.height)
        let points = values.map { value in geometry.point(reaching: value, onDay: cumulative.firstIndex { $0 >= value }!) }
        let labels = HomeMilestoneLayout.labels(for: zip(values, points).map { value, point in
            let short = HomeGrowthCard.compactNumber(value)
            return .init(point: point, fullSize: HomeGrowthCard.milestoneTextSize("\(short) · \(day)"),
                         shortSize: HomeGrowthCard.milestoneTextSize(short))
        }, in: bounds)
        XCTAssertEqual(labels.count, points.count, context)
        if !points.isEmpty { XCTAssertNotNil(labels.last ?? nil, "the newest milestone keeps its label: \(context)") }

        let frames = labels.compactMap { $0?.frame }
        let curve = geometry.line().cgPath.copy(strokingWithWidth: 1.6, lineCap: .round, lineJoin: .round, miterLimit: 10)
        for (index, frame) in frames.enumerated() {
            XCTAssertTrue(bounds.contains(frame), context)
            XCTAssertFalse(frames[(index + 1)...].contains(where: frame.intersects), context)
            XCTAssertFalse(points.contains { frame.intersects(CGRect(x: $0.x - 3.5, y: $0.y - 3.5, width: 7, height: 7)) }, context)
            XCTAssertFalse(curve.intersects(CGPath(rect: frame, transform: nil)), context)
        }
    }

    // MARK: - Accessibility

    @MainActor
    func testChartDescribesItself() {
        let result = summary(["2026-01-01": 90_000, "2026-08-01": 25_000], range: .oneMonth, today: date(2026, 8, 22))
        inBothLanguages { language in
            XCTAssertEqual(card(result).chartDescription(from: result.startDate!), language == "zh"
                ? "7/22 到今天，从 90,000 字到 115,000 字；9.5 万 · 8/1；10 万 · 8/1；10.5 万 · 8/1；11 万 · 8/1；11.5 万 · 8/1"
                : "7/22 to today, from 90,000 to 115,000; 95k · 8/1; 100k · 8/1; 105k · 8/1; 110k · 8/1; 115k · 8/1")
        }
    }

    func testCompactNumbersInBothLanguages() {
        let saved = UserDefaults.standard.string(forKey: "tf_language")
        defer { UserDefaults.standard.set(saved, forKey: "tf_language") }
        UserDefaults.standard.set("zh", forKey: "tf_language")
        XCTAssertEqual(HomeGrowthRange.allCases.map(\.title), ["1 个月", "3 个月", "6 个月", "全部"])
        XCTAssertEqual(HomeGrowthCard.compactNumber(5_000), "5,000")
        XCTAssertEqual(HomeGrowthCard.compactNumber(300_000), "30 万")
        XCTAssertEqual(HomeGrowthCard.compactNumber(365_000), "36.5 万")
        XCTAssertEqual(HomeGrowthCard.compactNumber(284_321, maxFractionDigits: 1), "28.4 万")
        UserDefaults.standard.set("en", forKey: "tf_language")
        XCTAssertEqual(HomeGrowthRange.allCases.map(\.title), ["1 mo", "3 mo", "6 mo", "All"])
        XCTAssertEqual(HomeGrowthCard.compactNumber(300_000), "300k")
        XCTAssertEqual(HomeGrowthCard.compactNumber(1_025_000), "1.025M")
        XCTAssertEqual(HomeGrowthCard.compactNumber(284_321, maxFractionDigits: 1), "284.3k")
    }
}
