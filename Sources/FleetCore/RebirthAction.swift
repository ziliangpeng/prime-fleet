/// Status and opaque confirmation for a user-requested rebirth.
import Foundation

public enum RebirthStatusItem: Equatable, Sendable {
    case available(name: String)
    case requesting
    case requested(dismissal: RebirthDismissal?)
    case deliveryUnknown(dismissal: RebirthDismissal?)

    public var hasAction: Bool {
        switch self {
        case .available, .requested(.some), .deliveryUnknown(.some): true
        default: false
        }
    }
}

public struct RebirthDismissal: Equatable, Sendable {
    let row: SidebarEntryID
    let sessionId: String
    let token: UUID
}

public enum RebirthNotice: Equatable, Sendable {
    public enum Refusal: Equatable, Sendable {
        case inactiveConfirmation, sessionChanged, sessionNotIdle, alreadyPending, admissionDenied, connectionFailed, daemonRefused, retirePending

        var text: String {
            switch self {
            case .inactiveConfirmation: "the confirmation is no longer active"
            case .sessionChanged: "the session changed"
            case .sessionNotIdle: "the session is not verified idle"
            case .alreadyPending: "a rebirth request is already pending"
            case .admissionDenied: "the final eligibility check did not pass"
            case .connectionFailed: "could not connect to the session"
            case .daemonRefused: "the daemon refused the request"
            case .retirePending: "Retire took precedence"
            }
        }
    }

    case notSent(Refusal)
    case cancelled

    public var text: String {
        switch self {
        case let .notSent(reason): "Rebirth request not sent: \(reason.text)."
        case .cancelled: "Rebirth cancelled: the session changed."
        }
    }
}

public struct RebirthConfirmation: Equatable, Sendable {
    public let name: String
    let sessionId: String
    let activeSessionId: String
    let row: SidebarEntryID
    let attachmentGeneration: UInt64
    let token = UUID()
}
