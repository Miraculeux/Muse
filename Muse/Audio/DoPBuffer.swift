import CoreAudio
import Foundation

/// Single producer (file worker), single consumer (HAL). Counters live at stable, aligned
/// addresses; full barriers publish bytes before indices. No file IO, locks or allocation in render.
final class DoPBuffer {
    let capacity: Int
    let layout: DoPLayout
    let total: Int64
    private let dsd: Bool
    private let bytes: UnsafeMutableRawPointer
    private let counters = UnsafeMutablePointer<Int64>.allocate(capacity: 4)
    private var tailFrames: UInt64 = 0 // callback only
    private var stride: Int { layout.bytes * 2 }
    var consumed: Int64 { OSAtomicAdd64Barrier(0,counters) }
    var produced: Int64 { OSAtomicAdd64Barrier(0,counters+1) }
    var fault: Int64 { OSAtomicAdd64Barrier(0,counters+2) }
    var drained: Bool { OSAtomicAdd64Barrier(0,counters+3) != 0 }

    init(layout: DoPLayout, total: UInt64, capacity: Int, dsd: Bool = true) {
        self.dsd = dsd
        self.layout = layout
        self.total = Int64(total)
        self.capacity = capacity
        counters.initialize(repeating:0,count:4)
        bytes = .allocate(byteCount:capacity*2*layout.bytes,alignment:64)
        memset(bytes,0,capacity*2*layout.bytes)
    }
    deinit { bytes.deallocate(); counters.deallocate() }
    func invalidate(_ reason: Int64) { _ = OSAtomicCompareAndSwap64Barrier(0,reason,counters+2) }

    func append(_ packet: Data) {
        let w = produced, n = packet.count / stride
        precondition(n <= capacity - Int(w - consumed) && n > 0 && packet.count % stride == 0)
        let at = Int(w % Int64(capacity)), first = min(n,capacity-at)*stride
        packet.withUnsafeBytes { p in
            memcpy(bytes+at*stride,p.baseAddress!,first)
            if first < p.count { memcpy(bytes,p.baseAddress!+first,p.count-first) }
        }
        OSAtomicAdd64Barrier(Int64(n),counters+1)
    }

    func render(_ list: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard fault == 0, buffers.count == 1, buffers[0].mNumberChannels == 2,
              let dest = buffers[0].mData, buffers[0].mDataByteSize > 0,
              Int(buffers[0].mDataByteSize) % stride == 0 else {
            invalidate(1)
            for b in buffers { if let p = b.mData { memset(p,0,Int(b.mDataByteSize)) } }
            return
        }
        let wanted = Int(buffers[0].mDataByteSize)/stride, r = consumed
        let n = min(wanted,Int(produced - r))
        if n < wanted && r + Int64(n) != total {
            invalidate(2)
            memset(dest,0,wanted*stride)
            return
        }
        let at = Int(r % Int64(capacity)), first = min(n,capacity-at)*stride
        memcpy(dest,bytes+at*stride,first)
        if first < n*stride { memcpy(dest+first,bytes,n*stride-first) }
        if n != 0 { OSAtomicAdd64Barrier(Int64(n),counters) }
        // The last partial IO buffer and subsequent drain buffer carry format-specific silence.
        // Do not report finished until the callback *after* the one carrying the final sample.
        if dsd {
            for i in n..<wanted {
                let marker: UInt8 = (UInt64(total) + tailFrames).isMultiple(of:2) ? 5 : 250
                let p = (dest+i*stride).assumingMemoryBound(to:UInt8.self)
                layout.write(p,first:0x69,second:0x69,marker:marker)
                layout.write(p+layout.bytes,first:0x69,second:0x69,marker:marker)
                tailFrames &+= 1
            }
        } else {
            memset(dest+n*stride,0,(wanted-n)*stride)
        }
        if r == total { _ = OSAtomicCompareAndSwap64Barrier(0,1,counters+3) }
    }
}
