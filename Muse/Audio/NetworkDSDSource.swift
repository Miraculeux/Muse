import Foundation

// Network writes and the exclusive session's non-realtime producer share this bounded FIFO.
final class NetworkDSDSource: IntegerStreamSource {
    let carrier: Double
    let frames: UInt64
    var duration: Double { Double(frames)/carrier }
    private var bufferWindow: LANBufferWindow
    var window: LANBufferWindow { lock.withLock { bufferWindow } }
    private let startupSeconds: Double
    private let lock = NSLock()
    private var chunks: [Data] = []
    private var received: UInt64 = 0, consumed: UInt64 = 0
    private var offset = 0, headIndex = 0
    var buffered: Int { lock.withLock { Int(received-consumed) } }
    var complete: Bool { lock.withLock { received == frames } }
    // Prime two 8 ms producer ticks before starting the exclusive device, not the lookahead window.
    var readyForOutput: Bool {
        UInt64(buffered) >= min(frames, UInt64(ceil(carrier * startupSeconds)))
    }

    func remainingCredits(outstanding: Int) -> Int {
        lock.withLock {
            let remaining = frames-received
            // Each packet (including the separate EOF message) consumes one credit.
            return max(0, Int((remaining+8191)/8192) + 1 - outstanding)
        }
    }

    func needsCredit(outstanding: Int) -> Bool { remainingCredits(outstanding: outstanding) > 0 }

    init(rate: Int, frames: UInt64, maxCredits: Int? = nil, bufferSeconds: Int = PCMHead.seconds,
         startupSeconds: Double = 0.016) throws {
        guard [64,128,256,512].contains(where: { $0 * 44100 == rate }),
              frames > 0, frames <= UInt64(Int64.max), (5...15).contains(bufferSeconds),
              (0.016...5).contains(startupSeconds) else { throw MuseError.message(L10n.text("lan.format")) }
        self.frames = frames; carrier = Double(rate)/16
        self.startupSeconds = startupSeconds
        bufferWindow = LANBufferWindow(rate: carrier, maxCredits: maxCredits, bufferSeconds: bufferSeconds)
    }
    func growBuffer(seconds: Int) {
        precondition((5...15).contains(seconds))
        lock.withLock {
            let larger = LANBufferWindow(rate: carrier, maxCredits: bufferWindow.creditLimit, bufferSeconds: seconds)
            if larger.capacity > bufferWindow.capacity { bufferWindow = larger }
        }
    }
    func append(_ bytes: Data, at frame: UInt64) throws {
        try lock.withLock {
            let n = bytes.count/4
            guard frame == received, (1...8192).contains(n), bytes.count == n*4,
                  UInt64(n) == min(8192, frames-received), Int(received-consumed)+n <= bufferWindow.capacity else {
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
            guard headIndex < chunks.count else { return Data() }
            let head = chunks[headIndex]
            let size = min(limit*4, head.count-offset)
            let data = head.subdata(in: offset..<offset+size)
            offset += size; consumed += UInt64(size/4)
            if offset == head.count {
                chunks[headIndex] = Data(); headIndex += 1; offset = 0
                if headIndex >= 64 && headIndex * 2 >= chunks.count {
                    chunks.removeFirst(headIndex); headIndex = 0
                }
            }
            return data
        }
        return DSDSource.pack(bytes, frame: frame, layout: layout)
    }
}
