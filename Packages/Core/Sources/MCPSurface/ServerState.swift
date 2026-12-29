import MCP

/// Resource subscriptions for the connection: which URIs `resources/subscribe` asked for. One server instance
/// serves one connection (stdio).
actor SubscriptionRegistry {
    private var uris: Set<String> = []

    func subscribe(_ uri: String) { uris.insert(uri) }
    func unsubscribe(_ uri: String) { uris.remove(uri) }
    func isSubscribed(_ uri: String) -> Bool { uris.contains(uri) }
    var all: Set<String> { uris }
}

/// Minimum log level set by `logging/setLevel`. The SDK's own filter sends every level until the client sets one;
/// ours starts at `info`, so the per-call debug messages stay off by default. Severity order is RFC 5424, as in the
/// MCP logging spec.
actor LogFilter {
    private var minimum: LogLevel

    init(minimum: LogLevel = .info) { self.minimum = minimum }

    func set(_ level: LogLevel) { minimum = level }
    var level: LogLevel { minimum }
    func allows(_ level: LogLevel) -> Bool { Self.severity(level) >= Self.severity(minimum) }

    static func severity(_ level: LogLevel) -> Int {
        switch level {
        case .debug: return 0
        case .info: return 1
        case .notice: return 2
        case .warning: return 3
        case .error: return 4
        case .critical: return 5
        case .alert: return 6
        case .emergency: return 7
        }
    }
}
