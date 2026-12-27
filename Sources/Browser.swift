import SwiftUI
import WebKit

final class BTab: ObservableObject, Identifiable {
    let id: String
    let incognito: Bool
    var web: WKWebView?
    var url: String?
    var title: String?
    var home = true
    var openerID: String?
    var popup = false
    var history: Data?
    var thumb: UIImage?
    var progress = 1.0
    var error: (title: String, message: String)?
    // входы на сайтах
    var loginForm = false
    var loginDismissed = false
    var filledUser: String?
    var lastUser: (host: String, name: String)?
    var previousHost = ""
    var lastDownload = Date.distantPast
    var observers: [NSKeyValueObservation] = []

    init(id: String = UUID().uuidString, incognito: Bool = false) {
        self.id = id
        self.incognito = incognito
    }
}

private struct SavedTab: Codable {
    var id: String
    var url: String?
    var title: String?
    var home: Bool
    var opener: String?
    var popup: Bool
    var history: Data?
}

private let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
private let shim = """
window.PS4DM={found:function(u,s){webkit.messageHandlers.ps4dm.postMessage({u:u,s:s})},css:function(){return ''},touch:function(){}};
webkit.messageHandlers.ps4dm.postMessage({css:location.href});
"""

private func script(_ name: String) -> String {
    Bundle.main.url(forResource: name, withExtension: "js").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
}

/// Не даёт userContentController удерживать браузер вечно.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: Browser?
    init(_ target: Browser) { self.target = target }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.received(message)
    }
}

@MainActor final class Browser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published var tabs: [BTab] = []
    @Published var current = ""
    @Published var address = ""
    @Published var screen = 0
    @Published var switcher = false
    let library = Library.shared
    private var pageURLs: Set<String> = []
    private var privateStore = WKWebsiteDataStore.nonPersistent()

    @Published var desktop = UserDefaults.standard.bool(forKey: "desktop") {
        didSet {
            UserDefaults.standard.set(desktop, forKey: "desktop")
            for t in tabs { t.web?.customUserAgent = desktop ? desktopUA : nil }
            tab.web?.reload()
        }
    }

    var tab: BTab { tabs.first { $0.id == current } ?? tabs[0] }

    override init() {
        super.init()
        restoreTabs()
        Adblock.shared.changed = { [weak self] in self?.applyRules() }
    }

    // MARK: вкладки

    private func restoreTabs() {
        let d = UserDefaults.standard
        let saved = loadJSON([SavedTab].self, d.data(forKey: "tabs")) ?? []
        tabs = saved.map { s -> BTab in
            let t = BTab(id: s.id)
            t.url = s.url
            t.title = s.title
            t.home = s.home || s.url == nil
            t.openerID = s.opener
            t.popup = s.popup
            t.history = s.history
            return t
        }
        if tabs.isEmpty { tabs = [BTab()] }
        let wanted = d.string(forKey: "currentTab") ?? ""
        select(tabs.contains { $0.id == wanted } ? wanted : tabs[0].id)
    }

    /// Вкладки инкогнито не сохраняются.
    func saveTabs() {
        let saved = tabs.filter { !$0.incognito }.map { t -> SavedTab in
            var history = t.history
            if let web = t.web { history = web.interactionState as? Data }
            if (history?.count ?? 0) > 2_000_000 { history = nil }
            return SavedTab(id: t.id, url: t.url, title: t.title, home: t.home, opener: t.openerID,
                            popup: t.popup, history: history)
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: "tabs")
        UserDefaults.standard.set(current, forKey: "currentTab")
    }

    func select(_ id: String) {
        guard let t = tabs.first(where: { $0.id == id }) else { return }
        current = id
        if !t.home && t.web == nil {
            let web = makeWeb(t)
            if let h = t.history { web.interactionState = h }
            else if let u = t.url.flatMap(URL.init(string:)) { web.load(URLRequest(url: u)) }
        }
        address = t.home ? "" : t.url ?? ""
    }

    @discardableResult
    func newTab(url: String? = nil, incognito: Bool = false, show: Bool = true, opener: BTab? = nil, popup: Bool = false) -> BTab {
        let t = BTab(incognito: incognito)
        t.openerID = opener?.id
        t.popup = popup
        let index = tabs.firstIndex { $0.id == current }.map { $0 + 1 } ?? tabs.count
        tabs.insert(t, at: index)
        if let url {
            t.home = false
            t.url = url
            t.title = cleanHost(url)
            if let u = URL(string: url) { makeWeb(t).load(URLRequest(url: u)) }
        }
        if show { select(t.id) }
        return t
    }

    func close(_ t: BTab, undo: Bool = false) {
        guard let index = tabs.firstIndex(where: { $0.id == t.id }) else { return }
        tabs.remove(at: index)
        for other in tabs where other.openerID == t.id { other.openerID = t.openerID }
        t.web?.stopLoading()
        t.web = nil
        t.observers = []
        if t.incognito && !tabs.contains(where: { $0.incognito }) { privateStore = .nonPersistent() }
        if tabs.isEmpty { newTab() }
        else if current == t.id {
            let opener = tabs.first { $0.id == t.openerID }
            select(opener?.id ?? tabs[min(index, tabs.count - 1)].id)
        }
        if undo && !t.home, let url = t.url {
            toast("Вкладка закрыта", action: "Отменить") { [weak self] in
                self?.newTab(url: url, incognito: t.incognito)
            }
        }
    }

    func closeAll() {
        for t in tabs { t.web?.stopLoading(); t.web = nil; t.observers = [] }
        tabs = []
        privateStore = .nonPersistent()
        newTab()
        switcher = false
    }

    func openSwitcher() {
        let t = tab
        if let web = t.web, !t.home {
            web.takeSnapshot(with: nil) { [weak self] image, _ in
                t.thumb = image
                self?.switcher = true
            }
        } else {
            switcher = true
        }
    }

    // MARK: навигация

    func open(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return }
        load(toURLOrSearch(t, engine: UserDefaults.standard.string(forKey: "engine").map(Self.engineID) ?? "google"))
    }

    // прежняя iOS-версия хранила название поисковика
    static func engineID(_ saved: String) -> String {
        engineList.first { $0.id == saved || $0.name == saved }?.id ?? "google"
    }

    func load(_ address: String) {
        let text = fixPS4Address(address)
        guard let url = URL(string: text) else { return }
        let t = tab
        t.home = false
        t.url = text
        t.title = cleanHost(text)
        t.error = nil
        remember(page: text)
        (t.web ?? makeWeb(t)).load(URLRequest(url: url))
        self.address = text
        screen = 0
        switcher = false
        objectWillChange.send()
    }

    func openShared(_ url: String) {
        if tab.home && tab.web == nil { load(url) } else { newTab(url: url) }
        screen = 0
    }

    func goHome() {
        tab.home = true
        address = ""
        objectWillChange.send()
    }

    func back() {
        let t = tab
        if t.home {
            if t.web != nil { t.home = false; address = t.url ?? ""; objectWillChange.send() }
        } else if let web = t.web, web.canGoBack, !(t.popup && web.backForwardList.backList.count < 1) {
            web.goBack()
        } else if tabs.contains(where: { $0.id == t.openerID }) {
            close(t)
        } else {
            t.web = nil
            t.observers = []
            t.url = nil
            t.home = true
            address = ""
            objectWillChange.send()
        }
    }

    func openPS4Page() {
        guard let host = PS4.normalize(PS4.saved.address) else {
            Sender.shared.showSetup { [weak self] in self?.openPS4Page() }
            return
        }
        screen = 0
        if !tab.home && PS4.isPage(tab.url) { return }
        if let t = tabs.first(where: { !$0.home && PS4.isPage($0.url) }) { select(t.id); return }
        if tab.home && tab.web == nil { load("http://\(host)/") } else { newTab(url: "http://\(host)/", opener: tab) }
    }

    private func makeWeb(_ t: BTab) -> WKWebView {
        let c = WKWebViewConfiguration()
        if t.incognito { c.websiteDataStore = privateStore }
        c.preferences.isElementFullscreenEnabled = true
        c.preferences.javaScriptCanOpenWindowsAutomatically = true
        c.allowsInlineMediaPlayback = true
        let u = c.userContentController
        u.add(WeakHandler(self), name: "ps4dm")
        u.addUserScript(WKUserScript(source: shim, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        u.addUserScript(WKUserScript(source: script("inject"), injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        // пароли живут в отдельном мире JavaScript: страница не может ни подделать сообщения, ни вызвать заполнение
        u.add(WeakHandler(self), contentWorld: .defaultClient, name: "lgpass")
        u.addUserScript(WKUserScript(source: script("passwords"), injectionTime: .atDocumentEnd,
                                     forMainFrameOnly: true, in: .defaultClient))
        let w = WKWebView(frame: .zero, configuration: c)
        w.navigationDelegate = self
        w.uiDelegate = self
        w.allowsBackForwardNavigationGestures = true
        if desktop { w.customUserAgent = desktopUA }
        let r = UIRefreshControl()
        r.addTarget(self, action: #selector(refresh(_:)), for: .valueChanged)
        w.scrollView.refreshControl = r
        t.observers = [
            w.observe(\.estimatedProgress) { [weak self, weak t] web, _ in
                Task { @MainActor [weak self, weak t] in t?.progress = web.estimatedProgress; self?.objectWillChange.send() }
            },
            w.observe(\.url) { [weak self, weak t] web, _ in
                Task { @MainActor [weak self, weak t] in
                    guard let self, let t, let url = web.url?.absoluteString, url != "about:blank" else { return }
                    t.url = url
                    if t.id == self.current && !t.home { self.address = url }
                }
            }
        ]
        t.web = w
        applyRules(t, page: t.url)
        return w
    }

    @objc private func refresh(_ r: UIRefreshControl) {
        tab.web?.reload()
        r.endRefreshing()
    }

    // MARK: блокировщик

    private func applyRules(_ t: BTab, page: String?) {
        guard let u = t.web?.configuration.userContentController else { return }
        u.removeAllContentRuleLists()
        let ab = Adblock.shared
        if ab.enabled && !ab.isAllowed(page) { ab.compiled.forEach { u.add($0) } }
    }

    func applyRules() {
        for t in tabs { applyRules(t, page: t.url) }
        objectWillChange.send()
    }

    func toggleSiteBlocking() {
        guard let url = tab.url else { return }
        let allow = !Adblock.shared.isAllowed(url)
        Adblock.shared.setAllowed(url, allow)
        toast(allow ? "Реклама разрешена на \(cleanHost(url))" : "Реклама блокируется на \(cleanHost(url))")
        tab.web?.reload()
    }

    // MARK: пойманные ссылки

    private func owner(_ w: WKWebView?) -> BTab? { tabs.first { $0.web === w } }

    private func remember(page: String) {
        let key = stripFragment(page)
        pageURLs.insert(key)
        if library.links.contains(where: { $0.confirmed != true && stripFragment($0.url) == key }) {
            library.links.removeAll { $0.confirmed != true && stripFragment($0.url) == key }
        }
    }

    /// confirmed: сайт действительно начал скачивание (или ссылку добавил пользователь).
    func capture(_ url: URL, tab t: BTab?, source: String, confirmed: Bool, size: Int64 = -1,
                 name: String? = nil, page: String? = nil) {
        let text = url.absoluteString
        guard text.lowercased().hasPrefix("http") else { return }
        let page = page ?? t?.web?.url?.absoluteString ?? t?.url
        // страница PS4DM показывает то, что уже скачано: ловить это нельзя
        if PS4.isPage(page) { return }
        if !confirmed && (!looksLikeFile(text) || pageURLs.contains(stripFragment(text))
                          || library.links.contains { $0.url == text }) { return }
        let store = t?.web?.configuration.websiteDataStore ?? .default()
        let web = t?.web
        Task {
            let host = url.host ?? ""
            let cookie = await store.httpCookieStore.allCookies().filter {
                let dot = $0.domain.hasPrefix(".")
                let d = dot ? String($0.domain.dropFirst()) : $0.domain
                return host == d || (dot && host.hasSuffix("." + d))
            }.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            let ua = (try? await web?.evaluateJavaScript("navigator.userAgent")) as? String
            let old = library.links.first { $0.url == text }
            if old != nil && !confirmed { return }
            var g = Grab(url: text, page: page, cookie: cookie, agent: ua, hidden: t?.incognito,
                         name: name ?? old?.name, source: source, size: size > 0 ? size : old?.size,
                         confirmed: confirmed, sent: old?.sent, time: nowMs())
            if g.name == nil && !fileName(text).isEmpty { g.name = fileName(text) }
            library.links.removeAll { $0.url == text }
            library.links.insert(g, at: 0)
            guard confirmed, source == "final" else { return }
            UIPasteboard.general.string = text
            UserDefaults.standard.set(UIPasteboard.general.changeCount, forKey: "clipCount")
            library.record(g)
            if UserDefaults.standard.bool(forKey: "autoSend") && PS4.isConfigured && g.sent != true {
                Sender.shared.send([g])
            } else {
                toast("Ссылка поймана и скопирована", action: "Показать") { [weak self] in self?.screen = 1 }
            }
        }
    }

    func received(_ m: WKScriptMessage) {
        guard let body = m.body as? [String: Any], let w = m.webView, let t = owner(w) else {
            if m.name == "lgpass" { passwordMessage(m) }
            return
        }
        if let page = body["css"] as? String {
            let css = Adblock.shared.css(w.url?.absoluteString ?? page)
            guard !css.isEmpty,
                  let data = try? JSONSerialization.data(withJSONObject: [css]) else { return }
            let js = "(function(){var c=\(String(decoding: data, as: UTF8.self))[0];function a(){if(document.getElementById('__lg_ab'))return;var s=document.createElement('style');s.id='__lg_ab';s.textContent=c;(document.head||document.documentElement).appendChild(s)}a();document.addEventListener('DOMContentLoaded',a)})()"
            w.evaluateJavaScript(js, in: m.frameInfo, in: .page, completionHandler: nil)
        } else if let s = body["u"] as? String, let url = URL(string: s) {
            capture(url, tab: t, source: body["s"] as? String ?? "page", confirmed: false,
                    page: m.frameInfo.request.url?.absoluteString)
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, let t = owner(w) else { return .allow }
        let scheme = url.scheme ?? ""
        if action.shouldPerformDownload {
            if scheme == "blob" || scheme == "data" { toast("Этот файл создаётся внутри страницы, прямой ссылки нет") }
            else { t.lastDownload = Date(); capture(url, tab: t, source: "final", confirmed: true) }
            return .cancel
        }
        // переадресации в магазины и другие приложения не пропускаем
        guard ["http", "https", "about", "blob", "data"].contains(scheme) else { return .cancel }
        if action.targetFrame?.isMainFrame == true && scheme.hasPrefix("http") {
            let text = url.absoluteString
            if let page = w.url?.absoluteString, baseDomain(text) != baseDomain(page),
               Adblock.shared.shouldBlock(text, page: page) {
                toast("Заблокирован переход на рекламную страницу")
                return .cancel
            }
            if looksLikeFile(text) { capture(url, tab: t, source: "nav", confirmed: false) }
            applyRules(t, page: text)
        }
        return .allow
    }

    func webView(_ w: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let http = response.response as? HTTPURLResponse
        let attachment = http?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") ?? false
        if let url = response.response.url, url.scheme?.hasPrefix("http") == true, !PS4.isPage(url.absoluteString),
           attachment || !response.canShowMIMEType || (looksLikeFile(url.absoluteString) && response.response.mimeType != "text/html") {
            let t = owner(w)
            t?.lastDownload = Date()
            let suggested = response.response.suggestedFilename
            capture(url, tab: t, source: "final", confirmed: true, size: response.response.expectedContentLength,
                    name: suggested == "Unknown" ? nil : suggested)
            return .cancel
        }
        return .allow
    }

    func webView(_ w: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard let t = owner(w) else { return }
        t.previousHost = cleanHost(t.url ?? "")
        t.error = nil
        objectWillChange.send()
    }

    func webView(_ w: WKWebView, didCommit navigation: WKNavigation!) {
        guard let t = owner(w), let url = w.url?.absoluteString else { return }
        t.url = url
        t.loginForm = false
        t.loginDismissed = false
        t.filledUser = nil
        remember(page: url)
        objectWillChange.send()
    }

    func webView(_ w: WKWebView, didFinish navigation: WKNavigation!) {
        guard let t = owner(w) else { return }
        if let title = w.title, !title.isEmpty { t.title = title }
        if t.id == current && !t.home { address = w.url?.absoluteString ?? "" }
        // странице PS4DM отдаём сохранённый код, чтобы не спрашивала заново (не больше одной перезагрузки)
        let code = PS4.saved.code
        if PS4.isPage(w.url?.absoluteString) && matches(code, "^[0-9]{4}$") {
            w.evaluateJavaScript("(function(){var c='\(code)';try{if(localStorage.getItem('ps4dm.pw')!==c&&sessionStorage.getItem('ps4app')!==c){sessionStorage.setItem('ps4app',c);localStorage.setItem('ps4dm.pw',c);location.reload()}}catch(e){}})()", completionHandler: nil)
        }
        objectWillChange.send()
    }

    func webView(_ w: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        show(error, in: w)
    }

    func webView(_ w: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        show(error, in: w)
    }

    private func show(_ error: Error, in w: WKWebView) {
        let e = error as NSError
        // начавшееся скачивание прерывает загрузку страницы: это не ошибка
        guard let t = owner(w), e.code != NSURLErrorCancelled, e.code != 102,
              Date().timeIntervalSince(t.lastDownload) > 3 else { return }
        switch e.code {
        case NSURLErrorNotConnectedToInternet:
            t.error = ("Нет подключения к интернету", "Проверьте Wi-Fi или мобильную сеть.")
        case NSURLErrorCannotFindHost:
            t.error = ("Сайт не найден", "Проверьте адрес, или сайт может быть недоступен.")
        case NSURLErrorTimedOut:
            t.error = ("Сайт слишком долго не отвечает", "Возможно, он занят. Попробуйте чуть позже.")
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate:
            t.error = ("Защищённое соединение не установлено", "Сертификат сайта не прошёл проверку.")
        default:
            t.error = ("Страницу не открыть", error.localizedDescription)
        }
        objectWillChange.send()
    }

    func retry() {
        let t = tab
        t.error = nil
        if let u = t.url.flatMap(URL.init(string:)) { t.web?.load(URLRequest(url: u)) }
        objectWillChange.send()
    }

    // вход на страницу PS4DM: пустой логин и код с телевизора, только для адреса приставки
    func webView(_ w: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        let saved = PS4.normalize(PS4.saved.address)
        guard challenge.previousFailureCount == 0, saved == "\(space.host):\(space.port)" else {
            return (.performDefaultHandling, nil)
        }
        return (.useCredential, URLCredential(user: "", password: PS4.saved.code, persistence: .forSession))
    }

    // MARK: WKUIDelegate

    func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let t = owner(w), let url = action.request.url, url.scheme?.hasPrefix("http") == true else { return nil }
        let text = url.absoluteString
        if looksLikeFile(text) {
            capture(url, tab: t, source: "popup", confirmed: false)
            w.load(action.request)
            return nil
        }
        let page = w.url?.absoluteString
        if Adblock.shared.shouldBlock(text, page: page) {
            toast("Рекламное окно заблокировано")
        } else if action.navigationType == .linkActivated && baseDomain(page ?? "") == baseDomain(text) {
            newTab(url: text, incognito: t.incognito, opener: t, popup: true)
        } else {
            toast("Всплывающее окно заблокировано: \(cleanHost(text))", action: "Открыть") { [weak self] in
                self?.newTab(url: text, incognito: t.incognito, opener: t, popup: true)
            }
        }
        return nil
    }

    func webViewDidClose(_ w: WKWebView) {
        if let t = owner(w), t.popup { close(t) }
    }

    func webView(_ w: WKWebView, contextMenuConfigurationFor element: WKContextMenuElementInfo) async -> UIContextMenuConfiguration? {
        guard let url = element.linkURL, url.scheme?.hasPrefix("http") == true, let t = owner(w) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(title: url.absoluteString, children: [
                UIAction(title: "Открыть в новой вкладке") { [weak self] _ in
                    Task { @MainActor in self?.newTab(url: url.absoluteString, incognito: t.incognito, opener: t) }
                },
                UIAction(title: "Копировать ссылку") { _ in UIPasteboard.general.url = url },
                UIAction(title: "Добавить в ссылки") { [weak self] _ in
                    Task { @MainActor in
                        self?.capture(url, tab: t, source: "click", confirmed: true)
                        toast("Добавлено в ссылки")
                    }
                }
            ])
        }
    }

    func webView(_ w: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        let resources = type == .camera ? ["camera"] : type == .microphone ? ["microphone"] : ["camera", "microphone"]
        var saved = UserDefaults.standard.dictionary(forKey: "site_permissions") as? [String: String] ?? [:]
        let keys = resources.map { "\(origin.host)|\($0)" }
        if keys.contains(where: { saved[$0] == "block" }) { return .deny }
        if keys.allSatisfy({ saved[$0] == "allow" }) { return .grant }
        let what = resources.map(permissionName).joined(separator: " и ")
        let allow = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            ask(origin.host, "Сайт хочет использовать: \(what).", [
                Choice(title: "Разрешить") { _ in c.resume(returning: true) },
                Choice(title: "Блокировать", style: .cancel) { _ in c.resume(returning: false) }
            ])
        }
        if owner(w)?.incognito != true {
            for k in keys { saved[k] = allow ? "allow" : "block" }
            UserDefaults.standard.set(saved, forKey: "site_permissions")
        }
        return allow ? .grant : .deny
    }

    func webView(_ w: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            ask(frame.securityOrigin.host, message, [Choice(title: "OK") { _ in c.resume() }])
        }
    }

    func webView(_ w: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            ask(frame.securityOrigin.host, message, [
                Choice(title: "OK") { _ in c.resume(returning: true) },
                Choice(title: "Отмена", style: .cancel) { _ in c.resume(returning: false) }
            ])
        }
    }

    func webView(_ w: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo) async -> String? {
        await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
            ask(frame.securityOrigin.host, prompt, fields: [Field(hint: "", value: defaultText ?? "")], [
                Choice(title: "OK") { v in c.resume(returning: v.first ?? "") },
                Choice(title: "Отмена", style: .cancel) { _ in c.resume(returning: nil) }
            ])
        }
    }

    // MARK: сохранённые входы

    /// Доверяем только главной странице и только для её собственного сайта.
    private func passwordMessage(_ m: WKScriptMessage) {
        guard m.frameInfo.isMainFrame, let w = m.webView, let t = owner(w),
              let text = m.body as? String,
              let o = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return }
        var host = m.frameInfo.securityOrigin.host.lowercased()
        if host.hasPrefix("www.") { host.removeFirst(4) }
        let pageHost = cleanHost(w.url?.absoluteString ?? "")
        guard !host.isEmpty, host == pageHost || host == t.previousHost else { return }
        let store = Passwords.shared
        switch str(o, "type") {
        case "form":
            guard host == pageHost else { return }
            t.loginForm = true
            if t.filledUser == nil, store.offerFill, store.autoFill, w.url?.scheme == "https",
               let c = store.forHost(host).first {
                fill(t, c, automatic: true)
            }
            objectWillChange.send()
        case "user":
            t.lastUser = (host, str(o, "user").trimmingCharacters(in: .whitespaces))
        case "save":
            let pass = str(o, "pass")
            var user = str(o, "user").trimmingCharacters(in: .whitespaces)
            if user.isEmpty, let last = t.lastUser, last.host == host { user = last.name }
            guard !pass.isEmpty, pass.count < 512, user.count < 512, !t.incognito, store.offerSave,
                  !store.never.contains(host) else { return }
            let existing = store.list.first { $0.host == host && $0.user == user }
            if let existing, existing.pass == pass { store.touch(existing); return }
            var choices = [Choice(title: "Сохранить") { values in
                if values.count == 2 && !values[1].isEmpty {
                    store.save(host: host, user: values[0].trimmingCharacters(in: .whitespaces), pass: values[1])
                    toast("Пароль сохранён")
                }
            }]
            if existing == nil {
                choices.append(Choice(title: "Никогда для этого сайта") { _ in store.never.append(host) })
            }
            choices.append(Choice(title: "Не сейчас", style: .cancel))
            ask(existing == nil ? "Сохранить пароль?" : "Обновить пароль?", host, fields: [
                Field(hint: "Имя пользователя", value: user), Field(hint: "Пароль", value: pass, secure: true)
            ], choices)
        default:
            break
        }
    }

    /// Подставляет вход только на том сайте, для которого он сохранён.
    func fill(_ t: BTab, _ c: Cred, automatic: Bool = false) {
        guard let w = t.web, cleanHost(w.url?.absoluteString ?? "") == c.host,
              let data = try? JSONSerialization.data(withJSONObject: [c.user, c.pass]) else { return }
        let args = String(decoding: data, as: UTF8.self)
        let js = "window.__lgFill ? window.__lgFill.apply(null, \(args).concat([\(automatic)])) : false"
        w.evaluateJavaScript(js, in: nil, in: .defaultClient) { [weak self] result in
            guard case .success(let value) = result, value as? Bool == true else { return }
            Passwords.shared.touch(c)
            if automatic {
                t.filledUser = c.user
                t.loginDismissed = Passwords.shared.forHost(c.host).count == 1
                toast("Вход заполнен")
            } else {
                t.loginDismissed = true
            }
            self?.objectWillChange.send()
        }
    }

    func clearData() async {
        await WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                                                      modifiedSince: .distantPast)
        toast("Cookies и кеш очищены")
    }
}

func permissionName(_ id: String) -> String {
    ["camera": "камера", "microphone": "микрофон"][id] ?? id
}

struct WebView: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_ v: WKWebView, context: Context) {}
}
