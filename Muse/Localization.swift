import Foundation

enum LanguagePreference: String, CaseIterable {
    case system, english = "en", chinese = "zh-Hans"

    static let key = "interfaceLanguage"

    func resolve(preferred: [String]) -> String {
        guard self == .system else { return rawValue }
        for id in preferred {
            switch Locale(identifier: id).language.languageCode?.identifier {
            case "zh": return "zh-Hans"
            case "en": return "en"
            default: continue
            }
        }
        return "en"
    }

    func save(to defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.key)
        // AppKit builds its standard menus and panels at launch.
        if self == .system { defaults.removeObject(forKey: "AppleLanguages") }
        else { defaults.set([rawValue], forKey: "AppleLanguages") }
    }
}

enum L10n {
    static let language = (LanguagePreference(rawValue: UserDefaults.standard.string(forKey: LanguagePreference.key) ?? "") ?? .system)
        .resolve(preferred: Locale.preferredLanguages)
    static let locale = Locale(identifier: language)
    private static let resources = bundle(for: language)

    static func bundle(for language: String) -> Bundle {
        guard let path = Bundle.main.path(forResource: language, ofType: "lproj"), let bundle = Bundle(path: path) else {
            preconditionFailure("Missing \(language) localization")
        }
        return bundle
    }

    static func text(_ key: String, _ arguments: CVarArg...) -> String {
        let format = resources.localizedString(forKey: key, value: nil, table: nil)
        return arguments.isEmpty ? format : String(format: format, locale: locale, arguments: arguments)
    }
}
