import AudioAppCore
import AudioAppRealtime
import Darwin

// A gain law as a small table. Its input is the reduction a stream needs now, in dB (0 when it needs none). Each row
// is a detector on that input, a peak hold with an exponential release or a running mean, and asks for a reduction
// read off its bins of what it holds (linear between bins, carried on at the last bins' slope past them). The stream
// gets the largest reduction any row asks for, and never less than it needs now: a row of identity on the input is
// the catch itself, and every other row only adds reduction, so the rows are the release and the hold. Monotone by
// construction: a table whose values fall anywhere is refused.

/// One row of a gain table: what it listens to and the reduction it asks for at each bin of what it holds.
public struct GainTableRow: Sendable, Equatable {
    public enum Detector: Sendable, Equatable {
        /// The largest value, let go with an exponential release of this time constant in milliseconds; 0 is the input itself.
        case peak(milliseconds: Double)
        /// A one-pole running mean over this time constant in milliseconds; 0 is the input itself.
        case mean(milliseconds: Double)
    }

    public var detector: Detector
    /// What the detector holds, in dB, rising.
    public var bins: [Double]
    /// The reduction asked for at each bin, in dB, never falling.
    public var values: [Double]

    public init(_ detector: Detector, bins: [Double], values: [Double]) {
        self.detector = detector
        self.bins = bins
        self.values = values
    }

    /// Whether it can be run: two bins or more, rising, a value for each, never falling, all finite.
    public var isMonotone: Bool {
        guard bins.count >= 2, bins.count == values.count, (bins + values).allSatisfy(\.isFinite) else { return false }
        return zip(bins, bins.dropFirst()).allSatisfy { $0 < $1 } && zip(values, values.dropFirst()).allSatisfy { $0 <= $1 }
    }
}

/// A gain table's numbers as the audio thread reads them: pointers into a `GainTable`.
@frozen public struct GainTableNumbers: BitwiseCopyable, @unchecked Sendable {
    public let rows: Int
    /// Bins per row: every row has the same number.
    public let width: Int
    /// Per row: 0 a peak hold, 1 a running mean, and its coefficient per sample.
    public let kinds: UnsafePointer<Int>
    public let coefficients: UnsafePointer<Double>
    /// Per row `width` bins and values, row after row; and the slope carried on past the last bin.
    public let bins: UnsafePointer<Double>
    public let values: UnsafePointer<Double>
    public let slopes: UnsafePointer<Double>

    /// The reduction one row asks for when it holds `value`.
    @_noAllocation @_noLocks
    @inlinable public func ask(_ row: Int, _ value: Double) -> Double {
        let numbers = self
        let width = numbers.width, bins = numbers.bins + row * width, values = numbers.values + row * width
        if value > bins[width - 1] { return values[width - 1] + (value - bins[width - 1]) * numbers.slopes[row] }
        return TableLookup.linear(value, bins, values, count: width, left: values[0], right: values[width - 1])
    }

    /// The reduction in dB a stream gets for needing `needed` dB now, its detectors' memory in `held` (one per row).
    @_noAllocation @_noLocks
    @inlinable public func reduction(_ needed: Double, held: UnsafeMutablePointer<Double>) -> Double {
        let numbers = self
        var reduction = needed
        for row in 0..<numbers.rows {
            var h: Double
            if numbers.kinds[row] == 0 {
                h = held[row] * numbers.coefficients[row]
                if needed > h { h = needed }
            } else {
                h = held[row] + numbers.coefficients[row] * (needed - held[row])
            }
            held[row] = h
            let asked = ask(row, h)
            if asked > reduction { reduction = asked }
        }
        return reduction
    }
}

/// A gain law as a table of rows, its numbers held for the audio thread. Made away from it, never written after.
public final class GainTable: @unchecked Sendable {
    public let rows: [GainTableRow]
    public let sampleRate: Double
    public let numbers: GainTableNumbers
    private let kinds: UnsafeMutablePointer<Int>
    private let memory: UnsafeMutablePointer<Double>

    /// nil for no rows, a row that is not monotone (`GainTableRow.isMonotone`), or rows of different widths.
    public init?(_ rows: [GainTableRow], sampleRate: Double) {
        guard let width = rows.first?.bins.count, rows.allSatisfy({ $0.isMonotone && $0.bins.count == width }), sampleRate > 0 else { return nil }
        self.rows = rows
        self.sampleRate = sampleRate
        let count = rows.count
        kinds = .allocate(capacity: count)
        memory = .allocate(capacity: count * (2 + 2 * width))
        let coefficients = memory, slopes = memory + count, bins = memory + 2 * count, values = bins + count * width
        for (index, row) in rows.enumerated() {
            switch row.detector {
            case .peak(let milliseconds):
                kinds[index] = 0
                coefficients[index] = milliseconds > 0 ? exp(-1 / (milliseconds * 1e-3 * sampleRate)) : 0
            case .mean(let milliseconds):
                kinds[index] = 1
                coefficients[index] = milliseconds > 0 ? 1 - exp(-1 / (milliseconds * 1e-3 * sampleRate)) : 1
            }
            for bin in 0..<width {
                bins[index * width + bin] = row.bins[bin]
                values[index * width + bin] = row.values[bin]
            }
            slopes[index] = (row.values[width - 1] - row.values[width - 2]) / (row.bins[width - 1] - row.bins[width - 2])
        }
        numbers = GainTableNumbers(rows: count, width: width, kinds: UnsafePointer(kinds), coefficients: UnsafePointer(coefficients), bins: UnsafePointer(bins),
                                   values: UnsafePointer(values), slopes: UnsafePointer(slopes))
    }

    deinit {
        kinds.deallocate()
        memory.deallocate()
    }

    /// A table built from a rule: each part asks for `slope` x (held - `offsetDB`) above the offset, with a soft knee
    /// `kneeDB` wide (0 for none), binned every `stepDB` from 0 to `topDB`.
    public static func rule(_ parts: [(detector: GainTableRow.Detector, offsetDB: Double, slope: Double)], topDB: Double = 24, stepDB: Double = 1, kneeDB: Double = 1,
                            sampleRate: Double) -> GainTable? {
        let count = Int(((topDB + stepDB / 2) / stepDB).rounded(.up))
        let bins = (0..<count).map { Double($0) * stepDB }
        let rows = parts.map { part in
            GainTableRow(part.detector, bins: bins, values: bins.map { bin in
                let z = bin - part.offsetDB, k = kneeDB
                let v = k > 0 ? (z <= -k / 2 ? 0 : z >= k / 2 ? z : (z + k / 2) * (z + k / 2) / (2 * k)) : max(z, 0)
                return part.slope * v
            })
        }
        return GainTable(rows, sampleRate: sampleRate)
    }

    /// The catch and a release: the reduction needed now, and the same held with a 15 ms release.
    public static func catchAndRelease(sampleRate: Double, releaseMilliseconds: Double = 15) -> GainTable {
        rule([(.peak(milliseconds: 0), 0, 1), (.peak(milliseconds: releaseMilliseconds), 0, 1)], kneeDB: 0, sampleRate: sampleRate)!
    }

    /// The reduction over a whole series of needed reductions in dB, from nothing held: for checking. Not for the audio thread.
    public func reductions(_ needed: [Double]) -> [Double] {
        let held = UnsafeMutablePointer<Double>.allocate(capacity: rows.count)
        held.initialize(repeating: 0, count: rows.count)
        defer { held.deallocate() }
        return needed.map { numbers.reduction($0, held: held) }
    }
}
