import Foundation

/// Разбор списков Adblock Plus / uBlock / hosts (перенос FilterEngine.java) в правила WebKit.
/// Неподдерживаемый синтаксис пропускается: одно непонятное WebKit правило ломает весь список.
struct Filters {
    var block: [[String: Any]] = []
    var allow: [[String: Any]] = []
    var important: [[String: Any]] = []
    var blockHosts: Set<String> = []
    var allowHosts: Set<String> = []
    var genericSelectors: [String] = []
    var genericExceptions: Set<String> = []
    var domainSelectors: [String: [String]] = [:]
    var domainExceptions: [String: Set<String>] = [:]
    var noCosmetic: Set<String> = []
    var noGeneric: Set<String> = []

    var ruleCount: Int {
        block.count + important.count + allow.count + genericSelectors.count + domainSelectors.values.reduce(0) { $0 + $1.count }
    }

    mutating func add(_ text: String) {
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { addLine(line) }
        }
    }

    private static func stripWww(_ h: String) -> String {
        var s = h.trimmingCharacters(in: .whitespaces)
        if s.hasSuffix(".") { s.removeLast() }
        return s.hasPrefix("www.") ? String(s.dropFirst(4)) : s
    }

    private static func isHost(_ h: String) -> Bool {
        !h.isEmpty && h.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") }
    }

    private static func hostRegex(_ h: String) -> String {
        "^[^:]+:(//)?([^/:]*\\.)?" + h.replacingOccurrences(of: ".", with: "\\.") + "[/:]"
    }

    private mutating func addHost(_ host: String, exception: Bool) {
        let h = Self.stripWww(host.lowercased())
        guard Self.isHost(h), h.contains(".") else { return }
        if exception {
            allowHosts.insert(h)
            allow.append(["trigger": ["url-filter": Self.hostRegex(h)], "action": ["type": "ignore-previous-rules"]])
        } else if blockHosts.insert(h).inserted {
            block.append(["trigger": ["url-filter": Self.hostRegex(h), "load-type": ["third-party"]], "action": ["type": "block"]])
        }
    }

    private mutating func addLine(_ line: String) {
        if line.hasPrefix("!") || line.hasPrefix("[") { return }
        if line.hasPrefix("#") && !line.hasPrefix("##") && !line.hasPrefix("#@#") { return }
        // файл hosts
        let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
        if words.count >= 2 && ["0.0.0.0", "127.0.0.1", "::", "::1", "0"].contains(words[0]) {
            if !["localhost", "0.0.0.0", "broadcasthost", "local"].contains(words[1]) && !words[1].hasSuffix(".localdomain") {
                addHost(words[1], exception: false)
            }
            return
        }
        // скрытие элементов
        if line.contains("#") {
            if let r = line.range(of: "#@#") { addCosmetic(String(line[..<r.lowerBound]), String(line[r.upperBound...]), exception: true); return }
            if let r = line.range(of: "##") { addCosmetic(String(line[..<r.lowerBound]), String(line[r.upperBound...]), exception: false); return }
            if ["#?#", "#$#", "#%#", "#@$#", "#@%#", "#@?#"].contains(where: { line.contains($0) }) { return }
        }
        if line.contains("$$") || line.contains("$@$") { return }
        if matches(line, "^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$") {
            addHost(line, exception: false)
            return
        }
        addNetwork(line)
    }

    private mutating func addCosmetic(_ domains: String, _ text: String, exception: Bool) {
        let selector = text.trimmingCharacters(in: .whitespaces)
        if selector.isEmpty || selector.hasPrefix("+js(") || selector.hasPrefix("^") || selector.hasPrefix("%") { return }
        let procedural = [":-abp-", ":has-text(", ":contains(", ":xpath(", ":upward(", ":remove(", ":style(", ":matches-",
                          ":min-text-length(", ":watch-attr(", ":others(", ":remove-attr(", ":remove-class(",
                          ":nth-ancestor(", ":if(", ":if-not(", ":properties(", "{"]
        if procedural.contains(where: { selector.contains($0) }) { return }
        var include: [String] = [], exclude: [String] = []
        for part in domains.split(separator: ",") {
            let d = part.trimmingCharacters(in: .whitespaces).lowercased()
            if d.isEmpty { continue }
            if d.contains("*") || d.contains("/") { return }
            if d.hasPrefix("~") { exclude.append(Self.stripWww(String(d.dropFirst()))) }
            else { include.append(Self.stripWww(d)) }
        }
        if exception {
            if include.isEmpty { genericExceptions.insert(selector) }
            for d in include { domainExceptions[d, default: []].insert(selector) }
        } else if include.isEmpty {
            genericSelectors.append(selector)
            for d in exclude { domainExceptions[d, default: []].insert(selector) }
        } else {
            for d in include { domainSelectors[d, default: []].append(selector) }
        }
    }

    private mutating func addNetwork(_ source: String) {
        var line = source
        let exception = line.hasPrefix("@@")
        if exception { line.removeFirst(2) }
        var pattern = line
        var options: [String] = []
        if let dollar = line.lastIndex(of: "$") {
            let o = String(line[line.index(after: dollar)...])
            if matches(o, "^[a-z~0-9][a-z0-9_\\-~=,|.*:/]*$") {
                options = o.lowercased().split(separator: ",").map(String.init)
                pattern = String(line[..<dollar])
            }
        }
        pattern = pattern.lowercased()
        // ||host^ без опций
        if options.isEmpty && pattern.hasPrefix("||") && (pattern.hasSuffix("^") || pattern.hasSuffix("^|")) {
            let host = pattern.dropFirst(2).prefix { $0 != "^" }
            if Self.isHost(String(host)) && pattern.dropFirst(2 + host.count).allSatisfy({ $0 == "^" || $0 == "|" }) {
                addHost(String(host), exception: exception)
                return
            }
        }

        var trigger: [String: Any] = [:]
        var types: Set<String> = [], excluded: Set<String> = []
        var important = false, document = false, elemhide = false, generichide = false
        var ifDomain: [String] = [], unlessDomain: [String] = []
        let typeNames = ["script": "script", "image": "image", "stylesheet": "style-sheet", "css": "style-sheet",
                         "font": "font", "media": "media"]
        for option in options {
            let negated = option.hasPrefix("~")
            let body = negated ? String(option.dropFirst()) : option
            let pair = body.split(separator: "=", maxSplits: 1).map(String.init)
            let name = pair.first ?? ""
            if let type = typeNames[name] {
                if negated { excluded.insert(type) } else { types.insert(type) }
                continue
            }
            switch name {
            case "third-party", "3p", "strict3p": trigger["load-type"] = [negated ? "first-party" : "third-party"]
            case "first-party", "1p", "strict1p": trigger["load-type"] = [negated ? "third-party" : "first-party"]
            case "domain", "from":
                guard pair.count == 2 else { return }
                for d in pair[1].split(separator: "|").map(String.init) {
                    let host = Self.stripWww(d.hasPrefix("~") ? String(d.dropFirst()) : d)
                    if !Self.isHost(host) { return }
                    if d.hasPrefix("~") { unlessDomain.append("*" + host) } else { ifDomain.append("*" + host) }
                }
            case "popup": if !negated { types.insert("popup") }
            case "document", "doc": if !negated { document = true; types.insert("document") }
            case "important": important = true
            case "elemhide", "ehide": elemhide = true
            case "generichide", "ghide": generichide = true
            case "xmlhttprequest", "xhr", "subdocument", "frame", "object", "object-subrequest", "ping", "beacon",
                 "websocket", "other", "webrtc", "all", "match-case", "redirect", "empty", "mp4":
                break
            default: return
            }
        }

        // исключения уровня страницы
        if exception && (document || elemhide || generichide) {
            guard pattern.hasPrefix("||") else { return }
            let host = Self.stripWww(String(pattern.dropFirst(2).prefix { $0 != "^" && $0 != "/" }))
            guard Self.isHost(host) else { return }
            if elemhide { noCosmetic.insert(host) }
            if generichide { noGeneric.insert(host) }
            if document {
                noCosmetic.insert(host)
                allow.append(["trigger": ["url-filter": ".*", "if-domain": ["*" + host]], "action": ["type": "ignore-previous-rules"]])
            }
            return
        }

        guard let filter = Self.regex(pattern) else { return }
        if filter == ".*" && ifDomain.isEmpty && !types.contains("popup") && !exception { return }
        trigger["url-filter"] = filter
        let all: Set<String> = ["script", "image", "style-sheet", "font", "media", "raw", "svg-document", "popup"]
        if types.isEmpty { types = all.subtracting(excluded) }
        trigger["resource-type"] = types.sorted()
        if !ifDomain.isEmpty { trigger["if-domain"] = ifDomain }
        else if !unlessDomain.isEmpty { trigger["unless-domain"] = unlessDomain }
        let rule: [String: Any] = ["trigger": trigger, "action": ["type": exception ? "ignore-previous-rules" : "block"]]
        if exception { allow.append(rule) }
        else if important { self.important.append(rule) }
        else { block.append(rule) }
    }

    /// Шаблон ABP в ограниченный синтаксис регулярных выражений WebKit (без | и {}).
    static func regex(_ source: String) -> String? {
        var p = Substring(source)
        if p.isEmpty || p == "*" { return ".*" }
        if p.count > 2 && p.hasPrefix("/") && p.hasSuffix("/") { return nil }
        var out = ""
        var end = false
        if p.hasPrefix("||") { out = "^[^:]+:(//)?([^/:]*\\.)?"; p = p.dropFirst(2) }
        else if p.hasPrefix("|") { out = "^"; p = p.dropFirst() }
        if p.hasSuffix("|") { end = true; p = p.dropLast() }
        while out.isEmpty && p.hasPrefix("*") { p = p.dropFirst() }
        while !end && p.hasSuffix("*") { p = p.dropLast() }
        if p.isEmpty { return nil }
        let chars = Array(p)
        for (i, c) in chars.enumerated() {
            if !c.isASCII || c.isWhitespace || c == "{" || c == "}" || c == "|" { return nil }
            switch c {
            case "*": out += ".*"
            case "^":
                if i == chars.count - 1 { out += "([^a-zA-Z0-9_.%-].*)?"; end = true }
                else { out += "[^a-zA-Z0-9_.%-]" }
            case ".", "?", "+", "(", ")", "[", "]", "\\", "$": out += "\\" + String(c)
            default: out.append(c)
            }
        }
        return end ? out + "$" : out
    }

    static func chain(_ host: String) -> [String] {
        let parts = host.split(separator: ".")
        return parts.indices.map { parts[$0...].joined(separator: ".") }
    }

    func isAdHost(_ url: String) -> Bool {
        let hosts = Self.chain(cleanHost(url))
        return hosts.contains { blockHosts.contains($0) } && !hosts.contains { allowHosts.contains($0) }
    }

    /// CSS, скрывающий рекламные блоки. Порции по 100: неверный селектор отбрасывает только свою.
    func css(for host: String) -> String {
        let hosts = Self.chain(host)
        if host.isEmpty || hosts.contains(where: { noCosmetic.contains($0) }) { return "" }
        var exceptions = genericExceptions
        var specific: [String] = []
        for h in hosts {
            exceptions.formUnion(domainExceptions[h] ?? [])
            specific += domainSelectors[h] ?? []
        }
        var out = ""
        if !hosts.contains(where: { noGeneric.contains($0) }) {
            let generic = genericSelectors.filter { !exceptions.contains($0) }
            for start in stride(from: 0, to: generic.count, by: 100) {
                out += generic[start..<min(start + 100, generic.count)].joined(separator: ",") + "{display:none!important}\n"
            }
        }
        for s in specific where !exceptions.contains(s) { out += s + "{display:none!important}\n" }
        return out
    }
}
