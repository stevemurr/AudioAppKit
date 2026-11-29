import AudioAppCore
import AudioAppRealtime
import Darwin

// A saturation curve given as data, and a shaper that runs a stream through it at a clip level that moves.
//
// The curve is odd, its positive half a table of points (x rising from 0) read as numpy's `interp` reads it, held at
// a ceiling past the last point. Normalised as the desk uses it: slope 1 at 0 and a ceiling of 1, so that a clip
// level k turns a sample v into k f(v / k). Two things follow from it and are worked out once: where it leaves its
// near-linear part (`linearTop`, the largest level whose ratio f(v) / v is within 3% of 1), and the inverse of that
// ratio (`clipFor`), for finding the clip level that takes a sample down by a given factor.
//
// The shaper (`CurveShaper`) runs one stereo stream through the curve, at the ordinary rate or at twice it around the
// curve only (a half-band filter up, the curve, the same filter down), and only where it acts: the timeline is cut
// into stretches of 32 samples, and a stretch where the clip level stays at rest passes the stream through untouched,
// held back by the shaper's latency. A stretch where it acts after one that did not fades the curve's output in over
// those 32 samples, and the stretch after the last that acts fades it out. The latency is 31 samples whether or not
// it oversamples, so that a stretch is known whole before the first of it goes out.

/// A saturation curve as a table. Never written after it is made.
public final class ShapingCurve: @unchecked Sendable {
    public let xs: [Double]
    public let ys: [Double]
    /// The value past the last point.
    public let beyond: Double
    /// The largest level whose ratio f(v) / v is within 3% of 1.
    public let linearTop: Double
    public let numbers: ShapingCurveNumbers
    private let memory: UnsafeMutablePointer<Double>

    /// nil for fewer than two points, points that do not rise, or numbers that are not finite.
    public init?(xs: [Double], ys: [Double], beyond: Double) {
        guard xs.count >= 2, xs.count == ys.count, (xs + ys + [beyond]).allSatisfy(\.isFinite), zip(xs, xs.dropFirst()).allSatisfy({ $0 < $1 }) else { return nil }
        self.xs = xs
        self.ys = ys
        self.beyond = beyond
        let count = xs.count
        // The ratio's inverse: v over 1e-4 to 60, the ratio f(v) / v at each, sorted by the ratio.
        let probes = Self.linspace(1e-4, 60, 60_001)
        var pairs = [(q: Double, v: Double)]()
        pairs.reserveCapacity(probes.count)
        func value(_ v: Double) -> Double {
            let a = abs(v)
            let y = xs.withUnsafeBufferPointer { x in ys.withUnsafeBufferPointer { y in
                TableLookup.linear(a, x.baseAddress!, y.baseAddress!, count: count, left: y[0], right: beyond)
            } }
            return v < 0 ? -y : v > 0 ? y : 0
        }
        for v in probes { pairs.append((value(v) / v, v)) }
        // Sorted by the ratio, ties kept in the order of v.
        let order = pairs.indices.sorted { pairs[$0].q < pairs[$1].q || (pairs[$0].q == pairs[$1].q && $0 < $1) }
        let linear = Self.linspace(1e-3, 2, 4_000)
        var top = 1.0
        if let bad = linear.firstIndex(where: { abs(value($0) / $0 - 1) > 0.03 }) { top = linear[bad == 0 ? linear.count - 1 : bad - 1] }
        linearTop = top
        memory = .allocate(capacity: 2 * count + 2 * order.count)
        let x = memory, y = memory + count, q = y + count, v = q + order.count
        for index in 0..<count {
            x[index] = xs[index]
            y[index] = ys[index]
        }
        for (index, at) in order.enumerated() {
            q[index] = pairs[at].q
            v[index] = pairs[at].v
        }
        numbers = ShapingCurveNumbers(count: count, xs: UnsafePointer(x), ys: UnsafePointer(y), beyond: beyond, ratios: order.count, ratio: UnsafePointer(q),
                                      clip: UnsafePointer(v), linearTop: top)
    }

    deinit { memory.deallocate() }

    /// numpy's `linspace`: `count` points from `start` to `stop`, the last exactly `stop`.
    public static func linspace(_ start: Double, _ stop: Double, _ count: Int) -> [Double] {
        guard count > 1 else { return count == 1 ? [start] : [] }
        let step = (stop - start) / Double(count - 1)
        var out = (0..<count).map { Double($0) * step + start }
        out[count - 1] = stop
        return out
    }

    /// A curve whose slope is piecewise linear in |x| between knots (the first at 0) and held past the last, as a
    /// table of `points` points from 0 to the last knot, integrated by trapezoids, normalised to slope 1 at 0 and a
    /// ceiling of 1 there and past it. A tape model's static saturation is this (`TapeCharacter.saturationKnots`).
    public static func integrating(knots: [Double], slopes: [Double], points: Int = 20_001) -> ShapingCurve? {
        guard knots.count >= 2, knots.count == slopes.count, knots[0] == 0, let last = knots.last, last > 0, slopes[0] > 0 else { return nil }
        let u = linspace(0, last, points)
        let slope = knots.withUnsafeBufferPointer { k in slopes.withUnsafeBufferPointer { s in
            u.map { TableLookup.linear($0, k.baseAddress!, s.baseAddress!, count: knots.count, left: s[0], right: s[s.count - 1]) }
        } }
        var value = [Double](repeating: 0, count: points)
        var sum = 0.0
        for index in 1..<points {
            sum += 0.5 * (slope[index] + slope[index - 1]) * (u[index] - u[index - 1])
            value[index] = sum
        }
        let ceiling = value[points - 1], s0 = slopes[0]
        guard ceiling > 0 else { return nil }
        return ShapingCurve(xs: u.map { $0 * s0 / ceiling }, ys: value.map { $0 / ceiling }, beyond: 1)
    }

    /// The curve at a level: odd, and `beyond` past the table. Not for the audio thread (it is `ShapingCurveNumbers.value`).
    public func value(_ v: Double) -> Double { numbers.value(v) }
}

/// A curve's numbers as the audio thread reads them: pointers into a `ShapingCurve`.
@frozen public struct ShapingCurveNumbers: BitwiseCopyable, @unchecked Sendable {
    public let count: Int
    public let xs: UnsafePointer<Double>
    public let ys: UnsafePointer<Double>
    public let beyond: Double
    /// The ratio f(v) / v rising, and the level at each.
    public let ratios: Int
    public let ratio: UnsafePointer<Double>
    public let clip: UnsafePointer<Double>
    public let linearTop: Double

    /// f(v), odd.
    @_noAllocation @_noLocks
    @inlinable public func value(_ v: Double) -> Double {
        let y = TableLookup.linear(abs(v), xs, ys, count: count, left: ys[0], right: beyond)
        return v < 0 ? -y : v > 0 ? y : 0
    }

    /// The level v at which f(v) / v is `ratio`: a sample at `a` comes down by that factor at the clip level a / v.
    @_noAllocation @_noLocks
    @inlinable public func level(forRatio ratio: Double) -> Double {
        TableLookup.linear(ratio, self.ratio, clip, count: ratios, left: clip[0], right: clip[ratios - 1])
    }
}

/// One stereo stream through a curve at a clip level that moves, gated and oversampled as above. Made of pointers.
public struct CurveShaper: @unchecked Sendable {
    /// How late the output is: one stretch less one sample.
    public static var latency: Int { @_noAllocation @_noLocks get { 31 } }
    /// The stretches of the timeline the gate decides for.
    public static var stretch: Int { @_noAllocation @_noLocks get { 32 } }
    /// The half-band filter's taps.
    static var taps: Int { @_noAllocation @_noLocks get { 63 } }
    static var ring: Int { @_noAllocation @_noLocks get { 128 } }

    /// The half-band low-pass, `taps` of it, summing to 1.
    let filter: UnsafeMutablePointer<Double>
    /// Per side: the input, a ring at the ordinary rate; the curve's output at twice it, a ring.
    let input: UnsafeMutablePointer<Double>
    let shaped: UnsafeMutablePointer<Double>
    /// The clip level at each input sample, a ring.
    let clips: UnsafeMutablePointer<Double>
    let state: UnsafeMutablePointer<CurveShaperState>

    public init() {
        filter = .allocate(capacity: Self.taps)
        let centre = Double(Self.taps - 1) / 2
        var values = (0..<Self.taps).map { SincDesign.lowPass(at: Double($0) - centre, cutoff: 0.25, halfWidth: centre + 1, beta: 10) }
        let sum = values.reduce(0, +)
        for index in values.indices { values[index] /= sum }
        filter.initialize(from: values, count: Self.taps)
        input = .allocate(capacity: 2 * Self.ring)
        input.initialize(repeating: 0, count: 2 * Self.ring)
        shaped = .allocate(capacity: 2 * Self.ring)
        shaped.initialize(repeating: 0, count: 2 * Self.ring)
        clips = .allocate(capacity: Self.ring)
        clips.initialize(repeating: 1, count: Self.ring)
        state = .allocate(capacity: 1)
        state.initialize(to: CurveShaperState())
    }

    public func free() {
        filter.deallocate()
        input.deallocate()
        shaped.deallocate()
        clips.deallocate()
        state.deallocate()
    }

    /// Nothing heard.
    @_noAllocation @_noLocks
    public func reset() {
        for index in 0..<(2 * Self.ring) {
            input[index] = 0
            shaped[index] = 0
        }
        for index in 0..<Self.ring { clips[index] = 1 }
        state.pointee = CurveShaperState()
    }

    /// The input `back` samples ago on a side.
    @_noAllocation @_noLocks
    @inline(__always) func past(_ side: Int, _ back: Int) -> Double {
        let ring = Self.ring
        return input[side * ring + ((state.pointee.time - back) % ring + ring) % ring]
    }

    @_noAllocation @_noLocks
    @inline(__always) func clipPast(_ back: Int) -> Double {
        let ring = Self.ring
        return clips[((state.pointee.time - back) % ring + ring) % ring]
    }

    /// The curve's output at twice the rate, at index `2 * (time - back) + odd`: the input raised (zeros between its
    /// samples, through the filter twice over), through the curve at the clip level in force there.
    @_noAllocation @_noLocks
    func raised(_ side: Int, back: Int, odd: Bool, _ curve: ShapingCurveNumbers) -> Double {
        // Even indices take the even taps over the input back from here; odd ones the odd taps.
        var sum = 0.0
        var tap = odd ? 1 : 0, at = back
        while tap < Self.taps {
            sum += 2 * filter[tap] * past(side, at)
            tap += 2
            at += 1
        }
        // The filter makes the raised signal 31 samples late at twice the rate: 15.5 at the ordinary one.
        let kap = odd ? clipPast(back + 15) : 0.5 * (clipPast(back + 15) + clipPast(back + 16))
        return kap > 0 ? kap * curve.value(sum / kap) : sum
    }

    /// The curve's output at twice the rate for the two newest indices, into the ring.
    @_noAllocation @_noLocks
    func raise(back: Int, _ curve: ShapingCurveNumbers) {
        let ring = Self.ring
        let index = 2 * (state.pointee.time - back)
        for side in 0..<2 {
            shaped[side * ring + ((index % ring) + ring) % ring] = raised(side, back: back, odd: false, curve)
            shaped[side * ring + (((index + 1) % ring) + ring) % ring] = raised(side, back: back, odd: true, curve)
        }
    }

    /// The raised output brought down, for the ordinary sample `latency` back: the filter over the ring.
    @_noAllocation @_noLocks
    func lowered(_ side: Int) -> Double {
        let ring = Self.ring
        let newest = 2 * state.pointee.time
        var sum = 0.0
        for tap in 0..<Self.taps { sum += filter[tap] * shaped[side * ring + (((newest - tap) % ring) + ring) % ring] }
        return sum
    }

    /// One sample in; the output for the sample `latency` back, on both sides.
    /// - Parameters:
    ///   - rho: the clip level as a share of `rest`, never over 1; under 1 the curve acts.
    ///   - rest: the clip level at rest, under which no sample of the stream is expected to go.
    ///   - position: where on the timeline this sample is.
    ///   - oversamples: through the curve at twice the rate.
    ///   - gated: only in the stretches where it acts; else on every sample.
    ///   - curve: nil to pass everything through untouched, held back all the same.
    @_noAllocation @_noLocks
    public func next(_ left: Double, _ right: Double, rho: Double, rest: Double, position: Int, oversamples: Bool, gated: Bool, _ curve: ShapingCurveNumbers?,
                     into out: UnsafeMutablePointer<Double>) {
        let ring = Self.ring
        let time = state.pointee.time
        input[time % ring] = left
        input[ring + time % ring] = right
        clips[time % ring] = rho * rest
        // Which stretches act, by where their samples are on the timeline: the newest three.
        let stretch = Self.stretch
        let here = position >= 0 ? position / stretch : (position - stretch + 1) / stretch
        if state.pointee.newest != here {
            state.pointee.newest = here
            state.pointee.acts = (state.pointee.acts << 1) & 0b111
        }
        if rho < 1 { state.pointee.acts |= 1 }
        // The sample going out, and its stretch: `latency` back.
        let outPosition = position - Self.latency
        let starts = ((outPosition % stretch) + stretch) % stretch == 0 || state.pointee.isFresh
        if starts {
            state.pointee.isFresh = false
            // The stretch going out is the one before the newest, or the newest itself when this is its first sample.
            let goingOut = (outPosition >= 0 ? outPosition / stretch : (outPosition - stretch + 1) / stretch)
            let offset = here - goingOut
            let thisActs = !gated || (state.pointee.acts >> offset) & 1 == 1
            let lastActs = !gated || (state.pointee.acts >> (offset + 1)) & 1 == 1
            state.pointee.mode = thisActs ? (lastActs || state.pointee.wasShaping ? 3 : 1) : (lastActs || state.pointee.wasShaping ? 2 : 0)
            if !gated { state.pointee.mode = 3 }
            if curve == nil { state.pointee.mode = 0 }
            state.pointee.within = 0
        }
        let mode = state.pointee.mode
        var wet = (0.0, 0.0)
        if mode != 0, let curve {
            if oversamples {
                if !state.pointee.isRaised {
                    // From not shaping: the raised output for the filter's span back, worked out from the input kept.
                    for back in stride(from: Self.taps / 2 + 1, through: 1, by: -1) { raise(back: back, curve) }
                    state.pointee.isRaised = true
                }
                raise(back: 0, curve)
                wet = (lowered(0), lowered(1))
            } else {
                let kap = clipPast(Self.latency), a = past(0, Self.latency), b = past(1, Self.latency)
                wet = kap > 0 ? (kap * curve.value(a / kap), kap * curve.value(b / kap)) : (a, b)
            }
        } else {
            state.pointee.isRaised = false
        }
        let dry = (past(0, Self.latency), past(1, Self.latency))
        state.pointee.within += 1
        let share = Double(state.pointee.within) / Double(stretch)
        switch mode {
        case 0:
            out[0] = dry.0
            out[1] = dry.1
        case 1:
            out[0] = dry.0 + (wet.0 - dry.0) * share
            out[1] = dry.1 + (wet.1 - dry.1) * share
        case 2:
            out[0] = wet.0 + (dry.0 - wet.0) * share
            out[1] = wet.1 + (dry.1 - wet.1) * share
        default:
            out[0] = wet.0
            out[1] = wet.1
        }
        state.pointee.wasShaping = mode == 1 || mode == 3
        state.pointee.time = time + 1
    }
}

struct CurveShaperState {
    var time = 0
    /// The newest stretch seen, and whether each of the newest three acts (bit 0 the newest).
    var newest = Int.min
    var acts = 0
    /// How the stretch going out is sent: 0 untouched, 1 fading the curve in, 2 fading it out, 3 through the curve.
    var mode = 0
    var within = 0
    var wasShaping = false
    var isRaised = false
    var isFresh = true
}
