import SwiftUI
import UIKit

/// Быстрые действия с иконки приложения.
@MainActor enum Inbox {
    static var shortcut: String?
}

extension Notification.Name {
    static let quickAction = Notification.Name("quickAction")
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions
                     options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        CrashReports.shared.start()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let item = options.shortcutItem { Inbox.shortcut = item.type }
        let c = UISceneConfiguration(name: nil, sessionRole: session.role)
        c.delegateClass = SceneDelegate.self
        return c
    }
}

final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        Inbox.shortcut = shortcutItem.type
        NotificationCenter.default.post(name: .quickAction, object: nil)
        completionHandler(true)
    }
}

@main struct PS4DMApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var browser = Browser()
    @ObservedObject private var monitor = Monitor.shared
    @ObservedObject private var library = Library.shared
    @AppStorage("theme") private var theme = "system"
    @Environment(\.scenePhase) private var phase
    @State private var started = false

    var body: some Scene {
        WindowGroup {
            TabView(selection: $browser.screen) {
                BrowserView().tabItem { Label("Браузер", systemImage: "globe") }.tag(0)
                LinksView().tabItem { Label("Ссылки", systemImage: "link") }.badge(library.links.count).tag(1)
                DownloadsView().tabItem { Label("Загрузки", systemImage: "arrow.down.circle") }.badge(monitor.trouble).tag(2)
                SettingsView().tabItem { Label("Настройки", systemImage: "gearshape") }.tag(3)
            }
            .environmentObject(browser)
            .environmentObject(monitor)
            .task { await monitor.run() }
            .task { await Adblock.shared.start() }
            .onAppear(perform: start)
            .onOpenURL(perform: receive)
            .onReceive(NotificationCenter.default.publisher(for: .openDownloads)) { _ in browser.screen = 2 }
            .onReceive(NotificationCenter.default.publisher(for: .quickAction)) { _ in quickAction() }
            .preferredColorScheme(theme == "light" ? .light : theme == "dark" ? .dark : nil)
        }
        .onChange(of: phase) { p in
            if p == .active {
                monitor.active = true
                monitor.follow()
                checkClipboard()
            } else if p == .background {
                browser.saveTabs()
                monitor.enteredBackground()
            }
        }
        .backgroundTask(.appRefresh(Monitor.taskID)) {
            await Monitor.shared.backgroundCheck()
        }
    }

    private func start() {
        if started { return }
        started = true
        Task {
            // окну нужно появиться, прежде чем открывать что-то поверх
            try? await Task.sleep(nanoseconds: 600_000_000)
            quickAction()
            if !PS4.isLinked { Sender.shared.showSetup { Sender.shared.showOptions() } }
            CrashReports.shared.offer()
            showWhatsNew(onlyOnce: true)
        }
    }

    private func quickAction() {
        guard let action = Inbox.shortcut else { return }
        Inbox.shortcut = nil
        if action == "paste" {
            if let text = UIPasteboard.general.string { browser.screen = 0; browser.open(text) }
            else { toast("Буфер обмена пуст") }
        } else if action == "history" {
            browser.screen = 1
        }
    }

    /// ps4dm://add?url=... или текстовый файл со ссылками. Сами на PS4 не отправляются.
    private func receive(_ url: URL) {
        var text = ""
        if url.isFileURL {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        } else {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            text = items.filter { $0.name == "url" }.compactMap(\.value).joined(separator: "\n")
        }
        let urls = linksIn(text)
        if urls.isEmpty { toast("Ссылок не найдено"); return }
        if urls.count == 1 {
            library.add(urls)
            browser.openShared(urls[0])
            return
        }
        ask("Найдено ссылок: \(urls.count)", urls.prefix(5).joined(separator: "\n"), [
            Choice(title: "Добавить все в ссылки") { _ in
                library.add(urls)
                browser.screen = 1
                toast("Добавлено ссылок: \(urls.count)")
            },
            Choice(title: "Открыть все во вкладках") { _ in
                for u in urls.prefix(20) { browser.newTab(url: u) }
                browser.screen = 0
            },
            Choice(title: "Отмена", style: .cancel)
        ])
    }

    /// Если в другом приложении скопировали ссылку, предложить открыть. Без кнопки буфер не читается.
    private func checkClipboard() {
        let d = UserDefaults.standard
        guard d.object(forKey: "clipboard_detect") as? Bool ?? true else { return }
        let count = UIPasteboard.general.changeCount
        if count == d.integer(forKey: "clipCount") { return }
        d.set(count, forKey: "clipCount")
        UIPasteboard.general.detectPatterns(for: [.probableWebURL]) { result in
            guard case .success(let found) = result, found.contains(.probableWebURL) else { return }
            Task { @MainActor in
                toast("В буфере обмена есть ссылка", action: "Открыть") {
                    if let u = linksIn(UIPasteboard.general.string ?? "").first { browser.openShared(u) }
                }
            }
        }
    }
}
