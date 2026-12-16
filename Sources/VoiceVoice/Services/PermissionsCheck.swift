import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import CoreGraphics

/// Единая проверка системных разрешений macOS для онбординга, настроек, меню и вставки.
///
/// Главная ловушка macOS: `NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged)`
/// работает БЕЗ разрешения Accessibility, поэтому клавиша `Fn` и запись запускаются, а
/// `CGEvent.post` (⌘V) и чтение полей ввода молча блокируются системой. Для реальной
/// авто-вставки нужны одновременно `AXIsProcessTrusted()` и `CGPreflightPostEventAccess()`.
@MainActor
final class PermissionsCheck: ObservableObject {
    static let shared = PermissionsCheck()

    enum AutomationState: Equatable {
        case granted
        case denied
        case notDetermined   // диалог ещё не показывался или System Events не запущен
    }

    struct Snapshot: Equatable {
        var microphone: Bool = false
        var accessibilityAPI: Bool = false
        var postEvent: Bool = false
        var eventTap: Bool = false
        var automation: AutomationState = .notDetermined
        var screenCapture: Bool = false
        var dictationEnabled: Bool = false
        var fnKeyAction: String? = nil

        /// Достаточно ли прав, чтобы вставлять текст в активное поле через ⌘V / AX.
        var canPaste: Bool { accessibilityAPI && postEvent }

        /// Типичная «протухшая» запись TCC после обновления/переноса .app:
        /// API считает доступ выданным, но отправка событий или перехватчик не работают.
        var accessibilityStale: Bool {
            (accessibilityAPI && !postEvent) || (accessibilityAPI && !eventTap)
        }

        /// Базовый набор для полноценной диктовки и авто-вставки.
        var allCoreGranted: Bool { microphone && canPaste }

        /// Мешает ли системная диктовка / действие 🌐 при выбранном хоткее Fn.
        var fnConflict: Bool {
            AppSettings.shared.hotkey == .fn && (dictationEnabled || fnKeyAction != nil)
        }
    }

    @Published private(set) var snapshot = Snapshot()

    private init() {
        _ = refresh()
    }

    /// Быстрая синхронная проверка без вызова системных диалогов.
    /// `probeAutomation`: если `true`, при не запущенном System Events мягко проверяет
    /// AppleScript (может показать системный запрос Автоматизации).
    @discardableResult
    func refresh(probeAutomation: Bool = false) -> Snapshot {
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let ax = AXIsProcessTrusted()
        let post = CGPreflightPostEventAccess()
        let tap = HotkeyMonitor.shared.canCreateEventTap()
        let screen = CGPreflightScreenCaptureAccess()
        let auto = checkAutomation(probe: probeAutomation)
        let dict = Self.isSystemDictationEnabled()
        let fnAction = Self.systemFnKeyAction()

        let next = Snapshot(
            microphone: mic,
            accessibilityAPI: ax,
            postEvent: post,
            eventTap: tap,
            automation: auto,
            screenCapture: screen,
            dictationEnabled: dict,
            fnKeyAction: fnAction
        )
        if next != snapshot {
            snapshot = next
        }
        return next
    }

    /// Быстрая потокобезопасная проверка перед вставкой текста (`TextInserter`).
    nonisolated static var canPasteNow: Bool {
        AXIsProcessTrusted() && CGPreflightPostEventAccess()
    }

    // MARK: - Запросы прав и открытие Системных настроек

    func requestMicrophone() {
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            Task { @MainActor in
                _ = self.refresh()
            }
        }
    }

    func requestAccessibility() {
        _ = HotkeyMonitor.shared.ensureAccessibility(prompt: true)
        if !CGPreflightPostEventAccess() {
            _ = CGRequestPostEventAccess()
        }
        _ = refresh()
    }

    func requestAutomation() {
        // Не блокируем главный поток: запуск System Events и системный диалог могут
        // занять время.
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = TextInserter.ensureAutomationPermission(askUser: true)
            Task { @MainActor in
                var s = self.refresh(probeAutomation: false)
                if ok { s.automation = .granted; self.snapshot = s }
            }
        }
    }

    func requestScreenCapture() {
        _ = CGRequestScreenCaptureAccess()
        _ = refresh()
    }

    func openMicrophoneSettings() {
        openPrefs("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    func openAccessibilitySettings() {
        openPrefs("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    func openAutomationSettings() {
        openPrefs("x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
    }

    func openScreenCaptureSettings() {
        openPrefs("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    func openDictationSettings() {
        openPrefs("x-apple.systempreferences:com.apple.preference.keyboard?Dictation")
    }

    func openKeyboardSettings() {
        openPrefs("x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
    }

    private func openPrefs(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Внутренние проверки

    private func checkAutomation(probe: Bool) -> AutomationState {
        var target = AEAddressDesc()
        let bundleID = "com.apple.systemevents"
        let created = bundleID.withCString { cstr in
            AECreateDesc(typeApplicationBundleID, cstr, strlen(cstr), &target)
        }
        if created == noErr {
            let status = AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, false)
            AEDisposeDesc(&target)
            switch status {
            case noErr:
                return .granted
            case OSStatus(errAEEventNotPermitted):      // -1743
                return .denied
            case OSStatus(errAEEventWouldRequireUserConsent): // -1744
                if !probe { return .notDetermined }
            default:
                // -600 (procNotFound): System Events не запущен — без явного probe не дёргаем его.
                if !probe {
                    // Если ранее в этой сессии уже видели .granted, не сбрасываем статус.
                    return snapshot.automation == .granted ? .granted : .notDetermined
                }
            }
        }
        if probe {
            return TextInserter.ensureAutomationPermission(askUser: true) ? .granted : .denied
        }
        return .notDetermined
    }

    private static func isSystemDictationEnabled() -> Bool {
        UserDefaults(suiteName: "com.apple.speech.recognition.AppleSpeechRecognition.prefs")?
            .bool(forKey: "DictationIMMasterDictationEnabled") ?? false
    }

    /// Что macOS делает по короткому нажатию 🌐/Fn (Клавиатура → «Нажатие клавиши 🌐»).
    /// nil — «Ничего не делать».
    static func systemFnKeyAction() -> String? {
        switch UserDefaults(suiteName: "com.apple.HIToolbox")?.integer(forKey: "AppleFnUsageType") ?? 0 {
        case 1: return "переключает раскладку"
        case 2: return "открывает панель эмодзи"
        case 3: return "запускает системную диктовку"
        default: return nil
        }
    }
}
