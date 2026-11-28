import AudioAppCore
import AudioAppProcessing
import AudioAppRealtime
import Foundation

// A tape machine whose character is data: a structured model trained on a tape plugin, its every number in a
// `TapeCharacter` (read from the model file a training run exports), run by one recursion in `TapeCore`.
//
//   in -> x scale -> filters A -> saturation curve -> bass-following gain -> inverse of A -> filters lin -> FIR -> / scale -> out
//
// The filters A ahead of the saturation are undone exactly after it (each section's numerator and denominator
// swapped), so what A does is only to choose which frequencies hit the curve hardest; lin is the small-signal
// response. The gain after the curve follows a one-pole low-pass of the curve's output: the low end of what is on
// the tape turns its level down. Everything runs in double: the low sections sit at 9 to 50 Hz. The model is mono
// (stereo is two cores), is made for one sample rate, and is late by the latency its FIR carries.

/// Everything a tape model is: its sample rate, its latency, and the numbers of each stage. What a model file holds.
public struct TapeCharacter: Codable, Sendable, Equatable {
    /// The only rate the numbers are right at.
    public var sampleRate: Double
    /// How many samples late the output is against the input (carried by the FIR).
    public var latency: Int
    /// The level the model works at: the output is f(input x scale) / scale.
    public var scale: Double
    /// The sections ahead of the saturation, and the gain that goes with them.
    public var gainA: Double
    public var a: [BiquadCoefficients]
    /// The small-signal response after the inverse of A, and its gain.
    public var gainLin: Double
    public var lin: [BiquadCoefficients]
    /// The saturation: an odd curve whose slope is piecewise linear in |x| between the knots (the first at 0, rising)
    /// and constant past the last.
    public var saturationKnots: [Double]
    public var saturationSlopes: [Double]
    /// The bass-following gain: y = x m(v), v a one-pole low-pass of x with this pole, m piecewise linear through the
    /// knots (rising) and held at the end ones.
    public var gainPole: Double
    public var gainKnots: [Double]
    public var gainValues: [Double]
    /// The FIR after everything.
    public var fir: [Double]
    /// Where the numbers came from, for a person reading the file.
    public var source: String?

    public init(sampleRate: Double, latency: Int, scale: Double, gainA: Double, a: [BiquadCoefficients], gainLin: Double, lin: [BiquadCoefficients],
                saturationKnots: [Double], saturationSlopes: [Double], gainPole: Double, gainKnots: [Double], gainValues: [Double], fir: [Double],
                source: String? = nil) {
        self.sampleRate = sampleRate
        self.latency = latency
        self.scale = scale
        self.gainA = gainA
        self.a = a
        self.gainLin = gainLin
        self.lin = lin
        self.saturationKnots = saturationKnots
        self.saturationSlopes = saturationSlopes
        self.gainPole = gainPole
        self.gainKnots = gainKnots
        self.gainValues = gainValues
        self.fir = fir
        self.source = source
    }

    /// What is wrong with the numbers for them to be run, or nil when nothing is.
    public var problem: String? {
        let numbers = [sampleRate, scale, gainA, gainLin, gainPole] + saturationKnots + saturationSlopes + gainKnots + gainValues + fir
            + (a + lin).flatMap { [$0.b0, $0.b1, $0.b2, $0.a1, $0.a2] }
        if !numbers.allSatisfy(\.isFinite) { return "a number that is not finite" }
        if sampleRate <= 0 || scale == 0 || gainA == 0 { return "no sample rate, scale or gain A" }
        if a.contains(where: { $0.b0 == 0 }) { return "a section of A that cannot be inverted (b0 = 0)" }
        if saturationKnots.isEmpty || saturationKnots.count != saturationSlopes.count || saturationKnots[0] != 0 { return "the saturation's knots and slopes" }
        if gainKnots.count < 2 || gainKnots.count != gainValues.count { return "the gain's knots and values" }
        for knots in [saturationKnots, gainKnots] where zip(knots, knots.dropFirst()).contains(where: { $0 >= $1 }) { return "knots that do not rise" }
        if fir.isEmpty || latency < 0 || latency >= fir.count { return "the FIR or its latency" }
        return nil
    }

    private enum CodingKeys: String, CodingKey {
        case sampleRate = "sample_rate", latency = "latency_samples", scale, gainA = "gain_a", a, gainLin = "gain_lin", lin
        case saturationKnots = "saturation_knots", saturationSlopes = "saturation_slopes", gainPole = "gain_pole", gainKnots = "gain_knots"
        case gainValues = "gain_values", fir, source
    }

    // A section is kept as its five numbers in a row, b0 b1 b2 a1 a2 (a0 = 1).
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func sections(_ key: CodingKeys) throws -> [BiquadCoefficients] {
            try container.decode([[Double]].self, forKey: key).map { row in
                guard row.count == 5 else { throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "a section has five numbers") }
                return BiquadCoefficients(b0: row[0], b1: row[1], b2: row[2], a1: row[3], a2: row[4])
            }
        }
        sampleRate = try container.decode(Double.self, forKey: .sampleRate)
        latency = try container.decode(Int.self, forKey: .latency)
        scale = try container.decode(Double.self, forKey: .scale)
        gainA = try container.decode(Double.self, forKey: .gainA)
        a = try sections(.a)
        gainLin = try container.decode(Double.self, forKey: .gainLin)
        lin = try sections(.lin)
        saturationKnots = try container.decode([Double].self, forKey: .saturationKnots)
        saturationSlopes = try container.decode([Double].self, forKey: .saturationSlopes)
        gainPole = try container.decode(Double.self, forKey: .gainPole)
        gainKnots = try container.decode([Double].self, forKey: .gainKnots)
        gainValues = try container.decode([Double].self, forKey: .gainValues)
        fir = try container.decode([Double].self, forKey: .fir)
        source = try container.decodeIfPresent(String.self, forKey: .source)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sampleRate, forKey: .sampleRate)
        try container.encode(latency, forKey: .latency)
        try container.encode(scale, forKey: .scale)
        try container.encode(gainA, forKey: .gainA)
        try container.encode(a.map { [$0.b0, $0.b1, $0.b2, $0.a1, $0.a2] }, forKey: .a)
        try container.encode(gainLin, forKey: .gainLin)
        try container.encode(lin.map { [$0.b0, $0.b1, $0.b2, $0.a1, $0.a2] }, forKey: .lin)
        try container.encode(saturationKnots, forKey: .saturationKnots)
        try container.encode(saturationSlopes, forKey: .saturationSlopes)
        try container.encode(gainPole, forKey: .gainPole)
        try container.encode(gainKnots, forKey: .gainKnots)
        try container.encode(gainValues, forKey: .gainValues)
        try container.encode(fir, forKey: .fir)
        try container.encodeIfPresent(source, forKey: .source)
    }
}

/// A character's numbers as the audio thread reads them, with what follows from them worked out once: the inverse
/// of A, the value of the saturation at each knot and the curvature between, the gain's step between its knots.
/// Pointers into a `TapeTables`, which keeps them alive.
@frozen public struct TapeNumbers: BitwiseCopyable, @unchecked Sendable {
    public let latency: Int
    /// scale x gain A, going in; gain lin / gain A, after the inverse; 1 / scale, coming out.
    public let inScale, midScale, outScale: Double
    public let sections: Int
    /// A, its inverse, lin: `sections`, `sections` and `linSections` of them.
    public let a, inverse: UnsafePointer<BiquadCoefficients>
    public let linSections: Int
    public let lin: UnsafePointer<BiquadCoefficients>
    public let knots: Int
    /// Per knot of the saturation: where it is, the slope there, the curve's value there, and the quadratic term up to the next.
    public let satKnots, satSlopes, satArea, satCurve: UnsafePointer<Double>
    public let gainCount: Int
    public let gainKnots, gainValues, gainSteps: UnsafePointer<Double>
    public let pole: Double
    public let taps: Int
    public let fir: UnsafePointer<Double>
}

/// A character's numbers prepared for running, held in memory of their own: made away from the audio thread, read
/// by any number of `TapeCore`s at once (it is never written after it is made).
public final class TapeTables: @unchecked Sendable {
    public let character: TapeCharacter
    public let numbers: TapeNumbers
    private let memory: UnsafeMutableRawPointer

    /// nil when the character's numbers cannot be run (`TapeCharacter.problem`).
    public init?(_ character: TapeCharacter) {
        guard character.problem == nil else { return nil }
        self.character = character
        let sections = character.a.count, linSections = character.lin.count, knots = character.saturationKnots.count
        let gains = character.gainKnots.count, taps = character.fir.count
        let filterCount = 2 * sections + linSections, doubleCount = 4 * knots + 3 * gains + taps
        let stride = MemoryLayout<BiquadCoefficients>.stride
        memory = .allocate(byteCount: max(1, filterCount * stride + doubleCount * MemoryLayout<Double>.stride), alignment: 16)
        let filters = memory.bindMemory(to: BiquadCoefficients.self, capacity: max(filterCount, 1))
        let doubles = (memory + filterCount * stride).bindMemory(to: Double.self, capacity: max(doubleCount, 1))
        for (index, s) in character.a.enumerated() {
            filters[index] = s
            // The exact inverse: numerator and denominator swapped, normalised to its new a0 (the old b0).
            filters[sections + index] = BiquadCoefficients(b0: 1.0 / s.b0, b1: s.a1 / s.b0, b2: s.a2 / s.b0, a1: s.b1 / s.b0, a2: s.b2 / s.b0)
        }
        for (index, s) in character.lin.enumerated() { filters[2 * sections + index] = s }
        let satKnots = doubles, satSlopes = doubles + knots, satArea = doubles + 2 * knots, satCurve = doubles + 3 * knots
        let gainKnots = doubles + 4 * knots, gainValues = gainKnots + gains, gainSteps = gainValues + gains, fir = gainSteps + gains
        for index in 0..<knots {
            satKnots[index] = character.saturationKnots[index]
            satSlopes[index] = character.saturationSlopes[index]
        }
        satArea[0] = 0
        for index in 0..<(knots - 1) {
            let h = satKnots[index + 1] - satKnots[index]
            satArea[index + 1] = satArea[index] + 0.5 * (satSlopes[index + 1] + satSlopes[index]) * h
            satCurve[index] = 0.5 * (satSlopes[index + 1] - satSlopes[index]) / h
        }
        satCurve[knots - 1] = 0
        for index in 0..<gains {
            gainKnots[index] = character.gainKnots[index]
            gainValues[index] = character.gainValues[index]
        }
        for index in 0..<(gains - 1) { gainSteps[index] = (gainValues[index + 1] - gainValues[index]) / (gainKnots[index + 1] - gainKnots[index]) }
        gainSteps[gains - 1] = 0
        for index in 0..<taps { fir[index] = character.fir[index] }
        numbers = TapeNumbers(latency: character.latency, inScale: character.scale * character.gainA, midScale: character.gainLin / character.gainA,
                              outScale: 1.0 / character.scale, sections: sections, a: UnsafePointer(filters), inverse: UnsafePointer(filters + sections),
                              linSections: linSections, lin: UnsafePointer(filters + 2 * sections), knots: knots, satKnots: UnsafePointer(satKnots),
                              satSlopes: UnsafePointer(satSlopes), satArea: UnsafePointer(satArea), satCurve: UnsafePointer(satCurve), gainCount: gains,
                              gainKnots: UnsafePointer(gainKnots), gainValues: UnsafePointer(gainValues), gainSteps: UnsafePointer(gainSteps),
                              pole: character.gainPole, taps: taps, fir: UnsafePointer(fir))
    }

    deinit { memory.deallocate() }

    /// A whole signal through a core of its own, from silence: away from the audio thread.
    /// - Parameter drive: the gain going in, taken back out coming out.
    public func process(_ samples: [Double], drive: Double = 1) -> [Double] {
        let core = TapeCore(fitting: numbers)
        defer { core.free() }
        var out = [Double](repeating: 0, count: samples.count)
        samples.withUnsafeBufferPointer { input in
            out.withUnsafeMutableBufferPointer { output in
                guard let from = input.baseAddress, let to = output.baseAddress else { return }
                core.process(numbers, from, to, frames: samples.count, drive: drive)
            }
        }
        return out
    }
}

extension TapeNumbers {
    /// The saturation curve on its own, at the model's level.
    @_noAllocation @_noLocks
    @inlinable @inline(__always) public func saturate(_ x: Double) -> Double {
        let magnitude = Swift.abs(x)
        // The last knot at or below |x| (the first knot is 0): a search for the first above it.
        var low = 0, high = knots
        while low < high {
            let middle = (low + high) >> 1
            if satKnots[middle] <= magnitude { low = middle + 1 } else { high = middle }
        }
        let index = Swift.max(low - 1, 0)
        let d = magnitude - satKnots[index]
        let y = satArea[index] + (satSlopes[index] + satCurve[index] * d) * d
        return Double(signOf: x, magnitudeOf: y)
    }

    /// The bass-following gain at a level of the low-passed signal.
    @_noAllocation @_noLocks
    @inlinable @inline(__always) public func gain(_ level: Double) -> Double {
        let v = Swift.min(Swift.max(level, gainKnots[0]), gainKnots[gainCount - 1])
        var low = 0, high = gainCount
        while low < high {
            let middle = (low + high) >> 1
            if gainKnots[middle] <= v { low = middle + 1 } else { high = middle }
        }
        let index = Swift.min(low - 1, gainCount - 2)
        return gainValues[index] + gainSteps[index] * (v - gainKnots[index])
    }
}

/// What a core carries between blocks besides its filters and its FIR's history.
@usableFromInline struct TapeMemory {
    /// Where the newest sample is in the history, which is kept twice over so the taps always read a run.
    @usableFromInline var at = 0
    /// The gain stage's low-pass.
    @usableFromInline var flux = 0.0
}

/// One channel of a tape model as the audio thread runs it: the memory of its filters, its gain stage and its FIR,
/// made for at most so many sections and taps. Made of pointers; the numbers are handed in with each block, so any
/// model that fits can be run (one that does not leaves the signal alone).
public struct TapeCore: @unchecked Sendable {
    public let sectionCapacity: Int
    public let linCapacity: Int
    public let tapCapacity: Int
    /// A's, the inverse's, then lin's.
    @usableFromInline let filters: UnsafeMutablePointer<BiquadState>
    @usableFromInline let history: UnsafeMutablePointer<Double>
    @usableFromInline let memory: UnsafeMutablePointer<TapeMemory>

    public init(sections: Int, linSections: Int, taps: Int) {
        sectionCapacity = max(sections, 0)
        linCapacity = max(linSections, 0)
        tapCapacity = max(taps, 1)
        filters = .allocate(capacity: max(2 * sectionCapacity + linCapacity, 1))
        filters.initialize(repeating: BiquadState(), count: max(2 * sectionCapacity + linCapacity, 1))
        history = .allocate(capacity: 2 * tapCapacity)
        history.initialize(repeating: 0, count: 2 * tapCapacity)
        memory = .allocate(capacity: 1)
        memory.initialize(to: TapeMemory())
    }

    /// A core just big enough for these numbers.
    public init(fitting numbers: TapeNumbers) {
        self.init(sections: numbers.sections, linSections: numbers.linSections, taps: numbers.taps)
    }

    public func free() {
        filters.deallocate()
        history.deallocate()
        memory.deallocate()
    }

    /// Whether the core has room for these numbers.
    @_noAllocation @_noLocks
    @inlinable public func fits(_ numbers: TapeNumbers) -> Bool {
        numbers.sections <= sectionCapacity && numbers.linSections <= linCapacity && numbers.taps <= tapCapacity
    }

    /// Nothing heard.
    @_noAllocation @_noLocks
    public func reset() {
        for index in 0..<max(2 * sectionCapacity + linCapacity, 1) { filters[index].reset() }
        for index in 0..<(2 * tapCapacity) { history[index] = 0 }
        memory.pointee = TapeMemory()
    }

    /// One sample, full scale in and out.
    @_noAllocation @_noLocks
    @inlinable @inline(__always) func step(_ n: TapeNumbers, _ input: Double, at: inout Int, flux: inout Double) -> Double {
        var x = input * n.inScale
        let a = filters, inverse = filters + n.sections, lin = filters + 2 * n.sections
        for index in 0..<n.sections { x = a[index].step(x, n.a[index]) }
        x = n.saturate(x)
        flux = (1.0 - n.pole) * x + n.pole * flux
        x *= n.gain(flux)
        for index in 0..<n.sections { x = inverse[index].step(x, n.inverse[index]) }
        x *= n.midScale
        for index in 0..<n.linSections { x = lin[index].step(x, n.lin[index]) }
        // The FIR over the doubled history.
        let taps = n.taps
        at = (at == 0 ? taps : at) - 1
        history[at] = x
        history[at + taps] = x
        var y = 0.0
        let h = history + at
        for k in 0..<taps { y += n.fir[k] * h[k] }
        return y * n.outScale
    }

    /// A block of one channel; `input` and `output` may be the same memory.
    /// - Parameter drive: the gain going in, as a factor, taken back out coming out: at 1 the model as trained.
    @_noAllocation @_noLocks
    @inlinable public func process(_ n: TapeNumbers, _ input: UnsafePointer<Double>, _ output: UnsafeMutablePointer<Double>, frames: Int, drive: Double = 1) {
        guard fits(n) else {
            for frame in 0..<frames { output[frame] = input[frame] }
            return
        }
        var at = memory.pointee.at, flux = memory.pointee.flux
        if drive == 1 {
            for frame in 0..<frames { output[frame] = step(n, input[frame], at: &at, flux: &flux) }
        } else {
            let back = 1 / drive
            for frame in 0..<frames { output[frame] = step(n, input[frame] * drive, at: &at, flux: &flux) * back }
        }
        settle(n, at: at, flux: flux)
    }

    /// The same for samples in single precision; the model still runs in double.
    @_noAllocation @_noLocks
    @inlinable public func process(_ n: TapeNumbers, _ input: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>, frames: Int, drive: Double = 1) {
        guard fits(n) else {
            for frame in 0..<frames { output[frame] = input[frame] }
            return
        }
        var at = memory.pointee.at, flux = memory.pointee.flux
        if drive == 1 {
            for frame in 0..<frames { output[frame] = Float(step(n, Double(input[frame]), at: &at, flux: &flux)) }
        } else {
            let back = 1 / drive
            for frame in 0..<frames { output[frame] = Float(step(n, Double(input[frame]) * drive, at: &at, flux: &flux) * back) }
        }
        settle(n, at: at, flux: flux)
    }

    /// Keeps where the block left off, with numbers too small to matter dropped so a long silence does not slow the filters.
    @_noAllocation @_noLocks
    @inlinable func settle(_ n: TapeNumbers, at: Int, flux: Double) {
        for index in 0..<(2 * n.sections + n.linSections) { filters[index].settle() }
        memory.pointee.at = at
        memory.pointee.flux = Swift.abs(flux) < 1e-30 ? 0 : flux
    }
}
