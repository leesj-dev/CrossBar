import SwiftUI
import SystemConfiguration

extension EnvironmentValues {
    /// The computer's name as System Settings has it.
    @Entry var macName = MacName.current
}

enum MacName {
    static let current = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
}
