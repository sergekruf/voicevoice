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
        case realWord             = "левая часть — обычное слово, замена сломает другие фразы"
        case duplicate            = "дубликат такого же правила"
        case rejected             = "вы уже отклоняли эту замену"
        case wrongPunctuation     = "знак препинания в левой части — правило никогда не сработает"
        case punctuation          = "в замене есть знак препинания"
        case typoInRight          = "похоже на опечатку или обрубок слова в правой части"
        case unrelatedCrossScript = "слова на разных алфавитах не похожи по звучанию"
        case selfReplacement      = "замена слова на само себя"
        case numbers              = "меняет число — сработает на любом таком числе"
        case conflict             = "для этих же слов есть другая замена"
        case chain                = "замена сама исправляется другим правилом"

        /// Насколько уверенно можно предлагать удаление (для сортировки списка).
        var severity: Int {
            switch self {
            case .selfReplacement, .duplicate, .numbers, .wrongPunctuation, .typoInRight: return 3
            case .rejected, .punctuation, .conflict, .chain, .unrelatedCrossScript: return 2
            case .realWord: return 1
            }
        }
    }

    struct Finding: Identifiable {
        let entry: CorrectionEntry
        let issues: [Issue]
        var id: Int64 { entry.id ?? 0 }
        var neverUsed: Bool { entry.lastUsedAt <= entry.createdAt.addingTimeInterval(0.05) }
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
            let ctxKey = normalized(entry.contextBefore ?? "")
            let key = ctxKey + "|" + normalized(entry.wrong) + "→" + normalized(entry.right)
            if seen.contains(key) { issues.append(.duplicate) }
            seen.insert(key)

            if entry.rejectedCount > 0 { issues.append(.rejected) }
            if hasUnmatchablePunctuation(inWrong: entry.wrong) {
                issues.append(.wrongPunctuation)
            }
            let right = entry.right.trimmingCharacters(in: .whitespaces)
            if let last = right.last, ".,;:!?-–—'".contains(last) { issues.append(.punctuation) }
            else if right.contains("\"") { issues.append(.punctuation) }
            // Висячий однобуквенный предлог/союз на конце замены («вбс → ВБ с», «тонку → тонкая и»).
            let rParts = right.split(whereSeparator: \.isWhitespace)
            if rParts.count >= 2, let tail = rParts.last, tail.count == 1,
               tail.first?.isLetter == true, tail.first?.isLowercase == true {
                issues.append(.typoInRight)
            }
            if normalized(entry.wrong) == normalized(entry.right) { issues.append(.selfReplacement) }
            if changesNumber(wrong: entry.wrong, right: entry.right) { issues.append(.numbers) }
            if entry.contextBefore == nil, (rightsByWrong[normalized(entry.wrong)]?.count ?? 0) > 1 {
                issues.append(.conflict)
            }
            if wrongs.contains(normalized(entry.right)), normalized(entry.right) != normalized(entry.wrong) {
                issues.append(.chain)
            }
            if hasLikelyTypoInRight(wrong: entry.wrong, right: entry.right) {
                issues.append(.typoInRight)
            }
            if isUnrelatedCrossScript(wrong: entry.wrong, right: entry.right) {
                issues.append(.unrelatedCrossScript)
            }
            if entry.contextBefore == nil {
                if isRealRussian(entry.wrong), !looksLikeProperNameFix(entry), !isSpacingFix(entry) {
                    issues.append(.realWord)
                } else if isRealEnglish(entry.wrong), !isSpacingFix(entry),
                          !isSameSoundTransliteration(wrong: entry.wrong, right: entry.right),
                          !isHomophoneBrandFix(wrong: entry.wrong, right: entry.right) {
                    issues.append(.realWord)
                }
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
        // Склейка нескольких слов в одно название: «купи пола» → «Купипола».
        if wrong.contains(" "), !right.contains(" "),
           right.first?.isUppercase == true,
           phoneticMatch(wrong: wrong, right: right, maxRatio: 0.55) {
            return true
        }
        // Две заглавные подряд — аббревиатура (ПЭК, ФБС, DBS, ROI), но звучание должно
        // быть близким, иначе «подскажите → MED» тоже пролезает как аббревиатура.
        var uppercaseRun = 0
        var hasAbbrev = false
        for ch in right where ch.isLetter {
            uppercaseRun = ch.isUppercase ? uppercaseRun + 1 : 0
            if uppercaseRun >= 2 { hasAbbrev = true; break }
        }
        if hasAbbrev, phoneticMatch(wrong: wrong, right: right, maxRatio: 0.55) {
            return true
        }
        // Латиница в замене — название сервиса или термин («опус» → «opus», «рут» → «root»),
        // тоже только при фонетической близости (отсекает «роутер» → «rou» и чужие слова).
        if right.contains(where: { $0.isASCII && $0.isLetter }),
           phoneticMatch(wrong: wrong, right: right, maxRatio: 0.55) {
            return true
        }
        return false
    }

    /// В левой части есть знаки препинания (запятая, точка, вопрос, слэш, тире), которые
    /// `Tokenizer` относит к `.other`. `CorrectionApplier` выбрасывает их из шаблона и
    /// разрешает между словами только пробелы — такое правило никогда не сработает.
    static func hasUnmatchablePunctuation(inWrong wrong: String) -> Bool {
        let trimmed = wrong.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return Tokenizer.tokenize(trimmed).contains { tok in
            !tok.isWord && !tok.text.allSatisfy(\.isWhitespace)
        }
    }

    /// Очевидная опечатка или обрубок слова в правой части:
    ///   • сбой Shift внутри кириллического слова («аВссистент»);
    ///   • несловарное русское слово, являющееся перестановкой букв словарного («конетнт» → «контент»);
    ///   • короткий обрубок левой части («будет ии» → «буде», «роутер» → «rou»).
    static func hasLikelyTypoInRight(wrong: String, right: String) -> Bool {
        let wTrim = wrong.trimmingCharacters(in: .whitespacesAndNewlines)
        let rTrim = right.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wTrim.isEmpty, !rTrim.isEmpty else { return false }

        let checker = NSSpellChecker.shared
        let rTokens = rTrim.split(whereSeparator: \.isWhitespace).map(String.init)
        let wTokens = wTrim.split(whereSeparator: \.isWhitespace).map(String.init)

        // Обрубок при правке на лету: было ≥2 слов или длинное слово, стало 1 короткое
        // слово (≤4 букв), которое совпадает с префиксом первого слова (или его транслита),
        // но не является аббревиатурой в верхнем регистре («будет ии → буде», «роутер → rou»).
        if rTokens.count == 1, let only = rTokens.first {
            let rLetters = only.filter(\.isLetter)
            let isUpperAbbrev = rLetters.count >= 2 && rLetters.allSatisfy(\.isUppercase)
            if !isUpperAbbrev, rLetters.count <= 4 {
                let wFirst = (wTokens.first ?? "").filter(\.isLetter).lowercased()
                let rLow = rLetters.lowercased()
                if wTokens.count >= 2, wFirst.count > rLow.count, wFirst.hasPrefix(rLow) {
                    return true
                }
                if rLow.allSatisfy({ $0.isASCII }), wFirst.allSatisfy({ $0.isCyrillic }),
                   wFirst.count >= 5, rLow.count <= 3 {
                    let wKey = phoneticKey(wFirst), rKey = phoneticKey(rLow)
                    if wKey.count >= rKey.count + 2, wKey.hasPrefix(rKey) {
                        return true
                    }
                }
            }
        }

        for tok in rTokens {
            for part in tok.split(separator: "-") {
                let letters = Array(part.filter(\.isLetter))
                guard letters.count >= 4, letters.allSatisfy(\.isCyrillic) else { continue }
                // Строчная буква, а сразу за ней заглавная в том же кириллическом корне («аВссистент»).
                for i in 1..<letters.count where letters[i - 1].isLowercase && letters[i].isUppercase {
                    return true
                }
                // Строчное кириллическое слово вне словаря, полученное перестановкой двух
                // соседних букв словарного слова («конетнт» → «контент»).
                if letters.count >= 5, letters.allSatisfy(\.isLowercase) {
                    let word = String(letters)
                    let range = checker.checkSpelling(of: word, startingAt: 0, language: "ru",
                                                      wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
                    if range.location != NSNotFound {
                        let nsLen = (word as NSString).length
                        let guesses = checker.guesses(forWordRange: NSRange(location: 0, length: nsLen),
                                                      in: word, language: "ru", inSpellDocumentWithTag: 0) ?? []
                        if guesses.contains(where: { isAdjacentTransposition(letters, Array($0.lowercased().filter(\.isLetter))) }) {
                            return true
                        }
                    }
                }
            }
        }
        return false
    }

    /// Два слова одинаковой длины отличаются ровно одной перестановкой соседних букв.
    private static func isAdjacentTransposition(_ a: [Character], _ b: [Character]) -> Bool {
        guard a.count == b.count, a.count >= 5 else { return false }
        var diffs: [Int] = []
        for i in 0..<a.count where a[i] != b[i] {
            diffs.append(i)
            if diffs.count > 2 { return false }
        }
        guard diffs.count == 2, diffs[1] == diffs[0] + 1 else { return false }
        let i = diffs[0]
        return a[i] == b[i + 1] && a[i + 1] == b[i]
    }

    /// Разные алфавиты слева и справа, но слова совсем не похожи по звучанию
    /// («doom → здание», «opus → антропик», «моём google-аккаунте → Ozon'»).
    static func isUnrelatedCrossScript(wrong: String, right: String) -> Bool {
        let wCyr = wrong.contains(where: \.isCyrillic)
        let wLat = wrong.contains(where: { $0.isASCII && $0.isLetter })
        let rCyr = right.contains(where: \.isCyrillic)
        let rLat = right.contains(where: { $0.isASCII && $0.isLetter })
        let crossScript = (wCyr && !wLat && rLat && !rCyr)
            || (wLat && !wCyr && rCyr && !rLat)
            || ((wCyr && wLat) && (rLat != wLat || rCyr != wCyr))
        guard crossScript else { return false }
        // Намеренное сокращение многословного термина до первых букв («fall filment → фф»).
        if isInitialsAbbreviation(phrase: wrong, abbrev: right) { return false }
        return !phoneticMatch(wrong: wrong, right: right, maxRatio: 0.55)
    }

    private static func isInitialsAbbreviation(phrase: String, abbrev: String) -> Bool {
        let words = phrase.split(whereSeparator: \.isWhitespace)
        let abbrLetters = Array(abbrev.filter(\.isLetter))
        guard words.count >= 2, abbrLetters.count == words.count else { return false }
        let wInit = words.compactMap { $0.first.map { phoneticKey(String($0)) } }
        let aInit = abbrLetters.map { phoneticKey(String($0)) }
        return wInit == aInit
    }

    /// Редкое словарное английское слово («makos», «aroid»), которое по буквам/звукам 1-в-1
    /// совпадает с названием бренда с заглавной буквой («macOS», «Aroy-d»), в отличие от
    /// «cloud → Claude» или «deploy → release».
    static func isHomophoneBrandFix(wrong: String, right: String) -> Bool {
        guard right.contains(where: \.isUppercase),
              right.allSatisfy({ $0.isASCII }) else { return false }
        return phoneticKey(wrong) == phoneticKey(right)
    }

    /// Левая часть на английском, правая — то же самое слово кириллицей («landing → лендинг»).
    static func isSameSoundTransliteration(wrong: String, right: String) -> Bool {
        let wLat = wrong.contains(where: { $0.isASCII && $0.isLetter }) && !wrong.contains(where: \.isCyrillic)
        let rCyr = right.contains(where: \.isCyrillic) && !right.contains(where: { $0.isASCII && $0.isLetter })
        guard wLat, rCyr, !hasLikelyTypoInRight(wrong: wrong, right: right) else { return false }
        return phoneticMatch(wrong: wrong, right: right, maxRatio: 0.4)
    }

    /// Фонетическая близость между кириллицей и латиницей (или аббревиатурой).
    static func phoneticMatch(wrong: String, right: String, maxRatio: Double = 0.5) -> Bool {
        let ka = phoneticKey(wrong)
        let kb = phoneticKey(right)
        guard !ka.isEmpty, !kb.isEmpty else { return false }
        let maxLen = max(ka.count, kb.count)
        if Double(ka.levenshteinDistance(to: kb)) / Double(maxLen) <= maxRatio {
            return true
        }
        // Аббревиатуры без гласных в латинской записи («jpg ↔ чпек», «dsh ↔ дис», «xml ↔ икс эмэль», «mcp ↔ эмсипи»).
        let vowels: Set<Character> = ["a", "i", "u"]
        let aVowels = ka.filter { vowels.contains($0) }.count
        let bVowels = kb.filter { vowels.contains($0) }.count
        if min(aVowels, bVowels) <= 1 {
            let ca = String(ka.filter { !vowels.contains($0) })
            let cb = String(kb.filter { !vowels.contains($0) })
            let cMax = max(ca.count, cb.count)
            if cMax >= 2, Double(ca.levenshteinDistance(to: cb)) / Double(cMax) <= 0.35 {
                return true
            }
        }
        return false
    }

    /// Единый грубый ключ звучания для русских и английских слов: сводит оба алфавита,
    /// парные звонкие/глухие согласные и безударные гласные к общему виду.
    static func phoneticKey(_ text: String) -> String {
        var s = text.lowercased()
            .replacingOccurrences(of: "ё", with: "е")
            .replacingOccurrences(of: "+", with: " plus ")
        // Названия латинских букв словами («икс эмэль» → «xml», «веб-пи» → «webp»).
        let spokenLetters: [(String, String)] = [
            ("икс", "ks"), ("эмэль", "ml"), ("эль", "l"), ("эм", "m"), ("эн", "n"),
            ("эс", "s"), ("эф", "f"), ("эйч", "h"), ("джи", "j"), ("си", "s"),
            ("би", "b"), ("пи", "p"), ("ди", "d"), ("ти", "t"), ("ви", "v"), ("кей", "k"),
        ]
        for part in s.split(whereSeparator: { $0.isWhitespace || $0 == "-" }) {
            let w = String(part)
            if let hit = spokenLetters.first(where: { $0.0 == w }) {
                s = s.replacingOccurrences(of: w, with: hit.1)
            }
        }
        for (from, to) in [
            ("shch", "s"), ("sch", "s"), ("sh", "s"), ("ch", "s"), ("zh", "s"),
            ("tion", "sn"), ("sion", "sn"), ("th", "t"), ("ph", "f"), ("wh", "f"),
            ("ck", "k"), ("qu", "kf"), ("ee", "i"), ("ea", "i"), ("ie", "i"),
            ("ay", "i"), ("ey", "i"), ("oo", "u"), ("ou", "u"), ("au", "a"), ("aw", "a"),
            ("ce", "si"), ("ci", "si"), ("cy", "si"),
            ("ge", "si"), ("gi", "si"), ("gy", "si"),
        ] {
            s = s.replacingOccurrences(of: from, with: to)
        }
        // Немая «e» в конце английских слов («Claude Code» → «claud cod»).
        let words = s.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { token -> String in
            var t = String(token)
            if t.count > 3, t.allSatisfy({ $0.isASCII }), t.hasSuffix("e") { t.removeLast() }
            return t
        }
        let joined = words.joined()

        var mapped = ""
        for ch in joined {
            let piece: String
            switch ch {
            case "а", "о", "ы", "я", "a", "o": piece = "a"
            case "и", "е", "э", "й", "e", "i", "y": piece = "i"
            case "у", "ю", "u": piece = "u"
            case "б", "п", "b", "p": piece = "p"
            case "в", "ф", "v", "f", "w": piece = "f"
            case "г", "к", "х", "g", "k", "q", "h", "c": piece = "k"
            case "д", "т", "d", "t": piece = "t"
            case "з", "с", "ц", "ж", "ш", "щ", "ч", "z", "s", "j": piece = "s"
            case "x": piece = "ks"
            case "л", "l": piece = "l"
            case "м", "m": piece = "m"
            case "н", "n": piece = "n"
            case "р", "r": piece = "r"
            case _ where ch.isNumber: piece = String(ch)
            default: piece = ""
            }
            for p in piece where mapped.last != p {
                mapped.append(p)
            }
        }
        return mapped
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
        isSpacingFix(wrong: entry.wrong, right: entry.right)
    }

    static func isSpacingFix(wrong: String, right: String) -> Bool {
        let squash = { (s: String) in s.lowercased().filter { $0.isLetter || $0.isNumber } }
        return squash(wrong) == squash(right)
    }

    private static func normalized(_ s: String) -> String {
        s.lowercased().trimmingCharacters(in: .whitespaces)
    }

    /// Все слова фразы — обычные английские слова из системного словаря (от 4 букв,
    /// чтобы не трогать короткие ослышки русских аббревиатур вроде «osn → УСН», «upd → УПД»).
    static func isRealEnglish(_ phrase: String) -> Bool {
        let checker = NSSpellChecker.shared
        var words: [String] = []
        for token in phrase.split(separator: " ") {
            if token.contains(where: \.isNumber) { return false }
            let parts = token.split(separator: "-").map { String($0.filter(\.isLetter)) }.filter { !$0.isEmpty }
            if parts.count != 1 { return false }
            words += parts
        }
        guard !words.isEmpty else { return false }
        for word in words {
            guard word.count >= 4, word.allSatisfy({ $0.isASCII && $0.isLetter }) else { return false }
            let r = checker.checkSpelling(of: word, startingAt: 0, language: "en",
                                          wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
            if r.location != NSNotFound { return false }
        }
        return true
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
