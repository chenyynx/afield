import AfieldData
import Foundation
import Observation

/// One message the user queued while the agent was still running. It is the
/// queue's own unit of work — distinct from `V2PendingMessage`, which models a
/// *send already on the wire*. A queued message takes the wire on its own turn,
/// so the two never share a lifecycle; this is why `id` is minted at enqueue
/// (a UUID that the eventual drain reuses as the send's `clientMessageId`) and
/// why state is a shape of its own rather than a `V2PendingMessage.Delivery`.
///
/// Attachments upload eagerly at enqueue time. `isUploadComplete` is the gate
/// the drain reads: a queued message whose bytes are not all on the server yet
/// cannot be sent, so the queue's head waits for it instead of failing a turn.
///
/// Rows with `.server(queueID:)` are a read-only mirror of AAP's server-side
/// queue (`snapshot.queued` / `queued_upsert`). They render in the same tail
/// and can be cancelled server-side, but the local drain, echo matching,
/// editing and archive persistence ignore them: only `.local` rows belong to
/// this device's outbound queue.
@MainActor @Observable
final class V2QueuedMessage: Identifiable {
    enum Origin: Equatable {
        case local
        case server(queueID: String)

        var isLocal: Bool {
            if case .local = self { return true }
            return false
        }

        var serverQueueID: String? {
            if case let .server(queueID) = self { return queueID }
            return nil
        }
    }

    enum State: Equatable { case queued, sending, awaitingEcho }
    let id: String
    let content: String
    /// Where this row came from. Local rows are enqueued and drained here;
    /// server rows mirror AAP's queue and are cancelled through the server.
    let origin: Origin
    private(set) var attachments: [ChatAttachment]
    private(set) var attachmentIDs: [V2AttachmentID]
    private(set) var state: State
    /// Unresolved pending records this queued message replaces: the draft was
    /// restored from them and the user queued the retry. The records leave the
    /// timeline with this message's confirming echo. Persisted with the queue
    /// (and, when a queued item is demoted, with its pending record) so the
    /// chain survives a relaunch.
    var supersededPendingIDs: [String] = []

    var isLocal: Bool { origin.isLocal }
    var serverQueueID: String? { origin.serverQueueID }
    /// Server-owned rows can only be cancelled; editing one would move a
    /// message another device queued back into this device's composer.
    var isEditable: Bool { origin.isLocal }

    /// Every attachment has a server reference on file, or there is nothing to
    /// upload. `attachmentIDs` is rebuilt from the uploaded references, so this
    /// and a well-formed `attachmentIDs` are the same fact. Server rows have
    /// no local upload to wait on.
    var isUploadComplete: Bool {
        if !origin.isLocal { return true }
        return attachments.allSatisfy { $0.uploaded != nil }
    }

    init(
        id: String = UUID().uuidString,
        content: String,
        attachments: [ChatAttachment] = [],
        state: State = .queued,
        origin: Origin = .local
    ) {
        self.id = id; self.content = content
        self.origin = origin
        self.attachments = attachments
        self.attachmentIDs = attachments.compactMap { $0.uploaded?.fileId }
        self.state = state
    }

    /// Binds one eager upload to the attachment that produced it, mirroring
    /// `V2PendingMessage.bindUpload`. The id list is recomputed, so it always
    /// agrees with `isUploadComplete`.
    func bindUpload(_ file: V2AttachmentReference, localID: String) {
        guard origin.isLocal else { return }
        guard let index = attachments.firstIndex(where: { $0.id == localID }) else { return }
        attachments[index].uploaded = file
        attachmentIDs = attachments.compactMap { $0.uploaded?.fileId }
    }

    func update(_ state: State) {
        // The drain advances the head (.sending → .awaitingEcho) and a failed
        // send rolls it back to .queued, so every transition is legal; the setter
        // exists mainly to keep the state observable to the row views.
        self.state = state
    }
}

extension V2QueuedMessage {
    /// Maps one AAP server-queued entry onto the preview row the frozen queue
    /// UI draws. Attachments are resolved as device-file references so the
    /// existing thumbnail/open path (not a local upload) serves their bytes.
    static func serverQueued(
        _ message: AapMappedQueuedMessage,
        sessionID: V2SessionID
    ) -> V2QueuedMessage {
        let content = V2MessageContent(rawContent: message.content)
        let attachments: [ChatAttachment] = content.attachments.enumerated().compactMap { index, attachment in
            let path = attachment.devicePath
            guard let fileID = attachment.fileId ?? path, !fileID.isEmpty else { return nil }
            let name = attachment.name ?? path.map { ($0 as NSString).lastPathComponent } ?? fileID
            let mediaType = attachment.mediaType ?? ""
            let size = attachment.size ?? 0
            var chat = ChatAttachment(
                id: "server:\(message.id):\(index)",
                name: name,
                data: Data(),
                mediaType: mediaType,
                previewData: nil,
                pixelSize: nil
            )
            chat.uploaded = V2AttachmentReference(
                fileId: fileID,
                sessionId: sessionID,
                name: name,
                mediaType: mediaType,
                size: size,
                width: nil,
                height: nil,
                sha256: "",
                createdAt: message.createdAt,
                downloadUrl: attachment.downloadUrl ?? "",
                openUrl: attachment.openUrl ?? "",
                path: path
            )
            return chat
        }
        return V2QueuedMessage(
            id: message.id,
            content: content.text,
            attachments: attachments,
            state: .queued,
            origin: .server(queueID: message.id)
        )
    }
}

/// Why the queue is holding. An explicit pause (a failed drain or a failed
/// retry) is distinct from the derived offline pause; the display collapses
/// both into one banner, so the reason only has to say which copy to show.
enum V2SendQueuePause: Equatable {
    case offline
    case failure(String)
}

/// The outcome of recalling (撤回发送) a waiting message from the pending
/// stack. Only `.recalled` changed anything; every other case is a report the
/// UI surfaces, because the message is past the point of a safe local
/// withdrawal.
enum V2QueueRecallResult: Equatable {
    /// Removed from the queue; its text and attachments are back in the composer.
    case recalled
    /// A drain has taken this message (`.sending`): the write may already be
    /// on the wire, so the recall is refused rather than racing it.
    case inFlight
    /// The send was accepted (`.awaitingEcho`) or already reconciled into a
    /// pending/echo row.
    case alreadySent
    /// Nothing with this id is waiting (already gone).
    case notFound
}

/// The session's outbound queue. It is a pure ordering container with a pause
/// latch — the session model owns the *decision* to drain, this owns the
/// *contents*. Shape follows `SessionNoticeStore`: a small `@Observable` store
/// the session model holds beside its composer and pending list.
///
/// `items` is the merged display list: server-mirrored rows first (in the
/// server's queue order), then this device's local rows (in enqueue order).
/// Server rows drain server-side when the turn ends, while local rows only
/// drain once the runtime is idle, so this matches the real send order and
/// keeps the user's own rows nearest the composer. Local-only operations read
/// `localItems`/`hasLocalItems`/`head` so a server row never becomes a drain,
/// upload, echo or pause target.
@MainActor @Observable
final class V2SendQueue {
    private(set) var items: [V2QueuedMessage] = []
    /// The user-facing pause that survives a retry-while-offline: a failure is
    /// sticky until an explicit retry clears it, so the banner cannot flicker
    /// away between a reconnect and the next attempt.
    private(set) var explicitPause: V2SendQueuePause?

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }
    var localItems: [V2QueuedMessage] { items.filter { $0.origin.isLocal } }
    var hasLocalItems: Bool { items.contains { $0.origin.isLocal } }
    var localCount: Int { items.reduce(0) { $0 + ($1.origin.isLocal ? 1 : 0) } }
    /// The next local message for the drain; server-mirrored rows never take
    /// the local wire.
    var head: V2QueuedMessage? { items.first { $0.origin.isLocal } }

    func enqueue(_ item: V2QueuedMessage) {
        items.append(item)
    }

    func remove(id: String) {
        items.removeAll { $0.id == id }
        // Nothing left to protect: an empty local queue cannot stall, and a
        // fresh message queued later must not inherit a stale pause nothing
        // explains. Server rows stay visible and do not hold a local pause.
        if !hasLocalItems { explicitPause = nil }
    }

    /// Replaces the server-mirrored rows while preserving the local queue and
    /// its pause latch. The order documented on the type keeps server rows
    /// first.
    func replaceServerItems(_ serverItems: [V2QueuedMessage]) {
        let local = items.filter { $0.origin.isLocal }
        items = serverItems + local
    }

    /// First reason wins: a queue already held for a reason the user can see
    /// must not be overwritten by a later, quieter one mid-flight.
    func pause(_ reason: V2SendQueuePause) {
        guard explicitPause == nil else { return }
        explicitPause = reason
    }

    func resume() {
        explicitPause = nil
    }

    /// Restores a persisted queue. Replaces wholesale — a restore is the only
    /// caller and it runs before any drain can have touched the queue.
    func replaceAll(_ items: [V2QueuedMessage]) {
        self.items = items
        explicitPause = nil
    }
}
