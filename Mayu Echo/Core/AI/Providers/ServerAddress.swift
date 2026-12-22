import Foundation

/// Makes sense of a server's address as people type or paste it: with no scheme, or copied
/// from an example with the whole endpoint on the end.
nonisolated enum ServerAddress {
    /// The base URL meant by `text`. An address that has a scheme and no endpoint is
    /// returned as it was, without spaces around it or slashes after it.
    ///
    /// A lone word stays as it is, which isn't an address yet: it's most likely the start of
    /// one, and nothing should be sent to it, least of all a key.
    static func baseURL(from text: String) -> String {
        var address = trimmed(text)

        guard !address.isEmpty else {
            return ""
        }

        if address.range(of: "^[A-Za-z][A-Za-z0-9+.-]*://", options: .regularExpression) == nil {
            let url = URL(string: "http://" + address)
            let host = url?.host() ?? ""

            guard host.contains(".") || host.contains(":") || host.lowercased() == "localhost" || url?.port != nil else {
                return address
            }

            address = (isNearby(host) ? "http://" : "https://") + address
        }

        // Most examples show the whole address requests go to.
        for endpoint in ["/chat/completions", "/completions", "/responses", "/messages", "/models"]
        where address.lowercased().hasSuffix(endpoint) {
            address = trimmed(String(address.dropLast(endpoint.count)))
            break
        }

        return address
    }

    /// Where the API is likely to be when it isn't at `baseURL` itself: under `/v1`, for an
    /// address that's only a host. Nil for one that already has a path.
    static func versionedURL(for baseURL: String) -> String? {
        guard let url = URL(string: baseURL), url.host() != nil, ["", "/"].contains(url.path()) else {
            return nil
        }

        return trimmed(baseURL) + "/v1"
    }

    /// Whether a host is this Mac or on the local network, where servers rarely have the
    /// certificate https needs.
    static func isNearby(_ host: String) -> Bool {
        let host = host.lowercased()

        if ["localhost", "0.0.0.0", "::1", "[::1]"].contains(host) || host.hasSuffix(".localhost") || host.hasSuffix(".local") {
            return true
        }

        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }

        guard parts.count == 4, let first = parts[0], let second = parts[1], parts[2] != nil, parts[3] != nil else {
            // A name with no dots, such as a Mac's or a router's, only means something here.
            return !host.isEmpty && !host.contains(".") && !host.contains(":")
        }

        return first == 127 || first == 10
            || (first == 192 && second == 168)
            || (first == 172 && (16...31).contains(second))
            // Tailscale and similar private networks.
            || (first == 100 && (64...127).contains(second))
    }

    private static func trimmed(_ text: String) -> String {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        while text.hasSuffix("/") {
            text.removeLast()
        }

        return text
    }
}
