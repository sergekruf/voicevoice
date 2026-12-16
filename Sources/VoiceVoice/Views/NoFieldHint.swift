import SwiftUI

struct NoFieldHint: View {
    /// true — ⌘V отправлен, но курсор мог уйти из поля; false — поля не было вовсе.
    var kept = false
    /// true — macOS заблокировала ⌘V (нет разрешения Accessibility).
    var noPermission = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: noPermission ? "lock.shield.fill" : "text.cursor.ibeam")
                .font(.system(size: 22))
                .foregroundStyle(noPermission ? .orange : .cyan)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if noPermission {
                Button("Разрешения…") {
                    WindowOpener.openSettings()
                    HUDManager.shared.hideResult()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: 460, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.black.opacity(0.85))
        )
        .padding(4)
    }

    private var title: String {
        if noPermission { return "Нет разрешения для авто-вставки" }
        return kept ? "Текст ещё и в буфере обмена" : "Поле ввода не найдено"
    }

    private var subtitle: String {
        if noPermission {
            return "Выдай доступ VoiceVoice в «Универсальном доступе» (Accessibility). Текст уже в буфере — можешь вставить ⌘V."
        }
        return kept ? "Проверить вставку не удалось. Если текста нет в поле — поставь курсор и нажми ⌘V."
                    : "Поставь курсор в нужное поле и нажми ⌘V — текст уже в буфере"
    }
}
