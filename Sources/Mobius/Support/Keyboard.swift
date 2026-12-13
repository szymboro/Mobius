import UIKit

@MainActor
enum Keyboard {
    /// Ends editing wherever it is, e.g. the search field after picking a suggestion.
    static func dismiss() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
