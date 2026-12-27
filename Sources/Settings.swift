import SwiftUI
import LocalAuthentication
import MetricKit
import UniformTypeIdentifiers

private let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.1"
private let news = [
    "Оповещения, когда на PS4 что-то идёт не так.",
    "Понятные сообщения об ошибках PS4DM и TorBox с кнопками «Повторить» и «Сменить папку».",
    "Папка сохранения со свободным местом; при первом выборе предпочитается USB.",
    "Проблемы распаковки и установки видны на экране загрузок.",
    "Главная страница, вкладки, история ссылок, пароли, блокировщик и резервная копия — как в Android-версии."
]

@MainActor func showWhatsNew(onlyOnce: Bool) {
    let d = UserDefaults.standard
    if onlyOnce {
        if d.string(forKey: "whats_new_seen") == appVersion { return }
        let fresh = d.string(forKey: "address") == nil      // первый запуск: ничего «нового» нет
        d.set(appVersion, forKey: "whats_new_seen")
        if fresh { return }
    }
    ask("Что нового в версии \(appVersion)", news.map { "• " + $0 }.joined(separator: "\n\n"), [Choice(title: "OK")])
}

/// Отчёты о сбоях присылает сама iOS (MetricKit), обычно при следующем запуске.
final class CrashReports: NSObject, MXMetricManagerSubscriber {
    static let shared = CrashReports()
    private var file: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("crash-log.txt")
    }
    var text: String { (try? String(contentsOf: file, encoding: .utf8)) ?? "" }

    func start() { MXMetricManager.shared.add(self) }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let crashes = payloads.filter { !($0.crashDiagnostics ?? []).isEmpty }
        if crashes.isEmpty { return }
        let new = crashes.map { "==== \($0.timeStampEnd)\n" + String(decoding: $0.jsonRepresentation(), as: UTF8.self) }
        let all = String((new.joined(separator: "\n") + "\n" + text).prefix(65536))
        try? all.write(to: file, atomically: true, encoding: .utf8)
        UserDefaults.standard.set(true, forKey: "newCrash")
    }

    @MainActor func offer() {
        guard UserDefaults.standard.bool(forKey: "newCrash") else { return }
        UserDefaults.standard.set(false, forKey: "newCrash")
        show()
    }

    @MainActor func show() {
        let report = text
        if report.isEmpty { toast("Сбоев не записано"); return }
        ask("Отчёт о сбое", "Приложение неожиданно закрылось. Отчёт можно отправить разработчику.", [
            Choice(title: "Поделиться") { _ in share([report]) },
            Choice(title: "Копировать") { _ in UIPasteboard.general.string = report; toast("Отчёт скопирован") },
            Choice(title: "Закрыть", style: .cancel)
        ])
    }
}

struct SettingsView: View {
    @EnvironmentObject var b: Browser
    @ObservedObject private var library = Library.shared
    @ObservedObject private var ab = Adblock.shared
    @ObservedObject private var passwords = Passwords.shared
    @ObservedObject private var sender = Sender.shared
    @AppStorage("engine") private var engine = "google"
    @AppStorage("theme") private var theme = "system"
    @AppStorage("autoSend") private var autoSend = false
    @AppStorage("clipboard_detect") private var clipboard = true
    @AppStorage("confirmed_only") private var confirmedOnly = false
    @AppStorage("save_history") private var saveHistory = true
    @AppStorage("address") private var address = ""
    @AppStorage("remember") private var remember = false
    @State private var importing = false

    var body: some View {
        NavigationStack {
            Form {
                Section("PS4") {
                    Button { sender.showSetup() } label: {
                        LabeledContent("Подключение", value: address.isEmpty ? "Не подключено" : address)
                    }
                    Button { sender.showOptions() } label: { LabeledContent("Параметры загрузки", value: sender.summary) }
                    if remember { Button("Спрашивать перед отправкой") { remember = false } }
                    Button("Открыть страницу PS4DM") { b.openPS4Page() }
                }
                Section("Общие") {
                    Picker("Поисковик", selection: Binding(get: { Browser.engineID(engine) }, set: { engine = $0 })) {
                        ForEach(engineList) { Text($0.name).tag($0.id) }
                    }
                    Picker("Тема", selection: Binding(get: { theme.isEmpty ? "system" : theme }, set: { theme = $0 })) {
                        Text("Как в системе").tag("system")
                        Text("Светлая").tag("light")
                        Text("Тёмная").tag("dark")
                    }
                }
                Section("Ссылки и загрузки") {
                    Toggle("Отправлять на PS4 автоматически", isOn: $autoSend)
                    Toggle("Замечать скопированные ссылки", isOn: $clipboard)
                    Toggle("Только подтверждённые ссылки", isOn: $confirmedOnly)
                    Toggle("Сохранять историю ссылок", isOn: $saveHistory)
                    NavigationLink("История ссылок (\(library.history.count))") { HistoryView() }
                }
                Section("Браузер и приватность") {
                    NavigationLink("Блокировщик рекламы: \(ab.enabled ? "вкл." : "выкл.")") { AdblockView() }
                    NavigationLink("Пароли (\(passwords.list.count))") { PasswordsView() }
                    NavigationLink("Разрешения сайтов") { PermissionsView() }
                    Button("Очистить данные браузера", role: .destructive) {
                        confirm("Очистить cookies, кеш и данные сайтов? Вы выйдете из аккаунтов.", yes: "Очистить") {
                            Task { await b.clearData() }
                        }
                    }
                }
                Section("Резервная копия") {
                    Button("Создать копию") { Backup.start() }
                    Button("Восстановить из файла") { importing = true }
                }
                Section("О приложении") {
                    LabeledContent("Версия", value: appVersion)
                    Button("Что нового") { showWhatsNew(onlyOnce: false) }
                    Button("Отчёты о сбоях") { CrashReports.shared.show() }
                    NavigationLink("О PS4DM Companion") { AboutView() }
                }
            }
            .navigationTitle("Настройки")
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { Backup.restore($0, browser: b) }
        }
    }
}

struct PermissionsView: View {
    @State private var saved = UserDefaults.standard.dictionary(forKey: "site_permissions") as? [String: String] ?? [:]

    private var hosts: [String] {
        Array(Set(saved.keys.compactMap { $0.split(separator: "|").first.map(String.init) })).sorted()
    }

    var body: some View {
        List {
            if saved.isEmpty { Text("Сайты ещё не запрашивали разрешений") }
            ForEach(hosts, id: \.self) { host in
                VStack(alignment: .leading) {
                    Text(host)
                    ForEach(saved.keys.filter { $0.hasPrefix(host + "|") }.sorted(), id: \.self) { k in
                        Text("\(permissionName(String(k.split(separator: "|").last ?? ""))): \(saved[k] == "allow" ? "разрешено" : "заблокировано")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .swipeActions {
                    Button("Сбросить", role: .destructive) {
                        saved = saved.filter { !$0.key.hasPrefix(host + "|") }
                        UserDefaults.standard.set(saved, forKey: "site_permissions")
                    }
                }
            }
        }
        .navigationTitle("Разрешения сайтов")
    }
}

struct PasswordsView: View {
    @ObservedObject var store = Passwords.shared
    @AppStorage("offer_save") private var offerSave = true
    @AppStorage("offer_fill") private var offerFill = true
    @AppStorage("auto_fill") private var autoFill = true
    @State private var search = ""
    @State private var unlockedUntil = Date.distantPast

    private var shown: [Cred] {
        store.list.filter { search.isEmpty || $0.host.localizedCaseInsensitiveContains(search) || $0.user.localizedCaseInsensitiveContains(search) }
            .sorted { ($0.host, $0.user) < ($1.host, $1.user) }
    }

    var body: some View {
        List {
            Section {
                Toggle("Предлагать сохранить пароль", isOn: $offerSave)
                Toggle("Предлагать заполнить вход", isOn: $offerFill)
                Toggle("Заполнять автоматически (только https)", isOn: $autoFill).disabled(!offerFill)
            }
            Section("Сохранённые пароли") {
                if shown.isEmpty { Text("Пока пусто. При входе на сайте приложение предложит сохранить пароль.") }
                ForEach(shown) { c in
                    Button { unlocked { details(c) } } label: {
                        VStack(alignment: .leading) {
                            Text(c.host)
                            Text(c.user.isEmpty ? "(без имени)" : c.user).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        Button("Удалить", role: .destructive) {
                            confirm("Удалить сохранённый вход для \(c.host)?", yes: "Удалить") { store.remove(c) }
                        }
                    }
                }
            }
            Section("Не сохранять для") {
                if store.never.isEmpty { Text("Нет сайтов") }
                ForEach(store.never, id: \.self) { Text($0) }
                    .onDelete { set in
                        var n = store.never
                        n.remove(atOffsets: set)
                        store.never = n
                    }
            }
        }
        .searchable(text: $search, prompt: "Поиск паролей")
        .navigationTitle("Пароли")
        .onDisappear { unlockedUntil = .distantPast }
    }

    private func unlocked(_ action: @escaping () -> Void) {
        if Date() < unlockedUntil { action(); return }
        authenticate("Разблокируйте, чтобы увидеть пароль") {
            unlockedUntil = Date().addingTimeInterval(60)
            action()
        }
    }

    private func details(_ c: Cred) {
        ask(c.host, "Пароль: \(c.pass)", fields: [
            Field(hint: "Имя пользователя", value: c.user), Field(hint: "Пароль", value: c.pass, secure: true)
        ], [
            Choice(title: "Сохранить") { v in
                if v.count == 2 && !v[1].isEmpty {
                    var n = c
                    n.user = v[0]
                    n.pass = v[1]
                    store.update(n)
                    toast("Пароль обновлён")
                }
            },
            Choice(title: "Копировать имя") { _ in UIPasteboard.general.string = c.user },
            Choice(title: "Копировать пароль") { _ in
                // пароль не уходит на другие устройства и исчезает из буфера через минуту
                UIPasteboard.general.setItems([["public.utf8-plain-text": c.pass]],
                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
            },
            Choice(title: "Удалить", style: .destructive) { _ in store.remove(c) },
            Choice(title: "Закрыть", style: .cancel)
        ])
    }
}

/// Face ID, Touch ID или код телефона.
@MainActor func authenticate(_ reason: String, _ then: @escaping () -> Void) {
    let context = LAContext()
    var error: NSError?
    guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
        toast("Настройте код-пароль телефона, чтобы видеть сохранённые пароли")
        return
    }
    context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
        if ok { Task { @MainActor in then() } }
    }
}

struct AboutView: View {
    var body: some View {
        List {
            Text("Версия \(appVersion)\n© 2026 @sgs2ofameer\nВсе права защищены.")
            SwiftUI.Link("Разработчик: @sgs2ofameer · X", destination: URL(string: "https://x.com/sgs2ofameer")!)
            SwiftUI.Link("Загрузки и обновления", destination: URL(string: "https://github.com/sgs2ofameer/PS4DM-Companion-App/releases")!)
            Section("Приватность") {
                Text("Без аккаунтов, рекламы и аналитики. Ссылки, история, избранное и настройки хранятся только на этом телефоне. Пароли лежат в Связке ключей iOS. Приложение подключается только к сайтам, которые вы открываете, к вашей PS4 и к сайтам списков фильтров.")
            }
            Section("Лицензия") {
                Text("Проприетарное ПО. Разрешено личное использование; копировать, изменять и распространять приложение или код без разрешения нельзя.")
            }
            Section("Открытые компоненты") {
                Text("Списки фильтров скачиваются у их авторов и сохраняют свои лицензии: EasyList и EasyPrivacy (GPLv3 / CC BY-SA 3.0), список Peter Lowe, uBlock Origin (GPLv3), AdGuard (GPLv3), Liste AR (GPLv3).")
            }
        }
        .navigationTitle("О приложении")
    }
}
