import SwiftUI

@main struct PS4DMApp: App {
    @StateObject private var browser = Browser()
    var body: some Scene {
        WindowGroup {
            TabView {
                BrowserView().tabItem { Label("Браузер", systemImage: "globe") }
                LinksView().tabItem { Label("Ссылки", systemImage: "link") }.badge(browser.links.count)
                DownloadsView().tabItem { Label("Загрузки", systemImage: "arrow.down.circle") }
                SettingsView().tabItem { Label("PS4", systemImage: "gamecontroller") }
            }
            .environmentObject(browser)
        }
    }
}

struct BrowserView: View {
    @EnvironmentObject var b: Browser
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { b.web.goBack() } label: { Image(systemName: "chevron.left") }
                TextField("Адрес или поиск", text: $b.address)
                    .textFieldStyle(.roundedBorder).keyboardType(.webSearch)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onSubmit { b.open(b.address) }
                Button { b.web.reload() } label: { Image(systemName: "arrow.clockwise") }
            }.padding(8)
            WebView(web: b.web)
        }
    }
}
