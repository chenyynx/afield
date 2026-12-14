import Foundation

nonisolated struct HTTPReadRetryPolicy {
    var maximumRetries = 2

    func delay(from header: String?, now: Date = Date()) -> TimeInterval? {
        guard let header else { return nil }
        if let seconds = TimeInterval(header) { return max(0, seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: header).map { max(0, $0.timeIntervalSince(now)) }
    }

    func permitsRetry(_ error: Error) -> Bool {
        if let error = error as? URLError {
            return [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed,
                    .cannotFindHost, .notConnectedToInternet].contains(error.code)
        }
        if let status = (error as? HTTPError)?.statusCode {
            return [408, 425, 429, 500, 502, 503, 504].contains(status)
        }
        return false
    }
}

enum V2MobileNetworking {
    /// Interactive JSON answers the UI is waiting on: 30s for a silent socket,
    /// 90s total. Anything slower is treated as a failed read.
    static let interactiveRequestTimeout: TimeInterval = 30
    static let interactiveResourceTimeout: TimeInterval = 90
    /// Bytes large by construction (attachment uploads/downloads, the inline
    /// attachment creation POST) get their own session. A single 25 MiB
    /// attachment needs ~2.3 Mbps just to fit the interactive 90s budget, and
    /// one creation request can carry nine of them; the total budget has to
    /// cover a slow link. The idle-request timeout stays interactive so a dead
    /// connection still fails fast; only the total resource ceiling grows.
    static let transferRequestTimeout: TimeInterval = interactiveRequestTimeout
    static let requiredTransferResourceTimeout: TimeInterval = 900

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = interactiveRequestTimeout
        config.timeoutIntervalForResource = interactiveResourceTimeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        // Cellular and Low Data Mode still support explicit reads/writes. The repository
        // exposes path cost so future views can defer optional media prefetching.
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        return config
    }

    /// Same policy as `configuration()` except the resource ceiling: large
    /// bodies must not be killed mid-transfer on a slow link, and a killed
    /// download would be retried from byte zero on the interactive policy.
    static func transferConfiguration() -> URLSessionConfiguration {
        let config = configuration()
        config.timeoutIntervalForRequest = transferRequestTimeout
        config.timeoutIntervalForResource = requiredTransferResourceTimeout
        return config
    }
}
