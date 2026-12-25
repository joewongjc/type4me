import Foundation

/// Recognizes instructions that ask for nothing but deleting the whole target.
///
/// A blank model result is only accepted for these, so a wrong match can erase the
/// user's text while a missed one only means saying it again: anything unclear must
/// not match. The complete instruction has to follow one fixed order:
///
///     filler, courtesy  command  particle, request, thanks
///
/// Nothing may stand between the parts of a command. In "把这些嗯都删了" and
/// "把这些，都删了" the filler and the comma are what is to be deleted.
///
/// Speech recognition usually removes fillers, so that first example may arrive as
/// "把这些都删了". A word that needs a noun after it ("这些", "这段", "把全部",
/// "删除全部", "delete all") therefore only counts together with that noun.
enum ReviseWholeDeletionCommand {
    enum Match {
        case none
        case wholeTarget
        /// "这段话" or "整段" was said, but the target has several paragraphs.
        case oneOfSeveralParagraphs
        /// A deletion that leaves open what to delete. See `ReviseVagueDeletion`.
        case vague
    }

    static func match(_ instruction: String, targetText: String) -> Match {
        let command = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let simplified = ReviseVagueDeletion.simplified(command)
        guard patterns.contains(where: { simplified.range(of: $0, options: .regularExpression) != nil }) else {
            return ReviseVagueDeletion.matches(simplified, targetText: targetText) ? .vague : .none
        }
        return simplified.contains("段") && hasSeveralParagraphs(targetText) ? .oneOfSeveralParagraphs : .wholeTarget
    }

    private static func hasSeveralParagraphs(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).rangeOfCharacter(from: .newlines) != nil
    }

    private static let patterns = [chinese, english]

    private static let chinese: String = {
        let delete = "(?:删除掉?|删掉|删了)"
        let clear = "(?:清空|清除|清掉)"
        let whole = "(?:整段(?:话|文字|内容)?|(?:全部|所有)(?:内容|文字)|全文)"
        // "那段", "它们" or "刚才说的" may mean something else than the target.
        let paragraph = "这一?段(?:话|文字|内容)"
        let reference = "(?:把|将)?(?:\(paragraph)|这些(?:话|文字|内容))"
        let all = "(?:全部都|整段都|全都|全部|整段|全|都)"

        let verbLast = "(?:" + [
            "(?:(?:把|将)?\(whole)|全部)都?(?:\(delete)|\(clear))", // 把整段删除, 全部内容都删掉, 全部删除
            "(?:把|将)\(paragraph)(?:\(delete)|清空)", // 把这段话删掉
            "(?:\(reference)\(all)|全都|全|都)\(delete)", // 把这段话全都删掉, 都删了
            "(?:\(reference))?(?:全部|全都|全)清空|清空", // 全都清空, 清空
        ].joined(separator: "|") + ")"
        // 删除全部内容, 清空全文, 删掉这段话
        let verbFirst = "(?:删除|删掉|清空|清除)(?:\(whole)|\(paragraph))"

        // A filler without a pause may be the word to delete: "嗯都删了".
        let filler = #"(?:(?:嗯|呃|好的?|算了)\s*[，,。.]\s*)?(?:那就)?"#
        let courtesy = #"(?:请[你您]?)?(?:麻烦[你您]?(?:\s*[，,]\s*)?)?(?:帮我|帮忙|给我)?"#
        // A question mark is only fine after an explicit request: "都删了？" asks.
        let request = "(?:好吗|可以吗|行吗)[？?]?"
        let pause = #"\s*[，,。]\s*"#
        // Without a pause, "谢谢" may be the word to delete.
        let thanks = #"(?:(?:(?<=[？?])|\s*[，,。.！!]\s*)(?:谢谢[你您]?|麻烦[你您]?了))?"#
        // No comma or ellipsis: the sentence may go on.
        let end = #"\s*[。.！!]?"#

        return "^\(filler)\(courtesy)"
            + "(?:\(verbLast)[吧啊呀啦]?(?:(?:\(pause))?\(request))?|\(verbFirst)(?:\(pause)\(request))?)"
            + "\(thanks)\(end)$"
    }()

    private static let english: String = {
        let opening = #"(?:(?:ok|okay)(?:\s*[,，]\s*|\s+))?(?:please(?:\s*[,，]\s*|\s+))?(?:just\s+)?"#
        let everything = #"(?:delete|clear|remove|erase)\s+(?:everything|it\s+all|all\s+of\s+(?:it|this)"#
            + #"|all\s+(?:of\s+)?(?:the\s+)?text|the\s+(?:whole|entire)\s+(?:thing|text))"#
        let pause = #"\s*[,.!，。！]\s*"#
        let courtesy = #"(?:please|thanks|thank\s+you)"#

        return "(?i)^\(opening)\(everything)(?:\\s+\(courtesy))?(?:\(pause)\(courtesy)){0,2}\\s*[.!。！]?$"
    }()
}
