import SwiftUI
import BackgroundTasks
import UserNotifications

private var device: PS4 {
    PS4(address: UserDefaults.standard.string(forKey: "address") ?? "",
        code: UserDefaults.standard.string(forKey: "code") ?? "")
}

struct Item: Identifiable {
    enum Kind { case download, torbox, extraction, needpw, install }
    let id: String
    let kind: Kind
    var num = 0
    var name = ""
    var state = ""
    var error = ""
    var url = ""
    var path = ""
    var progress: Double?
    var done: Int64 = 0
    var size: Int64 = 0
    var speed: Int64 = 0
    var passError = 0
    var trouble = false

    var folderProblem: Bool {
        let e = error.lowercased()
        return ["not enough space", "drive full", "no space left", "cannot write", "writing failed",
                "espaço insuficiente", "disco cheio"].contains { e.contains($0) }
    }
}

@MainActor final class Monitor: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    @Published var items: [Item] = []
    @Published var error: String?
    static let shared = Monitor()
    private var background = UIBackgroundTaskIdentifier.invalid
    private var table: [(String, String)] = []   // португальский -> английский, из самого PS4DM
    private let center = UNUserNotificationCenter.current()

    override init() {
        super.init()
        center.delegate = self
    }

    nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter,
                                            willPresent n: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func run() async {
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
        while !Task.isCancelled {
            if !device.address.isEmpty { await refresh() }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
    }

    func refresh() async {
        do {
            if table.isEmpty { await loadTable() }
            let state = try await device.call("/api/state")
            let past = try await device.call("/api/extractions")
            items = parse(state, past)
            error = nil
            notifyNew()
        } catch { self.error = error.localizedDescription }
    }

    private func loadTable() async {
        let ps4 = device
        guard let host = PS4.normalize(ps4.address), let url = URL(string: "http://\(host)/api/errtr") else { return }
        var r = URLRequest(url: url, timeoutInterval: 10)
        r.setValue("Basic " + Data(":\(ps4.code)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        guard let (data, _) = try? await URLSession.shared.data(for: r),
              let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[Any]] else { return }
        table = rows.compactMap { row -> (String, String)? in
            guard row.count > 1, let en = row[0] as? String, let pt = row[1] as? String,
                  !en.isEmpty, !pt.isEmpty, en != pt else { return nil }
            return (pt, en)
        }.sorted { $0.0.count > $1.0.count }
    }

    func explain(_ item: Item) -> String {
        var text = item.error
        for (from, to) in table { text = text.replacingOccurrences(of: from, with: to) }
        text = errorRu(text)
        if item.folderProblem { return "Не хватает места или нет записи в папку. " + text }
        if item.passError != 0 { return "Нужен пароль или он неверный. " + text }
        return text
    }

    private func parse(_ state: [String: Any], _ past: [String: Any]) -> [Item] {
        func rows(_ v: Any?) -> [[String: Any]] { v as? [[String: Any]] ?? [] }
        func text(_ d: [String: Any], _ k: String) -> String { d[k] as? String ?? "" }
        func number(_ d: [String: Any], _ k: String) -> Int64 { (d[k] as? NSNumber)?.int64Value ?? 0 }
        var out: [Item] = []
        for d in rows(state["downloads"]) {
            var i = Item(id: "d\(number(d, "id"))", kind: .download)
            i.num = Int(number(d, "id"))
            i.url = text(d, "url")
            i.name = text(d, "name").isEmpty ? (URL(string: i.url)?.lastPathComponent ?? i.id) : text(d, "name")
            i.state = text(d, "state")
            i.error = text(d, "error")
            i.passError = Int(number(d, "pass_error"))
            i.speed = number(d, "speed")
            let size = number(d, "size")
            i.done = number(d, "done")
            i.size = size
            if size > 0 { i.progress = min(Double(i.done) / Double(size), 1) }
            i.trouble = i.state == "failed"
            out.append(i)
        }
        for d in rows(state["torbox"]) {
            var i = Item(id: "t\(number(d, "id"))", kind: .torbox)
            i.num = Int(number(d, "id"))
            i.name = text(d, "name")
            i.state = text(d, "state")
            i.error = i.state == "choose" ? "Выберите файлы на странице PS4DM" : text(d, "error")
            i.trouble = i.state == "failed" || i.state == "choose"
            out.append(i)
        }
        for path in state["needpw"] as? [String] ?? [] {
            var i = Item(id: "p" + path, kind: .needpw)
            i.path = path
            i.name = (path as NSString).lastPathComponent
            i.error = "Архиву нужен пароль"
            i.trouble = true
            out.append(i)
        }
        for d in rows(past["extractions"]) where ["failed", "missing"].contains(text(d, "state")) {
            var i = Item(id: "x\(number(d, "id"))", kind: .extraction)
            i.num = Int(number(d, "id"))
            i.name = text(d, "name")
            i.state = "Ошибка распаковки"
            i.error = text(d, "error")
            i.trouble = true
            out.append(i)
        }
        if let d = state["install"] as? [String: Any], ["installing", "error"].contains(text(d, "state")) {
            var i = Item(id: "i" + text(d, "name"), kind: .install)
            i.name = text(d, "name")
            i.state = text(d, "state")
            i.trouble = i.state == "error"
            if i.trouble { i.error = String(format: "Ошибка установки 0x%08X", UInt32(truncatingIfNeeded: number(d, "error"))) }
            out.append(i)
        }
        return out
    }

    /// Уведомляет о новых ошибках и завершённых загрузках. Что уже показано, хранится
    /// на диске: фоновая проверка может запустить приложение заново.
    private func notifyNew() {
        let stored = UserDefaults.standard.dictionary(forKey: "seen") as? [String: String]
        var now: [String: String] = [:]
        for i in items {
            let key = i.id + (i.url.isEmpty ? i.name : i.url)
            let finished = i.kind == .download && i.state == "done"
            let said = i.trouble ? "\(i.state)|\(i.error)|\(i.passError)" : i.state
            now[key] = said
            // при самом первом запуске старое не показываем
            guard let stored, stored[key] != said, i.trouble || finished else { continue }
            let c = UNMutableNotificationContent()
            c.title = i.name
            c.body = finished ? "Загрузка завершена" : explain(i)
            c.sound = .default
            center.add(UNNotificationRequest(identifier: key, content: c, trigger: nil))
        }
        UserDefaults.standard.set(now, forKey: "seen")
    }

    // MARK: фон
    static let refreshID = "local.ps4dm.app.refresh"

    /// Просит iOS разбудить приложение позже. Когда именно, решает система.
    func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Сразу после сворачивания опрос продолжается ещё около 30 секунд.
    func enterBackground() {
        scheduleRefresh()
        leaveBackground()
        background = UIApplication.shared.beginBackgroundTask { [weak self] in
            Task { @MainActor in self?.leaveBackground() }
        }
    }

    func leaveBackground() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }
}

struct DownloadsView: View {
    @EnvironmentObject var m: Monitor
    @EnvironmentObject var b: Browser
    @AppStorage("dir") private var dir = "/data"
    @State private var asking: Item?
    @State private var doomed: Item?
    @State private var password = ""
    @State private var failure = ""

    var body: some View {
        NavigationStack {
            List {
                if let e = m.error { Text(e).foregroundStyle(.red) }
                if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
                ForEach(m.items) { row($0) }
            }
            .navigationTitle("Загрузки")
            .refreshable { await m.refresh() }
            .alert("Пароль", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                   presenting: asking) { item in
                SecureField("Пароль архива", text: $password)
                Button("Отправить") { unlock(item) }
                Button("Отмена", role: .cancel) { password = "" }
            }
            .confirmationDialog("Скачанная часть будет удалена с PS4",
                                isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }),
                                titleVisibility: .visible, presenting: doomed) { item in
                Button("Удалить", role: .destructive) { act("/api/downloads/\(item.num)", "DELETE") }
            }
        }
    }

    private func row(_ i: Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(i.name)
            if let p = i.progress { ProgressView(value: p) }
            Text(detail(i)).font(.caption).foregroundStyle(i.trouble ? Color.red : Color.secondary)
            HStack { buttons(i) }.buttonStyle(.bordered).font(.caption)
        }
    }

    private func detail(_ i: Item) -> String {
        func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        var parts = [stateRu(i.state)]
        if let p = i.progress {
            // вниз, чтобы не показать 100% раньше времени
            parts.append(String(format: "%.1f%%", (p * 1000).rounded(.down) / 10))
            parts.append(i.state == "done" ? bytes(i.size) : "\(bytes(i.done)) из \(bytes(i.size))")
        }
        if i.state == "running" && i.speed > 0 {
            parts.append(bytes(i.speed) + "/с")
            if i.size > i.done {
                let f = DateComponentsFormatter()
                f.allowedUnits = [.day, .hour, .minute, .second]
                f.maximumUnitCount = 2
                f.unitsStyle = .abbreviated
                if let left = f.string(from: Double((i.size - i.done) / i.speed)) { parts.append("осталось " + left) }
            }
        }
        parts.append(m.explain(i))
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    @ViewBuilder private func buttons(_ i: Item) -> some View {
        switch i.kind {
        case .download:
            if i.state == "running" { Button("Пауза") { act("/api/downloads/\(i.num)/pause") } }
            if i.state == "paused" { Button("Продолжить") { act("/api/downloads/\(i.num)/resume") } }
            if i.state == "failed" {
                if i.passError != 0 { Button("Ввести пароль") { asking = i } }
                else { Button("Повторить") { act("/api/downloads/\(i.num)/retry") } }
                if i.folderProblem { Button("В папку \(dir)") { move(i) } }
            }
            Button(i.state == "done" ? "Убрать" : "Удалить", role: .destructive) {
                if i.state == "done" { act("/api/downloads/\(i.num)", "DELETE") } else { doomed = i }
            }
        case .torbox:
            Button("Убрать", role: .destructive) { act("/api/torbox/\(i.num)", "DELETE") }
        case .extraction:
            Button("Убрать") { act("/api/extractions/\(i.num)", "DELETE") }
        case .needpw:
            Button("Ввести пароль") { asking = i }
        case .install:
            if i.trouble { Button("Скрыть") { act("/api/fs/install-clear") } }
        }
    }

    private func unlock(_ i: Item) {
        if i.kind == .needpw {
            let parent = (i.path as NSString).deletingLastPathComponent
            act("/api/fs/extract", body: ["path": i.path, "to": parent, "subfolder": true,
                                          "delete": false, "password": password])
        } else {
            act("/api/downloads/\(i.num)/retry", body: ["password": password])
        }
        password = ""
    }

    // сначала создаём новую загрузку и только потом убираем старую
    private func move(_ i: Item) {
        var body: [String: Any] = ["url": i.url, "dir": dir]
        if let l = b.links.first(where: { $0.url == i.url }) {
            if let v = l.page { body["referer"] = v }
            if let v = l.agent { body["agent"] = v }
            if let v = l.cookie, !v.isEmpty, v.utf8.count < 4000 { body["cookie"] = v }
        }
        Task {
            do {
                try await device.call("/api/downloads", method: "POST", body: body)
                try await device.call("/api/downloads/\(i.num)", method: "DELETE")
                await m.refresh()
            } catch { failure = error.localizedDescription }
        }
    }

    private func act(_ path: String, _ method: String = "POST", body: [String: Any] = [:]) {
        Task {
            do {
                try await device.call(path, method: method, body: method == "POST" ? body : nil)
                failure = ""
                await m.refresh()
            } catch { failure = error.localizedDescription }
        }
    }
}
