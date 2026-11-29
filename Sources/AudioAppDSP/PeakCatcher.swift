import AudioAppCore
import AudioAppRealtime
import Darwin
import Foundation

// A look-ahead peak catcher over N streams that sum to a mix, with program-dependent glue and colour: the mix is
// brought under a threshold T, the dip taken off the streams that make each peak, and no sample of the output is
// ever over T. Three shares of the reduction, one after the other (a fourth, density, would sit between the first
// and the second and leave the rest as they are):
//
//   1. Glue (`GlueFollower`): a slow gain shared by every stream, from the mix's held peak and its pressure.
//   2. Colour: of what still stands over T, a share taken by a saturation curve on the streams that make the peak
//      (`SourceSplit` at no glue says how much each needs; the share is Colour x the stream's policy, x a drive that
//      follows pressure if asked). The clip level that takes a sample down by that much is held at its lowest ahead
//      of the sample and Hann-averaged (`LookAheadDip`), so it is never above what the sample needs, and the stream
//      goes through the curve at it (`CurveShaper`).
//   3. The catch: what is left over T, taken by a dip on the streams that make it (`SourceSplit`), through the gain
//      law's table (`GainTable`: the catch and its release) and the look-ahead dip; then a last stage common to all
//      streams, a look-ahead dip of its own over their sum, which makes the landing exact: a stream that opposes a
//      peak and dips for a neighbouring one can raise it, and scaling everything by a number under 1 cannot.
//
// Live, each look-ahead makes the output later: (L - 1) for the colour's dip, the shaper's 31, (L - 1) for the catch,
// (L2 - 1) for the last stage, whatever the settings, so that a knob turned never moves the output in time. The
// arithmetic of every part is `heart/peaks.py`'s `catch_program` in its order, so that the two agree to rounding.

/// What the catcher works by that is fixed for a session: its tables and the curve. Never written after it is made.
public final class PeakCatcherTables: @unchecked Sendable {
    public let gainTable: GainTable
    public let glue: GlueTables
    /// The colour's curve; without one there is no colour.
    public let curve: ShapingCurve?

    public init(gainTable: GainTable, glue: GlueTables, curve: ShapingCurve?) {
        self.gainTable = gainTable
        self.glue = glue
        self.curve = curve
    }

    /// The tables the desk's design recommends: the catch with a 15 ms release, and the glue's rule.
    public static func standard(sampleRate: Double, curve: ShapingCurve?) -> PeakCatcherTables {
        PeakCatcherTables(gainTable: .catchAndRelease(sampleRate: sampleRate), glue: .rule(sampleRate: sampleRate), curve: curve)
    }

    public var numbers: PeakCatcherTableNumbers { PeakCatcherTableNumbers(gainTable: gainTable.numbers, glue: glue.numbers, curve: curve?.numbers) }
}

/// The tables' numbers as the audio thread reads them.
@frozen public struct PeakCatcherTableNumbers: BitwiseCopyable, @unchecked Sendable {
    public let gainTable: GainTableNumbers
    public let glue: GlueNumbers
    public let curve: ShapingCurveNumbers?
}

/// The catcher's settings for a block, in the streams' own units.
@frozen public struct PeakCatcherSettings: BitwiseCopyable, Sendable, Equatable {
    /// T, as a sample magnitude.
    public var threshold: Double
    /// 0 to 1: the shared gain's amount.
    public var glue: Double
    /// 0 to 1: the share of what is left over T that the curve takes, times each stream's policy.
    public var colour: Double
    /// The glue's knee, as a sample magnitude: the session's own loud level.
    public var knee: Double
    /// The lowest gain the split gives a stream.
    public var floor = 0.05
    /// The colour's share scaled by the glue's drive, which follows pressure; otherwise flat.
    public var drivesWithPressure = false
    /// The curve run at twice the rate.
    public var oversamples = true
    /// The curve run only in the stretches where it acts; otherwise on every sample of every stream, at rest where it
    /// takes nothing (as `heart/peaks.py` ran it: there a sum of the window's weights one rounding step under 1 put
    /// every stream through the curve, those with no colour of their own too).
    public var gated = true
    /// What the output is multiplied by on its way out.
    public var outputScale = 1.0

    public init(threshold: Double, glue: Double, colour: Double, knee: Double) {
        self.threshold = threshold
        self.glue = glue
        self.colour = colour
        self.knee = knee
    }
}

/// What the catcher has done since its statistics were last cleared.
@frozen public struct PeakCatcherCounts: Sendable, Equatable {
    public var samples = 0
    /// Samples more than 0.1 dB and more than 1 dB down, the deepest in dB, and the sum of the reductions in dB.
    public var over0p1 = 0
    public var over1 = 0
    public var deepestDB = 0.0
    public var sumDB = 0.0

    public init() {}

    @_noAllocation @_noLocks
    @inlinable mutating func take(_ reductionDB: Double) {
        samples += 1
        guard reductionDB > 0 else { return }
        sumDB += reductionDB
        if reductionDB > deepestDB { deepestDB = reductionDB }
        if reductionDB > 0.1 { over0p1 += 1 }
        if reductionDB > 1 { over1 += 1 }
    }

    /// The mean reduction in dB.
    public var meanDB: Double { samples > 0 ? sumDB / Double(samples) : 0 }
    /// The share of the time more than 0.1 dB and more than 1 dB down, in percent.
    public var percentOver0p1: Double { samples > 0 ? 100 * Double(over0p1) / Double(samples) : 0 }
    public var percentOver1: Double { samples > 0 ? 100 * Double(over1) / Double(samples) : 0 }
}

/// The catcher as the audio thread runs it, over up to `capacity` streams. Made of pointers.
public struct PeakCatcher: @unchecked Sendable {
    public let capacity: Int
    /// The catch's look-ahead (and the colour's), and the last stage's.
    public let lookAhead: Int
    public let lastStage: Int
    /// The most rows a gain table it is run with can have.
    public let maxRows: Int
    let split: SourceSplit
    let glue: GlueFollower
    let colourDips: UnsafeMutablePointer<LookAheadDip>
    let shapers: UnsafeMutablePointer<CurveShaper>
    let catchDips: UnsafeMutablePointer<LookAheadDip>
    let lastDip: LookAheadDip
    /// Per stream and side: the streams after the glue, held for the colour's dip (`lookAhead` long); after the colour,
    /// held for the catch's dip and the last stage's (`lookAhead + lastStage` long).
    let toColour: UnsafeMutablePointer<Double>
    let toCatch: UnsafeMutablePointer<Double>
    /// Per stream the catch's gain, held for the last stage (`lastStage` long); the shared reduction in dB, held to the output.
    let catchGains: UnsafeMutablePointer<Double>
    let sharedGains: UnsafeMutablePointer<Double>
    /// Per stream: the gain table's detectors.
    let held: UnsafeMutablePointer<Double>
    /// The sample being worked on: two sides per stream, and per stream a gain.
    let sample: UnsafeMutablePointer<Double>
    let gains: UnsafeMutablePointer<Double>
    let shaped: UnsafeMutablePointer<Double>
    let state: UnsafeMutablePointer<PeakCatcherState>
    /// Per stream what it has been given in all, then the shared gain's, then the last stage's: `capacity + 2`.
    public let counts: UnsafeMutablePointer<PeakCatcherCounts>
    /// The same order: the deepest reduction in dB over the last block.
    public let deepest: UnsafeMutablePointer<Double>

    /// - Parameters:
    ///   - capacity: the most streams it is run with.
    ///   - lookAhead: L, the catch's and the colour's look-ahead; `lastStage` the last stage's.
    ///   - maxRows: the most rows of a gain table it is run with.
    public init(capacity: Int, lookAhead: Int = 128, lastStage: Int = 64, maxRows: Int = 4) {
        self.capacity = max(capacity, 1)
        self.lookAhead = max(lookAhead, 1)
        self.lastStage = max(lastStage, 1)
        self.maxRows = max(maxRows, 1)
        let n = self.capacity, l = self.lookAhead, l2 = self.lastStage
        split = SourceSplit(capacity: n)
        glue = GlueFollower()
        colourDips = .allocate(capacity: n)
        shapers = .allocate(capacity: n)
        catchDips = .allocate(capacity: n)
        for index in 0..<n {
            (colourDips + index).initialize(to: LookAheadDip(length: l))
            (shapers + index).initialize(to: CurveShaper())
            (catchDips + index).initialize(to: LookAheadDip(length: l))
        }
        lastDip = LookAheadDip(length: l2)
        toColour = .allocate(capacity: 2 * n * l)
        toColour.initialize(repeating: 0, count: 2 * n * l)
        toCatch = .allocate(capacity: 2 * n * (l + l2))
        toCatch.initialize(repeating: 0, count: 2 * n * (l + l2))
        catchGains = .allocate(capacity: n * l2)
        catchGains.initialize(repeating: 1, count: n * l2)
        let total = (l - 1) + CurveShaper.latency + (l - 1) + (l2 - 1)
        sharedGains = .allocate(capacity: total + 1)
        sharedGains.initialize(repeating: 0, count: total + 1)
        held = .allocate(capacity: n * self.maxRows)
        held.initialize(repeating: 0, count: n * self.maxRows)
        sample = .allocate(capacity: 2 * n)
        sample.initialize(repeating: 0, count: 2 * n)
        gains = .allocate(capacity: n)
        gains.initialize(repeating: 1, count: n)
        shaped = .allocate(capacity: 2 * n)
        shaped.initialize(repeating: 0, count: 2 * n)
        state = .allocate(capacity: 1)
        state.initialize(to: PeakCatcherState())
        counts = .allocate(capacity: n + 2)
        counts.initialize(repeating: PeakCatcherCounts(), count: n + 2)
        deepest = .allocate(capacity: n + 2)
        deepest.initialize(repeating: 0, count: n + 2)
    }

    public func free() {
        split.free()
        glue.free()
        for index in 0..<capacity {
            colourDips[index].free()
            shapers[index].free()
            catchDips[index].free()
        }
        colourDips.deallocate()
        shapers.deallocate()
        catchDips.deallocate()
        lastDip.free()
        toColour.deallocate()
        toCatch.deallocate()
        catchGains.deallocate()
        sharedGains.deallocate()
        held.deallocate()
        sample.deallocate()
        gains.deallocate()
        shaped.deallocate()
        state.deallocate()
        counts.deallocate()
        deepest.deallocate()
    }

    /// How late the output is against the streams, in samples.
    public var latency: Int { @_noAllocation @_noLocks get { (lookAhead - 1) + CurveShaper.latency + (lookAhead - 1) + (lastStage - 1) } }

    /// Nothing heard: no glue, no pressure, nothing held, everything that waits silent. The defined start for the top of a song or a jump.
    @_noAllocation @_noLocks
    public func reset() {
        let n = capacity, l = lookAhead, l2 = lastStage
        glue.reset()
        for index in 0..<n {
            colourDips[index].reset()
            shapers[index].reset()
            catchDips[index].reset()
        }
        lastDip.reset()
        for index in 0..<(2 * n * l) { toColour[index] = 0 }
        for index in 0..<(2 * n * (l + l2)) { toCatch[index] = 0 }
        for index in 0..<(n * l2) { catchGains[index] = 1 }
        for index in 0..<(latency + 1) { sharedGains[index] = 0 }
        for index in 0..<(n * maxRows) { held[index] = 0 }
        state.pointee = PeakCatcherState()
    }

    /// Clears what `counts` has gathered.
    @_noAllocation @_noLocks
    public func clearCounts() {
        for index in 0..<(capacity + 2) { counts[index] = PeakCatcherCounts() }
    }

    /// The streams over a block into the output mix.
    /// - Parameters:
    ///   - streams: stream k's side s at `streams + (2 k + s) * stride`, `frames` of each.
    ///   - count: how many streams (no more than `capacity`).
    ///   - position: where on the timeline the block starts: the colour's stretches are cut on it.
    ///   - policy: per stream, how much of the colour's share it takes (0 to 1).
    ///   - rests: per stream, the clip level the colour's curve rests at: one under which none of its samples is expected to go.
    ///   - tables: the gain table (no more than `maxRows` rows), the glue's and the curve, kept by the caller.
    @_noAllocation @_noLocks
    public func process(_ streams: UnsafePointer<Double>, stride: Int, count: Int, frames: Int, position: Int, _ settings: PeakCatcherSettings,
                        policy: UnsafePointer<Double>, rests: UnsafePointer<Double>, tables: PeakCatcherTableNumbers,
                        into left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>) {
        let n = min(max(count, 0), capacity), l = lookAhead, l2 = lastStage
        let threshold = settings.threshold, floor = settings.floor
        let total = latency
        let curve = tables.curve
        let colouring = settings.colour > 0 && curve != nil
        let rows = min(tables.gainTable.rows, maxRows)
        var restsAtNothing = true
        for row in 0..<rows where tables.gainTable.ask(row, 0) != 0 { restsAtNothing = false }
        let glues = settings.knee > 0
        let sharedSlot = capacity, lastSlot = capacity + 1
        for index in 0..<(capacity + 2) { deepest[index] = 0 }
        var s = state.pointee
        for frame in 0..<frames {
            // 1. Glue: the mix's peak now, the shared gain on every stream.
            var x0 = 0.0, x1 = 0.0
            for k in 0..<n {
                x0 += streams[(2 * k) * stride + frame]
                x1 += streams[(2 * k + 1) * stride + frame]
            }
            let reductionDB = glues ? glue.next(peak: max(abs(x0), abs(x1)), knee: settings.knee, amount: settings.glue, tables.glue) : 0
            let shared = reductionDB > 0 ? RealtimeMath.pow(10, -reductionDB / 20) : 1
            for k in 0..<n {
                sample[2 * k] = streams[(2 * k) * stride + frame] * shared
                sample[2 * k + 1] = streams[(2 * k + 1) * stride + frame] * shared
            }
            sharedGains[s.time % (total + 1)] = reductionDB

            // 2. Colour: what each stream needs taken, the clip level that takes the coloured share of it, held ahead
            // and averaged; each stream held back to meet it, then through the curve.
            let drive = settings.drivesWithPressure && glues ? glue.drive(tables.glue) : 1
            var needs = false
            if colouring { needs = split.gains(UnsafePointer(sample), count: n, threshold: threshold, glue: 0, floor: floor, weights: nil, into: gains) }
            let colourAt = s.time % l, colourOut = (s.time + 1) % l
            for k in 0..<n {
                let share = settings.colour * policy[k] * drive
                var required = 1.0
                if needs, share > 0, gains[k] < 1, let curve {
                    let q = RealtimeMath.pow(gains[k], share)
                    if q < 1 {
                        let v = curve.level(forRatio: q)
                        let a = max(abs(sample[2 * k]), abs(sample[2 * k + 1]))
                        required = min(a / v / rests[k], 1)
                    }
                }
                let rho = colourDips[k].next(required)
                let ring = toColour + 2 * k * l
                ring[colourAt] = sample[2 * k]
                ring[l + colourAt] = sample[2 * k + 1]
                shapers[k].next(ring[colourOut], ring[l + colourOut], rho: rho, rest: rests[k], position: position + frame - (l - 1), oversamples: settings.oversamples,
                                gated: settings.gated, colouring ? curve : nil, into: shaped + 2 * k)
            }

            // 3. The catch: each stream's gain from the split, through the table, dipped ahead; the streams held back to meet it.
            split.gains(UnsafePointer(shaped), count: n, threshold: threshold, glue: 0, floor: floor, weights: nil, into: gains)
            let span = l + l2, catchAt = s.time % span, catchOut = (s.time + span - (l - 1)) % span, lastOut = (s.time + 2 * span - (l - 1) - (l2 - 1)) % span
            let gainAt = s.time % l2, gainOut = (s.time + 1) % l2
            var y0 = 0.0, y1 = 0.0
            for k in 0..<n {
                let r = gains[k], detectors = held + k * rows
                var required = 1.0
                var quiet = r >= 1 && restsAtNothing
                if quiet { for row in 0..<rows where detectors[row] != 0 { quiet = false } }
                if !quiet {
                    let needed = r < 1 ? -20 * RealtimeMath.log10(r) : 0
                    let reduction = tables.gainTable.reduction(needed, held: detectors)
                    if r >= 1, reduction < 1e-7 {
                        // The release's tail far under any sample's rounding: nothing left held.
                        for row in 0..<rows { detectors[row] = 0 }
                    } else if reduction > 0 {
                        required = RealtimeMath.pow(10, -reduction / 20)
                    }
                }
                let a = catchDips[k].next(required)
                let ring = toCatch + 2 * k * span
                ring[catchAt] = shaped[2 * k]
                ring[span + catchAt] = shaped[2 * k + 1]
                y0 += a * ring[catchOut]
                y1 += a * ring[span + catchOut]
                catchGains[k * l2 + gainAt] = a
            }

            // 4. The last stage over the streams' sum, common to all; the output is every stream at its two gains.
            let peak = max(abs(y0), abs(y1))
            let m = lastDip.next(peak > threshold ? threshold / max(peak, 1e-30) : 1)
            var out0 = 0.0, out1 = 0.0
            let sharedOut = sharedGains[(s.time + 1) % (total + 1)]
            for k in 0..<n {
                let g = catchGains[k * l2 + gainOut] * m
                let ring = toCatch + 2 * k * span
                out0 += g * ring[lastOut]
                out1 += g * ring[span + lastOut]
                let given = sharedOut + (g < 1 ? -20 * RealtimeMath.log10(g) : 0)
                counts[k].take(given)
                if given > deepest[k] { deepest[k] = given }
            }
            let lastDB = m < 1 ? -20 * RealtimeMath.log10(m) : 0
            counts[sharedSlot].take(sharedOut)
            counts[lastSlot].take(lastDB)
            if sharedOut > deepest[sharedSlot] { deepest[sharedSlot] = sharedOut }
            if lastDB > deepest[lastSlot] { deepest[lastSlot] = lastDB }
            left[frame] = Float(out0 * settings.outputScale)
            right[frame] = Float(out1 * settings.outputScale)
            s.time += 1
        }
        state.pointee = s
    }

}

struct PeakCatcherState {
    var time = 0
}

extension PeakCatcher {
    /// The catcher over whole streams offline, in blocks, from nothing heard: for checking it against its reference.
    /// Not for the audio thread.
    /// - Parameter streams: per stream its two sides.
    /// - Returns: the output, `latency` late, as long as the streams.
    public static func render(_ streams: [[[Float]]], settings: PeakCatcherSettings, policy: [Double], rests: [Double], tables: PeakCatcherTables,
                              lookAhead: Int = 128, lastStage: Int = 64, block: Int = 512, position: Int = 0)
        -> (left: [Float], right: [Float], latency: Int, counts: [PeakCatcherCounts], seconds: Double) {
        let n = streams.count, frames = streams.first?.first?.count ?? 0
        let catcher = PeakCatcher(capacity: max(n, 1), lookAhead: lookAhead, lastStage: lastStage, maxRows: tables.gainTable.rows.count)
        defer { catcher.free() }
        let numbers = tables.numbers
        var left = [Float](repeating: 0, count: frames), right = [Float](repeating: 0, count: frames)
        // Every stream's sides one after another, whole: a block is read from them `frames` apart.
        var planar = [Double](repeating: 0, count: 2 * max(n, 1) * max(frames, 1))
        for k in 0..<n { for side in 0..<2 { for frame in 0..<frames { planar[(2 * k + side) * frames + frame] = Double(streams[k][side][frame]) } } }
        var seconds = 0.0
        planar.withUnsafeBufferPointer { input in policy.withUnsafeBufferPointer { p in rests.withUnsafeBufferPointer { r in
            left.withUnsafeMutableBufferPointer { l in right.withUnsafeMutableBufferPointer { o in
                let began = Date()
                var done = 0
                while done < frames {
                    let count = min(block, frames - done)
                    catcher.process(input.baseAddress! + done, stride: frames, count: n, frames: count, position: position + done, settings, policy: p.baseAddress!,
                                    rests: r.baseAddress!, tables: numbers, into: l.baseAddress! + done, o.baseAddress! + done)
                    done += count
                }
                seconds = Date().timeIntervalSince(began)
            } }
        } } }
        return withExtendedLifetime(tables) { (left, right, catcher.latency, (0..<n).map { catcher.counts[$0] } + [catcher.counts[catcher.capacity], catcher.counts[catcher.capacity + 1]], seconds) }
    }
}
