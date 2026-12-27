import SwiftUI
import UserNotifications

/// Отправка ссылок на приставку (перенос Ps4Ui): параметры, очередь, настройка связи.
@MainActor final class Sender: ObservableObject {
    static let shared = Sender()
    private let d = UserDefaults.standard

    struct Job {
        var link: Grab
        var direct = false          // повтор: прямая ссылка уже есть, без TorBox
        var replaces: Int?          // убрать эту неудавшуюся загрузку после отправки новой
    }

    /// Ссылки, ждущие в открытом окне параметров.
    @Published var waiting: [Job] = []
    private var optionsOpen = false
    private var sentBefore: [String: Grab] = [:]
    private var queue: Task<Void, Never>?

    var remembers: Bool { d.bool(forKey: "remember") }
    var summary: String {
        remembers ? "Отправляет сразу · \(d.string(forKey: "dir") ?? "/data")" : "Спрашивает перед отправкой"
    }

    private func present<V: View>(_ view: V, closed: @escaping () -> Void = {}) {
        guard let top = topController(), !(top is UIAlertController) else {
            Task {
                try? await Task.sleep(nanoseconds: 500_000_000)
                present(view, closed: closed)
            }
            return
        }
        let host = SheetController(rootView: view)
        host.closed = closed
        top.present(host, animated: true)
    }

    func dismissTop() { topController()?.dismiss(animated: true) }

    func showSetup(_ saved: (() -> Void)? = nil) {
        present(SetupView(saved: saved))
    }

    func showOptions() {
        if !PS4.isConfigured { showSetup { [self] in showOptions() }; return }
        if optionsOpen { return }
        optionsOpen = true
        present(OptionsView(sending: false)) { [self] in optionsOpen = false; waiting = [] }
    }

    func send(_ links: [Grab]) {
        enqueue(links.map { Job(link: $0) })
    }

    /// Неудавшуюся загрузку отправить снова, сначала выбрав папку.
    func resend(url: String, failed: Int) {
        var link = sentBefore[url] ?? Library.shared.links.first { $0.url == url } ?? Grab(url: url)
        link.url = url
        let job = Job(link: link, direct: true, replaces: failed)
        if optionsOpen { return }
        waiting = [job]
        openSending()
    }

    private func openSending() {
        optionsOpen = true
        present(OptionsView(sending: true)) { [self] in optionsOpen = false; waiting = [] }
    }

    private func enqueue(_ jobs: [Job]) {
        if jobs.isEmpty { return }
        if !PS4.isConfigured { showSetup { [self] in enqueue(jobs) }; return }
        if remembers {
            deliver(jobs)
        } else {
            for j in jobs where !waiting.contains(where: { $0.link.url == j.link.url }) { waiting.append(j) }
            if !optionsOpen { openSending() }
        }
    }

    private func parameters(_ job: Job, sha: String) -> (String, [String: Any]) {
        let torbox = d.bool(forKey: "torbox") && !job.direct
        let link = job.link
        var body: [String: Any] = [torbox ? "link" : "url": link.url, "dir": d.string(forKey: "dir") ?? "/data"]
        let connections = d.integer(forKey: "connections")
        if connections > 0 { body["connections"] = connections }
        if !torbox {      // TorBox скачивает сам: сессия страницы туда не уходит
            if !sha.isEmpty { body["sha256"] = sha }
            if let v = link.page { body["referer"] = v }
            if let v = link.agent { body["agent"] = v }
            if let v = link.cookie, !v.isEmpty, v.utf8.count < 4000, !v.contains("\n"), !v.contains("\r") { body["cookie"] = v }
        }
        if d.bool(forKey: "install") {
            body["after"] = true
            let password = Keychain.read("archivePassword").map { String(decoding: $0, as: UTF8.self) } ?? ""
            if !password.isEmpty { body["after_pw"] = password }
            if d.bool(forKey: "delete") { body["after_del"] = true }
        }
        return (torbox ? "/api/torbox" : "/api/downloads", body)
    }

    /// Строго по очереди и до первой ошибки: повтор неверного кода заставит приставку его сменить.
    func deliver(_ jobs: [Job], sha: String = "", before: [[String: Any]] = []) {
        toast("Отправка на PS4…")
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let previous = queue
        queue = Task {
            await previous?.value
            let ps4 = PS4.saved
            await Messages.refresh(ps4)
            await Monitor.shared.prime()
            var done = 0
            do {
                for change in before { try await ps4.call("/api/settings", method: "POST", body: change) }
                for job in jobs {
                    let (path, body) = parameters(job, sha: sha)
                    try await ps4.call(path, method: "POST", body: body)
                    done += 1
                    sentBefore[job.link.url] = job.link
                    Library.shared.record(job.link)
                    Library.shared.markSent(job.link.url)
                    if let old = job.replaces { try await ps4.call("/api/downloads/\(old)", method: "DELETE") }
                }
                let said = done == 1 ? "Отправлено на PS4" : "Отправлено ссылок на PS4: \(done)"
                toast("\(said)\nПапка: \(d.string(forKey: "dir") ?? "/data")")
            } catch let e {
                var why = e.localizedDescription
                if jobs.count > 1 { why = "Отправлено \(done) из \(jobs.count).\n" + why }
                ask("Не удалось отправить", why, [
                    Choice(title: "Настройки связи") { [self] _ in showSetup() },
                    Choice(title: "Параметры загрузки") { [self] _ in showOptions() },
                    Choice(title: "Закрыть", style: .cancel)
                ])
            }
            Monitor.shared.follow()
        }
    }
}

final class SheetController<V: View>: UIHostingController<V> {
    var closed: () -> Void = {}
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed { closed() }
    }
}

// MARK: подключение

struct SetupView: View {
    var saved: (() -> Void)?
    @State private var address = UserDefaults.standard.string(forKey: "address") ?? ""
    @State private var code = UserDefaults.standard.string(forKey: "code") ?? ""
    @State private var status = ""
    @State private var found: [String] = []
    @State private var searching = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button(searching ? "Поиск в сети…" : "Найти мою PS4") { search() }.disabled(searching)
                    ForEach(found, id: \.self) { host in Button(host) { address = host } }
                }
                Section("Адрес, показанный на ТВ") {
                    TextField("192.168.1.80", text: $address).keyboardType(.numbersAndPunctuation)
                }
                Section("Код с ТВ (4 цифры)") {
                    TextField("0000", text: $code).keyboardType(.numberPad)
                }
                Section {
                    Button("Проверить связь") { test() }
                    if !status.isEmpty { Text(status) }
                }
            }
            .autocorrectionDisabled()
            .navigationTitle("Подключение PS4")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { Sender.shared.dismissTop() } }
                ToolbarItem(placement: .confirmationAction) { Button("Сохранить") { save() } }
            }
            .onAppear { if address.isEmpty { search() } }
        }
    }

    private func search() {
        searching = true
        status = ""
        Task {
            let hosts = await PS4.find()
            searching = false
            found = hosts.count > 1 ? hosts : []
            if let first = hosts.first {
                address = first
                status = "Найдена: \(first). Теперь введите код с ТВ."
            } else {
                status = "Не найдена. Откройте PS4DM на приставке, проверьте Wi-Fi и разрешение «Локальная сеть»."
            }
        }
    }

    private func test() {
        status = "Проверка…"
        Task {
            do { status = "Связь есть, PS4DM \(try await PS4(address: address, code: code).test())" }
            catch let e { status = e.localizedDescription }
        }
    }

    private func save() {
        guard let host = PS4.normalize(address) else {
            status = PS4Error.badAddress.localizedDescription
            return
        }
        UserDefaults.standard.set(host, forKey: "address")
        UserDefaults.standard.set(PS4.latinDigits(code.trimmingCharacters(in: .whitespaces)), forKey: "code")
        Sender.shared.dismissTop()
        Monitor.shared.restart()
        if let saved {
            Task {
                try? await Task.sleep(nanoseconds: 700_000_000)
                saved()
            }
        }
    }
}

// MARK: параметры загрузки

private let connectionChoices = [1, 2, 4, 8, 16, 32]
private let limitChoices: [Int64] = [0, 1, 2, 5, 10, 20, 30, 50]   // МБ/с, как на странице PS4DM
private let megabyte: Int64 = 1_000_000

struct Drive: Identifiable {
    var id: String { path }
    let path: String
    let free: Int64
}

struct OptionsView: View {
    let sending: Bool
    @ObservedObject var sender = Sender.shared
    @State private var dir = UserDefaults.standard.string(forKey: "dir") ?? "/data"
    @State private var install = UserDefaults.standard.bool(forKey: "install")
    @State private var deleteArchive = UserDefaults.standard.bool(forKey: "delete")
    @State private var password = Keychain.read("archivePassword").map { String(decoding: $0, as: UTF8.self) } ?? ""
    @State private var torbox = UserDefaults.standard.bool(forKey: "torbox")
    @State private var remember = UserDefaults.standard.bool(forKey: "remember")
    @State private var autoSend = UserDefaults.standard.bool(forKey: "autoSend")
    @State private var connections = UserDefaults.standard.integer(forKey: "connections")
    @State private var sha = ""
    @State private var drives: [Drive] = []
    @State private var places: [String] = []
    @State private var limit: Int64 = 0
    @State private var loadedLimit: Int64 = 0
    @State private var fallback = true
    @State private var loadedFallback = true
    @State private var hasKey = false
    @State private var key = ""
    @State private var loaded = false
    @State private var status = "Чтение настроек PS4DM…"

    var body: some View {
        NavigationStack {
            Form {
                if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
                if sending && !sender.waiting.isEmpty {
                    Section {
                        Text(sender.waiting.count == 1 ? sender.waiting[0].link.url : "Ссылок: \(sender.waiting.count)")
                            .font(.footnote).lineLimit(3)
                    }
                }
                Section("Сохранять в (на PS4)") {
                    Text(dir).font(.body.monospaced())
                    if !about.isEmpty { Text(about).font(.caption).foregroundStyle(.secondary) }
                    ForEach(places, id: \.self) { place in
                        Button { dir = place } label: {
                            HStack {
                                Text(place)
                                Spacer()
                                if let free = drives.first(where: { $0.path == place })?.free, free > 0 {
                                    Text("свободно \(sizeText(free))").foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    NavigationLink("Выбрать другую папку…") { FoldersView(dir: $dir, drives: drives.map(\.path)) }
                }
                Section("Соединения") {
                    Picker("Соединения", selection: $connections) {
                        if !connectionChoices.contains(connections) { Text(connections == 0 ? "авто" : "\(connections)").tag(connections) }
                        ForEach(connectionChoices, id: \.self) { Text("\($0)").tag($0) }
                    }.pickerStyle(.segmented)
                    Picker("Лимит скорости (все загрузки)", selection: $limit) {
                        if !limitChoices.map({ $0 * megabyte }).contains(limit) {
                            Text(String(format: "%.1f МБ/с", Double(limit) / Double(megabyte))).tag(limit)
                        }
                        ForEach(limitChoices, id: \.self) { mb in
                            Text(mb == 0 ? "Без лимита" : "\(mb) МБ/с").tag(mb * megabyte)
                        }
                    }.disabled(!loaded)
                }
                Section {
                    Toggle("Качать через TorBox", isOn: $torbox).disabled(loaded && !hasKey)
                    if loaded && hasKey {
                        Toggle("Переходить на TorBox при ошибке ссылки", isOn: $fallback)
                    } else if loaded {
                        SecureField("API-ключ TorBox", text: $key)
                        Button("Сохранить ключ на PS4") { saveKey() }.disabled(key.isEmpty)
                    }
                } header: { Text("TorBox") } footer: {
                    Text("TorBox скачивает файл, а PS4 забирает его оттуда. Нужен ваш ключ: torbox.app, Settings, API key.")
                }
                Section("Когда загрузка завершится") {
                    Toggle("Распаковать и установить", isOn: $install)
                    if install {
                        SecureField("Пароль архива (необязательно)", text: $password)
                        Toggle("Удалить архив после распаковки", isOn: $deleteArchive)
                    }
                }
                if sending && sender.waiting.count == 1 {
                    Section("Проверка SHA-256 (необязательно)") { TextField("64 символа", text: $sha) }
                }
                Section {
                    Toggle("Запомнить выбор и не спрашивать", isOn: $remember)
                    Toggle("Отправлять пойманные ссылки автоматически", isOn: $autoSend)
                    Button("Настройки связи") { Sender.shared.showSetup { Sender.shared.showOptions() } }
                }
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .navigationTitle("Параметры загрузки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { sender.dismissTop() } }
                ToolbarItem(placement: .confirmationAction) { Button(sending ? "На PS4" : "Сохранить") { confirmChoices() } }
            }
            .task { await load() }
        }
        .interactiveDismissDisabled()
    }

    private var about: String {
        let drive = drives.map(\.path).filter { dir == $0 || dir.hasPrefix($0 + "/") }.max { $0.count < $1.count }
        var lines: [String] = []
        if let free = drives.first(where: { $0.path == drive })?.free, free > 0 { lines.append("Свободно \(sizeText(free))") }
        if drive == "/data" && drives.count > 1 { lines.append("Это внутренний диск PS4; подключён ещё и USB.") }
        else if drive == nil && loaded { lines.append("Этот диск сейчас не подключён. Выберите другую папку.") }
        return lines.joined(separator: "\n")
    }

    private func load() async {
        if loaded { return }
        let ps4 = PS4.saved
        do {
            let state = try await ps4.call("/api/state")
            await Messages.refresh(ps4)
            let roots = try await ps4.data("/api/fs/roots")
            let json = try? JSONSerialization.jsonObject(with: roots)
            let rows = dictionaries(json) + dictionaries((json as? [String: Any])?["roots"])
            drives = rows.compactMap { r in (r["path"] as? String).map { Drive(path: $0, free: num(r, "free")) } }
            // пока пользователь не выбирал, USB лучше маленького внутреннего диска
            if UserDefaults.standard.string(forKey: "dir") == nil,
               let usb = drives.first(where: { $0.path.hasPrefix("/mnt/usb") || $0.path.hasPrefix("/mnt/ext") }) {
                dir = usb.path
            }
            let settings = state["settings"] as? [String: Any] ?? [:]
            var all = drives.map(\.path)
            for f in settings["favorites"] as? [String] ?? [] where !all.contains(f) { all.append(f) }
            places = all
            if connections <= 0 { connections = settings["conns"] as? Int ?? 32 }
            loadedLimit = num(settings, "limit")
            limit = loadedLimit
            hasKey = settings["torbox"] as? Bool ?? false
            loadedFallback = settings["tb_fallback"] as? Bool ?? true
            fallback = loadedFallback
            if !hasKey { torbox = false }
            loaded = true
            status = ""
        } catch let e {
            status = "Не удалось прочитать настройки PS4DM. \(e.localizedDescription)"
        }
    }

    private func saveKey() {
        status = "Проверка ключа…"
        Task {
            do {
                try await PS4.saved.call("/api/torbox/key", method: "POST", body: ["key": key])
                status = "Ключ TorBox сохранён"
                hasKey = true
                torbox = true
                key = ""
            } catch let e { status = e.localizedDescription }
        }
    }

    private func confirmChoices() {
        let hash = sender.waiting.count == 1 ? sha.trimmingCharacters(in: .whitespaces) : ""
        if !hash.isEmpty && !matches(hash, "^[0-9a-f]{64}$") {
            status = "SHA-256 — это 64 символа (0-9, a-f)"
            return
        }
        let d = UserDefaults.standard
        d.set(dir, forKey: "dir")
        d.set(install, forKey: "install")
        d.set(deleteArchive, forKey: "delete")
        Keychain.write("archivePassword", Data(password.utf8))
        d.set(torbox, forKey: "torbox")
        d.set(remember, forKey: "remember")
        d.set(autoSend, forKey: "autoSend")
        if connections > 0 { d.set(connections, forKey: "connections") }
        // лимит и запасной TorBox живут на приставке: отправляем только изменённое
        var changes: [[String: Any]] = []
        if loaded && limit != loadedLimit { changes.append(["limit": limit]) }
        if loaded && hasKey && fallback != loadedFallback { changes.append(["tb_fallback": fallback]) }
        let jobs = sender.waiting
        sender.dismissTop()
        if sending {
            sender.deliver(jobs, sha: hash, before: changes)
        } else {
            Task {
                do { for c in changes { try await PS4.saved.call("/api/settings", method: "POST", body: c) } }
                catch let e { toast(e.localizedDescription) }
            }
        }
    }
}

/// Выбор папки на дисках приставки. Пустой путь — список дисков.
struct FoldersView: View {
    @Binding var dir: String
    let drives: [String]
    @State private var path: String?
    @State private var names: [String] = []
    @State private var atDrive = false
    @State private var error = ""
    @State private var newName = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Text(path ?? dir).font(.body.monospaced())
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            if (path ?? dir).isEmpty {
                ForEach(drives, id: \.self) { d in Button("💽 \(d)") { path = d } }
            } else {
                Button("⬆ ..") { up() }
                ForEach(names, id: \.self) { n in Button("📁 \(n)") { path = join(n) } }
                Section("Новая папка") {
                    TextField("Название", text: $newName)
                    Button("Создать") { create() }.disabled(newName.isEmpty || newName.contains("/"))
                }
            }
        }
        .navigationTitle("Выберите папку")
        .toolbar {
            Button("Эта папка") { dir = path ?? dir; dismiss() }.disabled((path ?? dir).isEmpty)
        }
        .task(id: path) { await load() }
    }

    private func join(_ name: String) -> String {
        let base = path ?? dir
        return base.hasSuffix("/") ? base + name : base + "/" + name
    }

    private func up() {
        path = atDrive ? "" : ((path ?? dir) as NSString).deletingLastPathComponent
    }

    private func create() {
        let made = join(newName)
        Task {
            do {
                try await PS4.saved.call("/api/fs/mkdir", method: "POST", body: ["path": made])
                newName = ""
                path = made
            } catch let e { error = e.localizedDescription }
        }
    }

    private func load() async {
        let wanted = path ?? dir
        names = []
        error = ""
        if wanted.isEmpty { return }
        do {
            let data = try await PS4.saved.call("/api/fs/list?path=\(encodeQuery(wanted))")
            atDrive = data["root"] as? Bool ?? false
            names = dictionaries(data["entries"]).filter { $0["dir"] as? Bool == true }.map { str($0, "name") }
                .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        } catch let e {
            // сохранённой папки может уже не быть (вынули USB): начинаем с дисков
            if path == nil && !drives.isEmpty { path = "" } else { error = e.localizedDescription }
        }
    }
}
