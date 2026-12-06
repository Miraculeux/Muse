import Foundation

struct EQCatalogMatch: Identifiable, Hashable, Sendable {
    let model, target: String
    fileprivate let provider, form: String
    fileprivate let rig: String?
    fileprivate let boost: EQTargetBoost

    var source: String { [provider, rig, form].compactMap { $0 }.joined(separator: " · ") }
    var id: String {
        [model, provider, form, rig ?? "", target].map { "\($0.utf8.count):\($0)" }.joined()
    }
}

fileprivate struct EQTargetBoost: Decodable, Hashable, Sendable {
    let fc, gain, q: Double
}

enum EQCatalog {
    private static let client = Client()
    static let importByteLimit = 128 * 1024

    static func search(_ query: String) async throws -> [EQCatalogMatch] { try await client.search(query) }
    static func load(_ match: EQCatalogMatch) async throws -> HeadphoneEQ { try await client.load(match) }

    // AutoEq's live service permits personal and commercial use; do not redistribute its measurements.
    // https://autoeq.app/legal/terms-of-service.html — search terms never leave this process.
    actor Client {
        typealias Transport = @Sendable (URLRequest) async throws -> Data
        private let send: Transport
        private var index: ([String: [Measurement]], [Target])?

        init(send: @escaping Transport = { try await EQCatalog.request($0) }) { self.send = send }

        func search(_ query: String) async throws -> [EQCatalogMatch] {
            func searchKey(_ text: String) -> String {
                text.lowercased().filter { $0.isLetter || $0.isNumber }
            }
            let terms = query.split(whereSeparator: \.isWhitespace).map { searchKey(String($0)) }.filter { !$0.isEmpty }
            guard !terms.isEmpty else { return [] }
            if index == nil {
                async let entries = json([String: [Measurement]].self, from: endpoint("entries"))
                async let targets = json([Target].self, from: endpoint("targets"))
                let fetched = try await (entries, targets)
                guard !fetched.0.isEmpty, !fetched.1.isEmpty else { throw Failure.response }
                index = fetched
            }
            guard let (entries, targets) = index else { throw Failure.response }
            let models = entries.keys.filter { name in
                let key = searchKey(name)
                return terms.allSatisfy { key.contains($0) }
            }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            var results = [EQCatalogMatch]()
            for model in models {
                for measurement in entries[model] ?? [] {
                    for target in targets where target.compatible.contains(where: { $0.matches(measurement) }) {
                        results.append(.init(model: model, target: target.label, provider: measurement.source,
                                             form: measurement.form, rig: measurement.rig, boost: target.bassBoost))
                    }
                }
            }
            if !models.isEmpty && results.isEmpty { throw Failure.incompatible }
            return results
        }

        func load(_ match: EQCatalogMatch) async throws -> HeadphoneEQ {
            var request = endpoint("equalize")
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                // /entries uses JSON null for an unspecified rig; /equalize indexes it by the string "null".
                "name": match.model, "source": match.provider, "rig": match.rig ?? "null", "target": match.target,
                "bass_boost_gain": match.boost.gain, "bass_boost_fc": match.boost.fc, "bass_boost_q": match.boost.q,
                "parametric_eq": true, "parametric_eq_config": "8_PEAKING_WITH_SHELVES",
                "response": ["fr_fields": [String]()]
            ])
            let peq = try await json(Response.self, from: request).parametric_eq
            let bands = try peq.filters.map { filter in
                let kind: EQBandKind
                switch filter.type {
                case "PEAKING": kind = .peak
                case "LOW_SHELF": kind = .lowShelf
                case "HIGH_SHELF": kind = .highShelf
                default: throw Failure.incompatible
                }
                return EQBand(kind: kind, frequency: filter.fc, gain: filter.gain, q: filter.q)
            }
            return try HeadphoneEQ(preamp: peq.preamp, bands: bands).validated()
        }

        private func endpoint(_ path: String) -> URLRequest {
            URLRequest(url: URL(string: "https://autoeq.app")!.appendingPathComponent(path), timeoutInterval: 20)
        }

        private func json<T: Decodable>(_ type: T.Type, from request: URLRequest) async throws -> T {
            let data = try await send(request)
            do { return try JSONDecoder().decode(type, from: data) }
            catch { throw Failure.response }
        }
    }

    private struct Measurement: Decodable {
        let source, form: String
        let rig: String?
        func matches(_ other: Measurement) -> Bool {
            source == other.source && form == other.form && (rig == nil || rig == other.rig)
        }
    }

    private struct Target: Decodable {
        let label: String
        let compatible: [Measurement]
        let bassBoost: EQTargetBoost
    }

    private struct Response: Decodable {
        struct PEQ: Decodable {
            struct Filter: Decodable { let type: String; let fc, q, gain: Double }
            let preamp: Double
            let filters: [Filter]
        }
        let parametric_eq: PEQ
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    private static func request(_ request: URLRequest) async throws -> Data {
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw Failure.response }
            guard (200..<300).contains(http.statusCode) else { throw Failure.http(http.statusCode) }
            let limit = 4 * 1024 * 1024
            guard response.expectedContentLength <= limit else { throw Failure.response }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw Failure.response }
                data.append(byte)
            }
            return data
        } catch let error as URLError where error.code != .cancelled {
            throw Failure.connection(error.localizedDescription)
        }
    }

    private static let preampPattern = try! NSRegularExpression(pattern: #"(?i)^Preamp:\s*(\S+)\s+dB$"#)
    private static let filterPattern = try! NSRegularExpression(
        pattern: #"(?i)^Filter(?:\s+[0-9]+)?:\s*(ON|OFF)\s+(PK|LSC|HSC)\s+Fc\s+(\S+)\s+Hz\s+Gain\s+(\S+)\s+dB\s+Q\s+(\S+)$"#)

    static func parse(_ text: String) throws -> HeadphoneEQ {
        guard text.utf8.count <= importByteLimit else { throw Failure.size }
        var preamp: Double?
        var bands = [EQBand]()
        let input = text.hasPrefix("\u{feff}") ? String(text.dropFirst()) : text
        for (offset, raw) in input.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let line = raw.prefix(while: { $0 != "#" }).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let ns = line as NSString
            let range = NSRange(location: 0, length: ns.length)
            if let match = preampPattern.firstMatch(in: line, range: range), preamp == nil,
               let value = Double(ns.substring(with: match.range(at: 1))), (-30...30).contains(value) {
                preamp = value
            } else if let match = filterPattern.firstMatch(in: line, range: range) {
                func field(_ i: Int) -> String { ns.substring(with: match.range(at: i)) }
                guard let fc = Double(field(3)), let gain = Double(field(4)), let q = Double(field(5)),
                      bands.count < 10, (10...24000).contains(fc), (-30...30).contains(gain), (0.1...20).contains(q)
                else { throw Failure.line(offset + 1) }
                let kind: EQBandKind = field(2).uppercased() == "PK" ? .peak : field(2).uppercased() == "LSC" ? .lowShelf : .highShelf
                bands.append(EQBand(kind: kind, frequency: fc, gain: gain, q: q, enabled: field(1).uppercased() == "ON"))
            } else {
                // Never ignore includes, channel selectors, unsupported filters, or malformed lines.
                throw Failure.line(offset + 1)
            }
        }
        guard !bands.isEmpty else { throw Failure.noFilters }
        return try HeadphoneEQ(preamp: preamp ?? 0, bands: bands).validated()
    }

    private enum Failure: LocalizedError {
        case response, incompatible, connection(String), http(Int), line(Int), noFilters, size
        var errorDescription: String? {
            switch self {
            case .response: L10n.text("eq.catalog.response")
            case .incompatible: L10n.text("eq.catalog.incompatible")
            case .http(let status): L10n.text("eq.catalog.http", status)
            case .connection(let detail): L10n.text("eq.catalog.connection", detail)
            case .line(let line): L10n.text("eq.catalog.line", line)
            case .noFilters: L10n.text("eq.catalog.noFilters")
            case .size: L10n.text("eq.catalog.size")
            }
        }
    }
}
