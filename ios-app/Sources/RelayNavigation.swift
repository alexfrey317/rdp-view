import Foundation

// Chrome may report a title change, or echo a link the phone already followed.
// Neither should reload the phone's page, including after a local login redirect.
struct RelayNavigation {
    private(set) var desktop: URL?
    private var pending = [URL]()
    private var shared = Set<URL>()

    mutating func received(_ url: URL) -> Bool {
        guard desktop != url else { return false }
        desktop = url
        shared.insert(url)
        if let index = pending.lastIndex(of: url) {
            pending.removeFirst(index + 1)
            return false
        }
        pending.removeAll()
        return true
    }

    mutating func send(_ url: URL, history: Bool = false) -> Bool {
        guard !Self.workspaceApp(url), Self.shareable(url), !history || shared.contains(url),
              url != (pending.last ?? desktop) else { return false }
        // A round trip can finish between two desktop polls. In that case
        // there will be no echo to retire earlier intermediate destinations.
        if url == desktop { pending.removeAll() }
        else { pending.append(url) }
        shared.insert(url)
        return true
    }

    static func workspaceApp(_ url: URL) -> Bool {
        guard let port = url.port, [3190, 3191, 3200].contains(port),
              let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[].")) else { return false }
        return host == "localhost" || host == "::1" || host == "loopback" ||
            (host.hasPrefix("127.") && host.allSatisfy { $0.isNumber || $0 == "." })
    }

    static func shareable(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        let privateKeys = ["code", "access_token", "id_token", "refresh_token", "token", "samlresponse", "password"]
        // Match the helper's handling of callback URLs inside a query or hash route.
        for field in [parts.percentEncodedQuery, parts.percentEncodedFragment].compactMap({ $0 }) {
            let query = field.replacingOccurrences(of: "?", with: "&")
            guard let items = URLComponents(string: "?" + query)?.queryItems,
                  !items.contains(where: { privateKeys.contains($0.name.lowercased()) }) else { return false }
        }
        return true
    }

    mutating func disconnected() {
        pending.removeAll()
    }

    static func address(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let host = text.prefix { !"/?#".contains($0) }
        let spaced = text.contains(where: \.isWhitespace)
        if text.contains("://") || (!spaced && (host.contains(".") || host.hasPrefix("localhost"))) {
            guard var parts = URLComponents(string: text.contains("://") ? text : "https://" + text) else { return nil }
            if parts.path.isEmpty { parts.path = "/" }
            guard let url = parts.url, shareable(url) else { return nil }
            return url
        }
        if !spaced && host.contains(":") { return nil }
        guard let query = text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        return URL(string: "https://www.google.com/search?q=" + query)
    }
}
