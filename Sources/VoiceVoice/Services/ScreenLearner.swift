import AppKit
import ScreenCaptureKit
import SwiftUI
import Vision

/// Автообучение по снимку окна — для приложений, которые не показывают поле ввода
/// службам доступности (MAX на Qt, Bitrix24 на CEF, Chrome): TextChangeWatcher там правок
/// не видит.
///
/// После вставки ждём Enter в этом приложении (сообщение отправлено), через ~0,8 с
/// снимаем его окно, распознаём текст (Vision, русский + английский) и ищем на снимке
/// отправленное сообщение — участок, больше всего похожий на вставленный текст. Поле
/// ввода искать не нужно: сообщение уже в ленте. Отличия «вставлено → на экране» —
/// кандидаты в словарь, через те же фильтры, что у слежения за полем. Распознавание
/// картинки само ошибается, поэтому пары не пишутся сразу, а предлагаются тостом
/// «Выучить?». Снимок нигде не сохраняется.
///
/// Нужно разрешение «Запись экрана». Первое распознавание грузит модель ~25 с —
/// `warmUp()` делает это заранее в фоне.
@MainActor
final class ScreenLearner {
    static let shared = ScreenLearner()
    private init() {}

    private struct Session {
        let text: String
        let pid: pid_t
        let appName: String
        let appliedRights: Set<String>
    }

    private var session: Session?
    private var keyMonitor: Any?
    private var timeout: DispatchWorkItem?
    /// Сколько ждать отправки после вставки.
    private static let watchWindow: TimeInterval = 5 * 60
    /// Пауза после Enter: сообщение должно успеть появиться в ленте.
    private static let captureDelay: TimeInterval = 0.8

    var isEnabled: Bool { AppSettings.shared.screenLearning }
    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    // MARK: - Запуск

    /// Начать ждать отправку вставленного текста. Новая вставка заменяет прежнюю.
    func watch(pastedText: String, app: NSRunningApplication?, appliedSubstitutions: [AppliedSubstitution]) {
        stop()
        guard isEnabled, let app, Self.hasPermission else { return }
        let words = Self.normalizedWords(pastedText)
        guard words.count >= 3 else { return }   // в коротком тексте не найти надёжно
        session = Session(text: pastedText, pid: app.processIdentifier,
                          appName: app.localizedName ?? app.bundleIdentifier ?? "?",
                          appliedRights: Set(appliedSubstitutions.map { $0.right.lowercased() }))
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let code = Int(event.keyCode)
            guard code == 36 || code == 76 else { return }        // Return / Enter
            // Shift/Option + Enter в мессенджерах — перенос строки, не отправка.
            guard event.modifierFlags.intersection([.shift, .option]).isEmpty else { return }
            Task { @MainActor in self?.sent() }
        }
        let work = DispatchWorkItem { [weak self] in self?.stop() }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.watchWindow, execute: work)
        DebugLog.log("ScreenLearn: жду отправки в \(session?.appName ?? "?")")
    }

    func stop() {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
        timeout?.cancel()
        timeout = nil
        session = nil
    }

    private func sent() {
        guard let s = session, NSWorkspace.shared.frontmostApplication?.processIdentifier == s.pid else { return }
        stop()
        DebugLog.log("ScreenLearn: Enter в \(s.appName) — снимаю окно через \(Self.captureDelay) с")
        propose(pasted: s.text, pid: s.pid, appName: s.appName, appliedRights: s.appliedRights)
    }

    /// Сообщение только что ушло, а слежение за полем (TextChangeWatcher) не успело
    /// увидеть правку целиком: Enter нажат сразу после последней буквы. Отправленное
    /// сообщение в ленте уже полное — читаем его со снимка окна.
    func learnFromSentMessage(pasted: String, pid: pid_t, appliedSubstitutions: [AppliedSubstitution]) {
        guard isEnabled, Self.hasPermission else { return }
        let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"
        DebugLog.log("ScreenLearn: правка в \(name) не устоялась до отправки — снимаю окно через \(Self.captureDelay) с")
        propose(pasted: pasted, pid: pid, appName: name,
                appliedRights: Set(appliedSubstitutions.map { $0.right.lowercased() }))
    }

    private func propose(pasted: String, pid: pid_t, appName: String, appliedRights: Set<String>) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(Self.captureDelay * 1_000_000_000))
            let pairs = await Self.findEdits(pasted: pasted, pid: pid, appliedRights: appliedRights)
            guard !pairs.isEmpty else { return }
            HUDManager.shared.showScreenLearnCandidates(pairs: pairs, appName: appName)
        }
    }

    /// Загрузить модель распознавания заранее: первое распознавание идёт ~25 с.
    func warmUp() {
        guard isEnabled else { return }
        guard Self.hasPermission else {
            // Системный запрос (показывается один раз; дальше — только в Системных настройках).
            DebugLog.log("ScreenLearn: нет разрешения «Запись экрана» — запрашиваю")
            _ = CGRequestScreenCaptureAccess()
            return
        }
        DebugLog.log("ScreenLearn: загружаю модель распознавания текста")
        Task.detached(priority: .utility) {
            let t0 = Date()
            guard let ctx = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
                  let img = ctx.makeImage() else { return }
            _ = try? Self.recognize(img)
            DebugLog.log("ScreenLearn: модель распознавания текста загружена за \(Int(Date().timeIntervalSince(t0))) с")
        }
    }

    // MARK: - Поиск правок

    /// Снять окно, распознать, найти отправленное сообщение и вернуть пары-кандидаты.
    static func findEdits(pasted: String, pid: pid_t, appliedRights: Set<String> = []) async -> [(wrong: String, right: String)] {
        let t0 = Date()
        guard let image = await captureFrontWindow(pid: pid) else { return [] }
        let lines: [(text: String, confidence: Float)]
        do {
            lines = try await Task.detached(priority: .userInitiated) { try recognize(image) }.value
        } catch {
            DebugLog.log("ScreenLearn: распознавание не удалось — \(error.localizedDescription)")
            return []
        }
        guard let match = bestMatch(pasted: pasted, lines: lines) else {
            DebugLog.log("ScreenLearn: сообщение на снимке не найдено (строк \(lines.count), \(Int(Date().timeIntervalSince(t0) * 1000)) мс)")
            return []
        }
        DebugLog.log("ScreenLearn: найдено сходство \(String(format: "%.2f", match.score)), \(Int(Date().timeIntervalSince(t0) * 1000)) мс — «\(match.text.prefix(80))»")
        guard match.score < 1 else { return [] }   // без правок
        guard match.minConfidence >= 0.5 else {
            DebugLog.log("ScreenLearn: распознано неуверенно (\(match.minConfidence)) — не предлагаю")
            return []
        }
        var pairs: [(wrong: String, right: String)] = []
        for block in TextChangeWatcher.editBlocks(pasted: pasted, edited: match.text) {
            let wrong = block.wrong.lowercased()
            // Правка того, что подставил сам словарь, — откат автозамены, не новая пара.
            if appliedRights.contains(wrong) { continue }
            guard TextChangeWatcher.shared.isLearnable(wrong: wrong, right: block.right) else { continue }
            // Уже в словаре.
            if CorrectionStore.shared.allOrdered().contains(where: { $0.wrong == wrong && $0.right == block.right }) { continue }
            pairs.append((wrong: wrong, right: block.right))
        }
        // Много «правок» сразу — скорее мусор распознавания или переписанный текст.
        if pairs.count > 3 {
            DebugLog.log("ScreenLearn: \(pairs.count) отличий — похоже на ошибки распознавания, не предлагаю")
            return []
        }
        DebugLog.log("ScreenLearn: кандидаты — \(pairs.map { "\($0.wrong)→\($0.right)" }.joined(separator: ", "))")
        return pairs
    }

    /// Снимок самого верхнего обычного окна приложения (без курсора).
    private static func captureFrontWindow(pid: pid_t) async -> CGImage? {
        // Порядок окон спереди назад даёт только CGWindowList.
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        guard let front = list.first(where: {
            ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
        }), let frontID = front[kCGWindowNumber as String] as? CGWindowID else {
            DebugLog.log("ScreenLearn: окно приложения не найдено")
            return nil
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == frontID }) else { return nil }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let config = SCStreamConfiguration()
            let scale = NSScreen.screens.first(where: { $0.frame.intersects(window.frame) })?.backingScaleFactor ?? 2
            config.width = Int(window.frame.width * scale)
            config.height = Int(window.frame.height * scale)
            config.showsCursor = false
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            DebugLog.log("ScreenLearn: снимок окна не удался — \(error.localizedDescription)")
            return nil
        }
    }

    /// Строки текста на картинке сверху вниз.
    nonisolated static func recognize(_ image: CGImage) throws -> [(text: String, confidence: Float)] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ru-RU", "en-US"]
        // Без «исправления» по словарю: иначе редкое слово на экране подменится частым,
        // и пара выйдет ложной.
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        let observations = (request.results ?? []).sorted {
            // Vision считает y снизу; строки — сверху вниз, в строке — слева направо.
            abs($0.boundingBox.midY - $1.boundingBox.midY) > 0.005
                ? $0.boundingBox.midY > $1.boundingBox.midY
                : $0.boundingBox.minX < $1.boundingBox.minX
        }
        return observations.compactMap { obs in
            obs.topCandidates(1).first.map { ($0.string, $0.confidence) }
        }
    }

    // MARK: - Сопоставление

    struct Match {
        let text: String
        let score: Double
        let minConfidence: Float
    }

    /// Участок распознанного текста, больше всего похожий на вставленный: доля общих
    /// слов по порядку (LCS) от длины обоих. Ниже 0,6 — это не наше сообщение. При
    /// равенстве берётся нижний участок: последнее сообщение в ленте внизу.
    nonisolated static func bestMatch(pasted: String, lines: [(text: String, confidence: Float)]) -> Match? {
        let target = normalizedWords(pasted)
        let n = target.count
        guard n >= 3 else { return nil }
        // Слова снимка с исходным написанием (с пунктуацией) и уверенностью их строки.
        var words: [(raw: String, norm: String, conf: Float)] = []
        for line in lines {
            for raw in line.text.split(whereSeparator: { $0.isWhitespace }) {
                let norm = normalize(String(raw))
                if !norm.isEmpty { words.append((String(raw), norm, line.confidence)) }
            }
        }
        let total = words.count
        guard total >= 3 else { return nil }
        let minLen = max(2, Int(Double(n) * 0.7)), maxLen = Int(Double(n) * 1.3) + 1
        var best: (start: Int, len: Int, score: Double)?
        var row = [Int](repeating: 0, count: maxLen + 1)
        var prev = row
        for start in 0..<total {
            let span = min(maxLen, total - start)
            guard span >= minLen else { break }
            // LCS слов цели и words[start..<start+span]; последняя строка DP даёт LCS для
            // каждой длины участка сразу.
            prev = [Int](repeating: 0, count: span + 1)
            for i in 1...n {
                row = [Int](repeating: 0, count: span + 1)
                for j in 1...span {
                    row[j] = target[i - 1] == words[start + j - 1].norm
                        ? prev[j - 1] + 1 : max(prev[j], row[j - 1])
                }
                prev = row
            }
            for len in minLen...span {
                let score = 2 * Double(prev[len]) / Double(n + len)
                if best == nil || score >= best!.score { best = (start, len, score) }
            }
        }
        guard let b = best, b.score >= 0.6 else { return nil }
        // Границы сообщения — по выравниванию: сколько слов цели осталось без пары до
        // первого и после последнего совпадения, столько слов снимка и берём с краёв. Это
        // правки первого и последнего слова («через VIK» → «через VK»); дальше — чужой
        // текст (время отправки, следующее сообщение). Раньше края обрезались по
        // «слова нет в продиктованном» — и исправленное последнее слово отрезалось.
        let window = Array(words[b.start..<min(total, b.start + maxLen)]).map(\.norm)
        let pairs = alignedPairs(target, window)
        guard let firstPair = pairs.first, let lastPair = pairs.last else { return nil }
        let lo = max(0, b.start + firstPair.1 - firstPair.0)
        let hi = min(total - 1, b.start + lastPair.1 + (n - 1 - lastPair.0))
        let slice = Array(words[lo...hi])
        return Match(text: slice.map(\.raw).joined(separator: " "), score: b.score,
                     minConfidence: slice.map(\.conf).min() ?? 0)
    }

    /// Пары индексов (цель, участок) совпавших слов по LCS, по порядку.
    nonisolated static func alignedPairs(_ a: [String], _ b: [String]) -> [(Int, Int)] {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        var dp = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 1...a.count {
            for j in 1...b.count {
                dp[i][j] = a[i - 1] == b[j - 1] ? dp[i - 1][j - 1] + 1 : max(dp[i - 1][j], dp[i][j - 1])
            }
        }
        var i = a.count, j = b.count
        var pairs: [(Int, Int)] = []
        while i > 0, j > 0 {
            if a[i - 1] == b[j - 1] { pairs.append((i - 1, j - 1)); i -= 1; j -= 1 }
            else if dp[i - 1][j] >= dp[i][j - 1] { i -= 1 } else { j -= 1 }
        }
        return pairs.reversed()
    }

    nonisolated static func normalizedWords(_ s: String) -> [String] {
        s.split(whereSeparator: { $0.isWhitespace }).map { normalize(String($0)) }.filter { !$0.isEmpty }
    }

    nonisolated static func normalize(_ word: String) -> String {
        word.lowercased().replacingOccurrences(of: "ё", with: "е").filter { $0.isLetter || $0.isNumber }
    }
}

/// Пары, найденные на снимке окна: распознавание картинки может ошибиться, поэтому
/// в словарь они идут только по кнопке.
struct ScreenLearnToast: View {
    let pairs: [(wrong: String, right: String)]
    let appName: String
    let onAccept: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "text.viewfinder")
                .font(.system(size: 22))
                .foregroundStyle(.cyan)
            VStack(alignment: .leading, spacing: 6) {
                Text("Выучить правку из \(appName)?")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                ForEach(0..<pairs.count, id: \.self) { i in
                    HStack(spacing: 6) {
                        Text(pairs[i].wrong).strikethrough().foregroundStyle(.white.opacity(0.65))
                        Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(.white.opacity(0.55))
                        Text(pairs[i].right).fontWeight(.semibold).foregroundStyle(.white)
                    }
                    .font(.system(size: 12, design: .monospaced))
                }
                HStack(spacing: 8) {
                    Button(action: onAccept) {
                        Text("Выучить").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor))
                    }
                    .buttonStyle(.plain)
                    Button(action: onDismiss) {
                        Text("Не надо").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.16)))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: 460, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.85)))
        .padding(4)
    }
}
