import Foundation

enum PS4Error: LocalizedError {
    case offline, wrongCode, notPS4DM, badAddress
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .offline: return "PS4 не отвечает. Откройте PS4DM на приставке и проверьте, что телефон в той же сети."
        case .wrongCode: return "Неверный или пустой код. Введите 4 цифры с телевизора."
        case .notPS4DM: return "Этот адрес ответил не как PS4DM. Проверьте адрес и порт."
        case .badAddress: return "Введите адрес домашней сети, например 192.168.1.80"
        case .refused(let why): return "PS4DM отказал: \(Messages.text(why))"
        }
    }
}

struct PS4 {
    var address: String
    var code: String

    static var saved: PS4 {
        PS4(address: UserDefaults.standard.string(forKey: "address") ?? "",
            code: UserDefaults.standard.string(forKey: "code") ?? "")
    }
    static var isConfigured: Bool { normalize(saved.address) != nil }
    static var isLinked: Bool { isConfigured && matches(saved.code, "^[0-9]{4}$") }

    /// Отвергнутая пара адрес+код. С неверным кодом больше не спрашиваем: PS4DM меняет код после нескольких попыток.
    private static let lock = NSLock()
    private static var rejected: String?
    private static func setRejected(_ v: String?) { lock.lock(); rejected = v; lock.unlock() }
    private static func isRejected(_ v: String) -> Bool { lock.lock(); defer { lock.unlock() }; return rejected == v }

    /// Арабские цифры с арабской клавиатуры становятся 0-9.
    static func latinDigits(_ s: String) -> String {
        String(s.map { c -> Character in
            if let v = c.wholeNumberValue, v >= 0, v < 10, !c.isASCII { return Character(String(v)) }
            return c
        })
    }

    /// Только адреса домашней сети: код с ТВ и cookies идут без шифрования.
    static func normalize(_ text: String) -> String? {
        var s = latinDigits(text.trimmingCharacters(in: .whitespaces).lowercased())
        if s.hasPrefix("http://") { s.removeFirst(7) }
        while s.hasSuffix("/") { s.removeLast() }
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, let port = parts.count == 2 ? UInt16(parts[1]) : 8130, port > 0 else { return nil }
        let bytes = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        let n = bytes.compactMap { UInt8($0) }
        guard bytes.count == 4, n.count == 4 else { return nil }
        let local = n[0] == 10 || n[0] == 127 || (n[0] == 192 && n[1] == 168)
            || (n[0] == 172 && (16...31).contains(n[1])) || (n[0] == 169 && n[1] == 254)
        return local ? "\(n[0]).\(n[1]).\(n[2]).\(n[3]):\(port)" : nil
    }

    static func isPage(_ url: String?) -> Bool {
        guard let url, let host = normalize(saved.address) else { return false }
        return url == "http://\(host)" || url.hasPrefix("http://\(host)/")
    }

    func request(_ path: String, method: String = "GET", body: [String: Any]? = nil) throws -> URLRequest {
        guard let host = Self.normalize(address), let url = URL(string: "http://\(host)\(path)") else {
            throw PS4Error.badAddress
        }
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        r.httpMethod = method
        if !code.isEmpty {
            r.setValue("Basic " + Data(":\(Self.latinDigits(code))".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        }
        if let body {
            r.httpBody = try JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return r
    }

    /// force: проверка связи по кнопке, даже если этот код уже отвергался.
    func data(_ path: String, method: String = "GET", body: [String: Any]? = nil, force: Bool = false) async throws -> Data {
        let r = try request(path, method: method, body: body)
        let pair = "\(address)|\(code)"
        if !force && Self.isRejected(pair) { throw PS4Error.wrongCode }
        let data: Data
        let response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: r) } catch { throw PS4Error.offline }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 {
            Self.setRejected(pair)
            throw PS4Error.wrongCode
        }
        Self.setRejected(nil)
        if status >= 400 {
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if let why = json?["error"] as? String { throw PS4Error.refused(why) }
            throw PS4Error.notPS4DM
        }
        return data
    }

    @discardableResult
    func call(_ path: String, method: String = "GET", body: [String: Any]? = nil, force: Bool = false) async throws -> [String: Any] {
        let data = try await self.data(path, method: method, body: body, force: force)
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw PS4Error.notPS4DM }
        if json["ok"] as? Bool == false { throw PS4Error.refused(json["error"] as? String ?? "") }
        return json
    }

    func test() async throws -> String {
        guard let v = try await call("/api/state", force: true)["version"] as? String else { throw PS4Error.notPS4DM }
        return v
    }

    /// Перебор подсетей Wi-Fi: PS4DM отвечает на /ping без кода.
    static func find() async -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        var prefixes: [String] = []
        var p = list
        while let i = p?.pointee {
            if String(cString: i.ifa_name).hasPrefix("en"), let a = i.ifa_addr, a.pointee.sa_family == UInt8(AF_INET) {
                let length = 1025
                var buf = [CChar](repeating: 0, count: length)
                getnameinfo(a, socklen_t(a.pointee.sa_len), &buf, socklen_t(length), nil, 0, NI_NUMERICHOST)
                let ip = String(cString: buf)
                let prefix = ip.split(separator: ".").prefix(3).joined(separator: ".")
                if normalize(ip) != nil && !prefixes.contains(prefix) { prefixes.append(prefix) }
            }
            p = i.ifa_next
        }
        freeifaddrs(list)
        let hosts = prefixes.flatMap { prefix in (1..<255).map { "\(prefix).\($0)" } }
        return await withTaskGroup(of: String?.self) { group -> [String] in
            var next = 0
            var found: [String] = []
            func add() {
                guard next < hosts.count else { return }
                let host = hosts[next]
                next += 1
                group.addTask {
                    let r = URLRequest(url: URL(string: "http://\(host):8130/ping")!, timeoutInterval: 2)
                    guard let (d, _) = try? await URLSession.shared.data(for: r),
                          String(decoding: d, as: UTF8.self).hasPrefix("ps4dm-ok") else { return nil }
                    return host
                }
            }
            for _ in 0..<48 { add() }
            for await result in group {
                if let result { found.append(result) }
                add()
            }
            return found.sorted()
        }
    }
}

/// Сообщения PS4DM и TorBox по-русски. Таблица португальский -> английский берётся с самой приставки.
enum Messages {
    private static let lock = NSLock()
    private static var table: [(String, String)] = {
        let saved = UserDefaults.standard.data(forKey: "errtr")
        return saved.map(parse) ?? []
    }()
    private static var fetched = false

    private static func parse(_ data: Data) -> [(String, String)] {
        let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[Any]] ?? []
        return rows.compactMap { row -> (String, String)? in
            guard row.count > 1, let en = row[0] as? String, let pt = row[1] as? String,
                  !en.isEmpty, !pt.isEmpty, en != pt else { return nil }
            return (pt, en)
        }.sorted { $0.0.count > $1.0.count }
    }

    static func refresh(_ ps4: PS4) async {
        lock.lock(); let done = fetched; lock.unlock()
        if done { return }
        guard let data = try? await ps4.data("/api/errtr") else { return }
        let rows = parse(data)
        if rows.isEmpty { return }
        lock.lock(); table = rows; fetched = true; lock.unlock()
        UserDefaults.standard.set(data, forKey: "errtr")
    }

    static func text(_ raw: String) -> String {
        if raw.isEmpty { return "" }
        if let why = torBoxReason(raw) { return why + "\n" + raw }
        lock.lock(); let rows = table; lock.unlock()
        var text = raw
        for (from, to) in rows { text = text.replacingOccurrences(of: from, with: to) }
        return errorRu(text)
    }
}
