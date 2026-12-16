import Combine
import Foundation
import FreefallCore

/// The interface language as something views can watch. Changing it redraws
/// every window at once; only the system's own prompts (permission dialogs)
/// wait for the next launch, since macOS reads those from the app bundle.
@MainActor
public final class LanguageStore: ObservableObject {
    public static let shared = LanguageStore()

    @Published public private(set) var choice: UILanguageChoice

    init() { choice = Lang.choice }

    /// "zh" or "en": key a view's `.id` on this to redraw it in the new language.
    public var drawn: String { Lang.code }

    public func set(_ c: UILanguageChoice) {
        guard c != Lang.choice else { return }
        Lang.choice = c
        // The app's own language list, as System Settings > Language & Region >
        // Applications would set it: the bundle's zh-Hans.lproj or en.lproj from the next launch.
        if c == .system {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([c.rawValue], forKey: "AppleLanguages")
        }
        choice = c
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    public static let changed = Notification.Name("SkydivingLanguageChanged")
}
