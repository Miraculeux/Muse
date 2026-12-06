import Accelerate
import AudioToolbox
import Foundation
import os

private struct Biquad {
    let b0, b1, b2, a1, a2: Double

    init?(_ band: EQBand, rate: Double) {
        guard band.enabled, band.gain != 0, band.frequency > 0, band.frequency < rate / 2,
              band.q > 0 else { return nil }
        let a = pow(10, band.gain / 40), w = 2 * .pi * band.frequency / rate
        let c = cos(w), alpha = sin(w) / (2 * band.q)
        let u = a + 1, v = a - 1, s = 2 * sqrt(a) * alpha
        let n: (Double, Double, Double), d: (Double, Double, Double)
        switch band.kind {
        case .peak:
            n = (1 + alpha * a, -2 * c, 1 - alpha * a)
            d = (1 + alpha / a, -2 * c, 1 - alpha / a)
        case .lowShelf:
            n = (a * (u - v*c + s), 2*a * (v - u*c), a * (u - v*c - s))
            d = (u + v*c + s, -2 * (v + u*c), u + v*c - s)
        case .highShelf:
            n = (a * (u + v*c + s), -2*a * (v + u*c), a * (u + v*c - s))
            d = (u - v*c + s, 2 * (v - u*c), u - v*c - s)
        }
        (b0, b1, b2, a1, a2) = (n.0/d.0, n.1/d.0, n.2/d.0, d.1/d.0, d.2/d.0)
    }

    func decibels(_ w: Double) -> Double {
        func magnitude(_ x: Double, _ y: Double, _ z: Double) -> Double {
            hypot(x + y*cos(w) + z*cos(2*w), y*sin(w) + z*sin(2*w))
        }
        return 20 * log10(magnitude(b0, b1, b2) / magnitude(1, a1, a2))
    }
}

extension HeadphoneEQ {
    func estimatedPeakDecibels(plotted: [Double], sampleRate: Double) -> Double {
        // A narrow peak can fall between graph points or above the graph's 20 kHz limit.
        let frequencies = [0, sampleRate / 2] + bands.filter { $0.enabled && $0.frequency < sampleRate / 2 }.map(\.frequency)
        return max(plotted.max() ?? -.infinity, responseDecibels(at: frequencies, sampleRate: sampleRate).max() ?? preamp)
    }

    func responseDecibels(at frequencies: [Double], sampleRate: Double) -> [Double] {
        let filters = bands.compactMap { Biquad($0, rate: sampleRate) }
        return frequencies.map { hz in
            filters.reduce(preamp) { $0 + $1.decibels(2 * .pi * min(max(0, hz/sampleRate), 0.5)) }
        }
    }
}

// A bank belongs to one render thread. Double precision matters for low shelves
// at high DAC rates; chunking bounds scratch space regardless of render quantum.
final class EQBank {
    let scale: Double
    let setup: vDSP_biquad_SetupD?
    let channels, delayStride: Int
    private var delays: [Double]
    private var scratch = [Double](repeating: 0, count: 256)

    init?(_ eq: HeadphoneEQ?, gain: Float, rate: Double, channels: Int) {
        let filters = eq?.bands.compactMap { Biquad($0, rate: rate) } ?? []
        scale = Double(gain) * pow(10, (eq?.preamp ?? 0)/20)
        guard channels > 0, scale != 1 || !filters.isEmpty else { return nil }
        self.channels = channels
        let coefficients = filters.flatMap { [$0.b0, $0.b1, $0.b2, $0.a1, $0.a2] }
        setup = filters.isEmpty ? nil : vDSP_biquad_CreateSetupD(coefficients, UInt(filters.count))
        delayStride = 2 * filters.count + 2
        delays = [Double](repeating: 0, count: channels * delayStride)
    }
    deinit { if let setup { vDSP_biquad_DestroySetupD(setup) } }

    func process(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int, reset: Bool) {
        if reset { delays.withUnsafeMutableBufferPointer { $0.update(repeating: 0) } }
        var channel = 0
        for buffer in UnsafeMutableAudioBufferListPointer(list) {
            let stride = Int(buffer.mNumberChannels)
            guard stride > 0, channel + stride <= channels, let data = buffer.mData?.assumingMemoryBound(to: Float.self),
                  frames * stride <= Int(buffer.mDataByteSize) / MemoryLayout<Float>.size else { return }
            for c in 0..<stride {
                let samples = data + c
                if let setup {
                    delays.withUnsafeMutableBufferPointer { delay in
                        scratch.withUnsafeMutableBufferPointer { temp in
                            let block = temp.baseAddress!, history = delay.baseAddress! + (channel + c)*delayStride
                            var offset = 0
                            while offset < frames {
                                let count = min(temp.count, frames - offset), first = samples + offset*stride
                                vDSP_vspdp(first, stride, block, 1, UInt(count))
                                vDSP_biquadD(setup, history, block, 1, block, 1, UInt(count))
                                var gain = scale
                                if gain != 1 { vDSP_vsmulD(block, 1, &gain, block, 1, UInt(count)) }
                                vDSP_vdpsp(block, 1, first, stride, UInt(count))
                                offset += count
                            }
                        }
                    }
                } else {
                    var gain = Float(scale)
                    vDSP_vsmul(samples, stride, &gain, samples, stride, UInt(frames))
                }
            }
            channel += stride
        }
    }
}

// Publish fully prepared banks between render quanta. The callback never waits;
// the former bank returns to the control thread for destruction on its next edit.
final class PCMEqualizer {
    private struct Exchange { var pending: EQBank?; var changed = false }
    private let exchange = OSAllocatedUnfairLock(initialState: Exchange())
    private var active: EQBank?

    func configure(_ eq: HeadphoneEQ?, gain: Float = 1, rate: Double, channels: Int) {
        let bank = EQBank(eq, gain: gain, rate: rate, channels: channels)
        exchange.withLockUnchecked { $0.pending = bank; $0.changed = true }
    }

    func withRenderBank(_ body: (EQBank) -> Void) {
        _ = exchange.withLockIfAvailableUnchecked { state in
            if state.changed { swap(&active, &state.pending); state.changed = false }
        }
        if let active { body(active) }
    }

    @discardableResult
    func process(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int, reset: Bool = false) -> Bool {
        var mayHaveTail = false
        withRenderBank {
            $0.process(list, frames: frames, reset: reset)
            mayHaveTail = $0.setup != nil
        }
        return mayHaveTail
    }
}
