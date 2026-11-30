import Foundation
import Observation
import os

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

@Observable
final class InterfaceLanguage {
    // Audio and library workers also look up strings, outside the UI actor.
    private let selection: OSAllocatedUnfairLock<Locale>

    init(_ preference: LanguagePreference, preferred: [String]) {
        selection = .init(initialState: Locale(identifier: preference.resolve(preferred: preferred)))
    }

    var locale: Locale {
        access(keyPath: \.locale)
        return selection.withLock { $0 }
    }

    func apply(_ preference: LanguagePreference, preferred: [String]) {
        let next = Locale(identifier: preference.resolve(preferred: preferred))
        guard next != locale else { return }
        withMutation(keyPath: \.locale) { selection.withLock { $0 = next } }
    }
}

enum L10n {
    // Keep presentation state translatable without restarting a scan or audio route.
    indirect enum Message: Equatable {
        case literal(String), format(String, [Message]), lines([Message])

        static func key(_ key: String, _ arguments: Message...) -> Self { .format(key, arguments) }

        var text: String {
            switch self {
            case .literal(let value): return value
            case .format(let key, let arguments):
                return L10n.text(key, arguments: arguments.map(\.text), locale: current.locale)
            case .lines(let messages): return messages.map(\.text).joined(separator: "\n")
            }
        }
    }

    static var systemLanguages: [String] {
        // Locale.preferredLanguages can include Muse's launch-time AppleLanguages override.
        UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String]
            ?? Locale.preferredLanguages
    }
    static let current = InterfaceLanguage(
        LanguagePreference(rawValue: UserDefaults.standard.string(forKey: LanguagePreference.key) ?? "") ?? .system,
        preferred: systemLanguages)
    private static let bundles = ["en": bundle(for: "en"), "zh-Hans": bundle(for: "zh-Hans")]

    static func bundle(for language: String) -> Bundle {
        guard let path = Bundle.main.path(forResource: language, ofType: "lproj"), let bundle = Bundle(path: path) else {
            preconditionFailure("Missing \(language) localization")
        }
        return bundle
    }

    static func text(_ key: String, _ arguments: CVarArg...) -> String {
        text(key, arguments: arguments, locale: current.locale)
    }

    static func text(_ key: String, arguments: [CVarArg], locale: Locale) -> String {
        guard let resources = bundles[locale.identifier] else { preconditionFailure("Unsupported locale \(locale)") }
        let format = resources.localizedString(forKey: key, value: nil, table: nil)
        return arguments.isEmpty ? format : String(format: format, locale: locale, arguments: arguments)
    }
}
