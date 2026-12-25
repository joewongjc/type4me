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
enum ReviseWholeDeletionCommand {
    static func matches(_ instruction: String, targetText: String) -> Bool {
        let command = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        // Speech recognition may return Traditional Chinese.
        let simplified = command.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? command
        guard patterns.contains(where: { simplified.range(of: $0, options: .regularExpression) != nil }) else {
            return false
        }
        // "这段" and "整段" may mean one of several paragraphs.
        return !(simplified.contains("段") && hasSeveralParagraphs(targetText))
    }

    private static func hasSeveralParagraphs(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).rangeOfCharacter(from: .newlines) != nil
    }

    private static let patterns = [chinese, english]

    private static let chinese: String = {
        let delete = "(?:删除掉?|删掉|删了)"
        let clear = "(?:清空|清除|清掉)"
        let whole = "(?:整段(?:话|文字|内容)?|全部(?:内容|文字)?|所有(?:内容|文字)|全文)"
        // "那段", "它们" or "刚才说的" may mean something else than the target.
        let reference = "(?:把|将)?(?:这一?段(?:话|文字|内容)?|这些(?:话|文字|内容)?)"
        let all = "(?:全部都|整段都|全都|全部|整段|全|都)"

        // 把整段删除, 全部内容都删掉 / 把这段话全都删掉, 都删了 / 全都清空, 清空
        let verbLast = "(?:(?:把|将)?\(whole)都?(?:\(delete)|\(clear))"
            + "|(?:\(reference)\(all)|全都|全|都)\(delete)"
            + "|(?:\(reference))?(?:全部|全都|全)清空|清空)"
        // 删除全部, 清空全文
        let verbFirst = "(?:删除|删掉|清空|清除)\(whole)"

        // A filler without a pause may be the word to delete: "嗯都删了".
        let filler = #"(?:(?:嗯|呃|好的?|算了)\s*[，,。.]\s*)?(?:那就)?"#
        let courtesy = #"(?:请[你您]?)?(?:麻烦[你您]?(?:\s*[，,]\s*)?)?(?:帮我|帮忙|给我)?"#
        // A question mark is only fine after an explicit request: "都删了？" asks.
        let request = "(?:好吗|可以吗|行吗)[？?]?"
        let pause = #"\s*[，,。]\s*"#
        // Likewise, "删除全部谢谢" may be about the word "谢谢".
        let thanks = #"(?:(?:(?<=[？?])|\s*[，,。.！!]\s*)(?:谢谢[你您]?|麻烦[你您]?了))?"#
        // No comma or ellipsis: the sentence may go on.
        let end = #"\s*[。.！!]?"#

        return "^\(filler)\(courtesy)"
            + "(?:\(verbLast)[吧啊呀啦]?(?:(?:\(pause))?\(request))?|\(verbFirst)(?:\(pause)\(request))?)"
            + "\(thanks)\(end)$"
    }()

    private static let english: String = {
        let opening = #"(?:(?:ok|okay)(?:\s*[,，]\s*|\s+))?(?:please(?:\s*[,，]\s*|\s+))?(?:just\s+)?"#
        // "delete all thanks" may be about the word "thanks".
        let all = #"(?:delete|clear)\s+all"#
        let everything = #"(?:delete|clear|remove|erase)\s+(?:everything|it\s+all|all\s+of\s+(?:it|this)"#
            + #"|all\s+(?:of\s+)?(?:the\s+)?text|the\s+(?:whole|entire)\s+(?:thing|text))"#
        let pause = #"\s*[,.!，。！]\s*"#
        let courtesy = #"(?:please|thanks|thank\s+you)"#

        return "(?i)^\(opening)(?:\(all)|\(everything)(?:\\s+\(courtesy))?)(?:\(pause)\(courtesy)){0,2}\\s*[.!。！]?$"
    }()
}
