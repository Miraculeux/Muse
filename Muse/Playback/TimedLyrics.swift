import Foundation
import Darwin

struct TimedLyrics {
    private(set) var lines: [(time: Double, text: String)] = []
    private init?(_ source: String) throws {
        var offsetMilliseconds = 0.0
        for raw in source.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}")).split(whereSeparator: \.isNewline) {
            try Task.checkCancellation()
            var line = raw.trimmingCharacters(in: .whitespaces)[...]
            if let tag = line.wholeMatch(of: #/\[offset:([+-]?[0-9]+)\]/#.ignoresCase()),
               let milliseconds = Int(tag.1) {
                offsetMilliseconds = Double(milliseconds)
                continue
            }
            var times: [Double] = []
            while let tag = line.prefixMatch(of: #/\[([0-9]+):([0-5][0-9](?:\.[0-9]{1,3})?)\]/#),
                  let minutes = Int(tag.1), let seconds = Double(tag.2) {
                try Task.checkCancellation()
                times.append(Double(minutes) * 60_000 + (seconds * 1000).rounded())
                line = line[tag.range.upperBound...]
            }
            let text = line.trimmingCharacters(in: .whitespaces)
            for time in times { lines.append((time, text)) }
        }
        guard lines.contains(where: { !$0.text.isEmpty }) else { return nil }
        for index in lines.indices { lines[index].time = (lines[index].time - offsetMilliseconds) / 1000 }
        lines.sort { $0.time < $1.time }
    }

    static func load(for audio: URL) throws -> Self? {
        try sidecarData(for: audio).flatMap(decode)
    }

    static func decode(_ data: Data) throws -> Self? {
        guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        guard let source = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return try Self(source)
    }

    private static let limit = 1024 * 1024

    static func sidecarData(for audio: URL, sharing: Bool = false) throws -> Data? {
        guard audio.isFileURL else { return nil }
        let sidecar = audio.deletingPathExtension().appendingPathExtension("lrc")
        let fd = open(sidecar.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (sharing ? O_NOFOLLOW : 0))
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { file.closeFile() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadCorruptFile) }
        guard info.st_size <= limit else { throw CocoaError(.fileReadTooLarge) }
        var data = Data()
        while let chunk = try file.read(upToCount: min(64 * 1024, limit + 1 - data.count)), !chunk.isEmpty {
            try Task.checkCancellation()
            data.append(chunk)
            guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        }
        return data
    }

    func index(at seconds: Double) -> Int? {
        var low = 0, high = lines.count
        while low < high {
            let mid = low + (high - low) / 2
            if lines[mid].time <= seconds { low = mid + 1 } else { high = mid }
        }
        return low > 0 ? low - 1 : nil
    }

    func line(at seconds: Double) -> String? {
        guard let index = index(at: seconds), !lines[index].text.isEmpty else { return nil }
        return lines[index].text
    }
}
