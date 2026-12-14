import Foundation

struct V2APIClient {
    let serverURL: URL
    let account: V2AccountAPI
    let connectors: V2ConnectorAPI
    let projects: V2ProjectAPI
    let sessions: V2SessionAPI
    let runtime: V2RuntimeAPI
    let attachments: V2AttachmentAPI
    let realtime: V2RealtimeAPI
    /// Shared transport, surfaced for the raw byte routes (attachment images,
    /// workspace transfers) that bypass the JSON envelope.
    let transport: any HTTPTransport
    private let ownedURLSession: URLSession?
    private let ownedTransferURLSession: URLSession?

    init(
        serverURL: URL,
        tokenProvider: any AuthTokenProvider,
        urlSession: URLSession? = nil,
        transferURLSession: URLSession? = nil
    ) {
        let session = urlSession ?? URLSession(configuration: V2MobileNetworking.configuration())
        let transferSession: URLSession
        if let transferURLSession {
            transferSession = transferURLSession
            ownedTransferURLSession = nil
        } else if urlSession != nil {
            // One injected session keeps observing every request, as it did
            // before the transfer split; only the production default gets a
            // second session with its own resource budget.
            transferSession = session
            ownedTransferURLSession = nil
        } else {
            transferSession = URLSession(configuration: V2MobileNetworking.transferConfiguration())
            ownedTransferURLSession = transferSession
        }
        ownedURLSession = urlSession == nil ? session : nil
        self.serverURL = serverURL.normalizedV2ServerURL()
        let transport = URLSessionHTTPTransport(
            serverURL: serverURL,
            urlSession: session,
            transferURLSession: transferSession,
            tokenProvider: tokenProvider
        )
        self.transport = transport
        account = V2AccountAPI(transport: transport)
        connectors = V2ConnectorAPI(transport: transport)
        projects = V2ProjectAPI(transport: transport)
        sessions = V2SessionAPI(transport: transport)
        runtime = V2RuntimeAPI(transport: transport)
        attachments = V2AttachmentAPI(transport: transport)
        realtime = V2RealtimeAPI(
            serverURL: serverURL,
            transport: transport,
            webSocketTransport: URLSessionWebSocketTransport(urlSession: session)
        )
    }

    func cancelOutstandingRequests() {
        ownedURLSession?.invalidateAndCancel()
        ownedTransferURLSession?.invalidateAndCancel()
    }
}
