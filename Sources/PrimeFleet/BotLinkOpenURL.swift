import FleetCore
import SwiftUI

func botLinkOpenURLResult(_ route: BotLinkRoute, openBot: (String) -> Void) -> OpenURLAction.Result {
    switch route {
    case let .openBot(name):
        openBot(name)
        return .handled
    case .discard: return .discarded
    case .system: return .systemAction
    }
}
