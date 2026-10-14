import Foundation
import AppKit

/// Ревизия словаря правок: какие записи безопасны, а какие будут портить будущие
/// диктовки.
///
/// Зачем: словарь пополняется автоматически (из ваших правок вставленного текста),
/// и туда попадают не только ослышки, но и контекстные переформулировки — «боты» →
/// «бота», «задаче» → «задачам», «листа» → «к листу». Правило применяется ко ВСЕМ
/// последующим текстам без разбора контекста, поэтому такая запись ломает любую
/// фразу с этим словом. На словаре автора: 108 записей, из них 102 ни разу не
/// сработали, а несколько были откровенно вредными.
///
/// Главный признак вредности — левая часть является нормальным русским словом.
/// Проверяем это системным словарём macOS (`NSSpellChecker`), а не языковой моделью:
/// на контрольной выборке из 29 записей орфограф дал 28 верных ответов мгновенно,
/// тогда как Qwen3-1.7B — около 70% и по секунде на запись (модель уверенно
/// принимала «клуд», «мейтинга», «такены» за настоящие слова).
enum DictionaryAudit {

    enum Issue: String, CaseIterable {
        case realWord        = "левая часть — обычное слово, замена сломает другие фразы"
        case duplicate       = "дубликат такого же правила"
        case rejected        = "вы уже отклоняли эту замену"
        case punctuation     = "в замене есть знак препинания"
        case selfReplacement = "замена слова на само себя"
        case numbers         = "меняет число — сработает на любом таком числе"
        case conflict        = "для этих же слов есть другая замена"
        case chain           = "замена сама исправляется другим правилом"

        /// Насколько уверенно можно предлагать удаление (для сортировки списка).
        var severity: Int {
            switch self {
            case .selfReplacement, .duplicate, .numbers: return 3
            case .rejected, .punctuation, .conflict, .chain: return 2
            case .realWord: return 1
            }
        }
    }

    struct Finding: Identifiable {
        let entry: CorrectionEntry
        let issues: [Issue]
        var id: Int64 { entry.id ?? 0 }
        var neverUsed: Bool { entry.lastUsedAt == entry.createdAt }
        var reason: String { issues.map(\.rawValue).joined(separator: "; ") }
    }

    /// Проверяет весь словарь. Возвращает только записи с замечаниями,
    /// уверенные — первыми.
    static func audit(_ entries: [CorrectionEntry]) -> [Finding] {
        var seen = Set<String>()
        var rightsByWrong: [String: Set<String>] = [:]
        for e in entries where e.contextBefore == nil {
            rightsByWrong[normalized(e.wrong), default: []].insert(normalized(e.right))
        }
        let wrongs = Set(entries.filter { $0.contextBefore == nil }.map { normalized($0.wrong) })
        var findings: [Finding] = []
        for entry in entries {
            var issues: [Issue] = []
            let key = normalized(entry.wrong) + "→" + normalized(entry.right)
            if seen.contains(key) { issues.append(.duplicate) }
            seen.insert(key)

            if entry.rejectedCount > 0 { issues.append(.rejected) }
            let right = entry.right.trimmingCharacters(in: .whitespaces)
            if let last = right.last, ".,;:!?-–—".contains(last) { issues.append(.punctuation) }
            else if right.contains("\"") { issues.append(.punctuation) }
            if normalized(entry.wrong) == normalized(entry.right) { issues.append(.selfReplacement) }
            if changesNumber(wrong: entry.wrong, right: entry.right) { issues.append(.numbers) }
            if entry.contextBefore == nil, (rightsByWrong[normalized(entry.wrong)]?.count ?? 0) > 1 {
                issues.append(.conflict)
            }
            if wrongs.contains(normalized(entry.right)), normalized(entry.right) != normalized(entry.wrong) {
                issues.append(.chain)
            }
            if isRealRussian(entry.wrong), !looksLikeProperNameFix(entry), !isSpacingFix(entry) {
                issues.append(.realWord)
            }

            if !issues.isEmpty {
                findings.append(Finding(entry: entry, issues: issues))
            }
        }
        return findings.sorted {
            ($0.issues.map(\.severity).max() ?? 0, $0.neverUsed ? 1 : 0)
                > ($1.issues.map(\.severity).max() ?? 0, $1.neverUsed ? 1 : 0)
        }
    }

    /// Правая часть выглядит как название или аббревиатура — тогда левая, даже будучи
    /// словарным словом, скорее ослышка бренда: «пеке» → «ПЭК», «купи пола» →
    /// «Купипола». Такие правила не бракуем.
    static func looksLikeProperNameFix(_ entry: CorrectionEntry) -> Bool {
        looksLikeProperNameFix(wrong: entry.wrong, right: entry.right)
    }

    static func looksLikeProperNameFix(wrong: String, right: String) -> Bool {
        // Две заглавные подряд — аббревиатура (ПЭК, ФБС, DBS).
        var uppercaseRun = 0
        for ch in right where ch.isLetter {
            uppercaseRun = ch.isUppercase ? uppercaseRun + 1 : 0
            if uppercaseRun >= 2 { return true }
        }
        // Латиница в замене — название сервиса или термин.
        if right.contains(where: { $0.isASCII && $0.isLetter }) { return true }
        // Склейка нескольких слов в одно название: «купи пола» → «Купипола».
        if wrong.contains(" "), !right.contains(" "),
           right.first?.isUppercase == true { return true }
        return false
    }

    /// Левая часть — одно число, и замена меняет его значение («50» → «60», «56» →
    /// «5.6»): правило сработает на каждом таком числе в любой диктовке. Снятие пробела
    /// между разрядами («1 380» → «1380») — не замечание.
    static func changesNumber(wrong: String, right: String) -> Bool {
        let w = wrong.filter { !$0.isWhitespace }
        guard !w.isEmpty, w.allSatisfy({ $0.isNumber || ".,".contains($0) }),
              w.contains(where: \.isNumber) else { return false }
        return w != right.filter { !$0.isWhitespace }
    }

    /// Склейка или расклейка тех же букв: «колонку и того» → «колонку итого», «до
    /// хрена» → «дохрена». Слова слева настоящие, но правило срабатывает только на всю
    /// фразу целиком — чужие тексты оно не портит.
    static func isSpacingFix(_ entry: CorrectionEntry) -> Bool {
        let squash = { (s: String) in s.lowercased().filter { $0.isLetter || $0.isNumber } }
        return squash(entry.wrong) == squash(entry.right)
    }

    private static func normalized(_ s: String) -> String {
        s.lowercased().trimmingCharacters(in: .whitespaces)
    }

    /// Все слова фразы есть в русском словаре macOS. Короткие слова тоже проверяются:
    /// раньше всё до 3 букв считалось аббревиатурой, и «под» → «по», «кот» → «клод»,
    /// «в шапке» → «в папке» проходили ревизию. Орфограф отличает «под», «кот», «жду»
    /// от «бпл», «тод», «сбс» (проверено 14.10).
    static func isRealRussian(_ phrase: String) -> Bool {
        // Знаки препинания — не слова («, какое-то» раньше проходило как не-слово из-за
        // запятой); «какое-то», «где-нибудь» проверяем по основе до частицы.
        let checker = NSSpellChecker.shared
        func known(_ w: String) -> Bool {
            checker.checkSpelling(of: w, startingAt: 0, language: "ru", wrap: false,
                                  inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        }
        var words: [String] = []
        for token in phrase.split(separator: " ") {
            // «1се», «20б» — с цифрой это не слово, а ослышка обозначения.
            if token.contains(where: \.isNumber) { return false }
            var parts = token.split(separator: "-").map { String($0.filter { $0.isLetter }) }
                .filter { !$0.isEmpty }
            if parts.count > 1, let last = parts.last,
               ["то", "либо", "нибудь", "ка", "таки", "де"].contains(last.lowercased()) {
                parts.removeLast()
            } else if parts.count > 1 {
                // «вин-системе»: части — слова, а составное — ослышка (орфограф проверяет
                // такое слово по частям, поэтому целиком его не спросить).
                return false
            }
            words += parts
        }
        guard !words.isEmpty else { return false }
        for word in words {
            let letters = word.filter { $0.isLetter }
            // Кириллица: латиницу русским словарём не проверить, а англицизмы
            // («prime», «unity») в словаре автозамен обычно и есть цель правки.
            guard letters.allSatisfy({ $0.isCyrillic }) else { return false }
            if !known(letters) { return false }   // слова нет в словаре
        }
        return true
    }
}

private extension Character {
    var isCyrillic: Bool {
        unicodeScalars.allSatisfy { (0x0400...0x04FF).contains($0.value) }
    }
}
