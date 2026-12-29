import AppKit

enum Pasteboard {
    /// Puts `text` on the pasteboard in place of what is there.
    @MainActor
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
