import AppKit
import ApplicationServices

/// Watches the user's edits to the freshly-pasted transcription and learns corrections.
///
/// Strategy: after a paste we read the focused AX field's full value, locate where our
/// pasted text landed inside it (prefix = doc-before-paste, suffix = doc-after-paste),
/// then on every poll tick we re-read the field, strip the same prefix and suffix off
/// the new value, and diff what's left (the "paste region") against the original paste.
/// Everything outside the paste region is ignored — so the user can edit anywhere else
/// in the document and we won't mistake it for a correction.
///
/// Stops on: focus change, empty value, paste region becoming unrecoverable
/// (user edited the prefix/suffix), or 5-minute inactivity.
@MainActor
final class TextChangeWatcher {
    static let shared = TextChangeWatcher()
    private init() {}

    private struct PasteBoundary {
        let prefix: String   // doc contents before our pasted text
        let suffix: String   // doc contents after our pasted text
    }

    private var watchedElement: AXUIElement?
    private var watchedAppPid: pid_t = 0
    private var watchedPlaceholder: String?
    private var originalPasted: String = ""
    private var boundary: PasteBoundary?
    private var boundaryRetries: Int = 0
    private let maxBoundaryRetries = 5
    /// Last "edited paste region" we processed — for change detection.
    private var lastEdited: String = ""
    /// Пары, уже записанные в этой сессии слежения (`wrongLower → (right, context)`).
    /// Если пользователь задумался посреди печати и дописал слово секундой позже,
    /// промежуточная запись заменяется финальной вместо блокировки обновления.
    private var sessionLearned: [String: (right: String, context: String?)] = [:]
    /// Substitutions the dictionary applied to THIS dictation — needed to recognise
    /// a revert (user changed our substitution back) and penalise the entry instead
    /// of learning a reverse pair («code → код»).
    private var appliedSubs: [AppliedSubstitution] = []
    /// Rejections already recorded this session — the cumulative diff re-commits the
    /// same block after every stability window, without this the entry would be
    /// penalised once per commit.
    private var rejectedKeys: Set<String> = []
    /// Set to true on every observed value change. We hold off on learning until the value
    /// has been stable for `stableThresholdPolls` consecutive polls — that way we don't
    /// capture mid-typing intermediate junk like "кодоm" while the user is still editing.
    private var pendingChanges: Bool = false
    private var stablePollCount: Int = 0
    /// Поле очистилось — сообщение отправлено (а не слежение прервано по другой причине).
    private var messageSent = false
    /// Number of consecutive unchanged polls before committing. With pollInterval = 0.3 this
    /// means ~1.2 seconds of inactivity before the diff is captured — enough for the user to
    /// type a multi-letter correction, but not so long it feels sluggish.
    private let stableThresholdPolls: Int = 4
    private var pollTimer: Timer?
    private var inactivityDeadline: Date = .distantPast
    private var workspaceObserver: NSObjectProtocol?

    /// Apps where AX text reads are unreliable — skip watching.
    private let electronDenylist: Set<String> = [
        "com.tinyspeck.slackmacgap",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92",
        "com.hnc.Discord",
        "notion.id",
        "com.figma.Desktop",
        "com.linear",
        "com.github.Electron",
    ]

    /// Опрос раз в 0,3 с (было 1 с): правку, сделанную прямо перед отправкой сообщения,
    /// раньше выбрасывали как недописанную — по журналу 364 таких против 209 выученных.
    /// Теперь при отправке правка засчитывается, если после неё прошло хотя бы 0,3 с.
    private let pollInterval: TimeInterval = 0.3
    private let totalTimeout: TimeInterval = 300

    /// - field: поле, в которое вставка только что подтверждена (TextInserter). У
    ///   Electron-приложений (Claude, VS Code) запрос «где фокус» пуст, но само поле
    ///   найдено и прочитано при вставке — следим за ним напрямую.
    func startWatching(pastedText: String, frontBundleID: String?,
                       appliedSubstitutions: [AppliedSubstitution] = [],
                       field: AXUIElement? = nil) {
        stopWatching()

        if !AppSettings.shared.autoLearnCorrections {
            DebugLog.log("Watcher: auto-learn disabled in settings — skipping")
            return
        }

        if let bundle = frontBundleID, electronDenylist.contains(where: { bundle.hasPrefix($0) }) {
            DebugLog.log("Watcher: skipping \(bundle) (Electron / no AX text values)")
            return
        }

        var element: AXUIElement
        if let field, Self.readValue(from: field) != nil {
            element = field
        } else {
            let systemWide = AXUIElementCreateSystemWide()
            var focused: CFTypeRef?
            guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
                  let focusedRef = focused else {
                DebugLog.log("Watcher: cannot fetch focused element — app doesn't expose AX")
                return
            }
            element = focusedRef as! AXUIElement
        }

        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid != 0 else { return }

        // The systemwide focused element is sometimes a container (AXWindow in Qt apps
        // like Max — ru.oneme.desktop) whose own kAXValueAttribute isn't readable, but
        // a descendant text input does expose it. Walk the AX subtree looking for the
        // first node whose `kAXValueAttribute` is a non-empty string AND ideally has a
        // text-y role. Bail after a small depth/breadth cap so we don't stall on big trees.
        if Self.readValue(from: element) == nil {
            if let descendant = Self.findEditableDescendant(element) {
                DebugLog.log("Watcher: focused element has no value — using descendant with role=\(Self.role(of: descendant) ?? "?")")
                element = descendant
            } else {
                DebugLog.log("Watcher: focused element has no readable kAXValueAttribute and no editable descendant (pid=\(pid))")
                return
            }
        }

        self.watchedElement = element
        self.watchedAppPid = pid
        self.watchedPlaceholder = Self.readPlaceholder(from: element)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.originalPasted = pastedText
        self.boundary = nil
        self.boundaryRetries = 0
        self.lastEdited = pastedText
        self.sessionLearned = [:]
        self.appliedSubs = appliedSubstitutions
        self.rejectedKeys = []
        self.inactivityDeadline = Date().addingTimeInterval(totalTimeout)

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let newPid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            if newPid != self.watchedAppPid {
                DebugLog.log("Watcher: focus moved (pid \(newPid ?? -1) ≠ \(self.watchedAppPid)) — stopping")
                Task { @MainActor in self.stopWatching() }
            }
        }

        pollTimer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        DebugLog.log("Watcher: started polling pid=\(pid), pasted=\"\(pastedText.prefix(60))\"")
    }

    /// Сообщить слежению, что правка «wrong → right» уже внесена через QuickFix:
    /// избавляет от повторной записи и второго тоста через секунду.
    func noteExternalFix(wrong: String, right: String) {
        guard watchedElement != nil else { return }
        sessionLearned[wrong.lowercased()] = (right: right, context: nil)
    }

    func stopWatching() {
        // Flush any pending edit before we tear the session down — but ONLY if the
        // value survived at least one stable poll (~0.3 s idle). Otherwise the user hit
        // Enter / switched apps MID-TYPING, and we'd learn a truncated word
        // («кодом → кодо») — the stability window exists precisely against that.
        if pendingChanges, stablePollCount >= 1, !lastEdited.isEmpty, !originalPasted.isEmpty,
           Self.isStillSameDictation(pasted: originalPasted, edited: lastEdited) {
            DebugLog.log("Watcher: flushing pending diff before stopping")
            learnFromDiff(pasted: originalPasted, edited: lastEdited)
        } else if pendingChanges {
            DebugLog.log("Watcher: dropping mid-typing or unrelated pending diff")
            // Сообщение ушло сразу после правки — полный текст есть уже только в ленте.
            if messageSent, !originalPasted.isEmpty {
                ScreenLearner.shared.learnFromSentMessage(pasted: originalPasted, pid: watchedAppPid,
                                                          appliedSubstitutions: appliedSubs)
            }
        }
        messageSent = false
        pendingChanges = false

        pollTimer?.invalidate(); pollTimer = nil
        if let token = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        workspaceObserver = nil
        watchedElement = nil
        watchedAppPid = 0
        watchedPlaceholder = nil
        originalPasted = ""
        boundary = nil
        boundaryRetries = 0
        lastEdited = ""
        sessionLearned.removeAll()
        appliedSubs = []
        rejectedKeys.removeAll()
        pendingChanges = false
        stablePollCount = 0
    }

    // MARK: - Tick

    /// Известные строки-плейсхолдеры пустых полей ввода (например, Orca отдаёт
    /// плейсхолдер как обычный `AXValue`, когда сообщение отправлено).
    private static let knownPlaceholders: [String] = [
        "спросите о чём угодно, @ или /",
        "спросите о чем угодно, @ или /",
        "написать сообщение...",
        "напишите сообщение...",
    ]

    private func isFieldEmptyOrPlaceholder(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if let ph = watchedPlaceholder, !ph.isEmpty, trimmed == ph { return true }
        let low = trimmed.lowercased()
        return Self.knownPlaceholders.contains(low)
    }

    private func tick() {
        if Date() > inactivityDeadline {
            DebugLog.log("Watcher: 5-min timeout, stopping")
            stopWatching()
            return
        }
        guard let el = watchedElement else { return }
        guard let newText = Self.readValue(from: el) else {
            DebugLog.log("Watcher: AX read returned nil mid-watch — stopping")
            stopWatching()
            return
        }
        // После отправки поле пустое, с одним переносом строки или с текстом плейсхолдера.
        if isFieldEmptyOrPlaceholder(newText) {
            DebugLog.log("Watcher: field empty or placeholder (message sent?), stopping")
            messageSent = true
            stopWatching()
            return
        }

        // Establish the paste boundary on the first tick where our paste is visible.
        if boundary == nil {
            if let b = Self.computeBoundary(fullText: newText, pasted: originalPasted) {
                boundary = b
                DebugLog.log("Watcher: boundary set — prefix=\(b.prefix.count) chars, suffix=\(b.suffix.count) chars")
            } else {
                boundaryRetries += 1
                if boundaryRetries >= maxBoundaryRetries {
                    DebugLog.log("Watcher: pasted text never visible in AX field — giving up")
                    stopWatching()
                }
                return
            }
        }

        guard let boundary else { return }
        guard let edited = Self.extractEditedRegion(from: newText, boundary: boundary) else {
            DebugLog.log("Watcher: paste region lost (user edited prefix/suffix), stopping")
            stopWatching()
            return
        }
        if isFieldEmptyOrPlaceholder(edited) {
            DebugLog.log("Watcher: paste region erased/placeholder, stopping")
            stopWatching()
            return
        }
        // Защита от подмены всего поля (смена вкладки чата со своим черновиком, вставка URL,
        // новое сообщение поверх пустых границ): если это уже совсем другой текст — выходим.
        if !Self.isStillSameDictation(pasted: originalPasted, edited: edited) {
            DebugLog.log("Watcher: текст в поле сменился целиком — прекращаю слежение")
            pendingChanges = false
            stopWatching()
            return
        }
        if edited == lastEdited {
            // No change since last poll. If we're holding a pending edit, count down the
            // stability window — once it's reached, commit the diff.
            if pendingChanges {
                stablePollCount += 1
                if stablePollCount >= stableThresholdPolls {
                    DebugLog.log("Watcher: stable for \(stablePollCount) polls, committing")
                    learnFromDiff(pasted: originalPasted, edited: edited)
                    pendingChanges = false
                    stablePollCount = 0
                }
            }
            return
        }

        // Value just changed — restart the stability window.
        DebugLog.log("Watcher: paste region changed (waiting for stability): \"\(edited.prefix(80))\"")
        lastEdited = edited
        pendingChanges = true
        stablePollCount = 0
        inactivityDeadline = Date().addingTimeInterval(totalTimeout)
    }

    /// Проверяет, что `edited` — это всё ещё правка `pasted`, а не совершенно другой
    /// текст (чужой черновик при переключении чата, вставленная ссылка, новое сообщение).
    static func isStillSameDictation(pasted: String, edited: String) -> Bool {
        let a = ScreenLearner.normalizedWords(pasted)
        let b = ScreenLearner.normalizedWords(edited)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a.count <= 3 {
            // Короткая диктовка (1–3 слова) может быть исправлена целиком, но не в длинный абзац.
            return b.count <= max(6, a.count * 3)
        }
        // Сильное сжатие или разрастание текста (например, вопрос из 10 слов заменили на URL).
        if b.count * 3 < a.count || b.count > a.count * 3 {
            return false
        }
        let common = ScreenLearner.alignedPairs(a, b).count
        let ratio = Double(common) / Double(min(a.count, b.count))
        return ratio >= 0.45
    }

    // MARK: - Diff learning

    struct EditBlock {
        let wrong: String
        let right: String
        let contextBefore: String?
    }

    private func learnFromDiff(pasted: String, edited: String) {
        var learned: [(wrong: String, right: String)] = []
        for block in Self.editBlocksWithContext(pasted: pasted, edited: edited) {
            record(wrong: block.wrong, right: block.right, contextBefore: block.contextBefore, into: &learned)
        }

        if !learned.isEmpty {
            DebugLog.log("Watcher: learned \(learned.count) — \(learned.map { "\($0.wrong)→\($0.right)" }.joined(separator: ", "))")
            HUDManager.shared.showLearned(corrections: learned)
        }
    }

    /// Правки «было → стало» между вставленным и исправленным текстом — по блокам
    /// подряд идущих изменённых слов. Общая для слежения за полем и обучения по снимку
    /// окна (ScreenLearner).
    static func editBlocks(pasted: String, edited: String) -> [(wrong: String, right: String)] {
        editBlocksWithContext(pasted: pasted, edited: edited).map { ($0.wrong, $0.right) }
    }

    static func editBlocksWithContext(pasted: String, edited: String) -> [EditBlock] {
        let oldTokens = Tokenizer.tokenize(pasted)
        let newTokens = Tokenizer.tokenize(edited)
        let ops = DiffEngine.diff(oldTokens, newTokens)

        var blocks: [EditBlock] = []
        var i = 0
        var lastEqualWord: String? = nil
        var sentenceBreakSinceLastWord = true

        while i < ops.count {
            // Skip equal runs, tracking preceding word within the same sentence.
            while i < ops.count {
                if case .equal(let t) = ops[i] {
                    if t.isWord {
                        lastEqualWord = t.text.lowercased()
                        sentenceBreakSinceLastWord = false
                    } else if t.text.contains(where: { ".!?…\n".contains($0) }) {
                        sentenceBreakSinceLastWord = true
                    }
                    i += 1
                } else {
                    break
                }
            }
            if i >= ops.count { break }

            let blockContext: String? = sentenceBreakSinceLastWord ? nil : lastEqualWord

            // Collect a non-equal block, folding non-word equal tokens (spaces) between edits.
            var deletedWords: [String] = []
            var insertedTokens: [Token] = []
            collect: while i < ops.count {
                switch ops[i] {
                case .equal(let t):
                    if t.isWord { break collect }
                    var j = i
                    var filler: [Token] = []
                    while j < ops.count {
                        if case .equal(let tj) = ops[j] {
                            if tj.isWord { break }
                            filler.append(tj)
                            j += 1
                        } else { break }
                    }
                    if j >= ops.count { break collect }
                    if case .equal = ops[j] { break collect }
                    // Разделитель предложений разрывает блок правок.
                    if filler.contains(where: { $0.text.contains(where: { ".!?…\n".contains($0) }) }) {
                        break collect
                    }
                    for f in filler { insertedTokens.append(f) }
                    i = j
                case .delete(let t):
                    if t.isWord { deletedWords.append(t.text) }
                    i += 1
                case .insert(let t):
                    insertedTokens.append(t)
                    i += 1
                case .replace(let oldT, let newT):
                    if oldT.isWord {
                        // DiffEngine.collapseToReplace уже мог склеить фразу в один токен.
                        deletedWords.append(contentsOf: oldT.text.split(whereSeparator: \.isWhitespace).map(String.init))
                    }
                    insertedTokens.append(newT)
                    i += 1
                }
            }

            if deletedWords.isEmpty || insertedTokens.isEmpty { continue }

            let insertedString = Self.collapseSpaces(insertedTokens.map { $0.text }.joined())
            if insertedString.isEmpty { continue }

            let trimmed = Self.stripInflectionEdges(deletedWords: deletedWords,
                                                    insertedString: insertedString,
                                                    precedingWord: blockContext)
            guard !trimmed.wrong.isEmpty, !trimmed.right.isEmpty else { continue }
            blocks.append(trimmed)

            // После изменённого блока последним словом предложения становится его правый край.
            if let tail = trimmed.right.split(whereSeparator: \.isWhitespace).last {
                lastEqualWord = String(tail).lowercased()
                sentenceBreakSinceLastWord = false
            }
        }
        return blocks
    }

    /// Отрезает с краёв многословного блока обычные русские слова, у которых изменилось
    /// только окончание согласования («привязана Саларева → привязано Саларьево» →
    /// «Саларева → Саларьево», контекст: «привязана»).
    private static func stripInflectionEdges(deletedWords: [String],
                                             insertedString: String,
                                             precedingWord: String?) -> EditBlock {
        var wWords = deletedWords
        var rWords = insertedString.split(whereSeparator: \.isWhitespace).map(String.init)
        var ctx = precedingWord

        while wWords.count >= 2, rWords.count >= 2,
              isPureRussianInflectionPair(wWords[0], rWords[0]) {
            ctx = rWords[0].lowercased()
            wWords.removeFirst()
            rWords.removeFirst()
        }
        while wWords.count >= 2, rWords.count >= 2,
              let wl = wWords.last, let rl = rWords.last,
              isPureRussianInflectionPair(wl, rl) {
            wWords.removeLast()
            rWords.removeLast()
        }
        return EditBlock(wrong: wWords.joined(separator: " "),
                         right: rWords.joined(separator: " "),
                         contextBefore: ctx)
    }

    /// Два разных настоящих русских слова с общей основой (≥3 букв), отличающиеся лишь
    /// окончанием («привязана» / «привязано», «выбрана» / «выбрано»).
    private static func isPureRussianInflectionPair(_ a: String, _ b: String) -> Bool {
        let al = a.lowercased().replacingOccurrences(of: "ё", with: "е")
        let bl = b.lowercased().replacingOccurrences(of: "ё", with: "е")
        guard al != bl, al.count >= 4, bl.count >= 4,
              DictionaryAudit.isRealRussian(al), DictionaryAudit.isRealRussian(bl) else {
            return false
        }
        let common = al.commonPrefix(with: bl).count
        let maxLen = max(al.count, bl.count)
        return common >= max(3, maxLen - 3) && al.levenshteinDistance(to: bl) <= 2
    }

    private func record(wrong: String, right: String, contextBefore: String?,
                        into learned: inout [(wrong: String, right: String)]) {
        // Пользователь стёр/заменил то, что подставил СЛОВАРЬ (wrong == right одной из
        // применённых замен) → это откат автозамены. Штрафуем исходную запись; обратную
        // пару («code → код») НЕ учим — иначе в словаре заводятся противоборствующие
        // записи, а плохая исходная продолжает жить.
        if let sub = appliedSubs.first(where: { $0.output.lowercased() == wrong.lowercased() }) {
            let rejKey = sub.wrong.lowercased() + "→" + sub.right.lowercased()
            if !rejectedKeys.contains(rejKey) {
                CorrectionStore.shared.recordRejection(wrong: sub.wrong, right: sub.right, contextBefore: sub.context)
                rejectedKeys.insert(rejKey)
                DebugLog.log("Watcher: auto-substitution reverted — penalised \(sub.wrong)→\(sub.right)")
            }
            if right.normalizedForFuzzy() == sub.wrong.normalizedForFuzzy() { return }
            recordPlain(wrong: sub.wrong, right: right, contextBefore: sub.context ?? contextBefore, into: &learned)
            return
        }
        recordPlain(wrong: wrong, right: right, contextBefore: contextBefore, into: &learned)
    }

    private func recordPlain(wrong: String, right: String, contextBefore: String?,
                             into learned: inout [(wrong: String, right: String)]) {
        let storedContext = Self.effectiveContext(wrong: wrong, right: right, candidateContext: contextBefore)
        guard isLearnable(wrong: wrong, right: right, contextBefore: storedContext) else { return }
        let key = wrong.lowercased()
        if let prev = sessionLearned[key] {
            if prev.right == right && prev.context == storedContext { return }
            // Пользователь дописал или поправил то же слово в этой же сессии — убираем
            // промежуточный вариант («роутер → rou») и сохраняем финальный.
            CorrectionStore.shared.removeLearned(wrong: key, right: prev.right)
            DebugLog.log("Watcher: updating in-session edit «\(key)»: «\(prev.right)» → «\(right)»")
        }
        CorrectionStore.shared.recordConfirmation(wrong: key, right: right, contextBefore: storedContext)
        learned.append((wrong: wrong, right: right))
        sessionLearned[key] = (right: right, context: storedContext)
    }

    /// Короткие буквенно-цифровые индексы («m4 → AM4», «s3», «v4») глобально опасны —
    /// привязываем их к предыдущему содержательному слову («giga + m4 → AM4»).
    private static func requiresContext(wrong: String, right: String) -> Bool {
        let w = wrong.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !w.contains(" "), w.count <= 3 else { return false }
        let hasDigit = w.contains(where: \.isNumber)
        let hasAsciiLetter = w.contains(where: { $0.isASCII && $0.isLetter })
        return hasDigit && hasAsciiLetter
    }

    private static func effectiveContext(wrong: String, right: String, candidateContext: String?) -> String? {
        guard requiresContext(wrong: wrong, right: right) else { return nil }
        guard let ctx = candidateContext?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              ctx.count >= 2, !stopWords.contains(ctx.replacingOccurrences(of: "ё", with: "е")) else {
            return nil
        }
        return ctx
    }

    /// Частые служебные слова. Одиночную замену такого слова («в»→«на», «и»→«а»)
    /// почти никогда не стоит учить — это либо смысловая правка, либо случайность.
    private static let stopWords: Set<String> = [
        "и", "в", "во", "не", "что", "он", "на", "я", "с", "со", "как", "а", "то", "все",
        "она", "так", "его", "но", "да", "ты", "к", "у", "же", "вы", "за", "бы", "по",
        "только", "ее", "мне", "было", "вот", "от", "меня", "о", "из", "ему", "теперь",
        "или", "ни", "об", "до", "вас", "нас", "это", "для", "ли",
        "the", "a", "an", "of", "to", "in", "is", "it", "and", "or", "for",
    ]

    /// D — «умный фильтр захвата»: учим пару только если она похожа на ошибку
    /// РАСПОЗНАВАНИЯ, а не на смысловую правку пользователя.
    /// internal ради отладочного прогона `VoiceVoice --learn-test`.
    func isLearnable(wrong: String, right: String, contextBefore: String? = nil) -> Bool {
        let w = wrong.trimmingCharacters(in: .whitespacesAndNewlines)
        let r = right.trimmingCharacters(in: .whitespacesAndNewlines)
        if w.isEmpty || r.isEmpty { return false }
        if w.count < 2 || r.count < 2 { return false }
        if w.lowercased() == r.lowercased() { return false }

        // Знак препинания в левой части делает правило невыполнимым в CorrectionApplier,
        // а на конце правой — вставляет мусорную пунктуацию в середину будущих фраз.
        if DictionaryAudit.hasUnmatchablePunctuation(inWrong: w) { return false }
        if let last = r.last, ".,;:!?-–—'\"".contains(last) { return false }

        // Короткие индексы вида «m4 → AM4» без предыдущего слова ломают любые «M4».
        if Self.requiresContext(wrong: w, right: r), contextBefore == nil {
            DebugLog.log("Watcher: не учим «\(w)» → «\(r)» без слова-контекста")
            return false
        }

        // Опечатка или недописанный обрубок в правой части («Content → конетнт», «роутер → rou»).
        if DictionaryAudit.hasLikelyTypoInRight(wrong: w, right: r) {
            DebugLog.log("Watcher: не учим «\(w)» → «\(r)» — похоже на опечатку или обрубок справа")
            return false
        }

        // Длинные куски — почти всегда смысловой перефраз, а не ослышка.
        let wParts = w.split(whereSeparator: { $0.isWhitespace })
        let rParts = r.split(whereSeparator: { $0.isWhitespace })
        let wWords = wParts.count
        let rWords = rParts.count
        if wWords > 4 || rWords > 4 { return false }
        if w.count > 40 || r.count > 40 { return false }
        if abs(wWords - rWords) > 1 { return false }

        // Висячий однобуквенный предлог/союз на конце правой части («ВБС → ВБ с», «тонку → тонкая и») —
        // предлог относился к следующему слову конкретной фразы, а не к самому термину.
        if rWords >= 2, let tail = rParts.last, tail.count == 1, tail.first?.isLetter == true,
           tail.first?.isLowercase == true {
            DebugLog.log("Watcher: не учим «\(w)» → «\(r)» — висячий предлог/союз на конце")
            return false
        }

        // Одиночное стоп-слово слева — отсекаем («в»→«на»).
        if wWords == 1, Self.stopWords.contains(w.lowercased().replacingOccurrences(of: "ё", with: "е")) {
            return false
        }

        // Замена обычного русского или английского слова без контекста портит будущие фразы.
        if contextBefore == nil {
            if DictionaryAudit.isRealRussian(w),
               !DictionaryAudit.looksLikeProperNameFix(wrong: w, right: r),
               !DictionaryAudit.isSpacingFix(wrong: w, right: r) {
                DebugLog.log("Watcher: не учим «\(w)» → «\(r)» — «\(w)» обычное русское слово")
                return false
            }
            if DictionaryAudit.isRealEnglish(w),
               !DictionaryAudit.isSpacingFix(wrong: w, right: r),
               !DictionaryAudit.isSameSoundTransliteration(wrong: w, right: r) {
                DebugLog.log("Watcher: не учим «\(w)» → «\(r)» — «\(w)» обычное английское слово")
                return false
            }
        }

        // Главный фильтр: похоже ли это на ошибку распознавания.
        return looksLikeRecognitionFix(w, r, wWords: wWords, rWords: rWords)
    }

    /// Эвристика «это ошибка распознавания, а не перефраз»:
    ///  • кросс-скрипт («клод код»→«Claude Code», «чпек»→«jpg») — требуем фонетическую близость;
    ///  • один скрипт — требуем близость по написанию (при склейке/расклейке слов — строже,
    ///    чтобы отсечь оговорки речи вроде «влази делал»→«влазил»).
    private func looksLikeRecognitionFix(_ w: String, _ r: String, wWords: Int, rWords: Int) -> Bool {
        let wl = w.lowercased().replacingOccurrences(of: "ё", with: "е")
        let rl = r.lowercased().replacingOccurrences(of: "ё", with: "е")
        let wCyr = Self.hasCyrillic(wl), rCyr = Self.hasCyrillic(rl)
        let wLat = Self.hasLatin(wl), rLat = Self.hasLatin(rl)
        let isCrossScript = (wCyr && rLat && !rCyr && !wLat)
            || (wLat && rCyr && !wCyr && !rLat)
            || ((wCyr && wLat) != (rCyr && rLat))
        if isCrossScript {
            let ok = DictionaryAudit.phoneticMatch(wrong: wl, right: rl, maxRatio: 0.55)
            if !ok {
                DebugLog.log("Watcher: не учим «\(w)» → «\(r)» — кросс-скрипт без созвучия")
            }
            return ok
        }
        if wWords != rWords {
            // Склейка/расклейка разного числа слов («вент система → Вентсистема», «влк → в ЛК»):
            // сравниваем буквы без пробелов с жёстким порогом 0.30 (отсекает «влази делал → влазил»).
            let wa = wl.filter { !$0.isWhitespace }
            let ra = rl.filter { !$0.isWhitespace }
            let ok = Self.similarSpelling(wa, ra, maxRatio: 0.30)
            if !ok {
                DebugLog.log("Watcher: не учим «\(w)» → «\(r)» — разное число слов и далёкие буквы")
            }
            return ok
        }
        if Self.similarSpelling(wl, rl, maxRatio: 0.50) { return true }
        // Латиница: движок пишет английское слово «как слышит» — «VIK» вместо «week»,
        // «setch» вместо «search». По буквам такие пары далеки, по звучанию — одно слово.
        if wLat, rLat, !wCyr, !rCyr,
           Self.similarSpelling(Self.latinSoundKey(wl), Self.latinSoundKey(rl), maxRatio: 0.50) {
            return true
        }
        DebugLog.log("Watcher: не учим «\(w)» → «\(r)» — непохоже на ошибку распознавания (другое слово)")
        return false
    }

    private static func similarSpelling(_ a: String, _ b: String, maxRatio: Double = 0.5) -> Bool {
        let maxLen = max(a.count, b.count)
        guard maxLen > 0 else { return false }
        return Double(a.levenshteinDistance(to: b)) / Double(maxLen) <= maxRatio
    }

    /// Грубый ключ звучания английского слова: сходные звуки — одной буквой, удвоения и
    /// немая «e» на конце убраны. «week» → «vik», «router» → «ruter», «search» → «serk».
    static func latinSoundKey(_ s: String) -> String {
        var t = s.lowercased().filter { $0.isLetter }
        for (from, to) in [("ee", "i"), ("ea", "i"), ("ie", "i"), ("oo", "u"), ("ou", "u"), ("ow", "au"),
                           ("ph", "f"), ("ck", "k"), ("ch", "k"), ("sh", "s"), ("th", "t"), ("qu", "kv"),
                           ("w", "v"), ("y", "i"), ("q", "k"), ("x", "ks"), ("c", "k"), ("z", "s")] {
            t = t.replacingOccurrences(of: from, with: to)
        }
        if t.count > 2, t.hasSuffix("e") { t.removeLast() }
        var out = ""
        for ch in t where out.last != ch { out.append(ch) }
        return out
    }

    private static func hasCyrillic(_ s: String) -> Bool {
        s.unicodeScalars.contains { $0.value >= 0x0400 && $0.value <= 0x04FF }
    }
    private static func hasLatin(_ s: String) -> Bool {
        s.unicodeScalars.contains { ($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x61 && $0.value <= 0x7A) }
    }

    private static func collapseSpaces(_ s: String) -> String {
        var out = s
        while out.contains("  ") { out = out.replacingOccurrences(of: "  ", with: " ") }
        return out.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Helpers

    private static func readValue(from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value)
        guard err == .success else { return nil }
        return value as? String
    }

    private static func readPlaceholder(from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXPlaceholderValueAttribute as CFString, &value)
        guard err == .success else { return nil }
        return value as? String
    }

    private static func role(of element: AXUIElement) -> String? {
        var role: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        guard err == .success else { return nil }
        return role as? String
    }

    /// BFS over `kAXChildrenAttribute`, capped at depth=6 and ~200 nodes, looking for an
    /// element that's actually editable text. Returns the first node with a text-y role
    /// (TextField / TextArea / ComboBox / SearchField); failing that, the first node
    /// whose `kAXValueAttribute` is **settable**, a string, AND whose role is not on
    /// an explicit non-text deny-list (scroll bars, sliders, progress indicators —
    /// Qt apps like Max expose these with settable string-like values that aren't the
    /// actual text input).
    private static func findEditableDescendant(_ root: AXUIElement) -> AXUIElement? {
        let editableRoles: Set<String> = [
            kAXTextFieldRole as String,
            kAXTextAreaRole as String,
            kAXComboBoxRole as String,
            "AXSearchField",
        ]
        // Roles that may report a settable string value but are definitely not text inputs.
        let nonTextRoles: Set<String> = [
            kAXScrollBarRole as String,
            kAXSliderRole as String,
            kAXButtonRole as String,
            kAXImageRole as String,
            kAXCheckBoxRole as String,
            kAXRadioButtonRole as String,
            kAXMenuButtonRole as String,
            kAXPopUpButtonRole as String,
            kAXIncrementorRole as String,
            kAXProgressIndicatorRole as String,
            kAXValueIndicatorRole as String,
            kAXStaticTextRole as String,
            kAXDisclosureTriangleRole as String,
            kAXTabGroupRole as String,
            kAXToolbarRole as String,
            kAXMenuRole as String,
            kAXMenuItemRole as String,
            kAXMenuBarRole as String,
            kAXMenuBarItemRole as String,
            "AXLink",
        ]
        let maxDepth = 6
        let maxNodes = 200
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        var fallback: AXUIElement? = nil

        while !queue.isEmpty, visited < maxNodes {
            let (el, depth) = queue.removeFirst()
            visited += 1
            if depth > maxDepth { continue }

            if el != root, readValue(from: el) != nil {
                let r = role(of: el)
                if let r, editableRoles.contains(r) {
                    return el
                }
                // Fallback accepts only containers where the value is settable AND the
                // role is not a known non-text control.
                if fallback == nil,
                   isValueSettable(el),
                   r.map({ !nonTextRoles.contains($0) }) ?? true {
                    fallback = el
                }
            }

            var children: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &children) == .success,
               let arr = children as? [AXUIElement] {
                for child in arr {
                    queue.append((child, depth + 1))
                }
            }
        }
        return fallback
    }

    private static func isValueSettable(_ element: AXUIElement) -> Bool {
        var settable: DarwinBoolean = false
        let err = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
        return err == .success && settable.boolValue
    }

    private static func computeBoundary(fullText: String, pasted: String) -> PasteBoundary? {
        guard !pasted.isEmpty else { return nil }
        // ПОСЛЕДНЕЕ вхождение: вставка происходит у курсора (обычно в конце документа).
        // Поиск первого вхождения путал регионы, когда та же фраза уже встречалась
        // выше по тексту (повторная диктовка одинаковой фразы).
        guard let range = fullText.range(of: pasted, options: .backwards) else { return nil }
        return PasteBoundary(
            prefix: String(fullText[..<range.lowerBound]),
            suffix: String(fullText[range.upperBound...])
        )
    }

    private static func extractEditedRegion(from fullText: String, boundary: PasteBoundary) -> String? {
        guard fullText.hasPrefix(boundary.prefix) else { return nil }
        let afterPrefix = String(fullText.dropFirst(boundary.prefix.count))
        guard afterPrefix.hasSuffix(boundary.suffix) else { return nil }
        return String(afterPrefix.dropLast(boundary.suffix.count))
    }
}
