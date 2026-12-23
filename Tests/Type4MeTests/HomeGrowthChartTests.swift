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
            activityDays: days.map { .init(dayIdentifier: $0.key, recordCount: 1, characterCount: $0.value) },
            range: range, today: today, calendar: calendar)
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

    /// Labels stay inside the plot and clear of each other and of the curve,
    /// for early, late, steady and one-day growth at small and large sizes.
    func testMilestoneLabelsNeverCollide() {
        let shapes: [String: (Double) -> Double] = [
            "steady": { $0 },
            "early": { pow($0, 0.15) },
            "late": { pow($0, 8) },
            "plateau": { $0 < 0.1 ? $0 * 5 : ($0 < 0.8 ? 0.5 : 0.5 + ($0 - 0.8) * 2.5) },
            "one day": { $0 < 0.5 ? 0 : 1 },
        ]
        for (name, shape) in shapes {
            for total in [3_000, 50_000, 372_000, 699_999, 1_200_000] {
                for height in stride(from: CGFloat(64), through: 260, by: 28) {
                    let cumulative = (1...200).map { Int((shape(Double($0) / 200) * Double(total)).rounded()) }
                    let bottom = 17 + height
                    let geometry = HomeGrowthCard.CurveGeometry(
                        baseline: 0, cumulative: cumulative, width: 268, top: 17, bottom: bottom)
                    let points = HomeGrowthSummary.milestoneValues(after: 0, through: total).map { value in
                        geometry.point(reaching: value, onDay: cumulative.firstIndex { $0 >= value }!)
                    }
                    let labels = HomeMilestoneLayout.labels(
                        for: points.map { .init(point: $0, fullSize: CGSize(width: 74, height: 13), shortSize: CGSize(width: 34, height: 13)) },
                        in: CGRect(x: 0, y: 0, width: 268, height: bottom))
                    let frames = labels.compactMap { $0?.frame }
                    let curve = Self.samples(along: cumulative, geometry: geometry)
                    let context = "\(name) \(total) \(height)"

                    XCTAssertEqual(labels.count, points.count)
                    XCTAssertNotNil(labels.last ?? nil, "the newest milestone keeps its label: \(context)")
                    for (index, frame) in frames.enumerated() {
                        XCTAssertTrue(CGRect(x: 0, y: 0, width: 268, height: bottom).contains(frame), context)
                        XCTAssertFalse(frames[(index + 1)...].contains(where: frame.intersects), context)
                        XCTAssertFalse(points.contains(where: frame.contains), context)
                        XCTAssertFalse(curve.contains(where: frame.contains), context)
                    }
                }
            }
        }
    }

    /// Points on the curve, about one per half point of height.
    private static func samples(along cumulative: [Int], geometry: HomeGrowthCard.CurveGeometry) -> [CGPoint] {
        cumulative.indices.flatMap { day -> [CGPoint] in
            let before = day > 0 ? cumulative[day - 1] : 0
            let rise = cumulative[day] - before
            let steps = max(1, rise * 500 / max(cumulative.last ?? 1, 1))
            return (0...steps).map { geometry.point(reaching: before + rise * $0 / steps, onDay: day) }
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
        XCTAssertEqual(HomeGrowthRange.allCases.map(\.title), ["1M", "3M", "6M", "All"])
        XCTAssertEqual(HomeGrowthCard.compactNumber(300_000), "300k")
        XCTAssertEqual(HomeGrowthCard.compactNumber(1_025_000), "1.025M")
        XCTAssertEqual(HomeGrowthCard.compactNumber(284_321, maxFractionDigits: 1), "284.3k")
    }
}
