import Foundation

struct AppliedSubstitution: Hashable {
    var entryId: Int64? = nil
    let wrong: String         // lowercased original phrase
    let right: String         // dictionary's stored "right" string
    let output: String        // что вставлено: `right`, при смене падежа — с окончанием сказанного
    let context: String?
    let positionInOutput: Int
    let fuzzy: Bool           // true if this match wasn't exact, only fuzzy
}

struct ApplyResult {
    let text: String
    let substitutions: [AppliedSubstitution]
}

final class CorrectionApplier {
    static let shared = CorrectionApplier()
    private let store = CorrectionStore.shared
    private let settings = AppSettings.shared

    private struct PreparedEntry {
        let entry: CorrectionEntry
        let wrongWords: [String]      // lowercased word tokens of `wrong`
        let normalizedWrong: String   // normalized full phrase, for fuzzy compare
        let contextWord: String?      // normalized preceding word if rule is context-bound
    }

    private let cacheLock = NSLock()
    private var cachedRevision: UInt64 = 0
    private var cachedMinConfirmed: Int = -1
    private var cachedPrepared: [PreparedEntry] = []

    private func preparedEntries(minConfirmed: Int) -> [PreparedEntry] {
        let rev = store.revision
        cacheLock.lock()
        if rev == cachedRevision && minConfirmed == cachedMinConfirmed {
            let hit = cachedPrepared
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        let entries = store.allOrdered()
        let built: [PreparedEntry] = entries.compactMap { entry in
            guard shouldApply(entry, minConfirmed: minConfirmed) else { return nil }
            // Правила с пунктуацией внутри левой части («наля, моду») не имеют шансов
            // совпасть и только зря перебираются на каждом токене.
            guard !DictionaryAudit.hasUnmatchablePunctuation(inWrong: entry.wrong) else { return nil }
            let words = Tokenizer.tokenize(entry.wrong)
                .filter { $0.isWord }
                .map { $0.text.lowercased() }
            guard !words.isEmpty else { return nil }
            let normalized = words.joined(separator: " ").normalizedForFuzzy()
            let rawCtx = entry.contextBefore?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let ctx = rawCtx.isEmpty ? nil : rawCtx.normalizedForFuzzy()
            return PreparedEntry(entry: entry, wrongWords: words, normalizedWrong: normalized, contextWord: ctx)
        }
        .sorted { (a, b) -> Bool in
            if a.wrongWords.count != b.wrongWords.count {
                return a.wrongWords.count > b.wrongWords.count
            }
            if (a.contextWord != nil) != (b.contextWord != nil) {
                return a.contextWord != nil
            }
            return a.entry.netScore > b.entry.netScore
        }

        cacheLock.lock()
        cachedRevision = rev
        cachedMinConfirmed = minConfirmed
        cachedPrepared = built
        cacheLock.unlock()
        return built
    }

    /// Apply learned corrections. For each input position we try the longest matching dictionary
    /// entry first; if no entry matches exactly AND fuzzy matching is on, we also try fuzzy
    /// matches (Levenshtein on normalized form, within threshold).
    func apply(to raw: String, fuzzy fuzzyOverride: Bool? = nil, inflect: Bool = true) -> ApplyResult {
        let minConfirmed = settings.minConfirmedToApply
        let prepared = preparedEntries(minConfirmed: minConfirmed)
        guard !prepared.isEmpty else {
            return ApplyResult(text: raw, substitutions: [])
        }
        let tokens = Tokenizer.tokenize(raw)
        let fuzzyOn = fuzzyOverride ?? settings.fuzzyMatching
        let fuzzyThreshold = settings.fuzzyThreshold

        var outTokens: [Token] = []
        var subs: [AppliedSubstitution] = []
        var i = 0

        outer: while i < tokens.count {
            let tok = tokens[i]

            if !tok.isWord {
                outTokens.append(tok)
                i += 1
                continue
            }

            // First pass: exact phrase match.
            for prep in prepared {
                guard Self.contextMatches(prep.contextWord, before: i, in: tokens) else { continue }
                if let endIdx = matchExact(prep.wrongWords, startingAt: i, in: tokens) {
                    appendSub(prep: prep, fuzzy: false, original: tok.text, into: &outTokens, subs: &subs)
                    i = endIdx
                    continue outer
                }
            }

            // Второй проход: то же слово в другом падеже — правило «серимханов →
            // Селимханов» на «Серимханова» даёт «Селимханова», а не «Селимханов».
            // До нечёткого: оно поймало бы такое слово целиком и съело окончание.
            if inflect {
                for prep in prepared where prep.wrongWords.count == 1 {
                    guard Self.contextMatches(prep.contextWord, before: i, in: tokens) else { continue }
                    if let word = Self.inflected(tok.text, wrong: prep.wrongWords[0], right: prep.entry.right,
                                                 threshold: fuzzyOn ? fuzzyThreshold : 0) {
                        appendSub(prep: prep, output: word, fuzzy: true, original: tok.text, into: &outTokens, subs: &subs)
                        i += 1
                        continue outer
                    }
                }
            }

            // Third pass: fuzzy phrase match (Levenshtein on normalized input vs entry).
            if fuzzyOn {
                for prep in prepared {
                    guard Self.contextMatches(prep.contextWord, before: i, in: tokens) else { continue }
                    if let endIdx = matchFuzzy(prep, startingAt: i, in: tokens, threshold: fuzzyThreshold) {
                        // Движок уже написал исправление в другом падеже («Селимханову»):
                        // нечёткое совпадение с ослышкой не повод срезать окончание.
                        if inflect, prep.wrongWords.count == 1, Self.isForm(tok.text, of: prep.entry.right) {
                            outTokens.append(tok)
                            i += 1
                            continue outer
                        }
                        appendSub(prep: prep, fuzzy: true, original: tok.text, into: &outTokens, subs: &subs)
                        i = endIdx
                        continue outer
                    }
                }
            }

            outTokens.append(tok)
            i += 1
        }

        return ApplyResult(text: Tokenizer.join(outTokens), substitutions: subs)
    }

    /// Проверяет, что непосредственно перед позицией `index` в том же предложении стоит
    /// слово `expected` (если у правила задан `contextBefore`).
    private static func contextMatches(_ expected: String?, before index: Int, in tokens: [Token]) -> Bool {
        guard let expected else { return true }
        var j = index - 1
        while j >= 0 {
            if tokens[j].isWord {
                return tokens[j].text.normalizedForFuzzy() == expected
            }
            if tokens[j].text.contains(where: { ".!?…\n".contains($0) }) {
                return false
            }
            j -= 1
        }
        return false
    }

    private func appendSub(prep: PreparedEntry, output: String? = nil, fuzzy: Bool, original: String,
                           into outTokens: inout [Token], subs: inout [AppliedSubstitution]) {
        var text = output ?? prep.entry.right
        // Начало предложения: исправление строчными («лендинг») получает заглавную, как
        // сказанное слово («Лэннинг»). Написания со своими заглавными (iPhone, macOS) не трогаем.
        if let first = original.first, first.isUppercase,
           text.first?.isLowercase == true, !text.contains(where: \.isUppercase),
           Self.atSentenceStart(outTokens) {
            text = text.prefix(1).uppercased() + text.dropFirst()
        }
        outTokens.append(Token(kind: .word, text: text))
        subs.append(AppliedSubstitution(
            entryId: prep.entry.id,
            wrong: prep.entry.wrong.lowercased(),
            right: prep.entry.right,
            output: text,
            context: prep.entry.contextBefore,
            positionInOutput: outTokens.count - 1,
            fuzzy: fuzzy
        ))
    }

    /// Перед вставкой ничего нет или последний непробельный кусок кончается на . ! ? …
    static func atSentenceStart(_ tokens: [Token]) -> Bool {
        for t in tokens.reversed() {
            let trimmed = t.text.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if t.isWord { return false }
            if trimmed.contains("\n") { return true }
            guard let last = trimmed.last(where: { !"\"«»“”'()".contains($0) }) else { continue }
            return ".!?…".contains(last)
        }
        return true
    }

    // MARK: - Match strategies

    /// Exact case-insensitive token-by-token match. Between the phrase's words only
    /// WHITESPACE is allowed: punctuation is a boundary — matching across it used to
    /// swallow the separator («…клод. Код упал» → «…Claude Code упал», точка исчезала),
    /// склеивая предложения.
    private func matchExact(_ pattern: [String], startingAt start: Int, in tokens: [Token]) -> Int? {
        var ti = start
        var pi = 0
        while pi < pattern.count {
            while ti < tokens.count && !tokens[ti].isWord {
                guard tokens[ti].text.allSatisfy({ $0.isWhitespace }) else { return nil }
                ti += 1
            }
            if ti >= tokens.count { return nil }
            if tokens[ti].text.lowercased() != pattern[pi] { return nil }
            ti += 1
            pi += 1
        }
        return ti
    }

    /// Fuzzy match: collect next N word tokens (where N = entry.wrongWords.count) from input,
    /// normalize, Levenshtein-compare to entry's normalized form. Match if ratio ≤ threshold.
    /// Same boundary rule as matchExact: punctuation inside the window breaks the phrase.
    private func matchFuzzy(_ prep: PreparedEntry, startingAt start: Int, in tokens: [Token], threshold: Double) -> Int? {
        var collected: [String] = []
        var ti = start
        while collected.count < prep.wrongWords.count && ti < tokens.count {
            if tokens[ti].isWord {
                collected.append(tokens[ti].text)
            } else if !tokens[ti].text.allSatisfy({ $0.isWhitespace }) {
                return nil
            }
            ti += 1
        }
        if collected.count < prep.wrongWords.count { return nil }

        let inputPhrase = collected.joined(separator: " ").normalizedForFuzzy()
        let dictPhrase = prep.normalizedWrong

        // Short phrases under 4 chars are too dangerous for fuzzy (one char = huge ratio).
        if inputPhrase.count < 4 || dictPhrase.count < 4 { return nil }

        // Quick reject: if lengths differ by more than threshold × longest, can't match.
        let maxLen = max(inputPhrase.count, dictPhrase.count)
        let maxAllowed = Int((Double(maxLen) * threshold).rounded())
        if abs(inputPhrase.count - dictPhrase.count) > maxAllowed { return nil }

        let dist = inputPhrase.levenshteinDistance(to: dictPhrase)
        if dist > maxAllowed { return nil }
        // Нечёткое совпадение спасает ослышки, а не обычные слова: иначе правило
        // «клуд → клод» ловило «клуб», а «какое-то → …» — любые «какие-то»/«какой-то».
        if DictionaryAudit.isRealRussian(collected.joined(separator: " ")) { return nil }

        return ti
    }

    // MARK: - Падежи

    /// Окончания существительных, прилагательных и фамилий. Лишние безвредны: подходит
    /// только разбиение, при котором основа сказанного слова совпала с основой правила.
    private static let endings = [
        "а", "я", "у", "ю", "е", "и", "ы", "о", "ь", "й",
        "ой", "ей", "ою", "ею", "ом", "ем", "ём", "ам", "ям", "ах", "ях", "ов", "ев",
        "ами", "ями", "ый", "ий", "ая", "яя", "ое", "ее", "ые", "ие", "ую", "юю",
        "ого", "его", "ому", "ему", "ым", "им", "ых", "их", "ыми", "ими",
    ]

    /// Слово `token` — форма слова правила `wrong → right` с другим окончанием: вернуть
    /// `right` с окончанием `token`. Основы (слово без окончания) сравниваются точно
    /// или в пределах `threshold` (доля длины основы, 0 — только точно). Нет — nil.
    ///
    /// Только кириллица в `right` (латиница и аббревиатуры не склоняются по-русски) и
    /// только не-слова в `token`: «Антона» — настоящее слово, и никакое правило его
    /// не переделывает, даже похожее.
    static func inflected(_ token: String, wrong: String, right: String, threshold: Double) -> String? {
        let input = token.lowercased()
        let rightLower = right.lowercased()
        guard input != wrong, input.count >= 4,
              input.allSatisfy({ $0.isCyrillicLetter || $0 == "-" }),
              rightLower.allSatisfy({ $0.isCyrillicLetter || $0 == "-" }),
              right.contains(where: \.isLowercase) else { return nil }
        // Окончание, общее у ослышки и исправления («дефизоров → диффузоров»: «ов»).
        // Без общего окончания исправление годится как основа, только если кончается
        // на согласную: к «аквадело», «вентсистемы» окончание не приставить
        // («акваделоа»). На «о»/«е» — несклоняемое (Аквадело) или средний род, где
        // ослышка падежа почти не встречается: не трогаем.
        let consonantEnd = rightLower.last.map { !"аеёиоуыэюяйь".contains($0) } ?? false
        let shared = (consonantEnd ? [""] : [])
            + endings.filter { wrong.hasSuffix($0) && rightLower.hasSuffix($0) && $0 != "о" && $0 != "е" }
        let spoken = [""] + endings.filter { input.hasSuffix($0) }
        var best: (distance: Int, shared: String, spoken: String)?
        for e in shared {
            let wrongStem = String(wrong.dropLast(e.count))
            guard wrongStem.count >= 4 else { continue }
            // Без окончания бывает только форма слова на гласную («лямод» от «лямода»);
            // «Селимхан» от «Селимханов» — уже не форма, а обрубок.
            for e2 in spoken where e2 != e && (!e2.isEmpty || ["а", "я"].contains(e)) {
                let stem = String(input.dropLast(e2.count))
                let allowed = Int((Double(wrongStem.count) * threshold).rounded())
                guard abs(stem.count - wrongStem.count) <= allowed else { continue }
                let d = stem.normalizedForFuzzy().levenshteinDistance(to: wrongStem.normalizedForFuzzy())
                guard d <= allowed else { continue }
                if best == nil || d < best!.distance { best = (d, e, e2) }
            }
        }
        guard let best, !DictionaryAudit.isRealRussian(token) else { return nil }
        let result = String(right.dropLast(best.shared.count)) + best.spoken
        // Сказанное уже совпало с исправлением («аквадела» по правилу «аквадилу →
        // акваделу») — это не правка: слово идёт дальше, к нечёткому сравнению.
        return result.lowercased().normalizedForFuzzy() == input.normalizedForFuzzy() ? nil : result
    }

    /// `token` — то же слово, что `right`, в другом падеже: «Селимханову» от
    /// «Селимханов», «картриджам» от «картриджей».
    static func isForm(_ token: String, of right: String) -> Bool {
        let input = token.lowercased().normalizedForFuzzy()
        let r = right.lowercased().normalizedForFuzzy()
        guard input != r, r.allSatisfy({ $0.isCyrillicLetter || $0 == "-" }) else { return false }
        let consonantEnd = r.last.map { !"аеёиоуыэюяйь".contains($0) } ?? false
        let stems = (consonantEnd ? [r] : [])
            + endings.filter { r.hasSuffix($0) && $0 != "о" && $0 != "е" }.map { String(r.dropLast($0.count)) }
        return stems.contains { stem in
            stem.count >= 4 && input.hasPrefix(stem) && endings.contains(String(input.dropFirst(stem.count)))
        }
    }

    private func shouldApply(_ entry: CorrectionEntry, minConfirmed: Int) -> Bool {
        entry.isActive(minConfirmed: minConfirmed)
    }
}

private extension Character {
    var isCyrillicLetter: Bool {
        isLetter && unicodeScalars.allSatisfy { (0x0400...0x04FF).contains($0.value) }
    }
}
