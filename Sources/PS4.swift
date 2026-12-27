import Foundation

struct PS4Error: LocalizedError { let errorDescription: String? }

struct PS4 {
    var address: String
    var code: String

    /// Только адреса домашней сети: код с ТВ и cookies идут без шифрования.
    static func normalize(_ text: String) -> String? {
        var s = text.trimmingCharacters(in: .whitespaces).lowercased()
        if s.hasPrefix("http://") { s.removeFirst(7) }
        while s.hasSuffix("/") { s.removeLast() }
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, let port = parts.count == 2 ? UInt16(parts[1]) : 8130, port > 0 else { return nil }
        let n = parts[0].split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard n.count == 4 else { return nil }
        let local = n[0] == 10 || n[0] == 127 || (n[0] == 192 && n[1] == 168)
            || (n[0] == 172 && (16...31).contains(n[1])) || (n[0] == 169 && n[1] == 254)
        return local ? "\(parts[0]):\(port)" : nil
    }

    @discardableResult
    func call(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> [String: Any] {
        guard let host = Self.normalize(address), let url = URL(string: "http://\(host)\(path)") else {
            throw PS4Error(errorDescription: "Неверный адрес PS4")
        }
        var r = URLRequest(url: url, timeoutInterval: 15)
        r.httpMethod = method
        r.setValue("Basic " + Data(":\(code)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        if let body {
            r.httpBody = try JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: r)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw PS4Error(errorDescription: "Неверный код с телевизора") }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if status >= 400 || json?["ok"] as? Bool == false {
            throw PS4Error(errorDescription: json?["error"] as? String ?? "HTTP \(status)")
        }
        guard let json else { throw PS4Error(errorDescription: "Это не PS4DM") }
        return json
    }

    /// Перебор подсети Wi-Fi: PS4DM отвечает на /ping без кода.
    static func find() async -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var prefix: String?
        var p = list
        while let i = p?.pointee {
            if String(cString: i.ifa_name) == "en0", let a = i.ifa_addr, a.pointee.sa_family == UInt8(AF_INET) {
                var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(a, socklen_t(a.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST)
                prefix = String(cString: buf).split(separator: ".").prefix(3).joined(separator: ".")
            }
            p = i.ifa_next
        }
        guard let prefix else { return nil }
        return await withTaskGroup(of: String?.self) { group -> String? in
            for h in 1..<255 {
                group.addTask {
                    let host = "\(prefix).\(h)"
                    let r = URLRequest(url: URL(string: "http://\(host):8130/ping")!, timeoutInterval: 2)
                    guard let (d, _) = try? await URLSession.shared.data(for: r),
                          String(decoding: d, as: UTF8.self).hasPrefix("ps4dm-ok") else { return nil }
                    return host
                }
            }
            for await found in group where found != nil { group.cancelAll(); return found }
            return nil
        }
    }
}
