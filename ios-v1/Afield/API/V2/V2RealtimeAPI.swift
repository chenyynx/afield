import Foundation
import Synchronization

nonisolated protocol V2RealtimeAPIProtocol {
    func ticket(clientId: String, scope: V2RealtimeScope) async throws -> V2WebSocketTicket
    func recover(sessionId: V2SessionID, after cursor: String) async throws -> V2EventRecoveryResponse
    func sessionEvents(sessionId: V2SessionID, ticket: String) throws -> AsyncThrowingStream<V2SessionEvent, Error>
    func dashboardSnapshots(ticket: String) throws -> AsyncThrowingStream<V2DashboardSnapshot, Error>
    func wikiChanges(
        connectorId: String,
        root: String,
        ticket: String
    ) throws -> AsyncThrowingStream<V2WikiChangeEvent, Error>
}

nonisolated struct V2RealtimeAPI: V2RealtimeAPIProtocol {
    let serverURL: URL
    let transport: any HTTPTransport
    let webSocketTransport: any WebSocketTransport
    let decoder: JSONDecoder
    let heartbeatTimeout: Duration
    let heartbeatCheckInterval: Duration

    init(
        serverURL: URL,
        transport: any HTTPTransport,
        webSocketTransport: any WebSocketTransport,
        decoder: JSONDecoder = JSONDecoder(),
        heartbeatTimeout: Duration = .seconds(45),
        heartbeatCheckInterval: Duration = .seconds(15)
    ) {
        self.serverURL = serverURL.normalizedV2ServerURL()
        self.transport = transport
        self.webSocketTransport = webSocketTransport
        self.decoder = decoder
        self.heartbeatTimeout = heartbeatTimeout
        self.heartbeatCheckInterval = heartbeatCheckInterval
    }

    func ticket(clientId: String, scope: V2RealtimeScope) async throws -> V2WebSocketTicket {
        let body = V2WebSocketTicketRequest(
            clientId: clientId,
            scope: V2WebSocketTicketScope(scope: scope)
        )
        let request = HTTPRequest<V2WebSocketTicketRequest, V2WebSocketTicket>(
            method: .post,
            path: "/ws-ticket",
            body: body
        )
        return try await transport.send(request)
    }

    func recover(sessionId: V2SessionID, after cursor: String) async throws -> V2EventRecoveryResponse {
        let request = HTTPRequest<EmptyRequestBody, V2EventRecoveryResponse>(
            method: .get,
            path: "/sessions/\(sessionId.v2URLPathComponentEncoded)/events",
            queryItems: [URLQueryItem(name: "after", value: cursor)]
        )
        return try await transport.send(request)
    }

    func sessionEvents(
        sessionId: V2SessionID,
        ticket: String
    ) throws -> AsyncThrowingStream<V2SessionEvent, Error> {
        let path = "/api/v2/sessions/\(sessionId.v2URLPathComponentEncoded)/ws"
        return try decodedMessages(path: path, ticket: ticket, as: V2SessionEvent.self)
    }

    func dashboardSnapshots(ticket: String) throws -> AsyncThrowingStream<V2DashboardSnapshot, Error> {
        try decodedMessages(path: "/api/v2/dashboard/ws", ticket: ticket, as: V2DashboardSnapshot.self)
    }

    func wikiChanges(
        connectorId: String,
        root: String,
        ticket: String
    ) throws -> AsyncThrowingStream<V2WikiChangeEvent, Error> {
        // The connector id is a path segment; the vault root is a query value
        // that `webSocketURL` percent-encodes byte for byte (`/`, `:`, `+`,
        // non-ASCII included).
        let path = "/api/v2/connectors/\(connectorId.v2URLPathComponentEncoded)/wiki/ws"
        return try decodedMessages(
            path: path,
            queryItems: [URLQueryItem(name: "root", value: root)],
            ticket: ticket,
            as: V2WikiChangeEvent.self
        )
    }

    /// Raw phone-bridge socket. Frames are JSON text; the caller owns the
    /// heartbeat and the reconnect loop because it also owns the TCP tunnels.
    func phoneBridgeConnection(ticket: String) throws -> any WebSocketConnection {
        webSocketTransport.connect(
            url: try webSocketURL(path: "/api/v2/phone/ws", ticket: ticket)
        )
    }

    private func decodedMessages<Value: Decodable>(
        path: String,
        queryItems: [URLQueryItem] = [],
        ticket: String,
        as valueType: Value.Type
    ) throws -> AsyncThrowingStream<Value, Error> {
        let connection = webSocketTransport.connect(
            url: try webSocketURL(path: path, queryItems: queryItems, ticket: ticket)
        )
        return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(2048)) { continuation in
            let frameClock = V2HeartbeatClock()
            // Both session and dashboard endpoints send a frame/keepalive every 15s.
            // Path monitoring alone cannot detect a silent server or broken VPN route.
            let watchdog = Task {
                do {
                    while !Task.isCancelled {
                        try await Task.sleep(for: heartbeatCheckInterval)
                        if frameClock.idleDuration() >= heartbeatTimeout {
                            continuation.finish(throwing: URLError(.timedOut))
                            connection.close()
                            return
                        }
                    }
                } catch { /* Consumer cancellation stops the watchdog. */ }
            }
            let task = Task {
                do {
                    for try await data in connection.messages() {
                        frameClock.touch()
                        // Keepalive detection and value decoding share one parse.
                        guard let value = try decoder.decode(V2SocketFrame<Value>.self, from: data).value else { continue }
                        if case .dropped = continuation.yield(value) {
                            throw HTTPError.streamOverflow
                        }
                    }
                    continuation.finish()
                } catch let error as DecodingError {
                    continuation.finish(throwing: HTTPError.decoding(message: String(localized: "实时更新：\(error.v2Description)")))
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                watchdog.cancel()
                task.cancel()
                connection.close()
            }
        }
    }

    private func webSocketURL(
        path: String,
        queryItems: [URLQueryItem] = [],
        ticket: String
    ) throws -> URL {
        guard var components = URLComponents(
            url: URL(string: path, relativeTo: serverURL)?.absoluteURL ?? serverURL,
            resolvingAgainstBaseURL: false
        ) else {
            throw HTTPError.invalidRequestURL(path: path)
        }
        // Defense in depth: `serverURL` is normalized in `init` (lower-case
        // scheme), but never downgrade an upper-case `HTTPS` base to `ws`.
        components.scheme = components.scheme?.lowercased() == "https" ? "wss" : "ws"
        // `URLComponents.queryItems` leaves `+` alone, but HTTP query parsers
        // decode it as a space; a vault root containing `+` would then not
        // match the ticket scope. Encode every pair strictly instead.
        components.percentEncodedQuery = URLQueryEncoding.query(
            from: queryItems + [URLQueryItem(name: "ticket", value: ticket)]
        )
        guard let url = components.url else {
            throw HTTPError.invalidRequestURL(path: path)
        }
        return url
    }
}

/// The decode task and the watchdog run on separate executors, so the instant
/// of the last inbound frame crosses an isolation boundary. A plain `var`
/// captured by both tasks is a data race, and `ContinuousClock.Instant` is not
/// guaranteed to be read atomically (it is multi-word on 32-bit), so a
/// concurrent read could observe a torn value. The lock makes every read and
/// write atomic; the timeout semantics are unchanged — the socket is declared
/// silent once no frame has arrived for `heartbeatTimeout`.
///
/// A reference holder keeps the one lock shared by the decode task and the
/// watchdog; `Mutex` itself is noncopyable, and this mirrors the verified
/// `MutableAuthTokenProvider` pattern in this module.
nonisolated final class V2HeartbeatClock: Sendable {
    private let lastFrame: Mutex<ContinuousClock.Instant>

    init(lastFrame: ContinuousClock.Instant = .now) {
        self.lastFrame = Mutex(lastFrame)
    }

    /// Records an inbound frame; keepalives count as liveness.
    func touch(at instant: ContinuousClock.Instant = .now) {
        lastFrame.withLock { $0 = instant }
    }

    /// How long the clock has been silent as of `instant`.
    func idleDuration(at instant: ContinuousClock.Instant = .now) -> Duration {
        lastFrame.withLock { $0.duration(to: instant) }
    }
}

/// Reads the frame kind and, unless it is a keepalive, the typed value from the
/// same decoder pass.
nonisolated private struct V2SocketFrame<Value: Decodable>: Decodable {
    let value: Value?

    private enum CodingKeys: String, CodingKey { case type }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if try container.decodeIfPresent(String.self, forKey: .type) == "keepalive" {
            value = nil
        } else {
            value = try Value(from: decoder)
        }
    }
}
