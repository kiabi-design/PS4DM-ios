import SwiftUI
import CryptoKit
import CommonCrypto

/// Резервная копия в том же формате, что у Android-версии: копии переносятся между телефонами.
/// Адрес PS4, код с ТВ и пароль архива в неё не попадают.
@MainActor enum Backup {
    private static let d = UserDefaults.standard
    // имя файла настроек Android -> (ключ Android, ключ iOS, тип)
    private static let map: [(String, String, String, String)] = [
        ("settings", "search_engine", "engine", "s"), ("settings", "theme", "theme", "s"),
        ("settings", "auto_send", "autoSend", "b"), ("settings", "confirmed_only", "confirmed_only", "b"),
        ("settings", "clipboard_detect", "clipboard_detect", "b"), ("settings", "save_history", "save_history", "b"),
        ("settings", "desktop", "desktop", "b"),
        ("adblock", "enabled", "adblockEnabled", "b"), ("adblock", "cosmetic", "cosmetic", "b"),
        ("adblock", "auto_update", "auto_update", "b"), ("adblock", "my_rules", "my_rules", "s"),
        ("adblock", "allowed_sites", "allowed_sites", "ss"),
        ("passwords", "offer_save", "offer_save", "b"), ("passwords", "offer_fill", "offer_fill", "b"),
        ("passwords", "auto_fill", "auto_fill", "b"), ("passwords", "never", "never", "ss")
    ]

    static func start() {
        ask("Включить сохранённые пароли?", "Они будут зашифрованы паролем копии. Без него их не прочитать.", [
            Choice(title: "С паролями") { _ in authenticate("Чтобы сохранить пароли в копию") { askNewPassword() } },
            Choice(title: "Без паролей") { _ in write(nil) },
            Choice(title: "Отмена", style: .cancel)
        ])
    }

    private static func askNewPassword() {
        ask("Пароль копии", "Не менее 6 символов. Восстановить забытый пароль нельзя.",
            fields: [Field(hint: "Пароль копии", secure: true), Field(hint: "Повторите пароль", secure: true)], [
            Choice(title: "OK") { v in
                if v[0].count < 6 { toast("Нужно не менее 6 символов") }
                else if v[0] != v[1] { toast("Пароли не совпадают") }
                else { write(v[0]) }
            },
            Choice(title: "Отмена", style: .cancel)
        ])
    }

    private static func write(_ password: String?) {
        var prefs: [String: [String: Any]] = ["settings": [:], "favorites": [:], "adblock": [:], "passwords": [:], "site_permissions": [:]]
        for (group, key, mine, type) in map {
            guard var value = d.object(forKey: mine) else { continue }
            if mine == "engine" { value = Browser.engineID(value as? String ?? "") }
            prefs[group]?[key] = ["t": type, "v": value]
        }
        func text<T: Encodable>(_ value: T) -> String {
            String(decoding: (try? JSONEncoder().encode(value)) ?? Data(), as: UTF8.self)
        }
        prefs["favorites"]?["items"] = ["t": "s", "v": text(Library.shared.favorites)]
        prefs["adblock"]?["lists"] = ["t": "s", "v": text(Adblock.shared.lists)]
        for (k, v) in d.dictionary(forKey: "site_permissions") as? [String: String] ?? [:] {
            prefs["site_permissions"]?[k] = ["t": "s", "v": v]
        }
        var root: [String: Any] = ["app": "PS4DMCompanion", "format": 1, "created": Int64(nowMs()), "version": "1.1", "prefs": prefs]
        do {
            root["history"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Library.shared.history))
            if let password {
                let creds = Passwords.shared.list.map { ["host": $0.host, "user": $0.user, "pass": $0.pass] }
                root["passwords"] = try encrypt(JSONSerialization.data(withJSONObject: creds), password)
            }
            let day = DateFormatter()
            day.locale = Locale(identifier: "en_US_POSIX")
            day.dateFormat = "yyyy-MM-dd"
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("PS4DMCompanion-backup-\(day.string(from: Date())).json")
            try JSONSerialization.data(withJSONObject: root, options: .prettyPrinted).write(to: file)
            share([file])
        } catch { toast("Не удалось сохранить копию") }
    }

    private static func key(_ password: String, salt: Data, rounds: Int, kdf: String) -> SymmetricKey? {
        var out = [UInt8](repeating: 0, count: 32)
        let prf = kdf.hasSuffix("SHA1") ? kCCPRFHmacAlgSHA1 : kCCPRFHmacAlgSHA256
        let status = salt.withUnsafeBytes { s in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
                                 s.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                 CCPseudoRandomAlgorithm(prf), UInt32(rounds), &out, 32)
        }
        return status == 0 ? SymmetricKey(data: out) : nil
    }

    private static func encrypt(_ plain: Data, _ password: String) throws -> [String: Any] {
        let salt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        guard let k = key(password, salt: salt, rounds: 120_000, kdf: "SHA256") else { throw CocoaError(.coderInvalidValue) }
        let box = try AES.GCM.seal(plain, using: k)
        return ["kdf": "PBKDF2WithHmacSHA256", "iter": 120_000, "salt": salt.base64EncodedString(),
                "iv": box.nonce.withUnsafeBytes { Data($0) }.base64EncodedString(),
                "data": (box.ciphertext + box.tag).base64EncodedString()]
    }

    private static func decrypt(_ o: [String: Any], _ password: String) -> [[String: Any]]? {
        guard let salt = Data(base64Encoded: str(o, "salt")), let iv = Data(base64Encoded: str(o, "iv")),
              let data = Data(base64Encoded: str(o, "data")), data.count > 16,
              let k = key(password, salt: salt, rounds: Int(num(o, "iter")), kdf: str(o, "kdf")),
              let nonce = try? AES.GCM.Nonce(data: iv),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: data.dropLast(16), tag: data.suffix(16)),
              let plain = try? AES.GCM.open(box, using: k) else { return nil }
        return (try? JSONSerialization.jsonObject(with: plain)) as? [[String: Any]]
    }

    static func restore(_ result: Result<URL, Error>, browser: Browser) {
        guard case .success(let url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), data.count < 20_000_000,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            toast("Это не файл копии PS4DM")
            return
        }
        if root["app"] as? String == "PS4DMCompanion" {
            if let secret = root["passwords"] as? [String: Any] { askRestorePassword(root, secret) }
            else { confirmRestore(root, []) }
        } else if let settings = root["settings"] as? [String: Any] {
            restoreOld(root, settings)
        } else {
            toast("Это не файл копии PS4DM")
        }
    }

    // копии прежней iOS-версии
    private static func restoreOld(_ root: [String: Any], _ settings: [String: Any]) {
        for k in ["address", "dir", "connections", "install", "delete", "torbox", "autoSend", "engine", "theme", "ownRules", "allowedSites"] {
            if let v = settings[k] { d.set(v, forKey: k) }
        }
        let library = Library.shared
        for f in root["favorites"] as? [String] ?? [] where !library.favorites.contains(where: { $0.url == f }) {
            library.favorites.append(Favorite(title: siteName(f), url: f))
        }
        library.add(root["links"] as? [String] ?? [])
        toast("Восстановлено")
    }

    private static func askRestorePassword(_ root: [String: Any], _ secret: [String: Any]) {
        ask("Пароль копии", "В копии есть сохранённые пароли.", fields: [Field(hint: "Пароль копии", secure: true)], [
            Choice(title: "OK") { v in
                if let creds = decrypt(secret, v[0]) { confirmRestore(root, creds) }
                else { toast("Неверный пароль копии"); askRestorePassword(root, secret) }
            },
            Choice(title: "Пропустить пароли") { _ in confirmRestore(root, []) },
            Choice(title: "Отмена", style: .cancel)
        ])
    }

    private static func confirmRestore(_ root: [String: Any], _ creds: [[String: Any]]) {
        confirm("Настройки, избранное, блокировщик и история будут заменены данными из копии. Пароли из копии добавятся к вашим.",
                yes: "Восстановить") {
            apply(root, creds)
        }
    }

    private static func apply(_ root: [String: Any], _ creds: [[String: Any]]) {
        let prefs = root["prefs"] as? [String: Any] ?? [:]
        func value(_ group: String, _ key: String) -> Any? {
            ((prefs[group] as? [String: Any])?[key] as? [String: Any])?["v"]
        }
        for (group, key, mine, _) in map {
            if let v = value(group, key) { d.set(v, forKey: mine) } else { d.removeObject(forKey: mine) }
        }
        if let items = value("favorites", "items") as? String,
           let favorites = loadJSON([Favorite].self, Data(items.utf8)) {
            Library.shared.favorites = favorites
        }
        if let lists = value("adblock", "lists") as? String {
            // в копии Android у списков те же поля
            d.set(Data(lists.utf8), forKey: "adblockLists")
        }
        var permissions: [String: String] = [:]
        for (k, v) in prefs["site_permissions"] as? [String: Any] ?? [:] {
            if let s = (v as? [String: Any])?["v"] as? String { permissions[k] = s }
        }
        d.set(permissions, forKey: "site_permissions")
        if let history = root["history"], let data = try? JSONSerialization.data(withJSONObject: history),
           let entries = loadJSON([HistoryEntry].self, data) {
            Library.shared.history = entries
        }
        for c in creds where !str(c, "host").isEmpty && !str(c, "pass").isEmpty {
            Passwords.shared.save(host: str(c, "host"), user: str(c, "user"), pass: str(c, "pass"))
        }
        Task { await Adblock.shared.restored() }
        toast(creds.isEmpty ? "Копия восстановлена" : "Копия восстановлена, паролей: \(creds.count)")
    }
}
