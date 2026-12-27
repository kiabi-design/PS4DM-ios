import SwiftUI
import UserNotifications
import BackgroundTasks

struct Item: Identifiable {
    let id: String
    var num = 0
    var name = ""
    var state = ""           // состояние загрузки, tb_*, ex_failed, needpw, install
    var title = ""           // заголовок проблемы вне загрузок
    var stats = ""
    var error = ""
    var url = ""
    var path = ""
    var done: Int64 = 0
    var progress: Double?
    var passError = 0
    var folderProblem = false
    var torbox: Bool { state.hasPrefix("tb_") }
    var bad: Bool { !title.isEmpty || state == "failed" || state == "tb_failed" }
}

func reasonText(_ t: Trouble) -> String {
    switch t.kind {
    case .torboxChoose: return "Откройте страницу PS4DM и выберите файлы."
    case .needPassword: return "Введите пароль, чтобы распаковать: пакеты из архива затем установятся."
    case .install: return installReason(t.code)
    case .download:
        if t.passError != 0 { return t.passError == 2 ? "Пароль не принят." : "Этой ссылке нужен пароль." }
        if t.pageError { return "По ссылке пришла веб-страница вместо файла. Возможно, ссылка устарела." }
    default: break
    }
    return Messages.text(t.error)
}

/// Следит за приставкой и сообщает о том, что пошло не так (перенос Ps4Watcher/Ps4Alerts/DownloadsActivity).
@MainActor final class Monitor: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = Monitor()
    nonisolated static let taskID = "local.ps4dm.watch"
    @Published var items: [Item] = []
    @Published var status: String?
    @Published var trouble = 0
    var visible = false
    var active = true
    private var busyUntil = Date.distantPast
    private var generation = 0
    private var backgroundID = UIBackgroundTaskIdentifier.invalid

    // что уже сообщалось; переживает перезапуск, чтобы фоновая проверка не повторялась
    private var known: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "known") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "known") }
    }
    private var primed: Bool {
        get { UserDefaults.standard.bool(forKey: "primed") }
        set { UserDefaults.standard.set(newValue, forKey: "primed") }
    }

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter,
                                            willPresent n: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        await MainActor.run { NotificationCenter.default.post(name: .openDownloads, object: nil) }
    }

    func follow() { busyUntil = Date().addingTimeInterval(60) }

    func restart() {
        primed = false
        known = [:]
        status = nil
        follow()
    }

    func run() async {
        follow()
        while !Task.isCancelled {
            if PS4.isConfigured && (visible || Date() < busyUntil) { await refresh() }
            try? await Task.sleep(nanoseconds: visible ? 1_500_000_000 : 4_000_000_000)
        }
    }

    /// Запоминает то, что сломалось раньше, чтобы сообщать только о новом.
    func prime() async {
        if !primed { await refresh() }
    }

    func refresh() async {
        generation += 1
        let asked = generation
        let ps4 = PS4.saved
        do {
            await Messages.refresh(ps4)
            let state = try await ps4.call("/api/state")
            let past = (try? await ps4.call("/api/extractions"))?["extractions"]
            let extractions = past == nil ? nil : dictionaries(past)
            if asked != generation { return }
            let found = troubles(state, extractions)
            items = others(found) + parse(state)
            trouble = found.count
            status = items.isEmpty ? "На PS4 нет загрузок." : nil
            if isBusy(state) { follow() }
            report(found, extractionsRead: extractions != nil)
        } catch let e {
            if asked != generation { return }
            if case PS4Error.wrongCode = e { busyUntil = .distantPast; status = e.localizedDescription }
            else { status = items.isEmpty ? e.localizedDescription : "PS4 не отвечает. Пробую ещё раз…" }
        }
    }

    private func report(_ found: [Trouble], extractionsRead: Bool) {
        let before = known
        var now: [String: String] = [:]
        var news: [Trouble] = []
        for t in found {
            now[t.key] = t.said
            if primed && before[t.key] != t.said { news.append(t) }
        }
        if !extractionsRead {
            for (k, v) in before where k.hasPrefix("x") { now[k] = v }
        }
        known = now
        primed = true
        for (index, t) in news.enumerated() {
            if !active { notify(t) }
            else if index < 3 { window(t) }
        }
    }

    private func notify(_ t: Trouble) {
        let c = UNMutableNotificationContent()
        c.title = t.title
        c.body = [t.name, reasonText(t)].filter { !$0.isEmpty }.joined(separator: "\n")
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: t.key, content: c, trigger: nil))
    }

    private func window(_ t: Trouble) {
        var choices: [Choice] = []
        let retry = Choice(title: "Повторить") { [self] _ in act("/api/downloads/\(t.num)/retry", key: t.key) }
        switch t.kind {
        case .download:
            if t.passError != 0 {
                choices.append(Choice(title: "Ввести пароль") { [self] _ in askPassword { p in
                    act("/api/downloads/\(t.num)/retry", body: ["password": p], key: t.key)
                } })
            } else {
                if isFolderProblem(t.error) {
                    choices.append(Choice(title: "Сменить папку") { _ in Sender.shared.resend(url: t.url, failed: t.num) })
                }
                choices.append(retry)
            }
        case .needPassword:
            choices.append(Choice(title: "Ввести пароль") { [self] _ in askPassword { p in extract(t.path, password: p) } })
        default:
            break
        }
        if !visible {
            choices.append(Choice(title: "Открыть загрузки") { _ in
                NotificationCenter.default.post(name: .openDownloads, object: nil)
            })
        }
        choices.append(Choice(title: "Закрыть", style: .cancel))
        ask(t.title, [t.name, reasonText(t)].filter { !$0.isEmpty }.joined(separator: "\n"), choices)
    }

    func askPassword(_ then: @escaping (String) -> Void) {
        ask("Пароль архива", nil, fields: [Field(hint: "Пароль", secure: true)], [
            Choice(title: "Повторить") { v in if let p = v.first, !p.isEmpty { then(p) } },
            Choice(title: "Отмена", style: .cancel)
        ])
    }

    func extract(_ archive: String, password: String) {
        let parent = (archive as NSString).deletingLastPathComponent
        act("/api/fs/extract", body: ["path": archive, "to": parent, "subfolder": true, "delete": false, "password": password],
            key: "p" + archive)
    }

    /// Команда приставке, затем сразу перечитать список.
    func act(_ path: String, method: String = "POST", body: [String: Any] = [:], key: String? = nil) {
        // после повтора та же ошибка должна сообщиться снова
        if let key, !path.hasSuffix("/pause") { known[key] = nil }
        Task {
            do {
                try await PS4.saved.call(path, method: method, body: method == "POST" ? body : nil)
                follow()
            } catch let e {
                if case PS4Error.refused = e { toast("PS4DM сейчас не может это сделать.") }
                else { toast(e.localizedDescription) }
            }
            await refresh()
        }
    }

    private func others(_ found: [Trouble]) -> [Item] {
        found.compactMap { t -> Item? in
            let kind: String
            switch t.kind {
            case .extraction: kind = "ex_failed"
            case .needPassword: kind = "needpw"
            case .install: kind = "install"
            default: return nil
            }
            var i = Item(id: t.key)
            i.num = t.num
            i.name = t.name
            i.state = kind
            i.path = t.path
            i.title = t.title
            i.error = reasonText(t)
            return i
        }
    }

    /// TorBox, затем загрузки (новые выше), неудачи TorBox и готовое в конце.
    private func parse(_ state: [String: Any]) -> [Item] {
        var torbox: [Item] = [], failedTorbox: [Item] = [], active: [Item] = [], done: [Item] = []
        for j in dictionaries(state["torbox"]) {
            var i = Item(id: "t\(num(j, "id"))")
            i.num = Int(num(j, "id"))
            i.state = "tb_" + str(j, "state")
            i.name = str(j, "name").isEmpty ? "TorBox" : str(j, "name")
            let part = (j["progress"] as? NSNumber)?.doubleValue ?? 0
            if i.state == "tb_waiting" {
                i.progress = max(0, min(1, part))
                var s = [String(format: "%.1f%%", part * 100)]
                if num(j, "size") > 0 { s.append(sizeText(num(j, "size"))) }
                if num(j, "speed") > 0 { s.append(sizeText(num(j, "speed")) + "/с") }
                i.stats = s.joined(separator: " • ")
            }
            i.error = i.state == "tb_choose" ? "Откройте страницу PS4DM и выберите файлы." : Messages.text(str(j, "error"))
            if i.state == "tb_failed" { failedTorbox.append(i) } else { torbox.append(i) }
        }
        for d in dictionaries(state["downloads"]) {
            var i = Item(id: "d\(num(d, "id"))")
            i.num = Int(num(d, "id"))
            i.state = str(d, "state")
            i.url = str(d, "url")
            i.name = [str(d, "name"), fileName(i.url), str(d, "host")].first { !$0.isEmpty } ?? i.id
            i.passError = Int(num(d, "pass_error"))
            i.done = num(d, "done")
            let size = num(d, "size")
            var stats: [String] = []
            if size > 0 {
                i.progress = i.state == "done" ? 1 : min(Double(i.done) / Double(size), 1)
                stats.append(String(format: "%.1f%%", (i.progress ?? 0) * 100))
                stats.append("\(sizeText(i.state == "done" ? size : i.done)) из \(sizeText(size))")
            } else {
                stats.append(sizeText(i.done))
            }
            if i.state == "running" {
                stats.append(sizeText(num(d, "speed")) + "/с")
                if let eta = d["eta"] as? NSNumber, eta.intValue >= 0 {
                    let f = DateComponentsFormatter()
                    f.allowedUnits = [.hour, .minute, .second]
                    f.zeroFormattingBehavior = .pad
                    stats.append("осталось \(f.string(from: eta.doubleValue) ?? "")")
                }
            }
            i.stats = stats.joined(separator: " • ")
            if i.state == "failed" {
                var t = Trouble(kind: .download, key: i.id)
                t.error = str(d, "error")
                t.passError = i.passError
                t.pageError = d["page_error"] as? Bool ?? false
                i.error = reasonText(t)
                i.folderProblem = i.passError == 0 && isFolderProblem(t.error)
            }
            if i.state == "done" { done.append(i) } else { active.append(i) }
        }
        return torbox + active.sorted { $0.num > $1.num } + failedTorbox + done.sorted { $0.num > $1.num }
    }

    // MARK: проверка в фоне

    nonisolated static func scheduleBackground() {
        let request = BGAppRefreshTaskRequest(identifier: taskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    func backgroundCheck() async {
        active = false
        if PS4.isConfigured { await refresh() }
        if Date() < busyUntil { Self.scheduleBackground() }
    }

    /// Пока iOS даёт доработать после сворачивания (около 30 секунд), продолжаем следить.
    func enteredBackground() {
        active = false
        guard Date() < busyUntil else { return }
        Self.scheduleBackground()
        endBackground()
        backgroundID = UIApplication.shared.beginBackgroundTask { [weak self] in
            Task { @MainActor in self?.endBackground() }
        }
        Task {
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            endBackground()
        }
    }

    private func endBackground() {
        if backgroundID != .invalid { UIApplication.shared.endBackgroundTask(backgroundID) }
        backgroundID = .invalid
    }
}

extension Notification.Name {
    static let openDownloads = Notification.Name("openDownloads")
}

struct DownloadsView: View {
    @EnvironmentObject var m: Monitor
    @AppStorage("dir") private var dir = "/data"

    var body: some View {
        NavigationStack {
            List {
                if !PS4.isConfigured {
                    Text("Сначала подключите приложение к PS4.")
                    Button("Настроить связь") { Sender.shared.showSetup() }
                } else {
                    Button("Сохраняется в: \(dir)  ▸ изменить") { Sender.shared.showOptions() }
                    if let s = m.status {
                        Text(s).foregroundStyle(.secondary)
                        if s != "На PS4 нет загрузок." { Button("Настройки связи") { Sender.shared.showSetup() } }
                    }
                    ForEach(m.items) { row($0) }
                }
            }
            .navigationTitle("Загрузки")
            .refreshable { await m.refresh() }
            .onAppear { m.visible = true; Task { await m.refresh() } }
            .onDisappear { m.visible = false }
        }
    }

    private func row(_ i: Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(i.name)
            Text(i.title.isEmpty ? stateRu(i.state) : i.title).font(.caption.bold())
                .foregroundStyle(i.bad ? Color.red : Color.accentColor)
            if let p = i.progress { ProgressView(value: p) }
            if !i.stats.isEmpty { Text(i.stats).font(.caption).foregroundStyle(.secondary) }
            if !i.error.isEmpty { Text(i.error).font(.caption).foregroundStyle(i.bad ? Color.red : Color.secondary) }
            HStack { buttons(i) }.buttonStyle(.bordered).font(.caption)
        }
    }

    @ViewBuilder private func buttons(_ i: Item) -> some View {
        switch i.state {
        case "running", "queued": Button("Пауза") { m.act("/api/downloads/\(i.num)/pause", key: i.id) }
        case "paused": Button("Продолжить") { m.act("/api/downloads/\(i.num)/resume", key: i.id) }
        case "failed":
            if i.passError != 0 {
                Button("Ввести пароль") {
                    m.askPassword { p in m.act("/api/downloads/\(i.num)/retry", body: ["password": p], key: i.id) }
                }
            } else {
                Button("Повторить") { m.act("/api/downloads/\(i.num)/retry", key: i.id) }
            }
            if i.folderProblem { Button("Сменить папку") { Sender.shared.resend(url: i.url, failed: i.num) } }
        case "needpw": Button("Ввести пароль") { m.askPassword { p in m.extract(i.path, password: p) } }
        default: EmptyView()
        }
        if i.torbox {
            Button("Убрать", role: .destructive) { m.act("/api/torbox/\(i.num)", method: "DELETE") }
        } else if i.state == "ex_failed" {
            Button("Убрать из списка") { m.act("/api/extractions/\(i.num)", method: "DELETE") }
        } else if i.state == "install" {
            Button("Убрать из списка") { m.act("/api/fs/install-clear") }
        } else if i.state == "done" {
            Button("Убрать из списка") { m.act("/api/downloads/\(i.num)", method: "DELETE") }
        } else if i.state != "needpw" {
            Button("Отменить", role: .destructive) {
                ask("Отменить загрузку?",
                    "\(i.name)\n\nЗагрузка остановится, а скачанная часть (\(sizeText(i.done))) будет удалена с PS4.", [
                    Choice(title: "Отменить загрузку", style: .destructive) { _ in m.act("/api/downloads/\(i.num)", method: "DELETE") },
                    Choice(title: "Оставить", style: .cancel)
                ])
            }
        }
    }
}
