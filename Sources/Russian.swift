/// Русские названия состояний, которые присылает PS4DM.
func stateRu(_ state: String) -> String {
    let names = ["queued": "В очереди", "running": "Загружается", "paused": "Пауза", "done": "Готово",
                 "failed": "Ошибка", "adding": "Добавляется в TorBox", "waiting": "TorBox загружает",
                 "choose": "Нужно выбрать файлы", "installing": "Устанавливается", "error": "Ошибка"]
    return names[state] ?? state
}

/// Частые куски сообщений PS4DM (список из Android-версии). Длинные идут первыми.
func errorRu(_ message: String) -> String {
    let pieces = [
        ("the page asks for a captcha: use \"Open the page here\"", "страница просит капчу: откройте её в браузере приложения"),
        ("this 7z uses a feature that is not supported (BCJ2 or similar)", "этот 7z использует неподдерживаемый метод (BCJ2 или похожий)"),
        (".extracting is left from before: delete it first", ".extracting осталась с прошлого раза: сначала удалите её"),
        ("only http:// and https:// links work", "поддерживаются только ссылки http:// и https://"),
        ("the server ignored the range (HTTP ", "сервер не поддержал докачку (HTTP "),
        ("minute(s) between free downloads", "мин. между бесплатными загрузками"),
        ("not built into this binary", "не встроено в эту сборку"),
        ("1fichier asks to wait ", "1fichier просит подождать "),
        ("failed while reading", "сбой при чтении"),
        ("send() failed after ", "сбой отправки после "),
        ("socket() failed: ", "ошибка сокета: "),
        ("was closed early", "закрыто раньше времени"),
        ("the connection ", "соединение "),
        ("answered HTTP ", "ответил HTTP "),
        (": send failed", ": не удалось отправить"),
        (" (MEGA error ", " (ошибка MEGA "),
        ("bad answer", "неверный ответ")
    ]
    return pieces.reduce(message) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
}
