import Foundation

/// Interface language, chosen on the first setup page or in Settings > General.
/// `system` follows macOS's preferred languages (Chinese when the first one is Chinese).
public enum UILanguageChoice: String, CaseIterable, Sendable {
    case system
    case chinese = "zh-Hans"
    case english = "en"

    /// The choice's own name, the same in both interface languages so it can always be found.
    public var title: String {
        switch self {
        case .system: return tr("跟随系统", "Follow system")
        case .chinese: return "简体中文"
        case .english: return "English"
        }
    }
}

/// Skydiving's two interface languages. Every user-facing string is written as a
/// pair, `tr("中文", "English")`, so neither language can fall behind the other.
public enum Lang {
    public static let defaultsKey = "uiLanguage"

    /// Tests pin a language for one task: `Lang.$override.withValue(.chinese) { ... }`.
    @TaskLocal public static var override: UILanguageChoice?

    /// A test process with no pinned language draws English, whatever the
    /// language of the Mac running the tests.
    public static let underTest: Bool = {
        let p = ProcessInfo.processInfo
        let n = p.processName
        return n == "swiftpm-testing-helper" || n == "xctest" || n.hasSuffix("PackageTests")
            || p.environment["XCTestConfigurationFilePath"] != nil || Bundle.main.bundlePath.hasSuffix(".xctest")
    }()

    public static var choice: UILanguageChoice {
        get {
            if let override { return override }
            if underTest { return .english }
            return UILanguageChoice(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .system
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }

    /// True while the interface is drawn in Chinese.
    public static var isChinese: Bool { resolve(choice, preferred: Locale.preferredLanguages) }

    /// `system` means the first preferred language decides.
    public static func resolve(_ c: UILanguageChoice, preferred: [String]) -> Bool {
        switch c {
        case .chinese: return true
        case .english: return false
        case .system: return preferred.first.map { $0.lowercased().hasPrefix("zh") } ?? false
        }
    }

    /// Short code for the current interface language.
    public static var code: String { isChinese ? "zh" : "en" }
}

/// The interface text in the current language.
public func tr(_ zh: String, _ en: String) -> String { Lang.isChinese ? zh : en }
