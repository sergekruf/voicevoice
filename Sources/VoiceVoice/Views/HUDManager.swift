import AppKit
import SwiftUI

@MainActor
final class HUDManager {
    static let shared = HUDManager()

    private var centerOverlayPanel: NSPanel?
    /// Индикатор записи должен быть виден: при смене рабочего стола выводим его заново.
    private var overlayWanted = false
    private var spaceObserver: NSObjectProtocol?

    private var resultPanel: NSPanel?
    private var resultDismissTask: DispatchWorkItem?

    private var learnedPanel: NSPanel?
    private var screenLearnPanel: NSPanel?
    private var dictionaryCheckPanel: NSPanel?
    private var learnedDismissTask: DispatchWorkItem?

    private var loadingPanel: NSPanel?
    private var readyPanel: NSPanel?
    private init() {}

    /// True when the user has opted into Quiet Mode — suppresses all HUDs.
    private var isQuiet: Bool { AppSettings.shared.quietMode }

    // MARK: - Recording overlay (bottom-center pulsing mic)

    func showRecording() { showRecordingOverlay() }
    func showTranscribing() { showRecordingOverlay() }
    func hideRecording() { hideRecordingOverlay() }

    private func showRecordingOverlay() {
        // The recording indicator (mic icon) is functional UI, not a notification —
        // shown even in quiet mode so the user always knows when recording is active.
        if centerOverlayPanel == nil {
            let host = NSHostingController(rootView: RecordingOverlay())
            // Wide enough for the live-preview text bubble; the visible content is
            // bottom-aligned, the rest of the panel is transparent and click-through.
            let panel = makePanel(size: RecordingOverlay.panelSize, content: host.view)
            panel.ignoresMouseEvents = true
            centerOverlayPanel = panel
        }
        positionBottomCenter(centerOverlayPanel, offsetY: 24)
        centerOverlayPanel?.orderFrontRegardless()
        overlayWanted = true
        observeSpaceChanges()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.overlayWanted, let p = self.centerOverlayPanel else { return }
            DebugLog.log("HUD: индикатор записи — на текущем столе: \(p.isOnActiveSpace), видим: \(p.occlusionState.contains(.visible)), рамка \(p.frame.integral)")
        }
    }

    private func hideRecordingOverlay() {
        overlayWanted = false
        centerOverlayPanel?.orderOut(nil)
    }

    /// Индикатор помечен «на всех рабочих столах» (`canJoinAllSpaces`), но пользователь
    /// видел его только на одном столе из двух. Подстраховка: при переключении стола, пока
    /// идёт запись, индикатор выводится заново на текущий; в журнал — видит ли его macOS.
    private func observeSpaceChanges() {
        guard spaceObserver == nil else { return }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in HUDManager.shared.overlayAfterSpaceChange() }
        }
    }

    private func overlayAfterSpaceChange() {
        guard overlayWanted, let panel = centerOverlayPanel else { return }
        let before = panel.isOnActiveSpace
        positionBottomCenter(panel, offsetY: 24)
        panel.orderFrontRegardless()
        DebugLog.log("HUD: смена рабочего стола во время записи — индикатор на этом столе: был \(before), стал \(panel.isOnActiveSpace), видим: \(panel.occlusionState.contains(.visible))")
    }

    // MARK: - Result HUD

    func showResult(record: TranscriptionRecord) {
        hideRecording()
        if isQuiet { return }
        present(view: ResultHUD(record: record), ref: &resultPanel, size: NSSize(width: 520, height: 160), autohide: 7.0)
    }

    func hideResult() { resultPanel?.orderOut(nil) }

    /// Итог быстрой правки — ответ на явное действие, поэтому и в тихом режиме.
    func showQuickFixResult(wrong: String, right: String, learned: Bool, replaced: Bool) {
        let view = QuickFixResultToast(wrong: wrong, right: right, learned: learned, replaced: replaced)
        present(view: view, ref: &learnedPanel, size: NSSize(width: 520, height: learned && replaced ? 70 : 90),
                autohide: replaced ? 4.0 : 7.0)
    }

    /// Текст оказался в буфере обмена (поля нет, вставка не прошла или курсор мог уйти из
    /// поля). Обычный режим — полный HUD результата; тихий — короткая подсказка: это не
    /// уведомление «для красоты», без него текст выглядит пропавшим.
    func showClipboardNotice(record: TranscriptionRecord, outcome: PasteOutcome) {
        hideRecording()
        let autohide: TimeInterval = (outcome == .noPermission) ? 10.0 : 7.0
        if !isQuiet {
            present(view: ResultHUD(record: record), ref: &resultPanel, size: NSSize(width: 520, height: outcome == .noPermission ? 175 : 160), autohide: autohide)
            return
        }
        let kept = outcome == .pastedKeptInClipboard
        let noPerm = outcome == .noPermission
        present(view: NoFieldHint(kept: kept, noPermission: noPerm), ref: &resultPanel,
                size: NSSize(width: 520, height: noPerm ? 108 : 90), autohide: noPerm ? 10.0 : 6.0)
    }

    // MARK: - Обучение по снимку окна

    /// Пары, найденные на снимке окна (ScreenLearner). Ответ на ваше же действие и с
    /// кнопками — поэтому и в тихом режиме; без ответа за 15 с ничего не учится.
    func showScreenLearnCandidates(pairs: [(wrong: String, right: String)], appName: String) {
        var panelRef: NSPanel?
        let view = ScreenLearnToast(pairs: pairs, appName: appName, onAccept: { [weak self] in
            for p in pairs {
                CorrectionStore.shared.recordConfirmation(wrong: p.wrong, right: p.right, contextBefore: nil)
            }
            DebugLog.log("ScreenLearn: выучено по кнопке — \(pairs.map { "\($0.wrong)→\($0.right)" }.joined(separator: ", "))")
            panelRef?.orderOut(nil)
            self?.showLearned(corrections: pairs)
        }, onDismiss: {
            DebugLog.log("ScreenLearn: пользователь отказался")
            panelRef?.orderOut(nil)
        })
        let height = CGFloat(86 + pairs.count * 20)
        present(view: view, ref: &screenLearnPanel, size: NSSize(width: 520, height: height), autohide: 15.0)
        panelRef = screenLearnPanel
    }

    // MARK: - Learned-correction toast

    func showLearned(corrections: [(wrong: String, right: String)]) {
        if isQuiet { return }
        guard !corrections.isEmpty else { return }
        // Height grows with number of correction pairs shown (max 3 + "…and N more").
        let rowCount = min(corrections.count, 3) + (corrections.count > 3 ? 1 : 0)
        let height = CGFloat(64 + rowCount * 22)
        // Undo removes the just-learned pair(s) from the dictionary and dismisses the toast.
        let onUndo: () -> Void = { [weak self] in
            for c in corrections {
                CorrectionStore.shared.removeLearned(wrong: c.wrong, right: c.right)
            }
            DebugLog.log("Watcher: user UNDID \(corrections.count) learned pair(s) via toast")
            self?.learnedPanel?.orderOut(nil)
        }
        // 6s (vs 4s for passive toasts) — the toast is now interactive, give time to react.
        present(view: LearnedToast(corrections: corrections, onUndo: onUndo), ref: &learnedPanel, size: NSSize(width: 520, height: height), autohide: 6.0)
    }

    /// Итог автопроверки словаря (по расписанию из настроек).
    func showDictionaryCheck(auditCount: Int) {
        if isQuiet { return }
        guard auditCount > 0 else { return }
        let rows = 1
        let onOpen: () -> Void = { [weak self] in
            WindowOpener.openDictionary()
            self?.dictionaryCheckPanel?.orderOut(nil)
        }
        present(view: DictionaryCheckToast(auditCount: auditCount, onOpen: onOpen),
                ref: &dictionaryCheckPanel,
                size: NSSize(width: 520, height: CGFloat(52 + rows * 20)), autohide: 8.0)
    }

    // MARK: - Model loading

    func showLoadingIndicator() {
        if isQuiet { return }
        present(view: LoadingIndicator(), ref: &loadingPanel, autohide: nil)
    }

    func hideLoadingIndicator() {
        loadingPanel?.orderOut(nil)
    }

    // MARK: - Ready toast (after onboarding)

    func showReady() {
        if isQuiet { return }
        present(view: ReadyToast(), ref: &readyPanel, autohide: 5.0)
    }

    // MARK: - Panel presentation primitive

    /// Build (or reuse) a top-right panel for any SwiftUI toast.
    /// Toasts live in the top-right corner (standard macOS notification spot) so they
    /// don't cover input fields — most apps put text input at the bottom or center.
    /// Uses fixed panel dimensions (generous enough for wrapped text) — the inner SwiftUI
    /// views constrain themselves to `.frame(maxWidth: 460)` and use `.fixedSize(vertical:true)`
    /// so multi-line text renders cleanly. Don't combine `sizingOptions = .preferredContentSize`
    /// with manual `setContentSize` — they fight and trigger a layout-recursion crash.
    private func present<V: View>(view: V, ref: inout NSPanel?, size: NSSize = NSSize(width: 500, height: 120), autohide: TimeInterval?) {
        let panel: NSPanel
        if let existing = ref {
            panel = existing
        } else {
            panel = makePanel(size: size, content: NSView())
            ref = panel
        }
        let onClose: () -> Void = { [weak panel] in panel?.orderOut(nil) }

        let hostController: NSHostingController<AnyView>
        if let dur = autohide {
            hostController = NSHostingController(rootView: AnyView(
                HUDFrame(duration: dur, onClose: onClose) { view }
            ))
        } else {
            hostController = NSHostingController(rootView: AnyView(view))
        }
        panel.contentViewController = hostController
        panel.setContentSize(size)

        positionTopRight(panel, margin: 16)
        panel.orderFrontRegardless()

        if let autohide {
            let panelRef = panel
            DispatchQueue.main.asyncAfter(deadline: .now() + autohide) { [weak panelRef] in
                panelRef?.orderOut(nil)
            }
        }
    }

    // MARK: - Panel factory + positioning

    private func makePanel(size: NSSize, content: NSView) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.contentView = content
        return panel
    }

    private func positionBottomCenter(_ panel: NSPanel?, offsetY: CGFloat) {
        guard let panel else { return }
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let frame = screen?.visibleFrame else { return }
        let w = panel.frame.width
        let h = panel.frame.height
        let x = frame.midX - w / 2
        let y = frame.minY + offsetY
        panel.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
    }

    /// Top-right corner of the active screen's visible area (below the menu bar),
    /// with a uniform margin. Used for toast notifications so they stay clear of
    /// input fields, which apps typically place at the bottom or center.
    private func positionTopRight(_ panel: NSPanel?, margin: CGFloat) {
        guard let panel else { return }
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let frame = screen?.visibleFrame else { return }
        let w = panel.frame.width
        let h = panel.frame.height
        let x = frame.maxX - w - margin
        let y = frame.maxY - h - margin
        panel.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
    }
}
