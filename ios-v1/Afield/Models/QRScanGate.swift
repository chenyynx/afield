import AfieldClientCore
import Foundation

/// Why a scanned QR code was rejected, before any network work happens.
enum QRLoginCodeError: Error, Equatable {
    case invalidJSON
    case wrongType
    case wrongVersion
}

extension MobileLoginPayload {
    /// View-facing legacy spellings kept so the frozen QR screens did not need edits.
    var webUrl: String { serverURL }
    var userId: String { userID }

    /// Validates a scanned QR payload without touching the camera or the UI.
    /// The scanner reports any QR code it sees, so a foreign or malformed code
    /// must fail here with a reason the login screen can word for the user.
    static func parseLoginQRCode(_ raw: String) -> Result<MobileLoginPayload, QRLoginCodeError> {
        guard let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(MobileLoginPayload.self, from: data)
        else {
            return .failure(.invalidJSON)
        }
        guard decoded.type == "afield.mobile-login" else {
            return .failure(.wrongType)
        }
        guard decoded.version == 3 || decoded.version == 1 else {
            return .failure(.wrongVersion)
        }
        guard decoded.isSupportedMobileLoginCode else {
            return .failure(.invalidJSON)
        }
        return .success(decoded)
    }
}

/// Pure state machine behind the QR login scanner's one-shot read and explicit
/// rescan cycle.
///
/// The camera latches on the first QR code it sees; a code that does not parse
/// must not leave the scanner stopped with no way back. The view forwards
/// scanner/parse events here and mirrors the resulting phase:
///
///   idle -> scanning -> latched -> parsing -> failed -> rescanRequested -> scanning
///
/// `.latched` after `parseSucceeded` is terminal for this gate: the screen is
/// navigating away, and any late metadata callback must not start another read.
struct QRScanGate: Equatable {
    enum Failure: Equatable {
        /// The scanned code was not a valid Afield mobile login code.
        case parse(QRLoginCodeError)
        /// Camera permission / capture setup failed; its message is localized.
        case camera(String)

        var isParseFailure: Bool {
            if case .parse = self { return true }
            return false
        }
    }

    enum Phase: Equatable {
        case idle
        case scanning
        case latched(String)
        case parsing(String)
        case failed(Failure)
        case rescanRequested
    }

    enum Event: Equatable {
        case scannerReady
        case codeDetected(String)
        case beginParsing
        case parseSucceeded
        case parseFailed(QRLoginCodeError)
        case cameraFailed(String)
        case rescanRequested
    }

    private(set) var phase: Phase = .idle

    /// The only phase in which a detected code may start a parse. A latched or
    /// failed gate ignores every further callback, so one good code triggers
    /// exactly once and a bad code cannot re-fire until the user rescans.
    var shouldAcceptCode: Bool { phase == .scanning }

    /// A code has been read and is being parsed; the scanner is already stopped.
    var isHandlingCode: Bool {
        switch phase {
        case .latched, .parsing: return true
        default: return false
        }
    }

    var failure: Failure? {
        if case let .failed(failure) = phase { return failure }
        return nil
    }

    /// Something failed and the error surface offers an explicit retry.
    var needsRescan: Bool { failure != nil }

    /// Re-arms after the user taps 「重新扫码」 / 「重试」. Only a failure can
    /// request a rescan: an in-flight read must never be interrupted.
    mutating func resetForRescan() {
        handle(.rescanRequested)
    }

    /// Feeds one transition. Returns true only for a code the gate accepted,
    /// i.e. a `codeDetected` that moved `.scanning` -> `.latched`.
    @discardableResult
    mutating func handle(_ event: Event) -> Bool {
        switch event {
        case .scannerReady:
            switch phase {
            case .idle, .rescanRequested:
                phase = .scanning
            default:
                break
            }
            return false

        case let .codeDetected(code):
            guard phase == .scanning else { return false }
            phase = .latched(code)
            return true

        case .beginParsing:
            guard case let .latched(code) = phase else { return false }
            phase = .parsing(code)
            return false

        case .parseSucceeded:
            guard case let .parsing(code) = phase else { return false }
            phase = .latched(code)
            return false

        case let .parseFailed(error):
            guard case .parsing = phase else { return false }
            phase = .failed(.parse(error))
            return false

        case let .cameraFailed(message):
            // A running parse must win so a good code is never lost to a
            // camera-side error.
            switch phase {
            case .latched, .parsing:
                return false
            default:
                phase = .failed(.camera(message))
                return false
            }

        case .rescanRequested:
            guard case .failed = phase else { return false }
            phase = .rescanRequested
            return false
        }
    }
}
