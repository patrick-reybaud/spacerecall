import Foundation

/// Two languages, written side by side at each call site: `tr("Enregistrer", "Save")`.
/// French when the user's preferred languages lead to French, English for everything else —
/// the same matching macOS applies to any app that ships `fr` and `en` (the per-app language
/// setting in System Settings is honoured, since it changes `Locale.preferredLanguages`).
public enum L10n {
    public enum Language: String { case fr, en }

    /// Pins the language (tests, diagnostics). `nil` follows the system.
    public static var override: Language?

    public static var language: Language { override ?? detected }

    static let detected: Language = resolve(Locale.preferredLanguages)

    public static func resolve(_ preferences: [String]) -> Language {
        Bundle.preferredLocalizations(from: ["en", "fr"], forPreferences: preferences).first == "fr" ? .fr : .en
    }
}

/// The French or the English text, according to `L10n.language`. Only the chosen one is evaluated.
public func tr(_ fr: @autoclosure () -> String, _ en: @autoclosure () -> String) -> String {
    L10n.language == .fr ? fr() : en()
}
