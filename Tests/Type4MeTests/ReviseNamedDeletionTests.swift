import XCTest
@testable import Type4Me
@testable import Type4MeReviseCore

/// Everyday deletions of a word, as opposed to deleting everything: the word must be
/// found and the model's correct answer accepted.
final class ReviseNamedDeletionTests: XCTestCase {
    private func validate(_ instruction: String, _ target: String, _ result: String) -> ReviseValidationDecision {
        ReviseOutputValidator.validate(
            request: ReviseRequest(
                targetText: target,
                instruction: instruction,
                controlKind: .multiLine,
                sourceLanguage: ReviseLanguageProfile.detect(in: target),
                sourceModeKind: .direct
            ),
            response: ReviseModelResponse(
                intent: .delete,
                scope: ReviseScopeDescriptor(kind: .whole),
                ambiguous: false,
                externalActionRequested: false,
                result: result
            )
        ).decision
    }

    private func analysis(_ instruction: String, _ target: String) -> ReviseInstructionAnalysis {
        ReviseInstructionAnalyzer.analyze(instruction, targetText: target)
    }

    private let namedWords: [(instruction: String, target: String, result: String)] = [
        ("把那个删掉", "那个我们明天三点开会", "我们明天三点开会"),
        ("把那个都删了", "那个，明天那个开会", "明天开会"),
        ("去掉那个", "那个我们明天三点开会", "我们明天三点开会"),
        ("删掉那个", "那个我们明天三点开会", "我们明天三点开会"),
        ("把这个去掉", "我觉得这个可以", "我觉得可以"),
        ("把这个都去掉", "这个方案这个很好", "方案很好"),
        ("删掉谢谢", "明天三点开会，谢谢。", "明天三点开会。"),
        ("去掉谢谢", "明天三点开会，谢谢。", "明天三点开会。"),
        ("删除谢谢", "明天三点开会，谢谢。", "明天三点开会。"),
        ("把谢谢删掉", "明天三点开会，谢谢。", "明天三点开会。"),
        ("去掉谢谢你", "明天三点开会，谢谢你。", "明天三点开会。"),
        ("去掉哈哈", "明天见哈哈", "明天见"),
        ("删掉哈哈哈", "明天见哈哈哈", "明天见"),
        ("去掉啊", "好热啊", "好热"),
        ("去掉吧", "走吧", "走"),
        ("去掉好吗", "明天见好吗", "明天见"),
        ("去掉麻烦你", "麻烦你把文件发我", "把文件发我"),
        ("把麻烦你去掉", "麻烦你把文件发我", "把文件发我"),
        ("把麻烦去掉", "麻烦把文件发我", "把文件发我"),
        ("把所有的去掉", "所有的同事都来", "同事都来"),
        ("把刚才去掉", "我刚才去了公司", "我去了公司"),
        ("把刚刚删掉", "我刚刚到公司", "我到公司"),
        ("把他们删掉", "他们明天来公司", "明天来公司"),
        ("把它去掉", "把它放桌上", "把放桌上"),
        ("把不要去掉", "不要迟到", "迟到"),
        ("把没有去掉", "没有问题", "问题"),
        ("把一切去掉", "一切都很好", "都很好"),
        ("把整个去掉", "整个项目都停了", "项目都停了"),
        ("把一段去掉", "走一段路", "走路"),
        ("把我说的去掉", "我说的就是明天开会", "明天开会"),
        ("把里去掉", "我在家里", "我在家"),
        ("把东西去掉", "我买东西去了", "我买去了"),
        ("把内容去掉", "内容更新完了", "更新完了"),
        ("把可以去掉", "我觉得可以", "我觉得"),
        ("把已经去掉", "我已经到了", "我到了"),
        ("把就去掉", "我就来", "我来"),
        ("把想去掉", "我想去", "我去"),
        ("把然后删掉", "然后我们开会", "我们开会"),
        ("把好的删掉", "好的，明天开会", "明天开会"),
        ("去掉好的", "好的，明天开会", "明天开会"),
        ("把嗯去掉", "嗯，明天开会", "明天开会"),
        ("remove please", "Please send the file.", "Send the file."),
        ("remove the please", "Please send the file.", "Send the file."),
        ("delete thanks", "See you at noon, thanks.", "See you at noon."),
        ("delete the thanks", "See you at noon, thanks.", "See you at noon."),
        ("remove okay", "Okay, let's meet at noon.", "Let's meet at noon."),
        ("remove just", "I just want the file.", "I want the file."),
        ("remove the stuff", "Bring the stuff at noon.", "Bring at noon."),
        ("remove now", "Send it now please.", "Send it please."),
        ("remove not", "It is not good.", "It is good."),
        ("remove all of the text messages", "Text messages arrive at noon.", "Arrive at noon."),
        ("delete the message", "The message arrived at noon.", "Arrived at noon."),
        ("remove I want to", "I want to go home.", "Go home."),
        ("remove thank you", "See you, thank you.", "See you."),
        ("remove please and thanks", "Please come, thanks.", "Come."),
        ("delete the word please", "Please send the file.", "Send the file."),
        ("把嗯删掉", "好的，嗯，没问题。", "好的，没问题。"),
        ("把嗯删掉", "好的，嗯，收到。", "好的，收到。"),
        ("把可以删掉", "好的，可以，没问题", "好的，没问题"),
        ("把嗯去掉", "收到，嗯，明白了", "收到，明白了"),
        ("去掉多余的逗号", "好的，，收到", "好的，收到"),
        ("把明天删掉", "好的，明天处理完成", "好的，处理完成"),
        ("把文件两个字删掉", "文件已经处理完成了，没问题", "已经处理完成了，没问题"),
        ("把我去掉", "我已经处理好了", "已经处理好了"),
        ("把空格去掉", "好的 收到", "好的收到"),
        ("把嗯去掉", "嗯可以没问题", "可以，没问题"),
        ("把句号去掉", "好的。收到。", "好的收到"),
        ("remove um", "Okay, um, sure.", "Okay, sure."),
        ("把最后一句删掉", "已删除旧文件。请查看。", "已删除旧文件。"),
    ]

    func testDeletingAWordOfTheTextIsAccepted() {
        for (instruction, target, result) in namedWords {
            guard case .accept = validate(instruction, target, result) else {
                XCTFail("\(instruction) / \(target): \(validate(instruction, target, result))")
                continue
            }
        }
    }

    func testDeletingAWordOfTheTextStillRejectsABlankOrAnsweringResult() {
        for (instruction, target, _) in namedWords {
            for result in ["", " \n", "已删除", "好的，已删除", "已全部清空", "All deleted."] where !target.contains("已删除") {
                guard case .reject = validate(instruction, target, result) else {
                    XCTFail("\(instruction) / \(target) / \(result)")
                    continue
                }
            }
        }
    }

    /// Known limits. "都" and "全部" usually mean the text itself, and an answer is
    /// compared part by part, so a part joined across the deleted word is not found.
    func testRareDeletionsThatAreStillRefused() {
        for (instruction, target, result, rejection) in [
            ("把都去掉", "大家都来了", "大家来了", ReviseRejection.unclearDeletion),
            ("把全部去掉", "全部人员明天到", "人员明天到", .unclearDeletion),
            ("remove um", "it is, um, empty now", "It is empty now", .answerOrExplanation),
            // Refused before this check existed, too: the result starts with "好的，".
            ("把谢谢去掉", "好的谢谢，收到", "好的，收到", .answerOrExplanation),
            ("把重复的删掉", "好的好的，收到收到", "好的，收到", .answerOrExplanation),
        ] {
            XCTAssertEqual(validate(instruction, target, result), .reject(rejection), instruction)
        }
    }

    func testAWordThatIsNotInTheTextIsStillUnclear() {
        for instruction in [
            "删掉谢谢", "把那个删掉", "把刚才去掉", "remove please", "delete the thanks", "把这些都删了", "删掉这段", "删除全部", "delete it",
        ] {
            XCTAssertEqual(analysis(instruction, "今天开会，明天出差。").unclearDeletion, .unclearDeletion, instruction)
        }
        // These mean the text itself, even if it contains them.
        for instruction in ["把这些都删了", "删掉这段", "把都删了", "删除所有", "把全部删掉", "delete all", "delete it", "remove this"] {
            XCTAssertEqual(
                analysis(instruction, "这些都是这段全部所有的 all of it this way").unclearDeletion, .unclearDeletion, instruction
            )
        }
        XCTAssertEqual(analysis("不要把那个删掉", "那个我们明天开会").unclearDeletion, .unclearDeletion)
        XCTAssertEqual(analysis("删掉了", "我到了。").unclearDeletion, .unclearDeletion)
        XCTAssertEqual(analysis("remove just", "Adjust the file.").unclearDeletion, .unclearDeletion)
    }

    func testInstructionsWithAnObjectReachTheModel() {
        let target = "今天开会。明天出差。\n第二段写了什么。后天回公司。"
        for instruction in [
            "把这些错别字都删了", "把最后一句删掉", "delete all the commas", "把最后一句话删掉",
            "把开头删掉", "把结尾去掉", "把标题删掉", "把括号里的内容删掉", "把括号里的删掉",
            "把引号去掉", "把前面那句删掉", "把前面的删掉", "把后面那段删掉", "把中间那段删掉",
            "把上一句删掉", "把下面的都删了", "删掉前两句", "删掉前面两段", "删掉后面三段",
            "删掉第一段", "把第一段和第三段删掉", "删掉一个字", "删掉一句", "删掉两句",
            "删掉几个字", "删掉重复的内容", "把重复的那段删掉", "把多余的话删掉", "把多余的内容都删了",
            "把废话都删了", "把语气词去掉", "把口水话去掉", "把这个词删掉", "把那个词删掉",
            "把这个字删掉", "把这个词去掉", "把这个标点删掉", "把这个人名删掉", "把那句话删掉",
            "把那句删掉", "把我说的第一句删掉", "把我刚才说的时间删掉", "把刚才说的那个时间去掉",
            "把刚才说的第二点删掉", "把刚才加的那句删掉", "把刚加的删掉", "把新加的都删了",
            "把英文删掉", "把中文都删了", "把数字都清掉", "把空格去掉", "把空行去掉", "把换行去掉",
            "把表情去掉", "把链接删掉", "把电话号码删掉", "把日期去掉", "删除日期", "删除链接",
            "去掉句号", "去掉最后的句号", "去掉感叹号", "去掉客套话", "去掉您好", "把您好去掉",
            "把你好删掉", "把请删掉", "把请字去掉", "把吧去掉", "把了去掉", "把的都删了",
            "不要了吧改成算了", "不要那么正式", "不要逗号", "不要列表", "不要分段",
            "不要改动，直接翻译", "把内容精简一下", "内容太多了删一点", "删一点", "删减一下",
            "删短一点", "删到五十字", "删一半", "删掉一半", "删掉一些", "把内容删掉一些",
            "把文字删掉一半", "全部改成英文", "都改成句号",
        ] {
            XCTAssertNil(analysis(instruction, target).unclearDeletion, instruction)
            XCTAssertFalse(analysis(instruction, target).allowsEmptyResult, instruction)
        }
    }

    func testVariationsOfDeletingThisPassageAreNotWholeDeletion() {
        for instruction in [
            "把这段话里的嗯删掉", "把这段话里的删掉", "把这段话的嗯删掉", "把这段话的删掉",
            "把这段话嗯删掉", "把这段话的最后一句删掉", "把这段话最后删掉", "把这段话后面删掉",
            "把这段话删掉重写", "把这段话删掉一点", "把这段话删掉几个字", "把这段话删掉？",
            "把这段话删掉了", "把这段话删了，", "删掉这段话的", "删掉这段话里", "删掉这段话，",
            "删掉这段话…", "不要把这段话删掉", "别把这段话删了", "先别把这段话删掉",
            "谁把这段话删了", "我想把这段话删掉", "要不要把这段话删掉", "他把这段话删了",
            "能把这段话删掉吗", "把这段话删掉然后重写", "把这段话删掉，改成你好", "把这段话删除线去掉",
            "把那段话删掉", "把上面这段话删掉", "把最后这段话删掉", "把这段话删短",
            "把这段话删减一下", "把这段话缩短",
        ] {
            for target in ["今天开会，明天出差。", "今天开会。\n明天出差。"] {
                XCTAssertFalse(analysis(instruction, target).allowsEmptyResult, instruction)
                for result in ["", "已删除"] where result.isEmpty || instruction != "把这段话缩短" { // Not a deletion
                    guard case .reject = validate(instruction, target, result) else {
                        XCTFail("\(instruction) / \(target) / \(result)")
                        continue
                    }
                }
            }
        }
    }

    func testWholeDeletionWithCommonOpenings() {
        for instruction in [
            "OK，全部删除", "ok 全部删除", "直接全部删除", "那全部删掉吧", "那，全部删除", "对，全部删除", "全部 删除", "那就直接都删了",
            "好，那全部删掉", "直接清空",
        ] {
            for target in ["今天开会，明天出差。", "今天开会。\n明天出差。"] {
                XCTAssertTrue(analysis(instruction, target).allowsEmptyResult, instruction)
            }
        }
        // The word may be what is to be deleted.
        XCTAssertFalse(analysis("直接都删了", "我直接过去，你直接回家。").allowsEmptyResult)
        XCTAssertFalse(analysis("那都删了", "那我们走吧。").allowsEmptyResult)
        for instruction in ["那段话都删了", "那些都删了", "那个都删了", "直接？都删了", "直接把这些都删了", "把这些 都删了"] {
            XCTAssertFalse(analysis(instruction, "今天开会，明天出差。").allowsEmptyResult, instruction)
        }
    }

    func testOKWithoutAPauseIsNotWholeDeletionIfTheTextContainsIt() {
        let with = ["OK，我们明天开会，OK？", "这个 OK，那个也 OK", "这个ok的", "Okay，我们明天开会", "Ok, see you."]
        let without = ["今天开会，明天出差。", "See you at noon, bye."]
        for instruction in ["OK 都删了", "OK 全都删掉", "ok 全部删除", "Okay 都删了", "OK 那就都删了", "嗯，OK 都删了", "OK delete everything"] {
            for target in with {
                XCTAssertEqual(analysis(instruction, target).unclearDeletion, .unclearDeletion, "\(instruction) / \(target)")
                XCTAssertEqual(validate(instruction, target, ""), .reject(.unclearDeletion), "\(instruction) / \(target)")
            }
            guard instruction != "嗯，OK 都删了" else { continue } // Only one filler is allowed
            for target in without {
                XCTAssertTrue(analysis(instruction, target).allowsEmptyResult, "\(instruction) / \(target)")
            }
        }
        for instruction in ["ok，全部删除", "OK，都删了", "OK, 全都删掉", "Okay，都删了", "OK, delete everything"] {
            for target in with + without {
                XCTAssertTrue(analysis(instruction, target).allowsEmptyResult, "\(instruction) / \(target)")
            }
        }
    }

    /// The same rule for every word that may stand in front of a command.
    func testAnOpeningWordOfTheTextNeedsAPause() {
        for word in ReviseWholeDeletionCommand.openingWords {
            let target = "今天\(word)开会。"
            for spoken in [word, word.uppercased(), word + "你", word + "您", word + "的", word + "ay"] {
                for space in ["", " "] {
                    for command in ["都删了", "全部删除", "删除全文", "delete everything"] {
                        for opening in ["", "OK, "] {
                            let instruction = opening + spoken + space + command
                            XCTAssertFalse(analysis(instruction, target).allowsEmptyResult, "\(instruction) / \(target)")
                        }
                    }
                }
            }
        }
    }

    func testAnOpeningWordOfTheTextIsFoundBehindOthers() {
        for (instruction, target) in [
            ("请全部删除", "请明天把文件发给大家。"),
            ("请你全部删除", "请您明天来一趟。"),
            ("麻烦你全部删掉", "麻烦把文件发一下。"),
            ("帮我全部删掉", "你帮我看一下。"),
            ("请帮我全部删掉", "你帮我看一下。"),
            ("麻烦您给我都删了", "明天把文件发给我。"),
            ("那就都删了", "那就明天见。"),
            ("那就请都删了", "那就明天见。"),
            ("那就直接都删了", "那就明天见。"),
            ("OK 请帮忙全部删掉", "这个 OK。"),
            ("請全部刪除", "请明天来。"),
            ("please delete everything", "Please call me tomorrow."),
            ("OK, please just delete everything", "It is just a test."),
            ("ok please delete everything", "That is OK."),
        ] {
            XCTAssertEqual(analysis(instruction, target).unclearDeletion, .unclearDeletion, "\(instruction) / \(target)")
            XCTAssertTrue(analysis(instruction, "今天开会，明天出差。").allowsEmptyResult, instruction)
        }
        // A pause separates the word from the command.
        for (instruction, target) in [
            ("嗯，都删了", "嗯，今天嗯开会。"),
            ("好的，全部删除", "好的，明天见。"),
            ("算了，全都删掉", "这件事算了。"),
            ("对，全部删除", "对，明天开会。"),
            ("麻烦你，全部删除", "麻烦你明天来。"),
            ("Please, delete everything", "Please call me tomorrow."),
            ("全部删除，谢谢", "谢谢，请明天来。"),
        ] {
            XCTAssertTrue(analysis(instruction, target).allowsEmptyResult, "\(instruction) / \(target)")
        }
        // The hint about paragraphs is more precise.
        XCTAssertEqual(analysis("请把整段删除", "请明天来。\n后天回。").unclearDeletion, .severalParagraphs)
    }

    func testEnglishParagraphIsWholeDeletionOnlyForASingleParagraph() {
        for instruction in ["delete this paragraph", "Delete the whole paragraph.", "please remove the entire paragraph"] {
            XCTAssertTrue(analysis(instruction, "See you at noon, bye.").allowsEmptyResult, instruction)
            XCTAssertEqual(
                analysis(instruction, "See you at noon.\nBye.").unclearDeletion, .severalParagraphs, instruction
            )
        }
    }
}
