import AudioAppKit
import Foundation
import Testing

/// The peak catcher and its parts: the look-ahead dip never above what it answers and its live form the offline one
/// late, the split landing a peak exactly at any glue, the gain table monotone, and the whole catcher never putting a
/// sample over its threshold whatever its glue and colour, leaving a stream that made no peak alone, and the same in
/// blocks of any size. The guarantees of `tests/test_peaks.py`, which the catcher is the real-time form of.
@Suite struct PeakCatcherTests {
    static let rate = 44_100.0

    /// A random number generator that gives the same numbers on every run.
    struct Noise {
        var state: UInt64
        mutating func uniform() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }

        mutating func normal() -> Double {
            let u = max(uniform(), 1e-12), v = uniform()
            return (-2 * log(u)).squareRoot() * cos(2 * Double.pi * v)
        }
    }

    /// Four streams as `tests/test_peaks.py` makes them: drums, decaying noise hits every 0.25 s; bass, a 55 Hz sine;
    /// instruments, soft noise; vocals, a steady 300 Hz tone. The right side is 0.9 of the left.
    static func groups(seconds: Double = 4, seed: UInt64 = 1) -> [[[Float]]] {
        var noise = Noise(state: seed)
        let n = Int(seconds * rate)
        var drums = [Double](repeating: 0, count: n)
        let length = Int(0.08 * rate)
        var start = Int(0.1 * rate)
        while start < n - length {
            let level = 0.6 + 0.4 * noise.uniform()
            for index in 0..<length { drums[start + index] += level * exp(-Double(index) / (0.01 * rate)) * noise.normal() }
            start += Int(0.25 * rate)
        }
        let bass = (0..<n).map { 0.2 * sin(2 * Double.pi * 55 * Double($0) / rate) }
        let instruments = (0..<n).map { _ in 0.05 * noise.normal() }
        let vocals = (0..<n).map { 0.15 * sin(2 * Double.pi * 300 * Double($0) / rate) }
        return [drums, bass, instruments, vocals].map { stream in [stream.map { Float($0) }, stream.map { Float(0.9 * $0) }] }
    }

    static func mix(_ streams: [[[Float]]]) -> [[Double]] {
        let frames = streams[0][0].count
        return (0..<2).map { side in (0..<frames).map { frame in streams.reduce(0.0) { $0 + Double($1[side][frame]) } } }
    }

    static func peak(_ mix: [[Double]]) -> Double { mix.flatMap { $0 }.map(abs).max() ?? 0 }

    /// A curve like a tape's: straight at first, bending into a ceiling.
    static let curve = ShapingCurve.integrating(knots: [0, 0.3, 0.8, 1.5, 3, 6], slopes: [1, 0.99, 0.8, 0.4, 0.08, 0.0])!

    @Test func theDipIsNeverAboveWhatItAnswersAndTheLiveFormIsTheOfflineOneLate() {
        var noise = Noise(state: 3)
        let required = (0..<5_000).map { _ in noise.uniform() < 0.01 ? 0.2 + 0.8 * noise.uniform() : 1.0 }
        for length in [1, 7, 64, 128] {
            let offline = LookAheadDip.offline(required, length: length)
            #expect(zip(offline, required).allSatisfy { $0 <= $1 + 1e-12 }, "length \(length)")
            let dip = LookAheadDip(length: length)
            defer { dip.free() }
            let live = required.map { dip.next($0) }
            #expect(dip.latency == length - 1)
            // After the first window, where the offline form covers a dip at the very start that the live one has not heard of.
            for t in (2 * length)..<required.count { #expect(abs(live[t] - offline[t - (length - 1)]) < 1e-12, "length \(length) at \(t)") }
            if length > 1, let first = required.firstIndex(where: { $0 < 1 }) {
                #expect(offline[..<max(first - length + 1, 0)].allSatisfy { abs($0 - 1) < 1e-9 })
            }
        }
    }

    @Test func theSplitLandsEveryPeakExactlyAtAnyGlueAndLeavesWhatPullsAgainstItAlone() {
        let streams = Self.groups(seconds: 1)
        let mix = Self.mix(streams)
        let threshold = Self.peak(mix) * pow(10, -6.0 / 20)
        let split = SourceSplit(capacity: 4)
        defer { split.free() }
        var sample = [Double](repeating: 0, count: 8), gains = [Double](repeating: 1, count: 4)
        for glue in [0.0, 0.3, 1.0] {
            var worst = 0.0, touched = 0
            for frame in 0..<mix[0].count {
                for k in 0..<4 { for side in 0..<2 { sample[2 * k + side] = Double(streams[k][side][frame]) } }
                let any = split.gains(sample, count: 4, threshold: threshold, glue: glue, floor: 0.05, weights: nil, into: &gains)
                if any { touched += 1 }
                for side in 0..<2 {
                    var y = 0.0
                    for k in 0..<4 { y += gains[k] * sample[2 * k + side] }
                    worst = max(worst, abs(y))
                }
                #expect(gains.allSatisfy { $0 > 0 && $0 <= 1 })
                if glue == 1, any { #expect(gains.allSatisfy { abs($0 - gains[0]) < 1e-12 }) }
            }
            #expect(touched > 0)
            #expect(worst <= threshold * (1 + 1e-9), "glue \(glue): \(worst) against \(threshold)")
        }
    }

    @Test func aGainTableIsMonotoneOrRefused() throws {
        let table = GainTable.catchAndRelease(sampleRate: Self.rate)
        let monotone = table.rows.allSatisfy { $0.isMonotone }
        #expect(monotone)
        // Asked for more, it never gives less.
        let rising = (0..<300).map { Double($0) * 0.1 }
        let asked = rising.map { needed -> Double in
            let held = UnsafeMutablePointer<Double>.allocate(capacity: table.rows.count)
            held.initialize(repeating: 0, count: table.rows.count)
            defer { held.deallocate() }
            return table.numbers.reduction(needed, held: held)
        }
        #expect(zip(asked, asked.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(zip(asked, rising).allSatisfy { $0 >= $1 })
        // The release lets go after a hit, and never under what is needed now.
        let series = [6.0] + [Double](repeating: 0, count: 20_000)
        let released = table.reductions(series)
        #expect(released[0] == 6 && released[100] > 0 && released[100] < 6 && released[19_999] < 0.01)
        #expect(zip(released, released.dropFirst()).dropFirst().allSatisfy { $0 >= $1 })
        // Falling values, or bins that do not rise, are refused.
        #expect(GainTable([GainTableRow(.peak(milliseconds: 10), bins: [0, 1, 2], values: [0, 2, 1])], sampleRate: Self.rate) == nil)
        #expect(GainTable([GainTableRow(.mean(milliseconds: 10), bins: [0, 2, 1], values: [0, 1, 2])], sampleRate: Self.rate) == nil)
        let ruled = try #require(GainTable.rule([(.peak(milliseconds: 20), 4, 0.5), (.mean(milliseconds: 300), 0, 2)], kneeDB: 2, sampleRate: Self.rate))
        let ruledMonotone = ruled.rows.allSatisfy { $0.isMonotone }
        #expect(ruledMonotone && ruled.rows[0].values.first == 0)
    }

    /// The catcher with no glue and no colour, worked out offline over the whole stretch as `heart/peaks.py`'s `catch` does.
    static func offlineCatch(_ streams: [[[Float]]], threshold: Double, lookAhead: Int = 128, lastStage: Int = 64) -> [[Double]] {
        let n = streams.count, frames = streams[0][0].count
        let split = SourceSplit(capacity: n)
        defer { split.free() }
        let table = GainTable.catchAndRelease(sampleRate: rate)
        var required = [[Double]](repeating: [Double](repeating: 1, count: frames), count: n)
        var sample = [Double](repeating: 0, count: 2 * n), gains = [Double](repeating: 1, count: n)
        for frame in 0..<frames {
            for k in 0..<n { for side in 0..<2 { sample[2 * k + side] = Double(streams[k][side][frame]) } }
            split.gains(sample, count: n, threshold: threshold, glue: 0, floor: 0.05, weights: nil, into: &gains)
            for k in 0..<n { required[k][frame] = gains[k] }
        }
        let dips = (0..<n).map { k -> [Double] in
            let needed = required[k].map { $0 < 1 ? -20 * log10($0) : 0 }
            return LookAheadDip.offline(table.reductions(needed).map { pow(10, -$0 / 20) }, length: lookAhead)
        }
        var y = [[Double]](repeating: [Double](repeating: 0, count: frames), count: 2)
        for side in 0..<2 { for frame in 0..<frames { for k in 0..<n { y[side][frame] += dips[k][frame] * Double(streams[k][side][frame]) } } }
        let last = LookAheadDip.offline((0..<frames).map { frame in
            let peak = max(abs(y[0][frame]), abs(y[1][frame]))
            return peak > threshold ? threshold / peak : 1
        }, length: lastStage)
        var out = [[Double]](repeating: [Double](repeating: 0, count: frames), count: 2)
        for side in 0..<2 { for frame in 0..<frames { for k in 0..<n { out[side][frame] += dips[k][frame] * last[frame] * Double(streams[k][side][frame]) } } }
        return out
    }

    static let policy = [1.0, 0.0, 0.5, 0.0]

    static func rests(_ streams: [[[Float]]], curve: ShapingCurve) -> [Double] {
        streams.map { stream in Double(stream.flatMap { $0 }.map(abs).max() ?? 0) / curve.linearTop }
    }

    @Test func theCatchIsTheOfflineFormLateAndLandsExactly() {
        let streams = Self.groups(seconds: 2)
        let mix = Self.mix(streams)
        let threshold = Self.peak(mix) * pow(10, -6.0 / 20)
        let offline = Self.offlineCatch(streams, threshold: threshold)
        let tables = PeakCatcherTables.standard(sampleRate: Self.rate, curve: Self.curve)
        let settings = PeakCatcherSettings(threshold: threshold, glue: 0, colour: 0, knee: threshold)
        let live = PeakCatcher.render(streams, settings: settings, policy: Self.policy, rests: Self.rests(streams, curve: Self.curve), tables: tables)
        let latency = live.latency
        #expect(latency == 127 + 31 + 127 + 63)
        var worst = 0.0
        for frame in (4 * 128)..<(mix[0].count - latency) {
            worst = max(worst, abs(Double(live.left[frame + latency]) - offline[0][frame]), abs(Double(live.right[frame + latency]) - offline[1][frame]))
        }
        // Single precision on the way out, double inside.
        #expect(worst < 1e-6, "\(worst)")
        let over = (live.left + live.right).map { Double(abs($0)) }.max() ?? 0
        #expect(over <= threshold * (1 + 1e-6))
    }

    @Test func noSampleIsOverTheThresholdAtAnyGlueOrColour() {
        let streams = Self.groups(seconds: 3)
        let mix = Self.mix(streams)
        let threshold = Self.peak(mix) * pow(10, -6.0 / 20)
        let tables = PeakCatcherTables.standard(sampleRate: Self.rate, curve: Self.curve)
        let rests = Self.rests(streams, curve: Self.curve)
        // The glue's knee: the mix's loud level, about where the threshold is.
        let knee = threshold * pow(10, -4.0 / 20)
        for (glue, colour) in [(0.0, 0.0), (0.5, 0.0), (1.0, 0.0), (0.0, 1.0), (0.5, 0.5), (1.0, 1.0)] {
            for (oversamples, gated, pressure) in [(true, true, false), (false, false, false), (false, true, true), (true, false, false)] {
                var settings = PeakCatcherSettings(threshold: threshold, glue: glue, colour: colour, knee: knee)
                settings.oversamples = oversamples
                settings.gated = gated
                settings.drivesWithPressure = pressure
                let out = PeakCatcher.render(streams, settings: settings, policy: Self.policy, rests: rests, tables: tables)
                let peak = (out.left + out.right).map { Double(abs($0)) }.max() ?? 0
                #expect(peak <= threshold * (1 + 1e-6), "glue \(glue) colour \(colour) oversampled \(oversamples) gated \(gated): \(peak) against \(threshold)")
                #expect(peak > 0.5 * threshold)
                if glue == 0 { #expect(out.counts[4].deepestDB == 0) } else { #expect(out.counts[4].deepestDB > 0) }
            }
        }
    }

    @Test func atNoGlueAStreamThatMadeNoPeakIsLeftAloneAndGlueMovesEveryone() {
        let streams = Self.groups()
        let mix = Self.mix(streams)
        let threshold = Self.peak(mix) * pow(10, -6.0 / 20)
        let tables = PeakCatcherTables.standard(sampleRate: Self.rate, curve: Self.curve)
        let rests = Self.rests(streams, curve: Self.curve)
        let plain = PeakCatcher.render(streams, settings: PeakCatcherSettings(threshold: threshold, glue: 0, colour: 0, knee: threshold), policy: Self.policy, rests: rests, tables: tables)
        let drums = plain.counts[0].deepestDB, vocals = plain.counts[3].deepestDB
        #expect(drums > 3, "\(drums)")
        #expect(vocals < 0.5 * drums, "\(vocals) against \(drums)")
        let glued = PeakCatcher.render(streams, settings: PeakCatcherSettings(threshold: threshold, glue: 1, colour: 0, knee: threshold * pow(10, -6.0 / 20)), policy: Self.policy,
                                       rests: rests, tables: tables)
        #expect(glued.counts[3].meanDB > plain.counts[3].meanDB)
        #expect(glued.counts[4].meanDB > 0)
    }

    @Test func blocksOfAnySizeGiveTheSameOutput() {
        let streams = Self.groups(seconds: 1.5)
        let threshold = Self.peak(Self.mix(streams)) * pow(10, -6.0 / 20)
        let tables = PeakCatcherTables.standard(sampleRate: Self.rate, curve: Self.curve)
        let rests = Self.rests(streams, curve: Self.curve)
        let settings = PeakCatcherSettings(threshold: threshold, glue: 0.5, colour: 0.5, knee: threshold * pow(10, -4.0 / 20))
        let big = PeakCatcher.render(streams, settings: settings, policy: Self.policy, rests: rests, tables: tables, block: 512)
        let small = PeakCatcher.render(streams, settings: settings, policy: Self.policy, rests: rests, tables: tables, block: 37)
        #expect(big.left == small.left && big.right == small.right)
    }

    @Test func theShaperPassesWhatItDoesNotTouchUntouchedAndShapesWhereItActs() {
        let curve = Self.curve
        let shaper = CurveShaper()
        defer { shaper.free() }
        var noise = Noise(state: 9)
        let input = (0..<4_000).map { _ in 0.3 * noise.normal() }
        var out = [Double](repeating: 0, count: 2)
        // At rest everywhere: a delay of `latency`, to the bit, oversampled or not.
        for oversamples in [true, false] {
            shaper.reset()
            for (index, x) in input.enumerated() {
                shaper.next(x, -x, rho: 1, rest: 10, position: index, oversamples: oversamples, gated: true, curve.numbers, into: &out)
                let expected = index >= CurveShaper.latency ? input[index - CurveShaper.latency] : 0
                #expect(out[0] == expected && out[1] == -expected)
            }
        }
        // Not gated and not oversampled: the curve at the clip level on every sample, late.
        shaper.reset()
        let rest = 0.5
        for (index, x) in input.enumerated() {
            shaper.next(x, x, rho: 0.7, rest: rest, position: index, oversamples: false, gated: false, curve.numbers, into: &out)
            if index >= CurveShaper.latency {
                let kap = 0.7 * rest, v = input[index - CurveShaper.latency]
                #expect(abs(out[0] - kap * curve.value(v / kap)) < 1e-15)
            }
        }
        // Oversampled where it acts: close to the curve at the ordinary rate (the filters' passband and the folding apart).
        shaper.reset()
        var near = 0.0, energy = 0.0
        let slow = (0..<4_000).map { 0.4 * sin(2 * Double.pi * 200 * Double($0) / Self.rate) }
        for (index, x) in slow.enumerated() {
            shaper.next(x, x, rho: 0.5, rest: 1, position: index, oversamples: true, gated: true, curve.numbers, into: &out)
            if index >= 200 {
                let v = slow[index - CurveShaper.latency], expected = 0.5 * curve.value(v / 0.5)
                near += (out[0] - expected) * (out[0] - expected)
                energy += expected * expected
            }
        }
        #expect(10 * log10(near / energy) < -40)
        // The curve's inverse ratio: the level at which f(v) / v is q, found again.
        for q in [0.9, 0.7, 0.5, 0.3] {
            let v = curve.numbers.level(forRatio: q)
            #expect(abs(curve.value(v) / v - q) < 1e-3)
        }
        #expect(curve.linearTop > 0.2 && curve.linearTop < 1)
    }
}
