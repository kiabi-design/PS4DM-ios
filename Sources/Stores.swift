import Foundation
import Security

struct Grab: Identifiable, Codable, Equatable {
    var id: String { url }
    var url: String
    var page: String?
    var cookie: String?
    var agent: String?
    var hidden: Bool?      // из инкогнито: на диск не пишется
    var name: String?
    var source: String?
    var size: Int64?
    var confirmed: Bool?
    var sent: Bool?
    var time: Double?

    var title: String { name ?? (fileName(url).isEmpty ? url : fileName(url)) }
}

struct Favorite: Identifiable, Codable, Equatable {
    var id: String { url + "|" + title }
    var title: String
    var url: String
}

struct HistoryEntry: Identifiable, Codable, Equatable {
    var id: String { url }
    var url: String
    var name: String
    var page: String?
    var size: Int64?
    var time: Double
}

func loadJSON<T: Decodable>(_ type: T.Type, _ data: Data?) -> T? {
    data.flatMap { try? JSONDecoder().decode(T.self, from: $0) }
}

private func dataFile(_ name: String) -> URL {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent(name)
}

/// История ссылок, избранное и пойманные ссылки.
@MainActor final class Library: ObservableObject {
    static let shared = Library()
    private let d = UserDefaults.standard

    @Published var links: [Grab] = [] {
        didSet {
            let safe = links.filter { $0.hidden != true }.prefix(200).map { g -> Grab in
                var c = g
                c.cookie = nil
                c.agent = nil
                return c
            }
            d.set(try? JSONEncoder().encode(safe), forKey: "links")
        }
    }
    @Published var favorites: [Favorite] = [] {
        didSet { d.set(try? JSONEncoder().encode(favorites), forKey: "favItems") }
    }
    @Published var history: [HistoryEntry] = [] {
        didSet { try? JSONEncoder().encode(history).write(to: dataFile("links-history.json"), options: .atomic) }
    }

    private init() {
        links = loadJSON([Grab].self, d.data(forKey: "links")) ?? []
        if let saved = loadJSON([Favorite].self, d.data(forKey: "favItems")) {
            favorites = saved
        } else {
            favorites = (d.stringArray(forKey: "favorites") ?? []).map { Favorite(title: siteName($0), url: $0) }
        }
        history = loadJSON([HistoryEntry].self, try? Data(contentsOf: dataFile("links-history.json"))) ?? []
    }

    func record(_ g: Grab) {
        if g.hidden == true || !(d.object(forKey: "save_history") as? Bool ?? true) { return }
        var list = history.filter { $0.url != g.url }
        list.insert(HistoryEntry(url: g.url, name: g.title, page: g.page, size: g.size, time: nowMs()), at: 0)
        history = Array(list.prefix(1000))
    }

    func add(_ urls: [String]) {
        var list = links
        for u in urls.reversed() where !list.contains(where: { $0.url == u }) {
            list.insert(Grab(url: u, source: "page", confirmed: true, time: nowMs()), at: 0)
        }
        links = list
    }

    func markSent(_ url: String) {
        if let i = links.firstIndex(where: { $0.url == url }) { links[i].sent = true }
    }

    func favorite(for url: String) -> Favorite? {
        let h = cleanHost(url)
        return h.isEmpty ? nil : favorites.first { cleanHost($0.url) == h }
    }

    /// Добавить (old == nil) или изменить избранное.
    func edit(_ old: Favorite?, url: String = "") {
        ask(old == nil ? "Добавить в избранное" : "Изменить", nil, fields: [
            Field(hint: "Название", value: old?.title ?? (url.isEmpty ? "" : siteName(url))),
            Field(hint: "Ссылка на сайт", value: old?.url ?? (url.isEmpty ? "" : siteRoot(url)))
        ], [Choice(title: "Сохранить") { [self] values in
            var u = values[1].trimmingCharacters(in: .whitespaces)
            if u.isEmpty { return }
            if !u.contains("://") { u = withScheme(u) }
            let name = values[0].isEmpty ? siteName(u) : values[0]
            if let old, let i = favorites.firstIndex(of: old) { favorites[i] = Favorite(title: name, url: u) }
            else { favorites.append(Favorite(title: name, url: u)) }
        }, Choice(title: "Отмена", style: .cancel)])
    }

    func remove(_ f: Favorite) {
        guard let i = favorites.firstIndex(of: f) else { return }
        favorites.remove(at: i)
        toast("Удалено из избранного", action: "Отменить") { [self] in
            favorites.insert(f, at: min(i, favorites.count))
        }
    }
}

// MARK: Связка ключей

enum Keychain {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "local.ps4dm",
         kSecAttrAccount as String: key]
    }

    static func read(_ key: String) -> Data? {
        var q = query(key)
        q[kSecReturnData as String] = true
        var out: AnyObject?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    static func write(_ key: String, _ data: Data) {
        let attributes: [String: Any] = [kSecValueData as String: data,
                                         kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        if SecItemUpdate(query(key) as CFDictionary, attributes as CFDictionary) == errSecItemNotFound {
            SecItemAdd(query(key).merging(attributes) { _, new in new } as CFDictionary, nil)
        }
    }
}

struct Cred: Identifiable, Codable, Equatable {
    var id = UUID().uuidString
    var host: String
    var user: String
    var pass: String
    var used: Double = 0
}

@MainActor final class Passwords: ObservableObject {
    static let shared = Passwords()
    @Published private(set) var list: [Cred]

    private init() {
        list = loadJSON([Cred].self, Keychain.read("passwords")) ?? []
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(list) { Keychain.write("passwords", data) }
    }

    private static func flag(_ key: String) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
    var offerSave: Bool { Self.flag("offer_save") }
    var offerFill: Bool { Self.flag("offer_fill") }
    var autoFill: Bool { Self.flag("auto_fill") }
    var never: [String] {
        get { UserDefaults.standard.stringArray(forKey: "never") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "never"); objectWillChange.send() }
    }

    func forHost(_ host: String) -> [Cred] {
        list.filter { $0.host == host }.sorted { $0.used > $1.used }
    }

    func save(host: String, user: String, pass: String) {
        if let i = list.firstIndex(where: { $0.host == host && $0.user == user }) {
            list[i].pass = pass
            list[i].used = nowMs()
        } else {
            list.append(Cred(host: host, user: user, pass: pass, used: nowMs()))
        }
        persist()
    }

    func update(_ c: Cred) {
        if let i = list.firstIndex(where: { $0.id == c.id }) { list[i] = c; persist() }
    }

    func touch(_ c: Cred) {
        var n = c
        n.used = nowMs()
        update(n)
    }

    func remove(_ c: Cred) {
        list.removeAll { $0.id == c.id }
        persist()
        toast("Вход удалён", action: "Отменить") { [self] in
            list.append(c)
            persist()
        }
    }
}
