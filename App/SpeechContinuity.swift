import Accelerate
import Foundation

/// A short-lived acoustic hint for one input stream. Neither identifies a
/// speaker nor establishes intent. Uncertain, mixed and stale turns pass.
@MainActor final class SpeechContinuity {
    private var evidence = Evidence()
    private var lastPacket: ContinuousClock.Instant?
    private var rate = 0
    private enum Fragment { case aligned, low(UInt8), skipHigh }
    private var fragment = Fragment.aligned

    // Integrate source samples into 8 kHz buckets. The only sample buffer is
    // one 40 ms window, independent of the input rate and packet boundaries.
    private var samples = [Double](repeating: 0, count: 320)
    private var phase = 0, sum = 0, count = 0, filled = 0, active = 0

    init() {}

    private var stalled: Bool {
        guard let lastPacket else { return false }
        return lastPacket.duration(to: .now) >= .seconds(1)
    }

    var likelyBackground: Bool { !stalled && evidence.likelyBackground }

    func feed(_ bytes: Data, rate: Int, signal: Bool) {
        guard (8_000...384_000).contains(rate) else { reset(); return }
        if self.rate != rate {
            reset()
            self.rate = rate
        } else if stalled {
            finish(accepted: false) // same stream, preserve byte alignment
        }
        guard !bytes.isEmpty else { return }
        lastPacket = .now
        if signal { evidence.beginSignal() }
        bytes.withUnsafeBytes { raw in
            var i = 0
            switch fragment {
            case .aligned: break
            case .low(let byte):
                consume(Int16(bitPattern: UInt16(byte) | UInt16(raw[0]) << 8), signal)
                i = 1
            case .skipHigh: i = 1
            }
            while i + 1 < raw.count {
                consume(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i, as: Int16.self)), signal)
                i += 2
            }
            fragment = i < raw.count ? .low(raw[i]) : .aligned
        }
    }

    func finish(accepted: Bool) {
        if stalled {
            evidence = Evidence()
            lastPacket = nil
        } else {
            evidence.finish(accepted: accepted)
        }
        // A caption boundary can even split a sample. Discard both halves.
        if case .low = fragment { fragment = .skipHigh }
        clearWindow()
        phase = 0
    }

    func reset() {
        evidence = Evidence()
        lastPacket = nil
        rate = 0
        fragment = .aligned
        clearWindow()
        phase = 0
    }

    private func clearWindow() {
        samples.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        sum = 0; count = 0; filled = 0; active = 0
    }

    private func consume(_ sample: Int16, _ signal: Bool) {
        if signal { active += 1 }
        sum += Int(sample)
        count += 1
        phase += 8_000
        guard phase >= rate else { return }
        phase -= rate
        samples[filled] = Double(sum) / (Double(count) * 32_768)
        sum = 0; count = 0; filled += 1
        guard filled == samples.count else { return }
        let gated = active * 50 >= rate // at least half the window above the caller's gate
        let frame = gated ? samples.withUnsafeMutableBufferPointer { Self.measure($0) } : nil
        evidence.advance(frame, signal: gated)
        clearWindow()
    }

    private static func measure(_ x: UnsafeMutableBufferPointer<Double>) -> Frame? {
        let mean = x.reduce(0, +) / Double(x.count)
        var energy = 0.0, slope = 0.0, curvature = 0.0, previous = 0.0
        for i in x.indices {
            x[i] -= mean
            energy += x[i] * x[i]
            if i == 0 { continue }
            let d = x[i] - x[i - 1]
            slope += d * d
            if i > 1 { curvature += (d - previous) * (d - previous) }
            previous = d
        }
        let power = energy / Double(x.count)
        guard power >= 1e-6, slope > 0, curvature > 0 else { return nil }

        // Normalized autocorrelation over ~73–400 Hz. Prefer the earliest
        // comparable local peak to limit octave slips. Weak peaks abstain.
        // Both inputs point into the same 40 ms window. vDSP reads the
        // overlapping ranges in place and writes to a separate scalar.
        guard let base = x.baseAddress else { return nil }
        var norm = 2 * energy, before = 0.0, last = 0.0, best = 0.0
        var period = 0
        for lag in 1...111 {
            let a = x[lag - 1], b = x[x.count - lag]
            norm -= a * a + b * b
            guard lag >= 19 else { continue }
            var dot = 0.0
            vDSP_dotprD(base, 1, base.advanced(by: lag), 1, &dot, vDSP_Length(x.count - lag))
            let score = 2 * dot / norm
            if lag >= 21, last > before, last >= score, last > best + 0.05 {
                best = last
                period = lag - 1
            }
            before = last
            last = score
        }
        guard best >= 0.70 else { return nil }
        // Relative high-frequency energy of the first differences. Both
        // this coarse brightness measure and periodicity ignore uniform gain.
        return Frame(db: 10 * log10(power), hz: 8_000 / Double(period),
                     brightness: 10 * log10(curvature / slope), periodicity: best)
    }

    struct Frame {
        let db: Double, hz: Double, brightness: Double, periodicity: Double

        func pitchRatio(to other: Frame) -> Double { max(hz, other.hz) / min(hz, other.hz) }
        func similar(to other: Frame) -> Bool {
            pitchRatio(to: other) <= 1.30 && abs(brightness - other.brightness) <= 4
        }
    }

    /// Scalar-only state, clocked by completed 40 ms windows, never by
    /// caption frequency. A final can arrive well after the ~300 ms pause.
    struct Evidence {
        private var references: [Frame] = []
        private var recent: [(tick: Int, frame: Frame)] = []
        private var tick = 0, learned = 0, rejections = 0

        // Separate short triggers can be closer than the pause threshold.
        // Require at least half the intervening windows to be voiced too.
        private var sustained: Bool {
            guard let first = recent.first, let last = recent.last else { return false }
            return recent.count * 2 >= last.tick - first.tick + 1
        }

        mutating func beginSignal() {
            if let last = recent.last, tick - last.tick >= 6 {
                recent.removeAll(keepingCapacity: true)
            }
        }

        mutating func advance(_ frame: Frame?, signal: Bool) {
            if signal { beginSignal() }
            tick += 1
            if tick - learned == 1_500 { references.removeAll(); rejections = 0 } // one minute
            guard signal, let frame, (0.70...1).contains(frame.periodicity),
                  (72...400).contains(frame.hz), (-60...0).contains(frame.db),
                  frame.brightness.isFinite else {
                if let last = recent.last, tick - last.tick >= 25 {
                    recent.removeAll(keepingCapacity: true)
                }
                return
            }
            while let first = recent.first, tick - first.tick >= 25 { recent.removeFirst() }
            recent.append((tick, frame))
        }

        private func mismatch(_ frame: Frame) -> (quiet: Bool, extreme: Bool) {
            var quiet = true, extreme = frame.periodicity >= 0.82
            for ref in references {
                let pitch = frame.pitchRatio(to: ref)
                let color = abs(frame.brightness - ref.brightness)
                quiet = quiet && frame.db <= ref.db - 12 && pitch >= 1.55 && color >= 4
                // At normal level demand a much longer, clearer mismatch.
                // A near-octave pitch estimate is particularly ambiguous.
                extreme = extreme && pitch >= 1.75 && !(1.90...2.10).contains(pitch) && color >= 7
            }
            return (quiet, extreme)
        }

        var likelyBackground: Bool {
            guard references.count == 3, recent.count >= 8, sustained,
                  let last = recent.last?.frame else { return false }
            // Old votes must never outweigh fresh foreground evidence.
            let latest = mismatch(last)
            guard latest.quiet || latest.extreme else { return false }
            var quiet = 0, extreme = 0
            for (_, frame) in recent where frame.similar(to: last) {
                let vote = mismatch(frame)
                if vote.quiet { quiet += 1 }
                if vote.extreme { extreme += 1 }
            }
            return (latest.quiet && quiet >= 8 && quiet * 5 >= recent.count * 4) ||
                   (latest.extreme && extreme >= 14 && extreme * 10 >= recent.count * 9)
        }

        mutating func finish(accepted: Bool) {
            defer { recent.removeAll(keepingCapacity: true) }
            guard accepted else {
                if likelyBackground {
                    rejections += 1
                    if rejections >= 2 { references.removeAll(); rejections = 0 }
                }
                return
            }
            guard recent.count >= 6, sustained else { return }
            func median(_ key: KeyPath<Frame, Double>) -> Double {
                recent.map { $0.frame[keyPath: key] }.sorted()[recent.count / 2]
            }
            let turn = Frame(db: median(\.db), hz: median(\.hz),
                             brightness: median(\.brightness), periodicity: median(\.periodicity))
            guard turn.periodicity >= 0.76,
                  recent.count(where: { $0.frame.similar(to: turn) }) * 3 >= recent.count * 2 else { return }
            // A changed accepted voice or gain invalidates the old baseline.
            if !references.allSatisfy({ $0.similar(to: turn) && abs($0.db - turn.db) <= 10 }) {
                references.removeAll(keepingCapacity: true)
            }
            if references.count == 3 { references.removeFirst() }
            references.append(turn)
            learned = tick
            rejections = 0
        }
    }
}
