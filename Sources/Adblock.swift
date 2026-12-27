import SwiftUI
import WebKit

struct FilterList: Identifiable, Codable {
    var id: String
    var name: String
    var url: String
    var enabled: Bool
    var builtin: Bool
    var updated: Double?
    var rules: Int?
    var error: String?
}

/// Списки фильтров (загрузка, обновление, включение) и скомпилированные правила WebKit.
@MainActor final class Adblock: ObservableObject {
    static let shared = Adblock()
    private let d = UserDefaults.standard

    @Published var lists: [FilterList] = [] {
        didSet { d.set(try? JSONEncoder().encode(lists), forKey: "adblockLists") }
    }
    @Published private(set) var busy = false
    private(set) var compiled: [WKContentRuleList] = []
    private(set) var filters = Filters()
    var changed: () -> Void = {}
    private var again = false

    var enabled: Bool {
        get { d.object(forKey: "adblockEnabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "adblockEnabled"); objectWillChange.send(); Task { await reload() } }
    }
    var cosmetic: Bool {
        get { d.object(forKey: "cosmetic") as? Bool ?? true }
        set { d.set(newValue, forKey: "cosmetic"); objectWillChange.send(); changed() }
    }
    var autoUpdate: Bool {
        get { d.object(forKey: "auto_update") as? Bool ?? true }
        set { d.set(newValue, forKey: "auto_update"); objectWillChange.send() }
    }
    var myRules: String {
        get { d.string(forKey: "my_rules") ?? Self.oldOwnRules() }
        set { d.set(newValue, forKey: "my_rules"); objectWillChange.send(); Task { await reload() } }
    }
    var allowedSites: [String] {
        get { d.stringArray(forKey: "allowed_sites") ?? Self.words("allowedSites") }
        set { d.set(newValue.sorted(), forKey: "allowed_sites"); objectWillChange.send(); changed() }
    }
    var ruleCount: Int { lists.filter(\.enabled).reduce(0) { $0 + ($1.rules ?? 0) } }

    // настройки прежней iOS-версии: домены через пробел
    private static func words(_ key: String) -> [String] {
        (UserDefaults.standard.string(forKey: key) ?? "").lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }
    private static func oldOwnRules() -> String { words("ownRules").map { "||\($0)^" }.joined(separator: "\n") }

    private static func defaults() -> [FilterList] {
        func make(_ id: String, _ name: String, _ url: String, _ on: Bool) -> FilterList {
            FilterList(id: id, name: name, url: url, enabled: on, builtin: true)
        }
        return [
            make("easylist", "EasyList", "https://easylist.to/easylist/easylist.txt", true),
            make("easyprivacy", "EasyPrivacy", "https://easylist.to/easylist/easyprivacy.txt", true),
            make("peterlowe", "Peter Lowe's Ad and tracking server list",
                 "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=adblockplus&showintro=0&mimetype=plaintext", true),
            make("ublock_badware", "uBlock filters – Badware risks", "https://ublockorigin.github.io/uAssets/filters/badware.txt", true),
            make("adguard_mobile", "AdGuard Mobile Ads", "https://filters.adtidy.org/extension/ublock/filters/11.txt", false),
            make("adguard_base", "AdGuard Base", "https://filters.adtidy.org/extension/ublock/filters/2.txt", false),
            make("ublock", "uBlock filters", "https://ublockorigin.github.io/uAssets/filters/filters.txt", false),
            make("liste_ar", "Liste AR (Arabic)", "https://easylist-downloads.adblockplus.org/Liste_AR.txt", false)
        ]
    }

    private init() {
        var saved = loadJSON([FilterList].self, d.data(forKey: "adblockLists")) ?? []
        for f in Self.defaults() where !saved.contains(where: { $0.id == f.id }) { saved.append(f) }
        lists = saved
    }

    private func file(_ id: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("filters")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(id.replacingOccurrences(of: "[^a-zA-Z0-9_]", with: "_", options: .regularExpression) + ".txt")
    }

    func start() async {
        await reload()
        await update(force: false)
    }

    /// Скачивает включённые списки: все (force) или только отсутствующие и старше 4 дней.
    func update(force: Bool) async {
        if !enabled { return }
        var fresh = false
        for f in lists where f.enabled {
            let missing = !FileManager.default.fileExists(atPath: file(f.id).path)
            let stale = nowMs() - (f.updated ?? 0) > 4 * 24 * 3600 * 1000
            if !force && !missing && !(autoUpdate && stale) { continue }
            busy = true
            var error: String?
            do {
                guard let url = URL(string: f.url) else { throw URLError(.badURL) }
                let (data, response) = try await URLSession.shared.data(from: url)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status != 200 || data.count < 20 || data.count > 30 * 1024 * 1024 {
                    error = "HTTP \(status)"
                } else {
                    try data.write(to: file(f.id), options: .atomic)
                    fresh = true
                }
            } catch let e { error = e.localizedDescription }
            if let i = lists.firstIndex(where: { $0.id == f.id }) {
                lists[i].error = error
                if error == nil { lists[i].updated = nowMs() }
            }
        }
        busy = false
        if fresh { await reload() }
    }

    /// Компилирует по одному набору правил на список; исключения добавляются в каждый.
    func reload() async {
        if busy { again = true; return }
        busy = true
        repeat {
            again = false
            await build()
        } while again
        busy = false
        changed()
    }

    private func build() async {
        guard let store = WKContentRuleListStore.default() else { return }
        if !enabled {
            compiled = []
            filters = Filters()
            return
        }
        var sources: [(String, String)] = lists.filter(\.enabled).compactMap { f in
            (try? String(contentsOf: file(f.id), encoding: .utf8)).map { (f.id, $0) }
        }
        sources.append(("mine", myRules))
        let input = sources
        let prepared = await Task.detached(priority: .utility) { () -> (Filters, [(String, Filters)]) in
            var all = Filters()
            var parts: [(String, Filters)] = []
            for (id, text) in input {
                var one = Filters()
                one.add(text)
                all.add(text)
                parts.append((id, one))
            }
            return (all, parts)
        }.value
        filters = prepared.0
        let exceptions = Array(filters.allow.prefix(5000))
        var result: [WKContentRuleList] = []
        for (id, one) in prepared.1 {
            let important = Array(one.important.prefix(1000))
            let rules = Array(one.block.prefix(60000)) + exceptions + important
            if let i = lists.firstIndex(where: { $0.id == id }) { lists[i].rules = one.ruleCount }
            if one.block.isEmpty && important.isEmpty { continue }
            let name = "ab-" + id
            let key = "hash-" + name
            guard let data = try? JSONSerialization.data(withJSONObject: rules, options: .sortedKeys),
                  let json = String(data: data, encoding: .utf8) else { continue }
            // не компилируем заново то, что не менялось
            let mark = "\(data.count)-\(data.reduce(UInt64(5381)) { ($0 &* 33) &+ UInt64($1) })"
            if d.string(forKey: key) == mark, let old = try? await store.contentRuleList(forIdentifier: name) {
                result.append(old)
                continue
            }
            do {
                if let list = try await store.compileContentRuleList(forIdentifier: name, encodedContentRuleList: json) {
                    result.append(list)
                    d.set(mark, forKey: key)
                }
            } catch let e {
                if let i = lists.firstIndex(where: { $0.id == id }) { lists[i].error = e.localizedDescription }
            }
        }
        compiled = result
    }

    func isAllowed(_ pageURL: String?) -> Bool {
        guard let pageURL else { return false }
        let allowed = allowedSites
        return Filters.chain(cleanHost(pageURL)).contains { allowed.contains($0) }
    }

    func setAllowed(_ pageURL: String, _ allow: Bool) {
        let host = cleanHost(pageURL)
        if host.isEmpty { return }
        var sites = allowedSites.filter { !Filters.chain(host).contains($0) }
        if allow { sites.append(host) }
        allowedSites = sites
    }

    func shouldBlock(_ url: String, page: String?) -> Bool {
        enabled && !isAllowed(page) && filters.isAdHost(url)
    }

    func css(_ pageURL: String) -> String {
        enabled && cosmetic && !isAllowed(pageURL) ? filters.css(for: cleanHost(pageURL)) : ""
    }

    func toggle(_ id: String, _ on: Bool) {
        guard let i = lists.firstIndex(where: { $0.id == id }) else { return }
        lists[i].enabled = on
        Task { await reload(); await update(force: false) }
    }

    func edit(_ old: FilterList?) {
        ask(old == nil ? "Добавить список фильтров" : "Изменить список", nil, fields: [
            Field(hint: "Название", value: old?.name ?? ""),
            Field(hint: "Адрес списка (https://…)", value: old?.url ?? "")
        ], [Choice(title: "Сохранить") { [self] values in
            var u = values[1].trimmingCharacters(in: .whitespaces)
            if !u.lowercased().hasPrefix("http") {
                if u.contains(".") && !u.contains(" ") { u = "https://" + u }
                else { toast("Введите корректную http(s)-ссылку"); return }
            }
            let name = values[0].isEmpty ? cleanHost(u) : values[0]
            if let old, let i = lists.firstIndex(where: { $0.id == old.id }) {
                lists[i].name = name
                if lists[i].url != u {
                    lists[i].url = u
                    lists[i].updated = nil
                    try? FileManager.default.removeItem(at: file(old.id))
                }
            } else {
                lists.append(FilterList(id: "custom_\(Int(nowMs()))", name: name, url: u, enabled: true, builtin: false))
            }
            Task { await update(force: false); await reload() }
        }, Choice(title: "Отмена", style: .cancel)])
    }

    func remove(_ f: FilterList) {
        confirm("Удалить «\(f.name)»?", yes: "Удалить") { [self] in
            lists.removeAll { $0.id == f.id }
            try? FileManager.default.removeItem(at: file(f.id))
            Task { await reload() }
        }
    }

    /// После восстановления копии списки скачиваются заново.
    func restored() async {
        var saved = loadJSON([FilterList].self, d.data(forKey: "adblockLists")) ?? []
        for f in Self.defaults() where !saved.contains(where: { $0.id == f.id }) { saved.append(f) }
        lists = saved
        for f in saved { try? FileManager.default.removeItem(at: file(f.id)) }
        await update(force: true)
        await reload()
    }
}

struct AdblockView: View {
    @ObservedObject var ab = Adblock.shared
    @State private var rules = ""

    var body: some View {
        Form {
            Section {
                Toggle("Блокировать рекламу", isOn: Binding(get: { ab.enabled }, set: { ab.enabled = $0 }))
                Toggle("Скрывать рекламные блоки", isOn: Binding(get: { ab.cosmetic }, set: { ab.cosmetic = $0 }))
                    .disabled(!ab.enabled)
                Toggle("Обновлять списки (раз в 4 дня)", isOn: Binding(get: { ab.autoUpdate }, set: { ab.autoUpdate = $0 }))
                Button("Обновить сейчас") { Task { await ab.update(force: true) } }.disabled(!ab.enabled || ab.busy)
            } footer: {
                HStack {
                    if ab.busy { ProgressView() }
                    Text(ab.enabled ? (ab.busy ? "Обновление фильтров…" : "Активно правил: \(ab.ruleCount)") : "Блокировщик выключен")
                }
            }
            Section("Списки фильтров") {
                ForEach(ab.lists) { f in
                    Toggle(isOn: Binding(get: { f.enabled }, set: { ab.toggle(f.id, $0) })) {
                        VStack(alignment: .leading) {
                            Text(f.builtin ? f.name : "\(f.name) · свой")
                            Text(subtitle(f)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!ab.enabled)
                    .swipeActions {
                        if !f.builtin {
                            Button("Удалить") { ab.remove(f) }.tint(.red)
                            Button("Изменить") { ab.edit(f) }
                        }
                    }
                }
                Button("Добавить список") { ab.edit(nil) }
            }
            Section("Мои фильтры") {
                TextEditor(text: $rules).font(.caption.monospaced()).frame(minHeight: 100)
                Button("Сохранить фильтры") { ab.myRules = rules; toast("Сохранено") }
                Text("По одному правилу в строке, формат Adblock Plus: ||ads.example.com^, example.com##.banner, @@||site.com^")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Сайты-исключения") {
                if ab.allowedSites.isEmpty {
                    Text("Реклама блокируется везде. Чтобы разрешить сайт, откройте его и выключите «Блокировать рекламу на сайте» в меню вкладки.")
                        .font(.caption)
                }
                ForEach(ab.allowedSites, id: \.self) { Text($0) }
                    .onDelete { set in
                        var sites = ab.allowedSites
                        sites.remove(atOffsets: set)
                        ab.allowedSites = sites
                    }
            }
        }
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .navigationTitle("Блокировщик рекламы")
        .onAppear { rules = ab.myRules }
    }

    private func subtitle(_ f: FilterList) -> String {
        if !f.enabled { return "Выключен" }
        let failed = f.error.map { "Ошибка: \($0)" }
        guard let updated = f.updated else { return failed ?? "Ещё не скачан" }
        return ["\(f.rules ?? 0) правил", agoText(updated), failed].compactMap { $0 }.joined(separator: " · ")
    }
}
