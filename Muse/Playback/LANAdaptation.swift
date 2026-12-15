import Foundation

enum LANEncoding: String, Codable { case pcm, flac, aac, dsd }

struct LANStreamProfile: Codable, Equatable {
    let encoding: LANEncoding
    let rate: Int
    let channels: Int
    var bitRate: Int = 0

    var estimatedBitRate: Double {
        switch encoding {
        case .aac: return Double(bitRate)
        case .dsd: return Double(rate) * Double(channels)
        case .pcm: return Double(rate) * Double(channels) * 32
        case .flac: return Double(rate) * Double(channels) * 24
        }
    }
    var frameRate: Double { Double(rate) / (encoding == .dsd ? 16 : 1) }
}

struct LANFormatCapability: Codable, Equatable {
    let encoding: LANEncoding
    let minimumRate: Int
    let maximumRate: Int
    let rates: [Int]
    let channels: [Int]
    let bitRates: [Int]

    func supports(_ profile: LANStreamProfile) -> Bool {
        encoding == profile.encoding && profile.rate >= minimumRate && profile.rate <= maximumRate
            && (rates.isEmpty || rates.contains(profile.rate)) && channels.contains(profile.channels)
            && (encoding == .aac ? bitRates.contains(profile.bitRate) : profile.bitRate == 0)
    }
}

struct LANCapabilities: Codable, Equatable {
    static let pcmSourceRates = 8000.0...768000.0
    static let pcmWireRates = 8000...384000
    let version: Int
    let receive: [LANFormatCapability]
    let send: [LANFormatCapability]
    let adaptive: Bool
    let allowDSDConversion: Bool
    let maximumBufferSeconds: Int
    var pcmTCP: Bool?
    var lrc: Bool?
    var continuousDSD: Bool?
    // nil denotes a legacy peer; an empty list supports negotiation without a DAC constraint.
    var dacRates: [Int]?

    static func mac(dopRates: [Int], adaptive: Bool, allowDSDConversion: Bool) -> Self {
        let pcm = LANFormatCapability(encoding: .pcm, minimumRate: pcmWireRates.lowerBound, maximumRate: pcmWireRates.upperBound,
                                      rates: [], channels: [1, 2], bitRates: [])
        let flac = LANFormatCapability(encoding: .flac, minimumRate: pcmWireRates.lowerBound, maximumRate: pcmWireRates.upperBound,
                                       rates: [], channels: [1, 2], bitRates: [])
        let monoAAC = LANFormatCapability(encoding: .aac, minimumRate: 48000, maximumRate: 48000,
                                          rates: [48000], channels: [1], bitRates: [192000])
        let stereoAAC = LANFormatCapability(encoding: .aac, minimumRate: 48000, maximumRate: 48000,
                                            rates: [48000], channels: [2], bitRates: [192000, 256000, 320000])
        func dsd(_ rates: [Int]) -> LANFormatCapability {
            LANFormatCapability(encoding: .dsd, minimumRate: 2822400, maximumRate: 22579200,
                                rates: rates, channels: [2], bitRates: [])
        }
        let common = [pcm, flac, monoAAC, stereoAAC]
        return Self(version: 1, receive: common + (dopRates.isEmpty ? [] : [dsd(dopRates)]),
                    send: common + [dsd([2822400, 5644800, 11289600, 22579200])],
                    adaptive: adaptive, allowDSDConversion: allowDSDConversion,
                    maximumBufferSeconds: adaptive ? 15 : 5, pcmTCP: true, lrc: true, continuousDSD: true, dacRates: [])
    }

    func validate() throws {
        if let dacRates {
            guard dacRates.count <= 32, dacRates.allSatisfy(Self.pcmWireRates.contains),
                  Set(dacRates).count == dacRates.count else { throw MuseError.message(L10n.text("lan.format")) }
        }
        guard version == 1, (5...15).contains(maximumBufferSeconds), receive.count <= 8, send.count <= 8 else {
            throw MuseError.message(L10n.text("lan.format"))
        }
        for format in receive + send {
            guard format.minimumRate > 0, format.maximumRate >= format.minimumRate,
                  format.maximumRate <= 22579200, format.rates.count <= 32,
                  format.rates.allSatisfy({ (format.minimumRate...format.maximumRate).contains($0) }),
                  !format.channels.isEmpty, format.channels.count <= 2,
                  format.channels.allSatisfy({ (1...2).contains($0) }),
                  format.bitRates.count <= 16, format.bitRates.allSatisfy({ (192000...320000).contains($0) }),
                  format.encoding != .dsd || !format.rates.isEmpty else {
                throw MuseError.message(L10n.text("lan.format"))
            }
        }
    }

    func accepts(_ profile: LANStreamProfile, from peer: Self) -> Bool {
        receive.contains { $0.supports(profile) } && peer.send.contains { $0.supports(profile) }
    }

    func profiles(rate: Int, channels: Int, dsd: Bool, flac: Bool, peer: Self) throws -> [LANStreamProfile] {
        try validate(); try peer.validate()
        guard rate > 0, dsd || Self.pcmSourceRates.contains(Double(rate)), (1...2).contains(channels) else {
            throw MuseError.message(L10n.text("lan.format"))
        }
        if !dsd, !Self.pcmWireRates.contains(rate), peer.dacRates == nil {
            throw MuseError.message(L10n.text("lan.noCompatibleFormat"))
        }
        let input = dsd ? LANDSDPCMReader.rate : rate
        let original = LANStreamProfile(encoding: dsd ? .dsd : (flac ? .flac : .pcm), rate: rate, channels: channels)
        var choices = [original]
        if flac && !dsd { choices.append(.init(encoding: .pcm, rate: rate, channels: channels)) }
        if dsd && allowDSDConversion {
            choices.append(.init(encoding: .pcm, rate: input, channels: channels))
        }
        if adaptive && (!dsd || allowDSDConversion) {
            let family = input.isMultiple(of: 44100) ? [88200, 48000] : [96000, 48000]
            choices += family.filter { $0 < input }.map { .init(encoding: .pcm, rate: $0, channels: channels) }
            choices += (channels == 1 ? [192000] : [320000, 256000, 192000]).map {
                .init(encoding: .aac, rate: 48000, channels: channels, bitRate: $0)
            }
        }
        var supported = choices.filter { accepts($0, from: peer) }
        if let dacRates, !dacRates.isEmpty, !dsd || allowDSDConversion {
            let legacyPCM = supported.filter { $0.encoding == .pcm }
            let pcm = dacRates.map { LANStreamProfile(encoding: .pcm, rate: $0, channels: channels) }
                .filter { accepts($0, from: peer) && (peer.dacRates != nil || legacyPCM.contains($0)) }
            let ordered = Self.preferredPCM(pcm, input: input)
            if let best = ordered.first {
                supported = supported.filter { $0.encoding == .dsd || ($0.encoding == .flac && dacRates.contains($0.rate)) }
                supported.append(best)
                if adaptive {
                    var previous = best.rate
                    for profile in ordered.dropFirst() where profile.rate < previous {
                        supported.append(profile)
                        previous = profile.rate
                    }
                    supported += choices.filter { $0.encoding == .aac && accepts($0, from: peer) }
                }
            } else if supported.contains(where: { $0.rate == input && ($0.encoding == .pcm || $0.encoding == .flac) }) {
                // With no common DAC rate, preserve the source and let the client convert once.
                supported.removeAll { $0.encoding == .pcm && $0.rate != input }
            }
        }
        guard !supported.isEmpty else { throw MuseError.message(L10n.text("lan.noCompatibleFormat")) }
        return supported
    }

    private static func preferredPCM(_ profiles: [LANStreamProfile], input: Int) -> [LANStreamProfile] {
        func family(_ rate: Int) -> Int {
            if rate.isMultiple(of: 11025) { return 44100 }
            if rate.isMultiple(of: 8000) || rate.isMultiple(of: 12000) { return 48000 }
            return rate
        }
        return profiles.sorted { lhs, rhs in
            let a = lhs.rate, b = rhs.rate
            let sameA = family(a) == family(input), sameB = family(b) == family(input)
            if sameA != sameB { return sameA }
            if (a <= input) != (b <= input) { return a <= input }
            return a <= input ? a > b : a < b
        }
    }
}

struct LANStreamRequest: Codable {
    var profile: LANStreamProfile
    let capabilities: LANCapabilities
    let bufferSeconds: Int
    var directTCP = true
    var windowed = true
    var pcmTCP: Bool?
    var dsdSuccessors: [UUID]?

    func validateSuccessors(server: LANCapabilities) throws {
        guard let dsdSuccessors else { return }
        guard profile.encoding == .dsd, capabilities.continuousDSD == true, server.continuousDSD == true,
              (1...LANDSDPart.maximumSuccessors).contains(dsdSuccessors.count) else {
            throw MuseError.message(L10n.text("lan.format"))
        }
    }
}

struct LANDSDPart: Codable, Equatable {
    static let maximumSuccessors = DSDAlbumSource.maximumSuccessors
    let id: UUID
    let frames: UInt64

    static func validate(_ parts: [Self], requested: [UUID], total: UInt64) throws {
        guard (2...(maximumSuccessors + 1)).contains(parts.count), parts.count <= requested.count,
              total <= UInt64(Int64.max) else { throw MuseError.message(L10n.text("lan.format")) }
        var remaining = total
        for (part, id) in zip(parts, requested) {
            guard part.id == id, part.frames > 0, part.frames <= remaining else {
                throw MuseError.message(L10n.text("lan.format"))
            }
            remaining -= part.frames
        }
        guard remaining == 0 else { throw MuseError.message(L10n.text("lan.format")) }
    }
}

struct LANNetworkSample {
    let bandwidth: Double?
    let mediaBitRate: Double?
    let bufferedSeconds: Double
    let underruns: Int
}

struct LANNetworkMeter {
    private var bytes: Int64 = 0, previousBytes: Int64 = 0
    private var mediaSeconds = 0.0, previousMediaSeconds = 0.0
    private var activeSince: Double?
    private var activeSeconds = 0.0, previousActiveSeconds = 0.0
    private var bandwidth: Double?
    private var mediaBitRate: Double?

    mutating func requests(_ outstanding: Int, now: Double) {
        if outstanding > 0, activeSince == nil { activeSince = now }
        if outstanding == 0, let start = activeSince {
            activeSeconds += max(0, now - start); activeSince = nil
        }
    }
    mutating func received(bytes: Int, frames: Int, rate: Double) {
        self.bytes += Int64(bytes)
        mediaSeconds += Double(frames) / rate
    }
    mutating func probe(bytes: Int, elapsed: Double) {
        guard elapsed > 0 else { return }
        bandwidth = Double(bytes) * 8 / elapsed
    }
    mutating func sample(now: Double, bufferedSeconds: Double, underruns: Int) -> LANNetworkSample {
        let active = activeSeconds + (activeSince.map { max(0, now - $0) } ?? 0)
        let elapsed = active - previousActiveSeconds
        let delta = Double(bytes - previousBytes) * 8
        let media = mediaSeconds - previousMediaSeconds
        if elapsed >= 0.01 {
            let measured = delta / elapsed
            bandwidth = bandwidth.map { $0 * 0.5 + measured * 0.5 } ?? measured
        }
        if media > 0 {
            let measured = delta / media
            mediaBitRate = mediaBitRate.map { $0 * 0.75 + measured * 0.25 } ?? measured
        }
        previousBytes = bytes; previousMediaSeconds = mediaSeconds; previousActiveSeconds = active
        return LANNetworkSample(bandwidth: bandwidth, mediaBitRate: mediaBitRate,
                                bufferedSeconds: bufferedSeconds, underruns: underruns)
    }
}

struct LANAdaptivePlayback {
    enum Action: Equatable { case buffer(Int), profile(LANStreamProfile), insufficient }
    var songID: String
    var choices: [LANStreamProfile]
    private(set) var profile: LANStreamProfile
    private(set) var bufferSeconds = 5
    private var badSamples = 0, healthySamples = 0, previousUnderruns = 0
    private var lastChange = -Double.infinity
    private var originalBitRate: Double?

    init(songID: String, choices: [LANStreamProfile]) {
        precondition(!choices.isEmpty)
        self.songID = songID; self.choices = choices; profile = choices[0]
    }
    mutating func restart() { badSamples = 0; healthySamples = 0; previousUnderruns = 0 }
    mutating func select(_ selected: LANStreamProfile, now: Double) {
        precondition(choices.contains(selected))
        profile = selected; lastChange = now; restart()
    }
    mutating func fallback(_ selected: LANStreamProfile) {
        if let index = choices.firstIndex(of: profile) {
            choices.remove(at: index)
            if !choices.contains(selected) { choices.insert(selected, at: index) }
        }
        profile = selected; originalBitRate = nil; restart()
    }
    mutating func fallbackFromDSD() -> Bool {
        guard profile.encoding == .dsd,
              let selected = choices.first(where: { $0.encoding != .dsd }) else { return false }
        fallback(selected)
        return true
    }
    mutating func update(_ sample: LANNetworkSample, now: Double, maximumBuffer: Int, urgent: Bool = false) -> Action? {
        if profile == choices.first, let rate = sample.mediaBitRate { originalBitRate = rate }
        let underrun = sample.underruns > previousUnderruns
        previousUnderruns = sample.underruns
        let required = sample.mediaBitRate ?? profile.estimatedBitRate
        let slow = sample.bandwidth.map { $0 < required * 1.15 } ?? false
        if urgent || underrun || (sample.bufferedSeconds < 1.5 && slow) {
            badSamples += 1; healthySamples = 0
            if !urgent, bufferSeconds < maximumBuffer {
                bufferSeconds = min(maximumBuffer, bufferSeconds + 5)
                return .buffer(bufferSeconds)
            }
            guard urgent || badSamples >= 3 else { return nil }
            guard let index = choices.firstIndex(of: profile) else { return .insufficient }
            let comparisonRate = profile.encoding == .flac ? required : profile.estimatedBitRate
            let lower = choices.dropFirst(index + 1).filter {
                $0.estimatedBitRate < comparisonRate * ($0.encoding == .pcm ? 1 : 0.9)
            }
            let candidate = sample.bandwidth.flatMap { bandwidth in
                lower.first {
                    $0.encoding == .pcm ? $0.estimatedBitRate * 1.15 <= bandwidth : $0.estimatedBitRate <= bandwidth * 0.65
                } ?? lower.min { $0.estimatedBitRate < $1.estimatedBitRate }
            }
            if let selected = candidate ?? lower.first {
                profile = selected; lastChange = now; badSamples = 0
                return .profile(selected)
            }
            if urgent || badSamples >= 6 { return .insufficient }
        } else {
            if sample.bufferedSeconds >= 3, !slow { healthySamples += 1 } else { healthySamples = 0 }
            // Rebuffering alone is not recovery: require sustained spare bandwidth.
            if healthySamples >= 3 { badSamples = 0 }
            guard healthySamples >= 20, now - lastChange >= 30, let bandwidth = sample.bandwidth,
                  let index = choices.firstIndex(of: profile), index > 0 else { return nil }
            if let higher = choices.prefix(index).first(where: {
                let needed = $0 == choices.first ? originalBitRate ?? $0.estimatedBitRate : $0.estimatedBitRate
                return bandwidth > needed * 1.7
            }) {
                profile = higher; lastChange = now; healthySamples = 0
                return .profile(higher)
            }
        }
        return nil
    }
}
