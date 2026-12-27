import SwiftUI

private var ps4: PS4 {
    PS4(address: UserDefaults.standard.string(forKey: "address") ?? "",
        code: UserDefaults.standard.string(forKey: "code") ?? "")
}

struct MoreView: View {
    @EnvironmentObject var b: Browser
    @AppStorage("ownRules") private var own = ""
    @AppStorage("allowedSites") private var allowed = ""
    @State private var limit = ""
    @State private var key = ""
    @State private var jobs: [[String: Any]] = []
    @State private var status = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("PS4") {
                    NavigationLink("Папка для загрузок") { FoldersView() }
                    TextField("Лимит скорости, МБ/с (0 = без лимита)", text: $limit).keyboardType(.numberPad)
                    Button("Применить лимит") {
                        if let n = Int(limit), n >= 0 { send("/api/settings", ["limit": n * 1_048_576]) }
                    }
                    SecureField("API-ключ TorBox", text: $key)
                    Button("Сохранить ключ") { send("/api/torbox/key", ["key": key]) }
                    Button("TorBox при ошибке: включить") { send("/api/settings", ["tb_fallback": true]) }
                    Button("TorBox при ошибке: выключить") { send("/api/settings", ["tb_fallback": false]) }
                    Text(status)
                }
                Section("Задачи TorBox (свайп удаляет)") {
                    ForEach(jobs.indices, id: \.self) { i in row(jobs[i]) }
                        .onDelete { set in
                            for i in set { send("/api/torbox/\(jobs[i]["id"] as? Int ?? 0)", nil, "DELETE") }
                            jobs.remove(atOffsets: set)
                        }
                    Button("Обновить список") { Task { await load() } }
                }
                Section("Блокировщик рекламы") {
                    TextField("Свои домены для блокировки", text: $own, axis: .vertical)
                    TextField("Сайты-исключения", text: $allowed, axis: .vertical)
                    Button("Включить / обновить") { Task { await b.updateFilters(own: own, allowed: allowed) } }
                    Button("Выключить") { b.disableFilters() }
                    Text(b.status)
                }
                Section("Данные") {
                    NavigationLink("Настройки и резервная копия") { ExtrasView() }
                    NavigationLink("Избранное") {
                        List {
                            ForEach(b.favorites, id: \.self) { Text($0) }
                                .onDelete { b.favorites.remove(atOffsets: $0) }
                                .onMove { b.favorites.move(fromOffsets: $0, toOffset: $1) }
                        }.toolbar { EditButton() }
                    }
                    ShareLink("Экспорт ссылок", item: b.links.map(\.url).joined(separator: "\n"))
                }
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .navigationTitle("Ещё")
        }
    }

    private func row(_ j: [String: Any]) -> some View {
        let name = j["name"] as? String ?? "TorBox"
        let state = stateRu(j["state"] as? String ?? "")
        let why = j["error"] as? String ?? ""
        return Text("\(name): \(state) \(why)")
    }

    private func send(_ path: String, _ body: [String: Any]?, _ method: String = "POST") {
        Task {
            do { try await ps4.call(path, method: method, body: body); status = "Готово" }
            catch { status = error.localizedDescription }
        }
    }

    private func load() async {
        do { jobs = try await ps4.call("/api/state")["torbox"] as? [[String: Any]] ?? [] }
        catch { status = error.localizedDescription }
    }
}

struct FoldersView: View {
    @AppStorage("dir") private var dir = "/data"
    @State private var names: [String] = []
    @State private var newName = ""
    @State private var error = ""

    var body: some View {
        List {
            Text("Выбрано: \(dir)")
            HStack {
                ForEach(["/data", "/mnt/usb0", "/mnt/usb1"], id: \.self) { p in
                    Button(p) { dir = p }.buttonStyle(.bordered)
                }
            }
            Button("Наверх") { dir = (dir as NSString).deletingLastPathComponent }.disabled(dir == "/")
            ForEach(names, id: \.self) { n in
                Button(n) { dir = (dir as NSString).appendingPathComponent(n) }
            }
            TextField("Новая папка", text: $newName)
            Button("Создать") { create() }.disabled(newName.isEmpty)
            Text(error).foregroundStyle(.red)
        }
        .task(id: dir) { await load() }
    }

    private func create() {
        let path = (dir as NSString).appendingPathComponent(newName)
        Task {
            do {
                try await ps4.call("/api/fs/mkdir", method: "POST", body: ["path": path])
                newName = ""
                await load()
            } catch { self.error = error.localizedDescription }
        }
    }

    private func load() async {
        names = []
        let q = dir.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        do {
            let entries = try await ps4.call("/api/fs/list?path=\(q)")["entries"] as? [[String: Any]] ?? []
            names = entries.filter { $0["dir"] as? Bool == true }.compactMap { $0["name"] as? String }
            error = ""
        } catch { self.error = error.localizedDescription }
    }
}
