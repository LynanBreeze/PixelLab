import Foundation

/// Looks up `key` (the Chinese source string) in the bundle's Localizable.strings
/// for the user's language, falling back to the key itself. Extra arguments
/// are formatted in with `String(format:)` (%d, %@, %.0f …).
func L(_ key: String, _ args: CVarArg...) -> String {
    let s = Loc.bundle.localizedString(forKey: key, value: key, table: nil)
    return args.isEmpty ? s : String(format: s, locale: .current, arguments: args)
}

enum Loc {
    static let bundle = Bundle.main

    /// True when the UI shows Chinese; tells the AI which language to reply in.
    static var isChinese: Bool { (Bundle.main.preferredLocalizations.first ?? "en").hasPrefix("zh") }
}
