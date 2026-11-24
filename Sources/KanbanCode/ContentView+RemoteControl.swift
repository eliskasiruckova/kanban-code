import Foundation
import KanbanCodeCore

extension ContentView {
    /// The permission level picked last in the launch dialogs, which is also
    /// Settings' default: what a card the remote API starts begins at.
    static let defaultPermissionLevelKey = "defaultPermissionLevel"

    static var defaultPermissionLevel: PermissionLevel {
        UserDefaults.standard.string(forKey: defaultPermissionLevelKey).flatMap(PermissionLevel.init(rawValue:)) ?? .default
    }
}
