import SwiftUI
import WebKit

struct Link: Identifiable, Codable, Equatable {
    var id: String { url }
    var url: String
    var page: String?
    var cookie: String?
    var agent: String?
    var hidden: Bool?   // из инкогнито: на диск не пишется
}

struct BTab: Identifiable {
    let id = UUID()
    let web: WKWebView
    let incognito: Bool
}

final class Browser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    @Published var tabs: [BTab] = []
    @Published var current = UUID()
    @Published var address = ""
    @Published var status = ""
    @Published var screen = 0
    @Published var notice: String?
    @Published var links: [Link] = [] {
        didSet {
            let safe = links.filter { $0.hidden != true }.prefix(200).map { Link(url: $0.url, page: $0.page) }
            UserDefaults.standard.set(try? JSONEncoder().encode(safe), forKey: "links")
        }
    }
    @Published var favorites = UserDefaults.standard.stringArray(forKey: "favorites") ?? [] {
        didSet { UserDefaults.standard.set(favorites, forKey: "favorites") }
    }
    @Published var desktop = false {
        didSet { tabs.forEach { $0.web.customUserAgent = desktop ? desktopUA : nil; $0.web.reload() } }
    }
    private var rules: WKContentRuleList?
    private let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
    private let extPattern = "^(zip|rar|7z|tar|gz|tgz|bz2|xz|zst|iso|img|bin|exe|msi|apk|apks|xapk|obb|dmg|pkg|deb|rpm|appimage|jar|mp4|mkv|avi|mov|wmv|flv|webm|m4v|mpg|mpeg|3gp|mp3|flac|wav|aac|m4a|ogg|opus|pdf|epub|mobi|azw3|cbz|cbr|doc|docx|xls|xlsx|ppt|pptx|torrent|part\\d+|r\\d{2}|z\\d{2}|\\d{3})$"
    private let shim = "window.PS4DM={found:function(u){webkit.messageHandlers.ps4dm.postMessage(u)},css:function(){return ''},touch:function(){}};"

    var web: WKWebView { (tabs.first { $0.id == current } ?? tabs[0]).web }

    override init() {
        super.init()
        if let d = UserDefaults.standard.data(forKey: "links") {
            links = (try? JSONDecoder().decode([Link].self, from: d)) ?? []
        }
        newTab()
        Task {
            rules = try? await WKContentRuleListStore.default().contentRuleList(forIdentifier: "ab")
            applyRules()
        }
    }

    func newTab(incognito: Bool = false) {
        let c = WKWebViewConfiguration()
        if incognito { c.websiteDataStore = .nonPersistent() }
        let u = c.userContentController
        u.add(self, name: "ps4dm")
        u.addUserScript(WKUserScript(source: shim, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        if let file = Bundle.main.url(forResource: "inject", withExtension: "js"),
           let js = try? String(contentsOf: file, encoding: .utf8) {
            u.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        }
        if let rules { u.add(rules) }
        let w = WKWebView(frame: .zero, configuration: c)
        w.navigationDelegate = self
        w.uiDelegate = self
        w.allowsBackForwardNavigationGestures = true
        if desktop { w.customUserAgent = desktopUA }
        let r = UIRefreshControl()
        r.addTarget(self, action: #selector(refresh(_:)), for: .valueChanged)
        w.scrollView.refreshControl = r
        let tab = BTab(web: w, incognito: incognito)
        tabs.append(tab)
        select(tab.id)
        open("https://duckduckgo.com")
    }

    @objc private func refresh(_ r: UIRefreshControl) { web.reload(); r.endRefreshing() }

    func select(_ id: UUID) {
        current = id
        address = web.url?.absoluteString ?? ""
    }

    func closeTab() {
        tabs.removeAll { $0.id == current }
        if let last = tabs.last { select(last.id) } else { newTab() }
    }

    func open(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespaces)
        var url = URL(string: t.contains("://") ? t : "https://" + t)
        if t.contains(" ") || !t.contains(".") { url = searchURL(t) }
        if let url { web.load(URLRequest(url: url)) }
    }

    private func isFile(_ url: URL) -> Bool {
        url.pathExtension.range(of: extPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func capture(_ url: URL, from w: WKWebView, page: String?, tapped: Bool = false) {
        let hidden = tabs.first { $0.web === w }?.incognito
        Task {
            let host = url.host ?? ""
            let cookie = await w.configuration.websiteDataStore.httpCookieStore.allCookies().filter {
                let dot = $0.domain.hasPrefix(".")
                let d = dot ? String($0.domain.dropFirst()) : $0.domain
                return host == d || (dot && host.hasSuffix("." + d))
            }.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            let ua = (try? await w.evaluateJavaScript("navigator.userAgent")) as? String
            links.removeAll { $0.url == url.absoluteString }
            let link = Link(url: url.absoluteString, page: page, cookie: cookie, agent: ua, hidden: hidden)
            links.insert(link, at: 0)
            guard tapped, UserDefaults.standard.bool(forKey: "autoSend") else { return }
            do { try await sendToPS4(link); notice = "Отправлено на PS4" }
            catch { notice = "Не отправлено: \(error.localizedDescription)" }
        }
    }

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let s = m.body as? String, let url = URL(string: s), let w = m.webView, isFile(url),
              !links.contains(where: { $0.url == url.absoluteString }) else { return }
        capture(url, from: w, page: m.frameInfo.request.url?.absoluteString)
    }

    func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        ["http", "https", "about", "blob", "data"].contains(action.request.url?.scheme ?? "") ? .allow : .cancel
    }

    func webView(_ w: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let http = response.response as? HTTPURLResponse
        let attachment = http?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") ?? false
        if let url = response.response.url, url.scheme?.hasPrefix("http") == true,
           attachment || !response.canShowMIMEType || isFile(url) {
            capture(url, from: w, page: w.url?.absoluteString, tapped: true)
            return .cancel
        }
        return .allow
    }

    func webView(_ w: WKWebView, didFinish navigation: WKNavigation!) {
        if w === web { address = w.url?.absoluteString ?? "" }
    }

    // всплывающие окна: открываем только то, на что пользователь нажал
    func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.navigationType == .linkActivated { w.load(action.request) }
        return nil
    }

    // вход на страницу PS4DM: пустой логин и код с телевизора, только для адреса приставки
    func webView(_ w: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        let saved = PS4.normalize(UserDefaults.standard.string(forKey: "address") ?? "")
        guard challenge.previousFailureCount == 0, saved == "\(space.host):\(space.port)",
              let code = UserDefaults.standard.string(forKey: "code") else { return (.performDefaultHandling, nil) }
        return (.useCredential, URLCredential(user: "", password: code, persistence: .forSession))
    }

    // MARK: блокировщик
    func updateFilters(own: String, allowed: String) async {
        status = "Загружаю фильтры..."
        do {
            let (data, _) = try await URLSession.shared.data(from: URL(string: "https://easylist.to/easylist/easylist.txt")!)
            let listed = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
                .filter { $0.hasPrefix("||") && $0.hasSuffix("^") }.map { String($0.dropFirst(2).dropLast()) }
            func words(_ s: String) -> [String] { s.lowercased().split(whereSeparator: \.isWhitespace).map(String.init) }
            let ok = Set("abcdefghijklmnopqrstuvwxyz0123456789.-")
            let domains = (words(own) + listed).filter { $0.allSatisfy(ok.contains) }.prefix(40000)
            var json: [[String: Any]] = domains.map { d -> [String: Any] in
                let filter = "^[^:]+://+([^:/]+\\.)?" + d.replacingOccurrences(of: ".", with: "\\.") + "[:/]"
                let trigger: [String: Any] = ["url-filter": filter, "load-type": ["third-party"]]
                return ["trigger": trigger, "action": ["type": "block"]]
            }
            let sites = words(allowed).map { "*" + $0 }
            if !sites.isEmpty {
                let trigger: [String: Any] = ["url-filter": ".*", "if-domain": sites]
                json.append(["trigger": trigger, "action": ["type": "ignore-previous-rules"]])
            }
            let text = String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)
            rules = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "ab", encodedContentRuleList: text)
            applyRules()
            status = "Правил: \(json.count)"
        } catch { status = error.localizedDescription }
    }

    func disableFilters() {
        rules = nil
        applyRules()
        Task { try? await WKContentRuleListStore.default().removeContentRuleList(forIdentifier: "ab") }
        status = "Блокировщик выключен"
    }

    private func applyRules() {
        for t in tabs {
            t.web.configuration.userContentController.removeAllContentRuleLists()
            if let rules { t.web.configuration.userContentController.add(rules) }
        }
    }
}

struct WebView: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_ v: WKWebView, context: Context) {}
}
