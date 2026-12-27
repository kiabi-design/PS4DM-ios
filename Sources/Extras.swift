import SwiftUI
import WebKit
import UniformTypeIdentifiers

func sendToPS4(_ link: Link, password: String = "", sha: String = "") async throws {
    let d = UserDefaults.standard
    let torbox = d.bool(forKey: "torbox")
    var body: [String: Any] = [torbox ? "link" : "url": link.url, "dir": d.string(forKey: "dir") ?? "/data"]
    let connections = d.integer(forKey: "connections")
    if connections > 0 { body["connections"] = connections }
    if !torbox {
        if !sha.isEmpty { body["sha256"] = sha }
        if let v = link.page { body["referer"] = v }
        if let v = link.agent { body["agent"] = v }
        if let v = link.cookie, !v.isEmpty, v.utf8.count < 4000 { body["cookie"] = v }
    }
    if d.bool(forKey: "install") {
        body["after"] = true
        if !password.isEmpty { body["after_pw"] = password }
        if d.bool(forKey: "delete") { body["after_del"] = true }
    }
    let ps4 = PS4(address: d.string(forKey: "address") ?? "", code: d.string(forKey: "code") ?? "")
    try await ps4.call(torbox ? "/api/torbox" : "/api/downloads", method: "POST", body: body)
}

private let engines = ["DuckDuckGo": "https://duckduckgo.com/?q=", "Google": "https://www.google.com/search?q=",
                       "Bing": "https://www.bing.com/search?q=", "Яндекс": "https://yandex.ru/search/?text="]

func searchURL(_ query: String) -> URL? {
    let base = engines[UserDefaults.standard.string(forKey: "engine") ?? ""] ?? engines["DuckDuckGo"]!
    return URL(string: base + (query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""))
}

func linksIn(_ text: String) -> [String] {
    text.split(whereSeparator: \.isWhitespace).map(String.init)
        .filter { $0.lowercased().hasPrefix("http://") || $0.lowercased().hasPrefix("https://") }
}

extension Browser {
    func add(_ urls: [String]) {
        for u in urls.reversed() where !links.contains(where: { $0.url == u }) {
            links.insert(Link(url: u), at: 0)
        }
    }

    /// ps4dm://add?url=... или текстовый файл со ссылками. Сами на PS4 не отправляются.
    func receive(_ url: URL) {
        if url.isFileURL {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let text = try? String(contentsOf: url, encoding: .utf8) { add(linksIn(text)) }
        } else if let v = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "url" })?.value {
            add(linksIn(v))
        }
        screen = 1
    }

    func openPS4Page() {
        guard let host = PS4.normalize(UserDefaults.standard.string(forKey: "address") ?? "") else {
            notice = "Сначала укажите адрес PS4"
            return
        }
        open("http://" + host)
        screen = 0
    }

    func clearData() async {
        await WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                                                      modifiedSince: .distantPast)
        notice = "Cookies и кеш очищены"
    }
}

struct ExtrasView: View {
    @EnvironmentObject var b: Browser
    @AppStorage("autoSend") private var autoSend = false
    @AppStorage("engine") private var engine = "DuckDuckGo"
    @AppStorage("theme") private var theme = ""
    @State private var backup: URL?
    @State private var importing = false

    // код с телевизора в копию не попадает
    private let keys = ["address", "dir", "connections", "install", "delete", "torbox",
                        "autoSend", "engine", "theme", "ownRules", "allowedSites"]

    var body: some View {
        Form {
            Section {
                Toggle("Отправлять на PS4 автоматически", isOn: $autoSend)
            } footer: {
                Text("Только когда вы нажали на скачивание. Ссылки, найденные в коде страницы, не отправляются.")
            }
            Picker("Поисковик", selection: $engine) {
                ForEach(engines.keys.sorted(), id: \.self) { Text($0).tag($0) }
            }
            Picker("Тема", selection: $theme) {
                Text("Как в системе").tag("")
                Text("Светлая").tag("light")
                Text("Тёмная").tag("dark")
            }
            Button("Открыть страницу PS4DM") { b.openPS4Page() }
            Button("Очистить cookies и кеш", role: .destructive) { Task { await b.clearData() } }
            Section("Резервная копия") {
                Button("Создать копию") { makeBackup() }
                if let backup { ShareLink("Сохранить файл", item: backup) }
                Button("Восстановить из файла") { importing = true }
            }
        }
        .navigationTitle("Настройки")
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { restore($0) }
    }

    private func makeBackup() {
        let d = UserDefaults.standard
        var settings: [String: Any] = [:]
        for k in keys { if let v = d.object(forKey: k) { settings[k] = v } }
        let all: [String: Any] = ["settings": settings, "favorites": b.favorites, "links": b.links.map(\.url)]
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ps4dm-backup.json")
        do {
            try JSONSerialization.data(withJSONObject: all).write(to: file)
            backup = file
        } catch { b.notice = error.localizedDescription }
    }

    private func restore(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url),
              let all = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let settings = all["settings"] as? [String: Any] else {
            b.notice = "Это не файл копии PS4DM"
            return
        }
        for k in keys { if let v = settings[k] { UserDefaults.standard.set(v, forKey: k) } }
        for f in all["favorites"] as? [String] ?? [] where !b.favorites.contains(f) { b.favorites.append(f) }
        b.add(all["links"] as? [String] ?? [])
        b.notice = "Восстановлено"
    }
}
