import SwiftUI

@main struct PS4DMApp: App {
    @StateObject private var browser = Browser()
    @StateObject private var monitor = Monitor()
    @AppStorage("theme") private var theme = ""
    var body: some Scene {
        WindowGroup {
            TabView(selection: $browser.screen) {
                BrowserView().tabItem { Label("Браузер", systemImage: "globe") }.tag(0)
                LinksView().tabItem { Label("Ссылки", systemImage: "link") }.badge(browser.links.count).tag(1)
                DownloadsView().tabItem { Label("Загрузки", systemImage: "arrow.down.circle") }
                    .badge(monitor.items.filter(\.trouble).count).tag(2)
                SettingsView().tabItem { Label("PS4", systemImage: "gamecontroller") }.tag(3)
                MoreView().tabItem { Label("Ещё", systemImage: "ellipsis") }.tag(4)
            }
            .environmentObject(browser)
            .environmentObject(monitor)
            .task { await monitor.run() }
            .onAppear {
                if (UserDefaults.standard.string(forKey: "address") ?? "").isEmpty { browser.screen = 3 }
            }
            .onOpenURL { browser.receive($0) }
            .preferredColorScheme(theme == "light" ? .light : theme == "dark" ? .dark : nil)
            .alert(browser.notice ?? "", isPresented: Binding(get: { browser.notice != nil },
                                                             set: { if !$0 { browser.notice = nil } })) {}
        }
    }
}

struct BrowserView: View {
    @EnvironmentObject var b: Browser

    private func title(_ t: BTab) -> String {
        let mark = t.id == b.current ? "✓ " : ""
        let kind = t.incognito ? "Инкогнито: " : ""
        return mark + kind + (t.web.title ?? "Вкладка")
    }

    var body: some View {
        VStack(spacing: 0) {
            TextField("Адрес или поиск", text: $b.address)
                .textFieldStyle(.roundedBorder).keyboardType(.webSearch)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .onSubmit { b.open(b.address) }
                .padding(8)
            WebView(web: b.web).id(b.current)
            HStack {
                Button { b.web.goBack() } label: { Image(systemName: "chevron.left") }
                Spacer()
                Button { b.web.goForward() } label: { Image(systemName: "chevron.right") }
                Spacer()
                Button {
                    if let u = b.web.url?.absoluteString, !b.favorites.contains(u) { b.favorites.append(u) }
                } label: { Image(systemName: "star") }
                Spacer()
                Menu {
                    ForEach(b.favorites, id: \.self) { f in Button(f) { b.open(f) } }
                } label: { Image(systemName: "book") }
                Spacer()
                Menu {
                    ForEach(b.tabs) { t in Button(title(t)) { b.select(t.id) } }
                    Divider()
                    Button("Новая вкладка") { b.newTab() }
                    Button("Вкладка инкогнито") { b.newTab(incognito: true) }
                    Button("Закрыть вкладку", role: .destructive) { b.closeTab() }
                    Toggle("Версия для ПК", isOn: $b.desktop)
                    Button("Обновить") { b.web.reload() }
                } label: { Label("\(b.tabs.count)", systemImage: "square.on.square") }
            }
            .padding(.horizontal, 24).padding(.vertical, 8)
        }
    }
}
