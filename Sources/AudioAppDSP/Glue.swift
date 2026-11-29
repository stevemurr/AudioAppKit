import AudioAppCore
import AudioAppRealtime
import Darwin

// A slow gain shared by a whole mix, program-dependent. One state variable, pressure: the running mean of how far the
// mix's held peak stands above a knee (the session's own loud level), in dB. An isolated hit lifts it a little and
// briefly; a dense loud passage holds it up. The reduction is looked up from the held level against the knee and the
// pressure (a soft-knee ratio above the knee, scaled by a share that rises with pressure), times the amount, and
// followed with a fast attack and a release that is looked up from pressure too: sustained reduction lets go slower.
// A third lookup on pressure, the drive, is for whatever else follows pressure (the colour's share, if asked).
// The arithmetic is `heart/peaks.py`'s `pressure_and_shared`, in its order.

/// The glue's law as tables over binned held level (dB about the knee) and binned pressure (dB). Never written after it is made.
public final class GlueTables: @unchecked Sendable {
    public let levelBins: [Double]
    public let pressureBins: [Double]
    /// Per level bin, per pressure bin: the reduction in dB at an amount of 1.
    public let reduction: [[Double]]
    /// Per pressure bin: the release in milliseconds, and the drive.
    public let releaseMilliseconds: [Double]
    public let drive: [Double]
    /// The held peak's release, the pressure's time constant and the attack, in milliseconds.
    public let heldMilliseconds: Double
    public let pressureMilliseconds: Double
    public let attackMilliseconds: Double
    public let sampleRate: Double
    public let numbers: GlueNumbers
    private let memory: UnsafeMutablePointer<Double>

    /// nil for tables of the wrong sizes, fewer than two bins either way, or bins that are not evenly spaced and rising.
    public init?(levelBins: [Double], pressureBins: [Double], reduction: [[Double]], releaseMilliseconds: [Double], drive: [Double], heldMilliseconds: Double = 100,
                 pressureMilliseconds: Double = 500, attackMilliseconds: Double = 5, sampleRate: Double) {
        let levels = levelBins.count, pressures = pressureBins.count
        guard levels >= 2, pressures >= 2, reduction.count == levels, reduction.allSatisfy({ $0.count == pressures }),
              releaseMilliseconds.count == pressures, drive.count == pressures, sampleRate > 0,
              zip(levelBins, levelBins.dropFirst()).allSatisfy({ $0 < $1 }), zip(pressureBins, pressureBins.dropFirst()).allSatisfy({ $0 < $1 }) else { return nil }
        self.levelBins = levelBins
        self.pressureBins = pressureBins
        self.reduction = reduction
        self.releaseMilliseconds = releaseMilliseconds
        self.drive = drive
        self.heldMilliseconds = heldMilliseconds
        self.pressureMilliseconds = pressureMilliseconds
        self.attackMilliseconds = attackMilliseconds
        self.sampleRate = sampleRate
        memory = .allocate(capacity: levels + pressures + levels * pressures + 2 * pressures)
        let lb = memory, pb = memory + levels, table = pb + pressures, release = table + levels * pressures, drives = release + pressures
        for index in 0..<levels { lb[index] = levelBins[index] }
        for index in 0..<pressures {
            pb[index] = pressureBins[index]
            release[index] = releaseMilliseconds[index]
            drives[index] = drive[index]
        }
        for level in 0..<levels { for pressure in 0..<pressures { table[level * pressures + pressure] = reduction[level][pressure] } }
        numbers = GlueNumbers(levels: levels, pressures: pressures, levelBins: UnsafePointer(lb), pressureBins: UnsafePointer(pb), table: UnsafePointer(table),
                              release: UnsafePointer(release), drive: UnsafePointer(drives), heldDecay: exp(-1 / (heldMilliseconds * 1e-3 * sampleRate)),
                              pressureCoefficient: 1 - exp(-1 / (pressureMilliseconds * 1e-3 * sampleRate)),
                              attackCoefficient: 1 - exp(-1 / (attackMilliseconds * 1e-3 * sampleRate)), rate: sampleRate)
    }

    deinit { memory.deallocate() }

    /// The law from a rule: `ratio`:1 above the knee with a soft knee `softDB` wide, levels -12 to +12 dB about it in
    /// 1 dB bins; pressures 0 to 8 dB in 0.5 dB bins; a share that rises smoothly from 0 at `pressureOn` to 1 at
    /// `pressureFull`, which scales the reduction, takes the release from `releaseFast` to `releaseSlow` ms, and the
    /// drive from `driveLow` to 1.
    public static func rule(ratio: Double = 3, softDB: Double = 4, pressureOn: Double = 0.25, pressureFull: Double = 1.5, releaseFast: Double = 60, releaseSlow: Double = 400,
                            driveLow: Double = 0.5, pressureMilliseconds: Double = 500, sampleRate: Double) -> GlueTables {
        let levelBins = (0..<25).map { -12.0 + Double($0) * 1.0 }
        let pressureBins = (0..<17).map { 0.0 + Double($0) * 0.5 }
        let k = softDB
        let law = levelBins.map { z -> Double in
            (z <= -k / 2 ? 0 : z >= k / 2 ? z : (z + k / 2) * (z + k / 2) / (2 * k)) * (1 - 1 / ratio)
        }
        let share = pressureBins.map { p -> Double in
            let z = min(max((p - pressureOn) / (pressureFull - pressureOn), 0), 1)
            return z * z * (3 - 2 * z)
        }
        return GlueTables(levelBins: levelBins, pressureBins: pressureBins, reduction: law.map { l in share.map { l * $0 } },
                          releaseMilliseconds: share.map { releaseFast + (releaseSlow - releaseFast) * $0 }, drive: share.map { driveLow + (1 - driveLow) * $0 },
                          pressureMilliseconds: pressureMilliseconds, sampleRate: sampleRate)!
    }
}

/// The glue's tables as the audio thread reads them: pointers into a `GlueTables`.
@frozen public struct GlueNumbers: BitwiseCopyable, @unchecked Sendable {
    public let levels: Int
    public let pressures: Int
    public let levelBins: UnsafePointer<Double>
    public let pressureBins: UnsafePointer<Double>
    public let table: UnsafePointer<Double>
    public let release: UnsafePointer<Double>
    public let drive: UnsafePointer<Double>
    public let heldDecay: Double
    public let pressureCoefficient: Double
    public let attackCoefficient: Double
    public let rate: Double
}

/// Where the glue has got to: its held peak, the pressure, and the reduction in force.
@frozen public struct GlueState: Sendable, Equatable {
    public var held = 0.0
    public var pressure = 0.0
    /// The shared reduction in dB, 0 or more.
    public var reductionDB = 0.0

    public init() {}
}

/// The shared gain over a mix, a sample at a time. Made of a pointer to its state.
public struct GlueFollower: @unchecked Sendable {
    public let state: UnsafeMutablePointer<GlueState>

    public init() {
        state = .allocate(capacity: 1)
        state.initialize(to: GlueState())
    }

    public func free() { state.deallocate() }

    /// Nothing heard: no held peak, no pressure, no reduction. The defined start, for the top of a song or a jump.
    @_noAllocation @_noLocks
    public func reset() { state.pointee = GlueState() }

    /// The table read between its bins, held at its edges.
    @_noAllocation @_noLocks
    @inlinable static func lookup(_ level: Double, _ pressure: Double, _ n: GlueNumbers) -> Double {
        var xi = (level - n.levelBins[0]) / (n.levelBins[1] - n.levelBins[0])
        xi = min(max(xi, 0), Double(n.levels - 1) - 1e-9)
        var yi = (pressure - n.pressureBins[0]) / (n.pressureBins[1] - n.pressureBins[0])
        yi = min(max(yi, 0), Double(n.pressures - 1) - 1e-9)
        let i0 = Int(xi), j0 = Int(yi)
        let fx = xi - Double(i0), fy = yi - Double(j0)
        let t = n.table, w = n.pressures
        return t[i0 * w + j0] * (1 - fx) * (1 - fy) + t[(i0 + 1) * w + j0] * fx * (1 - fy) + t[i0 * w + j0 + 1] * (1 - fx) * fy + t[(i0 + 1) * w + j0 + 1] * fx * fy
    }

    /// The drive the pressure asks for now.
    @_noAllocation @_noLocks
    public func drive(_ n: GlueNumbers) -> Double {
        TableLookup.linear(state.pointee.pressure, n.pressureBins, n.drive, count: n.pressures, left: n.drive[0], right: n.drive[n.pressures - 1])
    }

    /// One sample: the mix's peak now (the larger of its sides' magnitudes), against the knee, at this amount.
    /// - Returns: the shared reduction in dB now.
    @_noAllocation @_noLocks
    @discardableResult
    public func next(peak: Double, knee: Double, amount: Double, _ n: GlueNumbers) -> Double {
        var s = state.pointee
        s.held *= n.heldDecay
        if peak > s.held { s.held = peak }
        var target = 0.0
        // Well under the knee (2.5 dB or more) the table asks nothing and there is no pressure to add: no logarithm needed.
        if s.held > knee * 0.7498942093324559 {
            let ratio = s.held / knee
            let level = 20 * RealtimeMath.log10(max(abs(ratio), 1e-30))
            let over = max(level, 0)
            s.pressure += n.pressureCoefficient * (over - s.pressure)
            target = amount * Self.lookup(level, s.pressure, n)
        } else {
            s.pressure += n.pressureCoefficient * (0 - s.pressure)
        }
        if target > s.reductionDB {
            s.reductionDB += n.attackCoefficient * (target - s.reductionDB)
        } else if s.reductionDB != 0 || target != 0 {
            let release = TableLookup.linear(s.pressure, n.pressureBins, n.release, count: n.pressures, left: n.release[0], right: n.release[n.pressures - 1])
            s.reductionDB += (1 - RealtimeMath.exp(-1 / (release * 1e-3 * n.rate))) * (target - s.reductionDB)
        }
        state.pointee = s
        return s.reductionDB
    }
}
