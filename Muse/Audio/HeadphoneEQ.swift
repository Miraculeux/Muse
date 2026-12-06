import Foundation

enum EQBandKind: String, CaseIterable, Codable, Sendable {
    case peak, lowShelf, highShelf
}

struct EQBand: Codable, Equatable, Sendable {
    var kind: EQBandKind
    var frequency, gain, q: Double
    var enabled = true
}

struct HeadphoneEQ: Codable, Equatable, Sendable {
    var preamp: Double
    var bands: [EQBand]

    static let flat = Self(preamp: 0, bands: [
        EQBand(kind: .lowShelf, frequency: 80, gain: 0, q: 0.707),
        EQBand(kind: .peak, frequency: 250, gain: 0, q: 1),
        EQBand(kind: .peak, frequency: 1000, gain: 0, q: 1),
        EQBand(kind: .peak, frequency: 3500, gain: 0, q: 1),
        EQBand(kind: .highShelf, frequency: 8000, gain: 0, q: 0.707)
    ])

    func validated() throws -> Self {
        guard (1...10).contains(bands.count), (-30...30).contains(preamp),
              bands.allSatisfy({ (10...24000).contains($0.frequency) && (-30...30).contains($0.gain) && (0.1...20).contains($0.q) })
        else { throw MuseError.message(L10n.text("eq.invalid")) }
        return self
    }
}

struct HeadphonePreset: Identifiable, Equatable, Codable {
    var id = UUID()
    var name: String
    var eq: HeadphoneEQ
    var source: String?
    var target: String?
}

struct HeadphonePresets: Codable {
    var presets: [HeadphonePreset] = []
    private var outputs: [String: UUID] = [:]

    init() {}
    func active(on uid: String?) -> HeadphonePreset? {
        guard let uid, let id = outputs[uid] else { return nil }
        return presets.first { $0.id == id }
    }

    mutating func save(_ preset: HeadphonePreset) throws {
        var value = preset
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try value.eq.validated()
        guard !value.name.isEmpty else { throw MuseError.message(L10n.text("eq.needName")) }
        guard !presets.contains(where: { $0.id != value.id && $0.name.localizedCaseInsensitiveCompare(value.name) == .orderedSame })
        else { throw MuseError.message(L10n.text("eq.duplicate")) }
        if let i = presets.firstIndex(where: { $0.id == value.id }) { presets[i] = value }
        else { presets.append(value) }
    }

    mutating func select(_ id: UUID?, on uid: String) throws {
        guard !uid.isEmpty, id == nil || presets.contains(where: { $0.id == id }) else {
            throw MuseError.message(L10n.text("eq.unavailable"))
        }
        outputs[uid] = id
    }

    mutating func remove(_ id: UUID) {
        presets.removeAll { $0.id == id }
        outputs = outputs.filter { $0.value != id }
    }

    private static func file(_ directory: URL) -> URL { directory.appendingPathComponent("headphone-eq-v1.json") }
    static func load(from directory: URL) throws -> Self {
        do {
            let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file(directory)))
            var validated = Self()
            for preset in value.presets {
                guard !validated.presets.contains(where: { $0.id == preset.id }) else { throw MuseError.message(L10n.text("eq.invalid")) }
                try validated.save(preset)
            }
            for (uid, id) in value.outputs { try validated.select(id, on: uid) }
            return validated
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return Self()
        }
    }

    func write(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.file(directory), options: .atomic)
    }
}
