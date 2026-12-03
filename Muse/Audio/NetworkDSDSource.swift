import Foundation

// Network writes and the exclusive session's non-realtime producer share this bounded FIFO.
final class NetworkDSDSource: IntegerStreamSource {
    let carrier: Double
    let frames: UInt64
    var duration: Double { Double(frames)/carrier }
    let capacity: Int
    private let lock = NSLock()
    private var chunks: [Data] = []
    private var received: UInt64 = 0, consumed: UInt64 = 0
    private var offset = 0
    var buffered: Int { lock.withLock { Int(received-consumed) } }
    var complete: Bool { lock.withLock { received == frames } }

    init(rate: Int, frames: UInt64) throws {
        guard [64,128,256,512].contains(where: { $0 * 44100 == rate }),
              frames > 0, frames <= UInt64(Int64.max) else { throw MuseError.message(L10n.text("lan.format")) }
        self.frames = frames; carrier = Double(rate)/16
        capacity = Int(carrier) + 4*8192
    }
    func append(_ bytes: Data, at frame: UInt64) throws {
        try lock.withLock {
            let n = bytes.count/4
            guard frame == received, (1...8192).contains(n), bytes.count == n*4,
                  UInt64(n) == min(8192, frames-received), Int(received-consumed)+n <= capacity else {
                throw MuseError.message(L10n.text("lan.format"))
            }
            chunks.append(bytes); received += UInt64(n)
        }
    }
    func seekFrame(_ seconds: Double) throws -> UInt64 {
        guard seconds == 0 else { throw MuseError.message(L10n.text("lan.format")) }
        return 0
    }
    func packet(frame: UInt64, origin: UInt64, limit: Int, layout: DoPLayout) throws -> Data {
        let bytes: Data = try lock.withLock {
            guard frame == consumed, origin == 0, limit > 0 else { throw MuseError.message(L10n.text("lan.format")) }
            guard let head = chunks.first else { return Data() }
            let size = min(limit*4, head.count-offset)
            let data = head.subdata(in: offset..<offset+size)
            offset += size; consumed += UInt64(size/4)
            if offset == head.count { chunks.removeFirst(); offset = 0 }
            return data
        }
        return DSDSource.pack(bytes, frame: frame, layout: layout)
    }
}
