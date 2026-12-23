import XCTest
@testable import Type4Me

final class VolcHotwordLimitNoticeTests: XCTestCase {

    private var previousLanguage: String?

    override func setUp() {
        super.setUp()
        previousLanguage = UserDefaults.standard.string(forKey: "tf_language")
    }

    override func tearDown() {
        if let previousLanguage {
            UserDefaults.standard.set(previousLanguage, forKey: "tf_language")
        } else {
            UserDefaults.standard.removeObject(forKey: "tf_language")
        }
        super.tearDown()
    }

    private func message(
        _ count: Int,
        provider: ASRProvider = .volcano,
        boostingTableID: String? = "",
        twoPass: Bool
    ) -> String? {
        // Every term costs six tokens: four characters and a four-digit number.
        VolcHotwordLimitNotice.message(
            hotwords: (0..<count).map { "自编热词\(1000 + $0)" },
            provider: provider,
            boostingTableID: boostingTableID,
            twoPass: twoPass
        )
    }

    func testShowsDroppedCountOver5000WithTwoPassOn() {
        UserDefaults.standard.set("zh", forKey: "tf_language")
        XCTAssertEqual(message(5012, twoPass: true), "火山最多用前 5000 条，12 条未生效")
        UserDefaults.standard.set("en", forKey: "tf_language")
        XCTAssertEqual(message(5012, twoPass: true), "Volcengine uses the first 5,000; 12 not used")
    }

    func testShowsUsedCountWithTwoPassOff() {
        UserDefaults.standard.set("zh", forKey: "tf_language")
        XCTAssertEqual(message(17, twoPass: false), "二遍识别已关闭，仅 16 条生效")
        UserDefaults.standard.set("en", forKey: "tf_language")
        XCTAssertEqual(message(17, twoPass: false), "Two-pass is off; only 16 in use")
    }

    func testHiddenWhenEveryHotwordIsUsed() {
        XCTAssertNil(message(0, twoPass: true))
        XCTAssertNil(message(5000, twoPass: true))
        XCTAssertNil(message(16, twoPass: false))
    }

    func testHiddenWhenVolcanoDirectLimitDoesNotApply() {
        XCTAssertNil(message(5012, provider: .soniox, twoPass: true))
        XCTAssertNil(message(17, provider: .deepgram, twoPass: false))
        XCTAssertNil(message(5012, boostingTableID: "boost-123", twoPass: true))
    }
}
