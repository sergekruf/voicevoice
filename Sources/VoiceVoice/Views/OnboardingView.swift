import SwiftUI
import AVFoundation

struct OnboardingView: View {
    let onClose: () -> Void
    @ObservedObject private var controller = AppController.shared
    @ObservedObject private var perms = PermissionsCheck.shared

    init(onClose: @escaping () -> Void = {}) {
        self.onClose = onClose
    }

    private var snap: PermissionsCheck.Snapshot { perms.snapshot }
    var accessGranted: Bool { snap.canPaste }
    var staleHint: Bool { snap.accessibilityStale }
    var automationGranted: Bool { snap.automation == .granted }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Добро пожаловать в VoiceVoice")
                .font(.title2.bold())
            Text("Локальная диктовка для macOS. Голос → текст с пунктуацией, без облака, с обучаемым словарём правок.")
                .foregroundStyle(.secondary)

            Step(
                number: 1,
                title: "Микрофон",
                description: "Нужен для записи голоса.",
                done: snap.microphone
            ) {
                Button(snap.microphone ? "Разрешено" : "Запросить доступ") { perms.requestMicrophone() }
                    .disabled(snap.microphone)
                if !snap.microphone {
                    Button("Открыть настройки") { perms.openMicrophoneSettings() }
                }
            }

            Step(
                number: 2,
                title: "Универсальный доступ (Accessibility)",
                description: "Нужен для авто-вставки текста (⌘V) в активное поле и автообучения словаря. Без него запись по Fn сработает, но текст останется в буфере.",
                done: accessGranted
            ) {
                Button(accessGranted ? "Разрешено" : "Запросить доступ") { perms.requestAccessibility() }
                    .disabled(accessGranted)
                Button("Открыть System Settings") { perms.openAccessibilitySettings() }
            }

            if staleHint {
                VStack(alignment: .leading, spacing: 4) {
                    Text("⚠︎ В System Settings галочка VoiceVoice стоит, но авто-вставка заблокирована.")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text("Это случается после переноса или обновления приложения. Открой Конфиденциальность и безопасность → Универсальный доступ, удали VoiceVoice кнопкой «−», добавь заново из /Applications и перезапусти приложение.")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
                .padding(.leading, 38)
            }

            Step(
                number: 3,
                title: "Automation → System Events",
                description: "Запасной путь авто-вставки через ⌘V, если основной путь заблокирован приложением.",
                done: automationGranted
            ) {
                Button(automationGranted ? "Разрешено" : "Запросить доступ") { perms.requestAutomation() }
                    .disabled(automationGranted)
                Button("Открыть System Settings") { perms.openAutomationSettings() }
            }

            Step(
                number: 4,
                title: "Скачивание модели",
                description: "При первом запуске скачается модель выбранного движка (~400–600 МБ): по умолчанию GigaAM v4 для русского; Parakeet для 25 европейских языков выбирается в настройках.",
                done: false
            ) {
                EmptyView()
            }

            if snap.microphone && !accessGranted {
                Text("⚠︎ Без «Универсального доступа» запись сработает, но вставлять текст придётся вручную (⌘V).")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            }

            HStack {
                Button("Проверить заново") { refresh(force: true) }
                Spacer()
                Button("Готово") {
                    controller.dismissOnboarding()
                    onClose()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!snap.microphone)
            }
        }
        .padding(20)
        .frame(minWidth: 540, minHeight: 560)
        .onAppear { refresh(force: true) }
        .onReceive(Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()) { _ in refresh() }
    }

    private func refresh(force: Bool = false) {
        let s = perms.refresh(probeAutomation: false)
        if force && s.eventTap {
            HotkeyMonitor.shared.start(with: AppSettings.shared.hotkey)
            QuickFixService.shared.start()
        }
    }
}

private struct Step<Content: View>: View {
    let number: Int
    let title: String
    let description: String
    let done: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(done ? Color.green : Color.secondary.opacity(0.25))
                    .frame(width: 26, height: 26)
                if done {
                    Image(systemName: "checkmark").foregroundStyle(.white).font(.system(size: 12, weight: .bold))
                } else {
                    Text("\(number)").foregroundStyle(.primary).font(.system(size: 12, weight: .bold))
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(description).foregroundStyle(.secondary).font(.system(size: 12))
                HStack { content() }.padding(.top, 4)
            }
            Spacer()
        }
    }
}
