import Foundation

public struct ContinueAction: Equatable, Sendable {
    public enum Status: Equatable, Sendable { case available, claiming, notSent, deliveryUnknown }

    public let id: UUID
    public let status: Status
    public let canActivate: Bool
}
