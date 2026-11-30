import XCTest
import Observation
@testable import Muse

final class LocalizationTests: XCTestCase {
    @MainActor
    func testSwitchRetranslatesExistingUIAndPlayerWithoutRelaunch() {
        let current = L10n.current
        let original = current.locale.identifier
        defer { current.apply(.system, preferred: [original]) }
        current.apply(.english, preferred: [])
        let model = MuseModel(activate: false)
        let changed = expectation(description: "UI strings invalidate when the language changes")
        withObservationTracking {
            XCTAssertEqual(L10n.text("settings.language"), "Interface language")
            XCTAssertEqual(model.signal, L10n.bundle(for: "en").localizedString(forKey: "status.idle", value: nil, table: nil))
        } onChange: { changed.fulfill() }
        current.apply(.chinese, preferred: ["en"])
        wait(for: [changed], timeout: 1)
        XCTAssertEqual(L10n.text("settings.language"), "界面语言")
        XCTAssertEqual(model.signal, L10n.bundle(for: "zh-Hans").localizedString(forKey: "status.idle", value: nil, table: nil))
        current.apply(.system, preferred: ["en-GB"])
        XCTAssertEqual(L10n.text("settings.language"), "Interface language")
    }

    func testLanguageResolutionAndFallback() {
        XCTAssertEqual(LanguagePreference.system.resolve(preferred: ["zh-CN", "en"]), "zh-Hans")
        XCTAssertEqual(LanguagePreference.system.resolve(preferred: ["zh-Hant-TW"]), "zh-Hans")
        XCTAssertEqual(LanguagePreference.system.resolve(preferred: ["de", "en-GB", "zh"]), "en")
        XCTAssertEqual(LanguagePreference.system.resolve(preferred: ["ja", "fr"]), "en")
        XCTAssertEqual(LanguagePreference.system.resolve(preferred: []), "en")
        XCTAssertEqual(LanguagePreference.chinese.resolve(preferred: ["en"]), "zh-Hans")
        XCTAssertEqual(LanguagePreference.english.resolve(preferred: ["zh"]), "en")
    }

    func testSelectionPersistsAndFollowSystemClearsAppOverride() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        LanguagePreference.chinese.save(to: defaults)
        XCTAssertEqual(defaults.string(forKey: LanguagePreference.key), "zh-Hans")
        XCTAssertEqual(defaults.stringArray(forKey: "AppleLanguages"), ["zh-Hans"])
        LanguagePreference.system.save(to: defaults)
        XCTAssertNil(defaults.persistentDomain(forName: suite)?["AppleLanguages"])
    }

    func testBundledStringsMatchAndFormat() throws {
        func table(_ lang: String) throws -> [String: String] {
            let url = try XCTUnwrap(L10n.bundle(for: lang).url(forResource: "Localizable", withExtension: "strings"))
            return try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: String])
        }
        let en = try table("en"), zh = try table("zh-Hans")
        XCTAssertEqual(Set(en.keys), Set(zh.keys))
        XCTAssertEqual(en["settings.language"], "Interface language")
        XCTAssertEqual(zh["settings.language"], "界面语言")
        for key in en.keys {
            let pattern = #"%\d+\$@"#
            func fields(_ text: String) -> [String] {
                text.matches(of: try! Regex(pattern)).map { String(text[$0.range]) }.sorted()
            }
            XCTAssertEqual(fields(en[key]!), fields(zh[key]!), key)
        }
        XCTAssertEqual(String(format: try XCTUnwrap(en["scan.issues"]), "2", "A.flac"), "Scan notices (2): A.flac")
    }
}
