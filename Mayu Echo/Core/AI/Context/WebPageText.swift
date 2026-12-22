import Foundation

/// Fetches a web page the user mentioned and reduces it to readable text.
nonisolated enum WebPageText {
    enum FetchError: LocalizedError {
        case badStatus(Int)
        case unsupportedContent(String)
        case localAddress

        var errorDescription: String? {
            switch self {
            case .localAddress:
                return "it leads to an address on this Mac or its local network, which can't be opened."
            case .badStatus(let code):
                return "the page returned HTTP \(code)."
            case .unsupportedContent(let type):
                return "this isn't a text page (\(type))."
            }
        }
    }

    private static let maximumBytes = 2_000_000

    /// - Parameter publicOnly: For pages the model asks for. Refuses a page that's on this
    ///   Mac or its network, whether its name stands for a local address or it sends the
    ///   request on to one. Pages the user mentions themselves can be anywhere.
    @concurrent
    static func fetch(_ url: URL, publicOnly: Bool = false) async throws -> String {
        if publicOnly, await WebAccess.leadsToLocalAddress(url) {
            throw FetchError.localAddress
        }

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("text/html,text/plain,application/json;q=0.9,*/*;q=0.5", forHTTPHeaderField: "Accept")

        // Don't send cookies: pages should look the way they do to someone signed out.
        let session = URLSession(configuration: .ephemeral)
        // Cancel rather than finish: after stopping at `maximumBytes`, the task would otherwise
        // keep downloading the rest of a huge response that nobody reads.
        defer { session.invalidateAndCancel() }

        let (bytes, response) = try await session.bytes(for: request, delegate: publicOnly ? PublicRedirectsOnly() : nil)

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            // The only redirects left unfollowed are the ones that were refused.
            throw publicOnly && (300..<400).contains(http.statusCode)
                ? FetchError.localAddress
                : FetchError.badStatus(http.statusCode)
        }

        let type = response.mimeType?.lowercased() ?? "text/html"

        guard type.hasPrefix("text/") || type.contains("json") || type.contains("xml") else {
            throw FetchError.unsupportedContent(type)
        }

        var data = Data()

        for try await byte in bytes {
            data.append(byte)

            if data.count >= maximumBytes {
                break
            }
        }

        let text = decoded(data, encodingName: response.textEncodingName)
        return type.contains("html") ? plainText(fromHTML: text) : text
    }

    /// The page's text in the encoding its server named, or UTF-8 if it named none or the
    /// text isn't in it after all.
    private static func decoded(_ data: Data, encodingName: String?) -> String {
        if let encodingName {
            let encoding = CFStringConvertIANACharSetNameToEncoding(encodingName as CFString)

            if encoding != kCFStringEncodingInvalidId,
               let text = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))) {
                return text
            }
        }

        return String(decoding: data, as: UTF8.self)
    }

    /// A small HTML-to-text conversion. `NSAttributedString` can do this too, but it runs
    /// WebKit, needs the main thread, and loads the page's images and stylesheets.
    static func plainText(fromHTML html: String) -> String {
        var text = html

        func replace(_ pattern: String, with replacement: String) {
            text = text.replacingOccurrences(
                of: pattern,
                with: replacement,
                options: [.regularExpression, .caseInsensitive]
            )
        }

        replace("<!--[\\s\\S]*?-->", with: "")
        replace("<(script|style|noscript|svg|head|nav|footer|template)\\b[\\s\\S]*?</\\1\\s*>", with: " ")
        replace("<li\\b[^>]*>", with: "\n- ")
        replace("<(br|/p|/div|/h[1-6]|/tr|/section|/article|/pre|/ul|/ol|/table)\\b[^>]*>", with: "\n")
        replace("<[^>]+>", with: "")

        // "&amp;" must come last, or "&amp;lt;" would wrongly turn into "<".
        let entities = [
            ("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
            ("&#39;", "'"), ("&apos;", "'"), ("&mdash;", "—"), ("&ndash;", "–"),
            ("&hellip;", "…"), ("&amp;", "&")
        ]

        for (entity, character) in entities {
            text = text.replacingOccurrences(of: entity, with: character)
        }

        replace("[ \\t\\u00A0]+", with: " ")
        replace(" ?\\n ?", with: "\n")
        replace("\\n{3,}", with: "\n\n")

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Follows a page's redirects only to public addresses, so a page can't send the request on
/// to something on this Mac or its network.
private nonisolated final class PublicRedirectsOnly: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let url = request.url, WebAccess.problem(with: url) == nil, !WebAccess.resolvesToLocalAddress(url) else {
            completionHandler(nil)
            return
        }

        completionHandler(request)
    }
}
