import Foundation

// Логика без интерфейса (перенесена из UrlUtils, Ps4Errors, Ps4Watcher и MainActivity Android-версии).

private let fileExt = "\\.(zip|rar|7z|tar|gz|tgz|bz2|xz|zst|iso|img|bin|exe|msi|apk|apks|xapk|obb|dmg|pkg|deb|rpm|appimage|jar"
    + "|mp4|mkv|avi|mov|wmv|flv|webm|m4v|mpg|mpeg|3gp|mp3|flac|wav|aac|m4a|ogg|opus"
    + "|pdf|epub|mobi|azw3|cbz|cbr|doc|docx|xls|xlsx|ppt|pptx|torrent|part\\d+|r\\d{2}|z\\d{2}|\\d{3})$"

func matches(_ text: String, _ pattern: String) -> Bool {
    text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
}

func looksLikeFile(_ text: String) -> Bool {
    guard let c = URLComponents(string: text), c.scheme == "http" || c.scheme == "https" else {
        return matches(URL(string: text)?.path ?? "", fileExt)
    }
    if matches(c.path, fileExt) { return true }
    for item in c.queryItems ?? [] where matches(item.value ?? item.name, fileExt) { return true }
    return text.lowercased().contains("/download/web/")
}

func stripFragment(_ url: String) -> String {
    url.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? url
}

func cleanHost(_ url: String) -> String {
    let h = URL(string: url)?.host?.lowercased() ?? ""
    return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
}

func siteName(_ url: String) -> String {
    let h = cleanHost(url)
    if matches(h, "^[0-9.]+$") { return h }
    let p = h.split(separator: ".")
    return (p.count >= 2 ? String(p[p.count - 2]) : h).capitalized
}

func siteRoot(_ url: String) -> String {
    guard let u = URL(string: url), let host = u.host else { return url }
    return "\(u.scheme ?? "https")://\(host)\(u.port.map { ":\($0)" } ?? "")/"
}

func baseDomain(_ url: String) -> String {
    let h = cleanHost(url)
    let p = h.split(separator: ".")
    return p.count >= 2 ? "\(p[p.count - 2]).\(p[p.count - 1])" : h
}

func fileName(_ url: String) -> String {
    guard let u = URL(string: url), u.path.count > 1 else { return "" }
    return u.lastPathComponent
}

/// Все http(s)-ссылки из текста, по порядку и без повторов.
func linksIn(_ text: String) -> [String] {
    var out: [String] = []
    var rest = text[...]
    while out.count < 200, let r = rest.range(of: "https?://\\S+", options: [.regularExpression, .caseInsensitive]) {
        var u = String(rest[r])
        while let last = u.last, ").,;:!?\"'»”’>]".contains(last) { u.removeLast() }
        if u.count > 10 && !out.contains(u) { out.append(u) }
        rest = rest[r.upperBound...]
    }
    return out
}

// MARK: поиск и адресная строка

struct Engine: Identifiable {
    let id: String
    let name: String
    let prefix: String
}

let engineList: [Engine] = [
    Engine(id: "google", name: "Google", prefix: "https://www.google.com/search?q="),
    Engine(id: "duckduckgo", name: "DuckDuckGo", prefix: "https://duckduckgo.com/?q="),
    Engine(id: "bing", name: "Bing", prefix: "https://www.bing.com/search?q="),
    Engine(id: "brave", name: "Brave Search", prefix: "https://search.brave.com/search?q="),
    Engine(id: "yandex", name: "Яндекс", prefix: "https://yandex.ru/search/?text=")
]

func encodeQuery(_ s: String) -> String {
    s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
}

/// Устройства домашней сети открываются по http, остальное по https.
func withScheme(_ address: String) -> String {
    let hostPort = address.split(whereSeparator: { "/?#".contains($0) }).first.map(String.init) ?? address
    return (PS4.normalize(hostPort) != nil ? "http://" : "https://") + address
}

/// У PS4DM нет https: чинит, например, избранное вида https://192.168.0.175:8130.
func fixPS4Address(_ url: String) -> String {
    guard url.lowercased().hasPrefix("https://") else { return url }
    let rest = String(url.dropFirst(8))
    let hostPort = rest.split(whereSeparator: { "/?#".contains($0) }).first.map(String.init) ?? rest
    return hostPort.hasSuffix(":8130") && PS4.normalize(hostPort) != nil ? "http://" + rest : url
}

func toURLOrSearch(_ text: String, engine: String) -> String {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if matches(t, "^https?://\\S+$") { return t }
    let host = "^(localhost|[\\p{L}0-9-]+(\\.[\\p{L}0-9-]+)*\\.\\p{L}{2,}|\\d{1,3}(\\.\\d{1,3}){3})(:\\d+)?([/?#].*)?$"
    if !t.contains(" ") && matches(t, host) { return withScheme(t) }
    if let u = linksIn(t).first, u.count > t.count / 2 { return u }
    let prefix = engineList.first { $0.id == engine }?.prefix ?? engineList[0].prefix
    return prefix + encodeQuery(t)
}

// MARK: тексты

func stateRu(_ state: String) -> String {
    let names = ["queued": "Ждёт очереди", "running": "Загружается", "paused": "Пауза", "done": "Готово",
                 "failed": "Ошибка", "tb_adding": "TorBox: добавляется", "tb_waiting": "TorBox загружает",
                 "tb_choose": "TorBox: выберите файлы", "tb_failed": "Ошибка TorBox"]
    return names[state] ?? state
}

/// Частые куски сообщений PS4DM. Длинные идут первыми.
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

/// Что означает код отказа TorBox.
func torBoxReason(_ message: String) -> String? {
    guard message.contains("TorBox"),
          let r = message.range(of: "\\(([A-Z][A-Z_]{3,})\\)\\s*$", options: .regularExpression) else { return nil }
    let code = message[r].trimmingCharacters(in: CharacterSet(charactersIn: "() \n"))
    switch code {
    case "UNSUPPORTED_SITE": return "TorBox не поддерживает этот сайт. Отключите TorBox и отправьте ссылку снова."
    case "LINK_OFFLINE": return "TorBox сообщает, что файл недоступен: возможно, его удалили."
    case "INVALID_LINK": return "TorBox не принимает эту ссылку."
    case "TEMPORARILY_DISABLED": return "TorBox временно отключил этот сайт. Попробуйте позже или без TorBox."
    case "DOWNLOAD_TOO_LARGE": return "Файл больше, чем разрешает ваш тариф TorBox."
    case "ACTIVE_LIMIT": return "Достигнут лимит одновременных загрузок тарифа TorBox."
    case "MONTHLY_LIMIT": return "Месячный лимит TorBox исчерпан."
    case "COOLDOWN_LIMIT": return "Аккаунт TorBox в периоде ожидания. Попробуйте позже."
    case "PLAN_RESTRICTED_FEATURE": return "Ваш тариф TorBox это не включает."
    case "BAD_TOKEN", "NO_AUTH", "AUTH_ERROR": return "TorBox не принял API-ключ. Проверьте ключ."
    case "BOZO_TORRENT", "BOZO_NZB", "BOZO_FILE": return "TorBox не смог прочитать этот файл."
    case "DUPLICATE_ITEM": return "Это уже есть в вашем аккаунте TorBox."
    case "DOWNLOAD_SERVER_ERROR", "NO_SERVERS_AVAILABLE_ERROR", "DATABASE_ERROR", "UNKNOWN_ERROR":
        return "Проблема на стороне TorBox. Попробуйте позже."
    default: return nil
    }
}

/// Коды ошибок установки PS4, читаются так же, как на странице PS4DM.
func installReason(_ code: UInt32) -> String {
    switch code {
    case 0x80990015, 0x80990088:
        return "PS4 отказала: скорее всего, уже установлено. Если это обновление или DLC, проверьте, что игра установлена."
    case 0x80f00612:
        return "PS4 отказала: не подходит к установленной игре. Код CUSA должен совпадать, а игра и обновление должны быть из одного источника. (0x80f00612)"
    case 0xd1c0000e:
        return "DLC не установилось. Сначала установите игру, потом DLC снова."
    default:
        return "PS4 не смогла установить (0x\(String(code, radix: 16)))."
    }
}

/// Кончилось место или нет записи в папку: может помочь другая папка.
func isFolderProblem(_ message: String) -> Bool {
    let m = message.lowercased()
    return ["not enough space", "drive full", "no space left", "cannot write", "writing failed",
            "espaço insuficiente", "disco cheio"].contains { m.contains($0) }
}

// MARK: слежение за приставкой

struct Trouble {
    enum Kind { case download, torboxFailed, torboxChoose, extraction, needPassword, install }
    let kind: Kind
    let key: String
    var num = 0
    var name = ""
    var error = ""
    var url = ""
    var path = ""
    var passError = 0
    var pageError = false
    var code: UInt32 = 0

    var said: String { "\(error)|\(passError)|\(code)" }

    var title: String {
        switch kind {
        case .torboxFailed: return "Ошибка TorBox"
        case .torboxChoose: return "TorBox: выберите файлы"
        case .extraction: return "Не удалось распаковать"
        case .needPassword: return "Архиву нужен пароль"
        case .install: return "Не удалось установить"
        case .download: return "Загрузка не удалась"
        }
    }
}

func dictionaries(_ v: Any?) -> [[String: Any]] { v as? [[String: Any]] ?? [] }
func str(_ d: [String: Any], _ k: String) -> String { d[k] as? String ?? "" }
func num(_ d: [String: Any], _ k: String) -> Int64 { (d[k] as? NSNumber)?.int64Value ?? 0 }

func troubles(_ state: [String: Any], _ extractions: [[String: Any]]?) -> [Trouble] {
    var out: [Trouble] = []
    for d in dictionaries(state["downloads"]) where str(d, "state") == "failed" {
        var t = Trouble(kind: .download, key: "d\(num(d, "id"))")
        t.num = Int(num(d, "id"))
        t.url = str(d, "url")
        t.name = [str(d, "name"), fileName(t.url), str(d, "host")].first { !$0.isEmpty } ?? ""
        t.error = str(d, "error")
        t.passError = Int(num(d, "pass_error"))
        t.pageError = d["page_error"] as? Bool ?? false
        out.append(t)
    }
    for d in dictionaries(state["torbox"]) {
        let s = str(d, "state")
        guard s == "failed" || s == "choose" else { continue }
        var t = Trouble(kind: s == "failed" ? .torboxFailed : .torboxChoose, key: "t\(num(d, "id"))")
        t.num = Int(num(d, "id"))
        t.name = str(d, "name")
        t.error = s == "failed" ? str(d, "error") : ""
        out.append(t)
    }
    for d in extractions ?? [] where ["failed", "missing"].contains(str(d, "state")) {
        var t = Trouble(kind: .extraction, key: "x\(num(d, "id"))")
        t.num = Int(num(d, "id"))
        t.name = str(d, "name")
        t.error = str(d, "error")
        out.append(t)
    }
    for path in state["needpw"] as? [String] ?? [] {
        var t = Trouble(kind: .needPassword, key: "p" + path)
        t.path = path
        t.name = (path as NSString).lastPathComponent
        out.append(t)
    }
    if let d = state["install"] as? [String: Any], str(d, "state") == "error" {
        var t = Trouble(kind: .install, key: "i" + str(d, "name"))
        t.name = str(d, "name")
        t.code = UInt32(truncatingIfNeeded: num(d, "error"))
        out.append(t)
    }
    return out
}

/// Делает ли приставка ещё что-то, что может не получиться.
func isBusy(_ state: [String: Any]) -> Bool {
    if dictionaries(state["downloads"]).contains(where: { ["running", "queued"].contains(str($0, "state")) }) { return true }
    if dictionaries(state["torbox"]).contains(where: { ["adding", "waiting"].contains(str($0, "state")) }) { return true }
    if let j = state["job"] as? [String: Any], str(j, "state") == "running" { return true }
    if let i = state["install"] as? [String: Any], str(i, "state") == "installing" { return true }
    return false
}
