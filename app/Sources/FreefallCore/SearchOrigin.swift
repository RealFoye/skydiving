import Foundation

/// Small grammar for public, anonymous search. URLComponents alone accepts
/// passwords, IP aliases and encoded separators that this flow must reject.
public enum SearchOrigin {
    static let engineHosts = ["baidu.com", "bing.com", "google.com", "google.cn", "sogou.com", "so.com", "duckduckgo.com", "yahoo.com", "yandex.com"]
    private static let reserved = ["localhost", "local", "test", "example", "invalid", "internal", "intranet", "corp",
                                   "lan", "private", "arpa", "home", "onion", "localdomain", "localtest.me", "nip.io",
                                   "xip.io", "sslip.io", "lvh.me", "example.org", "example.net", "example.com"]

    public static func publicHost(_ host: String) -> Bool {
        guard host.utf8.count <= 253, !host.isEmpty else { return false }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, let suffix = parts.last, suffix.count >= 2,
              suffix.utf8.allSatisfy({ (97...122).contains($0) }),
              !reserved.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return false }
        return parts.allSatisfy { part in
            guard (1...63).contains(part.utf8.count), !part.hasPrefix("-"), !part.hasSuffix("-"),
                  !part.hasPrefix("xn--") else { return false }
            return part.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }

    /// The user types (or explicitly imports from a browser) a page, never a
    /// tokenised URL, search-engine result, arbitrary service endpoint or IP.
    public static func page(_ raw: String) -> URL? {
        guard let address = clean(raw), let host = address.host,
              !engineHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
        let path = address.path
        guard path.utf8.count <= 160,
              path.split(separator: "/").allSatisfy({ $0.count <= 35 && !$0.contains("..") }),
              !path.searchMatches(#"password|passwd|sign[-_]?in|sign[-_]?out|login|logout|token|secret|credential|callback|session|oauth|admin|account|auth/|verify|reset|confirm|delete|remove|payment|purchase|submit|redirect|unsubscribe|download|upload|private|invite|[0-9a-f]{16}"#)
        else { return nil }
        return address
    }

    private static func clean(_ raw: String) -> URL? {
        guard raw.utf8.count <= 512, raw.lowercased().hasPrefix("https://"),
              raw.utf8.allSatisfy({ (33...126).contains($0) }),
              !raw.contains(where: { "\\%@?#".contains($0) }),
              let components = URLComponents(string: raw), components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              let host = components.host?.lowercased(), publicHost(host),
              components.port == nil || components.port == 443 else { return nil }
        let authority = raw.dropFirst(8).prefix { $0 != "/" }.lowercased()
        guard authority == host || authority == host + ":443" else { return nil }
        let path = components.percentEncodedPath
        guard path.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                  || [45, 46, 47, 95, 126].contains($0) }), !path.contains("//"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return URL(string: "https://" + host + (path.isEmpty ? "/" : path))
    }

    /// Resolve only same-origin static search forms. No response can change
    /// the chosen host, add parameters or supply a next navigation.
    static func form(_ raw: String, from page: URL, name: String) -> SearchForm? {
        guard !raw.isEmpty, raw.utf8.count <= 230, !raw.hasPrefix("//"), !raw.contains("\\"),
              !raw.contains("%"), !raw.contains("?"), !raw.contains("#"), !raw.contains("@"),
              !raw.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              let url = URL(string: raw, relativeTo: page)?.absoluteURL, let endpoint = clean(url.absoluteString),
              endpoint.host == page.host,
              endpoint.path.searchMatches(#"^/(?:[a-z0-9_-]{1,28}/){0,4}(?:search|site[-_]?search|search[-_]?result[s]?|query|s|so|find|search[-_]?list)(?:\.(?:s?html?|asp[x]?|jsp|php|do|action))?/?$"#),
              !endpoint.path.searchMatches(#"redirect|account|login|logout|delete|token|admin|submit|payment|upload|download"#),
              ["q", "query", "wd", "kw", "keyword", "keywords", "key", "search", "searchword", "word", "keys", "searchkey"].contains(name.lowercased()) else { return nil }
        return SearchForm(endpoint: endpoint, field: name)
    }

    /// RFC 3986 unreserved bytes only. A literal '&', '+' or '=' in a term
    /// remains part of that term, never an additional form field.
    static func query(_ term: String, form: SearchForm) -> URL? {
        guard SearchPlan.validTerm(term) else { return nil }
        let encoded = term.utf8.map { byte -> String in
            if (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                || [45, 46, 95, 126].contains(byte) { return String(UnicodeScalar(byte)) }
            return String(format: "%%%02X", byte)
        }.joined()
        return URL(string: form.endpoint.absoluteString + "?" + form.field + "=" + encoded)
    }

    /// Used on DNS answers before sending. Reject all non-global IPv4 space,
    /// IPv6 special-use, documentation, transition and local ranges.
    public static func publicIP(_ bytes: [UInt8]) -> Bool {
        switch bytes.count {
        case 4:
            let a = bytes[0], b = bytes[1], c = bytes[2]
            if [0, 10, 127].contains(a) || a >= 224 { return false }
            if a == 100 && (64...127).contains(b) || a == 169 && b == 254 || a == 172 && (16...31).contains(b) { return false }
            if a == 192 && (b == 168 || b == 0 || (b == 88 && c == 99)) { return false }
            if a == 192 && [(31, 196), (52, 193), (175, 48)].contains(where: { $0.0 == Int(b) && $0.1 == Int(c) }) { return false }
            if a == 198 && ((18...19).contains(b) || (b == 51 && c == 100)) { return false }
            if a == 203 && b == 0 && c == 113 { return false }
            return true
        case 16:
            guard (0x20...0x3f).contains(bytes[0]) else { return false }
            if bytes[0] == 0x3f && bytes[1] == 0xff { return false }
            if bytes[0] == 0x20 && bytes[1] == 2 { return false }
            if bytes[0] == 0x20 && bytes[1] == 1 &&
                (bytes[2] <= 1 || (bytes[2] == 0x0d && bytes[3] == 0xb8)) { return false }
            return true
        default: return false
        }
    }
}

public struct SearchForm: Equatable, Sendable {
    public let endpoint: URL
    public let field: String
}
