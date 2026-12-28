import Foundation

enum MenuLanguage {
    private static let russian = [
        "Copied to clipboard. Enable Accessibility for LocalSTT.": "Текст в буфере обмена. Разрешите LocalSTT универсальный доступ.",
        "Enable automatic text input…": "Разрешить автоматический ввод…",
        "Ready": "Готово",
        "Start recording": "Начать запись",
        "Stop and transcribe": "Остановить и распознать",
        "Dictate with AI cleanup": "Диктовка с очисткой",
        "Voice command": "Голосовая команда",
        "Cancel dictation": "Отменить диктовку",
        "Settings…": "Настройки…",
        "Quit LocalSTT": "Завершить LocalSTT",
        "Open latest release": "Открыть последний релиз",
        "Recording…": "Идёт запись…",
        "Waiting for microphone access…": "Ожидание доступа к микрофону…",
        "Allow microphone access in System Settings.": "Разрешите доступ к микрофону в Системных настройках.",
        "Finalizing recording…": "Завершение записи…",
        "Recognizing…": "Распознавание…",
        "Delivering…": "Ввод текста…",
        "Live dictation complete.": "Потоковая диктовка завершена.",
        "Cancelled": "Отменено",
        "Voice commands are disabled in Settings.": "Голосовые команды отключены в настройках.",
        "Clipboard unavailable.": "Буфер обмена недоступен.",
        "Copied to clipboard. Paste in the intended field.": "Текст скопирован. Вставьте его в нужное поле.",
        "Typing stopped after focus changed. Full text copied.": "Поле ввода изменилось. Весь текст скопирован в буфер обмена."
    ]

    static func text(_ english: String, in defaults: UserDefaults) -> String {
        guard defaults.string(forKey: "interfaceLanguage") == "ru" else { return english }
        if let translated = russian[english] { return translated }
        for (prefix, translation) in [("Delivered to ", "Текст введён в "), ("Command: ", "Команда: "),
                                      ("Shortcut unavailable: ", "Сочетание недоступно: "), ("Local files: ", "Локальные файлы: ")] {
            if english.hasPrefix(prefix) { return translation + english.dropFirst(prefix.count) }
        }
        return english
    }
}
