/// Fixture-only status and opaque confirmation for a user-requested rebirth.
import Foundation

public enum RebirthStatusItem: Equatable, Sendable {
    case available(name: String)
    case requesting
    case requested
    case deliveryUnknown
    case notSent(name: String)
}

public struct RebirthConfirmation: Equatable, Sendable {
    public let name: String
    let sessionId: String
    let activeSessionId: String
    let row: SidebarEntryID
    let attachmentGeneration: UInt64
    let token = UUID()
}
