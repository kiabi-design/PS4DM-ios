import SwiftUI
import WebKit

struct Link: Identifiable, Codable, Equatable {
    var id: String { url }
    var url: String
    var page: String?
    var cookie: String?
    var agent: String?
}

final class Browser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let web = WKWebView()
    @Published var address = ""
    @Published var links: [Link] = [] {
        didSet {
            // cookies на диск не пишем
            let safe = links.prefix(200).map { Link(url: $0.url, page: $0.page) }
            UserDefaults.standard.set(try? JSONEncoder().encode(safe), forKey: "links")
        }
    }
    private let fileExt: Set<String> = ["pkg", "zip", "rar", "7z", "tar", "gz", "iso", "bin", "xz", "zst"]

    override init() {
        super.init()
        if let d = UserDefaults.standard.data(forKey: "links") {
            links = (try? JSONDecoder().decode([Link].self, from: d)) ?? []
        }
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true
        open("https://duckduckgo.com")
    }

    func open(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespaces)
        var url = URL(string: t.contains("://") ? t : "https://" + t)
        if t.contains(" ") || !t.contains(".") {
            var c = URLComponents(string: "https://duckduckgo.com/")!
            c.queryItems = [URLQueryItem(name: "q", value: t)]
            url = c.url
        }
        if let url { web.load(URLRequest(url: url)) }
    }

    private func capture(_ url: URL) {
        let page = web.url?.absoluteString
        web.configuration.websiteDataStore.httpCookieStore.getAllCookies { all in
            let host = url.host ?? ""
            let cookie = all.filter {
                let d = $0.domain.hasPrefix(".") ? String($0.domain.dropFirst()) : $0.domain
                return host == d || ($0.domain.hasPrefix(".") && host.hasSuffix("." + d))
            }.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            self.web.evaluateJavaScript("navigator.userAgent") { ua, _ in
                self.links.removeAll { $0.url == url.absoluteString }
                self.links.insert(Link(url: url.absoluteString, page: page, cookie: cookie, agent: ua as? String), at: 0)
            }
        }
    }

    func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        ["http", "https", "about", "blob", "data"].contains(action.request.url?.scheme ?? "") ? .allow : .cancel
    }

    func webView(_ w: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let http = response.response as? HTTPURLResponse
        let attachment = http?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") ?? false
        if let url = response.response.url, url.scheme?.hasPrefix("http") == true,
           attachment || !response.canShowMIMEType || fileExt.contains(url.pathExtension.lowercased()) {
            capture(url)
            return .cancel
        }
        return .allow
    }

    func webView(_ w: WKWebView, didFinish navigation: WKNavigation!) {
        address = w.url?.absoluteString ?? ""
    }

    // target=_blank открываем здесь же, всплывающие окна без нажатия блокирует сам WebKit
    func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        w.load(action.request)
        return nil
    }
}

struct WebView: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_ v: WKWebView, context: Context) {}
}
