import Foundation
import Network
import OSLog

/// Network failures that are worth trying again: the connection dropped, timed out, or
/// couldn't be made. A long silence while a model thinks can be enough for a router or VPN
/// to close the connection, and the next try usually works.
nonisolated enum NetworkRetry {
    // A failure that might pass doesn't end the work at once: it's tried again, waiting
    // longer each time, for as long as `patience`. Then the work stops where it is, with
    // everything it did kept, and Continue carries on from there.

    /// Failures that mean there's no internet at all, even if the Mac thinks it's connected,
    /// like a name that can't be looked up.
    static func isOffline(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else {
            return false
        }

        return [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .dataNotAllowed]
            .contains(code)
    }

    /// The server itself can't be reached: it isn't running, the address is wrong, or its
    /// certificate is. With the Mac online, trying for ever doesn't help.
    static func isUnreachableServer(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else {
            return false
        }

        return [.cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed].contains(code)
    }

    /// How long work keeps trying when nothing gets through, before it stops. Long enough for
    /// a rate limit to reset, a server to restart, or Wi-Fi to come back, so a blip doesn't
    /// throw away a long task. Past that, it stops with everything it did kept, and carries
    /// on from there when the user says to.
    static let patience: TimeInterval = 300

    /// How many times a reply that ends unfinished is asked for before that's reported.
    static let maximumCutOffAttempts = 3

    /// What to report instead of trying again, or nil to keep trying.
    ///
    /// - Parameter stalledFor: How long nothing has got through: failed attempts and the
    ///   waits between them. Time a reply spent arriving before it dropped doesn't count.
    /// - Parameter attempts: How many times it has been tried.
    static func failure(
        for error: Error,
        stalledFor: TimeInterval,
        isOnline: Bool,
        attempts: Int = 1
    ) -> LLMEngineError? {
        if case LLMEngineError.replyCutOff(let message) = error, attempts >= maximumCutOffAttempts {
            return .apiError(message)
        }

        guard stalledFor >= patience else {
            return nil
        }

        let minutes = Int((patience / 60).rounded())
        let tried = "after trying for \(minutes) minutes"
        let resume = "Nothing done so far is lost."

        if case LLMEngineError.serverBusy(let message) = error {
            return .stalled("The server kept refusing \(tried): \(brief(message)) \(resume)")
        }

        guard isOnline else {
            return .stalled("There’s been no internet connection for \(minutes) minutes, so the work stopped here. \(resume)")
        }

        guard isUnreachableServer(error) else {
            return .stalled("The connection kept dropping, so the work stopped \(tried). \(resume)")
        }

        let url = (error as? URLError)?.failingURL
        let host = url?.host().map { $0 + (url?.port.map { ":\($0)" } ?? "") } ?? "the server"

        return .stalled((error as? URLError)?.code == .secureConnectionFailed
            ? "Couldn’t make a secure connection to \(host) \(tried). Check the address, and whether it should start with http:// instead of https://. \(resume)"
            : "Couldn’t reach \(host) \(tried). Check that the server is running and the address is right. \(resume)")
    }

    /// A server's message, short enough for a notice, ending in a full stop.
    static func brief(_ message: String) -> String {
        let line = message.split(whereSeparator: \.isNewline).first.map(String.init) ?? message
        let short = line.count > 140 ? String(line.prefix(140)).trimmingCharacters(in: .whitespaces) + "…" : line
        return short.hasSuffix(".") || short.hasSuffix("…") || short.hasSuffix("!") || short.hasSuffix("?") ? short : short + "."
    }

    /// What's shown while it tries again, by what went wrong.
    static func reason(for error: Error, isOnline: Bool) -> String {
        if !isOnline {
            return "No internet connection."
        }

        if case LLMEngineError.serverBusy(let message) = error {
            return "The server said: \(brief(message))"
        }

        if case LLMEngineError.replyCutOff = error {
            return "The reply stopped partway through."
        }

        return isUnreachableServer(error) ? "Couldn’t reach the server." : "The connection dropped."
    }

    static func isTransient(_ error: Error) -> Bool {
        switch error {
        case LLMEngineError.serverBusy, LLMEngineError.replyCutOff: return true
        default: break
        }

        guard let code = (error as? URLError)?.code else {
            return false
        }

        return [
            .networkConnectionLost, .timedOut, .cannotConnectToHost, .notConnectedToInternet,
            .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed, .cannotLoadFromNetwork
        ].contains(code)
    }

    /// Requests bigger than this can keep a model quiet long enough for the server to close
    /// the connection. Trying the same request again usually fails the same way.
    static let largeRequestTokens = 60_000

    /// The budget for the next try after a large request dropped: a good deal smaller, so
    /// older results are shortened or left out. Nil for a small request, which is tried again
    /// as it was.
    static func reducedBudget(afterSending tokens: Int) -> Int? {
        guard tokens > largeRequestTokens else {
            return nil
        }

        return max(largeRequestTokens / 2, tokens * 6 / 10)
    }

    /// An attempt that ran this long before it dropped was most likely still thinking. Trying
    /// again with as much thinking would probably drop the same way.
    static let longAttempt: TimeInterval = 90

    /// The Intelligence for the next try after an attempt dropped: a level less after a long
    /// one, so the model answers sooner. Nil to try again as it was.
    static func reducedIntelligence(
        _ intelligence: LLMGenerationOptions.Intelligence,
        afterAttemptOf duration: TimeInterval
    ) -> LLMGenerationOptions.Intelligence? {
        guard duration >= longAttempt else {
            return nil
        }

        switch intelligence {
        case .low: return nil
        case .medium: return .low
        case .high: return .medium
        case .max: return .high
        }
    }

    /// Longer each time, up to half a minute, then a minute once it has failed for a while,
    /// so a network that's coming back has time to.
    static func delay(beforeRetry retry: Int) -> TimeInterval {
        retry > 10 ? 60 : [2, 4, 8, 15, 30][min(max(retry, 1), 5) - 1]
    }
}

/// Whether the Mac is online. When it isn't, work that lost its connection waits for the
/// network to come back, for as long as `NetworkRetry.patience`, instead of failing at once.
nonisolated final class NetworkWatcher: @unchecked Sendable {
    static let shared = NetworkWatcher()

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    // Until the first update, it's assumed to be online, so nothing waits for no reason.
    private var online = true
    /// Set by tests, which can't turn the network off.
    private var forced: Bool?

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            self?.lock.withLock { self?.online = path.status == .satisfied }
        }
        monitor.start(queue: DispatchQueue(label: "com.piggylabs.Mayu-Echo.network", qos: .utility))
    }

    var isOnline: Bool {
        lock.withLock { forced ?? online }
    }

    /// Makes the app act as if it were online or offline, for tests. Nil goes back to the
    /// real network.
    func force(online value: Bool?) {
        lock.withLock { forced = value }
    }

    /// Returns once the Mac is online again, after a moment for names to resolve. Throws if
    /// the work is stopped first.
    ///
    /// - Parameter timeout: How long to wait at most.
    /// - Returns: False if it was still offline when the time ran out.
    @discardableResult
    func waitUntilOnline(timeout: TimeInterval = .infinity) async throws -> Bool {
        let start = Date()

        while !isOnline {
            guard Date().timeIntervalSince(start) < timeout else {
                return false
            }

            try await Task.sleep(for: .seconds(1))
        }

        try await Task.sleep(for: .seconds(2))
        return true
    }
}

/// Keeps the connection to a model's server from going quiet while a reply is on its way.
///
/// Something between the Mac and the server (a router, a VPN, or the server's front end) was
/// closing connections that had carried nothing for about 20 seconds: every reply sharing the
/// connection dropped at the same moment, however long each had run. A model thinking hard
/// before it answers is silent for longer than that, which is why a long chat kept dropping
/// while a new one with a short question worked. A tiny request on the same connection every
/// few seconds keeps it busy.
nonisolated final class ConnectionKeepAlive: @unchecked Sendable {
    static let shared = ConnectionKeepAlive()
    /// Well under the 20 seconds after which quiet connections were closed.
    static let interval: TimeInterval = 8

    private let lock = NSLock()
    /// Replies on their way to each server, and the task that keeps its connection busy.
    private var servers: [String: (replies: Int, task: Task<Void, Never>)] = [:]

    /// Starts keeping the connection to `url`'s server busy. Returns what to pass to `end`,
    /// or nil for servers that don't need it, like ones on this Mac.
    func begin(_ url: URL) -> String? {
        guard url.scheme == "https", let host = url.host()?.lowercased(),
              host != "localhost", !host.hasSuffix(".localhost") else {
            return nil
        }

        let origin = "https://\(host)\(url.port.map { ":\($0)" } ?? "")"

        lock.withLock {
            if let server = servers[origin] {
                servers[origin] = (server.replies + 1, server.task)
            } else {
                servers[origin] = (1, Task.detached(priority: .utility) { await Self.keepBusy(origin) })
            }
        }

        return origin
    }

    func end(_ origin: String) {
        lock.withLock {
            guard let server = servers[origin] else {
                return
            }

            if server.replies <= 1 {
                server.task.cancel()
                servers[origin] = nil
            } else {
                servers[origin] = (server.replies - 1, server.task)
            }
        }
    }

    /// Whether the connection to this server is being kept busy, for tests.
    func isKeepingBusy(_ origin: String) -> Bool {
        lock.withLock { servers[origin] != nil }
    }

    /// Asks for the headers of the server's front page, which carries no key and changes
    /// nothing. The app's requests to the same server share one connection, so this keeps it
    /// from going quiet.
    private static func keepBusy(_ origin: String) async {
        guard let url = URL(string: origin + "/") else {
            return
        }

        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(interval))

            guard !Task.isCancelled else {
                return
            }

            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
            request.httpMethod = "HEAD"
            _ = try? await URLSession.shared.data(for: request)
        }
    }
}

/// Notes each dropped connection in the system log, so the cause can be found later:
/// `log show --predicate 'subsystem == "com.piggylabs.Mayu-Echo"'`. A drop that always
/// follows the same silence points to something closing quiet connections.
nonisolated enum NetworkLog {
    private static let logger = Logger(subsystem: "com.piggylabs.Mayu-Echo", category: "network")

    static func dropped(
        _ error: Error,
        in place: String,
        attempt: Int,
        after duration: TimeInterval,
        silence: TimeInterval?
    ) {
        let code = (error as? URLError)?.code.rawValue ?? (error as NSError).code
        let quiet = silence.map { "\(Int($0))s" } ?? "the whole time"

        logger.error("\(place, privacy: .public): connection dropped, code \(code, privacy: .public), attempt \(attempt, privacy: .public), after \(Int(duration), privacy: .public)s, nothing received for \(quiet, privacy: .public)")
    }

    /// A Google search that a model turned down, and why.
    static func searchFailed(model: String, status: Int, message: String) {
        logger.error("search with \(model, privacy: .public) failed, HTTP \(status, privacy: .public): \(message, privacy: .public)")
    }
}
