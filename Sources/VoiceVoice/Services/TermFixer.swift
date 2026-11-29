import Foundation

/// Термины, которые движок пишет словами и которые нельзя исправить словарём правок.
///
/// «1С»: GigaAM v4 пишет «из один с в Яндекс Маркет», v3 — «один эска». Правило словаря
/// «один с → 1С» испортило бы «один с другим», «один с ним», поэтому замена идёт по
/// грамматике:
///   • после «из / для / через / от / до / под / по / без / к / между» форма «один» не
///     встречается (было бы «из одного»), значит это всегда 1С;
///   • после «в / на / во» — только если дальше знак препинания, конец или служебное
///     слово: «в один с ним день» и «на один с половиной» не трогаются;
///   • «один эс / один эска / одинэс» — всегда: других значений у них нет.
enum TermFixer {
    private static let oneC = #"(?:один|1)\s*с"#
    private static let strongPrep = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(из|для|через|от|до|под|по|без|к|между)\s+"# + oneC + #"(?![\p{L}\p{N}])"#,
        options: [.caseInsensitive])
    private static let weakPrep = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(в|во|на)\s+"# + oneC
            + #"(?=\s*(?:[,.;:!?)»"]|$)|\s+(?:в|на|и|из|для|через|по|или|а|но|с|к|у|до|от|под)(?![\p{L}]))"#,
        options: [.caseInsensitive])
    private static let unambiguous = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(?:один|1)\s*эс(?:к[а-яё]*)?(?![\p{L}\p{N}])"#, options: [.caseInsensitive])

    static func fix(_ text: String) -> String {
        let lower = text.lowercased()
        guard lower.contains("один") || lower.contains("1") else { return text }
        var t = text
        for re in [strongPrep, weakPrep].compactMap({ $0 }) {
            t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "$1 1С")
        }
        if let re = unambiguous {
            t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "1С")
        }
        return t
    }
}
