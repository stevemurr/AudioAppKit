import AudioAppCore
import AudioAppRealtime
import Foundation

/// Up to four channels of tape models stepped side by side in the lanes of the processor's vectors: each lane the same
/// scalar arithmetic, in the same order, as `TapeCore` runs it, so every channel comes out exactly as its own core
/// would have made it.
///
/// The channels' state stays in their own `TapeCore`s: a lane takes its core's state in where its channel starts
/// running in a call and gives it back where it stops, so which channels share a call, and in which lanes, changes
/// nothing. What the lanes hold between calls is room to work in, made for at most so many sections and taps: one
/// `TapeLanes` serves one thread at a time. The saturation's and the gain's knots are found lane by lane; everything
/// else runs in the lanes.
public struct TapeLanes: @unchecked Sendable {
    /// How many channels it steps at once.
    public static var width: Int { @_noAllocation @_noLocks get { 4 } }

    public let sectionCapacity: Int
    public let linCapacity: Int
    public let tapCapacity: Int
    /// Per section (A's, the inverse's, lin's) its two states, and the FIR's history twice over: room to work in.
    @usableFromInline let z: UnsafeMutablePointer<SIMD4<Double>>
    @usableFromInline let history: UnsafeMutablePointer<SIMD4<Double>>
    @usableFromInline let lanes: UnsafeMutablePointer<LaneState>

    /// Where the call has got to: the history's newest place, the gain stage's low-pass, the drive and its inverse,
    /// and which lanes' channels are running.
    @usableFromInline struct LaneState {
        @usableFromInline var at = 0
        @usableFromInline var flux = SIMD4<Double>(repeating: 0)
        @usableFromInline var drive = SIMD4<Double>(repeating: 1)
        @usableFromInline var back = SIMD4<Double>(repeating: 1)
        /// Per lane: 0 while its channel is not running, else which of its runs it is in (1 or 2).
        @usableFromInline var running = SIMD4<Int64>(repeating: 0)
        @inlinable init() {}
    }

    public init(sections: Int, linSections: Int, taps: Int) {
        sectionCapacity = max(sections, 0)
        linCapacity = max(linSections, 0)
        tapCapacity = max(taps, 1)
        let states = max(2 * (2 * sectionCapacity + linCapacity), 1)
        z = .allocate(capacity: states)
        z.initialize(repeating: SIMD4(repeating: 0), count: states)
        history = .allocate(capacity: 2 * tapCapacity)
        history.initialize(repeating: SIMD4(repeating: 0), count: 2 * tapCapacity)
        lanes = .allocate(capacity: 1)
        lanes.initialize(to: LaneState())
    }

    /// Lanes just big enough for these numbers.
    public init(fitting numbers: TapeNumbers) {
        self.init(sections: numbers.sections, linSections: numbers.linSections, taps: numbers.taps)
    }

    public func free() {
        z.deallocate()
        history.deallocate()
        lanes.deallocate()
    }

    /// Whether the lanes have room for these numbers.
    @_noAllocation @_noLocks
    @inlinable public func fits(_ numbers: TapeNumbers) -> Bool {
        numbers.sections <= sectionCapacity && numbers.linSections <= linCapacity && numbers.taps <= tapCapacity
    }

    /// Runs `count` channels (1 to `width`) over a stretch of `frames`, channel k from `inputs[k]` into `outputs[k]`
    /// (they may be the same memory) through `cores[k]`, in at most two runs: `runs[4k]..<runs[4k + 1]`, then
    /// `runs[4k + 2]..<runs[4k + 3]` (empty when the bounds are equal; the second, if any, after the first). It is, to
    /// the bit, what this does for each channel:
    ///
    ///     for each chunk of `chunk` frames from the stretch's start (the last may be short):
    ///         the part of the chunk inside each run, if any: cores[k].process(numbers, its input, its output, drive: drives[c * width + k])
    ///     at the end of the first run, when `clears[k]`: cores[k].reset()
    ///     every frame outside the runs: output 0, and the core is not touched
    ///
    /// - Parameters:
    ///   - drives: per chunk, `width` drives (the gain going in, taken back out coming out), one per lane.
    ///   - runs: per channel, four frames (each from 0 to `frames`).
    @_noAllocation @_noLocks
    @inlinable public func process(_ n: TapeNumbers, count: Int, cores: UnsafePointer<TapeCore>, inputs: UnsafePointer<UnsafePointer<Float>>,
                        outputs: UnsafePointer<UnsafeMutablePointer<Float>>, frames: Int, chunk: Int, drives: UnsafePointer<Double>,
                        runs: UnsafePointer<Int>, clears: UnsafePointer<Bool>) {
        let count = min(max(count, 0), Self.width)
        guard frames > 0, count > 0 else { return }
        let chunk = max(chunk, 1)
        // A channel whose core does not fit these numbers, or the lanes not fitting them: each core by itself, as it would be run.
        var alone = !fits(n)
        for lane in 0..<count where !cores[lane].fits(n) { alone = true }
        if alone {
            for lane in 0..<count {
                single(n, cores[lane], inputs[lane], outputs[lane], frames: frames, chunk: chunk, drives: drives, lane: lane, runs: runs + 4 * lane, clears: clears[lane])
            }
            return
        }
        let sections = n.sections, linSections = n.linSections
        let states = 2 * (2 * sections + linSections)
        for index in 0..<states { z[index] = SIMD4(repeating: 0) }
        for index in 0..<(2 * n.taps) { history[index] = SIMD4(repeating: 0) }
        lanes.pointee = LaneState()
        loadDrives(drives, 0, count: count)
        // Lane k's run r is runs[4k + 2r]..<runs[4k + 2r + 1], held to the stretch.
        @inline(__always) func bound(_ lane: Int, _ index: Int) -> Int { min(max(runs[4 * lane + index], 0), frames) }
        for lane in 0..<count where bound(lane, 0) == 0 && bound(lane, 1) > 0 { takeIn(n, cores[lane], lane, run: 1) }
        var frame = 0
        while frame < frames {
            // Up to the next frame where something changes: a chunk's end, or a channel starting or stopping.
            var next = min(frames, (frame / chunk + 1) * chunk)
            for lane in 0..<count {
                for index in 0..<4 where bound(lane, index) > frame && bound(lane, index) < next { next = bound(lane, index) }
            }
            let running = lanes.pointee.running
            for f in frame..<next {
                var input = SIMD4<Double>(repeating: 0)
                for lane in 0..<count where running[lane] != 0 { input[lane] = Double(inputs[lane][f]) }
                let y = step(n, input * lanes.pointee.drive) * lanes.pointee.back
                for lane in 0..<count { outputs[lane][f] = running[lane] != 0 ? Float(y[lane]) : 0 }
            }
            frame = next
            let chunkEnds = frame % chunk == 0 || frame == frames
            if chunkEnds { settle(states) }
            for lane in 0..<count {
                let run = Int(lanes.pointee.running[lane])
                guard run != 0, bound(lane, 2 * run - 1) == frame else { continue }
                if !chunkEnds { settle(states, lane: lane) }
                giveBack(n, cores[lane], lane)
                if run == 1, clears[lane] { cores[lane].reset() }
            }
            if frame < frames {
                if frame % chunk == 0 { loadDrives(drives, frame / chunk, count: count) }
                for lane in 0..<count where lanes.pointee.running[lane] == 0 {
                    if bound(lane, 0) == frame, bound(lane, 1) > frame {
                        takeIn(n, cores[lane], lane, run: 1)
                    } else if bound(lane, 2) == frame, bound(lane, 3) > frame, bound(lane, 2) >= bound(lane, 1) {
                        takeIn(n, cores[lane], lane, run: 2)
                    }
                }
            }
        }
    }

    /// A lane's channel starts running: its core's state taken in, its history laid along the lanes' own.
    @_noAllocation @_noLocks
    @inlinable func takeIn(_ n: TapeNumbers, _ core: TapeCore, _ lane: Int, run: Int64) {
        let taps = n.taps, at = lanes.pointee.at
        for index in 0..<(2 * n.sections + n.linSections) {
            z[2 * index][lane] = core.filters[index].z1
            z[2 * index + 1][lane] = core.filters[index].z2
        }
        let mine = core.memory.pointee.at
        for k in 0..<taps {
            let value = core.history[mine + k]
            history[(at + k) % taps][lane] = value
            history[(at + k) % taps + taps][lane] = value
        }
        lanes.pointee.flux[lane] = core.memory.pointee.flux
        lanes.pointee.running[lane] = run
    }

    /// It stops: its state given back to its core.
    @_noAllocation @_noLocks
    @inlinable func giveBack(_ n: TapeNumbers, _ core: TapeCore, _ lane: Int) {
        let taps = n.taps, at = lanes.pointee.at
        for index in 0..<(2 * n.sections + n.linSections) {
            core.filters[index].z1 = z[2 * index][lane]
            core.filters[index].z2 = z[2 * index + 1][lane]
        }
        for k in 0..<taps {
            let value = history[at + k][lane]
            core.history[k] = value
            core.history[k + taps] = value
        }
        core.memory.pointee.at = 0
        core.memory.pointee.flux = lanes.pointee.flux[lane]
        lanes.pointee.running[lane] = 0
    }

    /// The end of a core's `process` call: what `TapeCore.settle` does, in every lane (|v| < 1e-30, as the scalar test reads it).
    @_noAllocation @_noLocks
    @inlinable func settle(_ states: Int) {
        let tiny = SIMD4<Double>(repeating: 1e-30), zero = SIMD4<Double>(repeating: 0)
        for index in 0..<states { z[index].replace(with: zero, where: (z[index] .< tiny) .& (z[index] .> -tiny)) }
        lanes.pointee.flux.replace(with: zero, where: (lanes.pointee.flux .< tiny) .& (lanes.pointee.flux .> -tiny))
    }

    /// The same for one lane, where its channel stops inside a chunk.
    @_noAllocation @_noLocks
    @inlinable func settle(_ states: Int, lane: Int) {
        for index in 0..<states where Swift.abs(z[index][lane]) < 1e-30 { z[index][lane] = 0 }
        if Swift.abs(lanes.pointee.flux[lane]) < 1e-30 { lanes.pointee.flux[lane] = 0 }
    }

    @_noAllocation @_noLocks
    @inlinable func loadDrives(_ drives: UnsafePointer<Double>, _ number: Int, count: Int) {
        for lane in 0..<count {
            let drive = drives[number * Self.width + lane]
            lanes.pointee.drive[lane] = drive
            lanes.pointee.back[lane] = 1 / drive
        }
    }

    /// One frame of every lane: `TapeCore.step`'s arithmetic, the drive already applied.
    @_noAllocation @_noLocks
    @inlinable @inline(__always) func step(_ n: TapeNumbers, _ driven: SIMD4<Double>) -> SIMD4<Double> {
        var x = driven * n.inScale
        let sections = n.sections
        for index in 0..<sections { x = biquad(index, x, n.a[index]) }
        // The saturation: each lane's knot found by itself, the curve's arithmetic in the lanes.
        var magnitude = SIMD4<Double>(repeating: 0), knot = magnitude, area = magnitude, slope = magnitude, curve = magnitude
        for lane in 0..<4 {
            let m = Swift.abs(x[lane])
            var low = 0, high = n.knots
            while low < high {
                let middle = (low + high) >> 1
                if n.satKnots[middle] <= m { low = middle + 1 } else { high = middle }
            }
            let index = Swift.max(low - 1, 0)
            magnitude[lane] = m
            knot[lane] = n.satKnots[index]
            area[lane] = n.satArea[index]
            slope[lane] = n.satSlopes[index]
            curve[lane] = n.satCurve[index]
        }
        let d = magnitude - knot
        let shaped = area + (slope + curve * d) * d
        for lane in 0..<4 { x[lane] = Double(signOf: x[lane], magnitudeOf: shaped[lane]) }
        let flux = (1.0 - n.pole) * x + n.pole * lanes.pointee.flux
        lanes.pointee.flux = flux
        // The gain: each lane's knot by itself, the line in the lanes.
        var v = SIMD4<Double>(repeating: 0), values = v, steps = v, knots = v
        for lane in 0..<4 {
            let level = Swift.min(Swift.max(flux[lane], n.gainKnots[0]), n.gainKnots[n.gainCount - 1])
            var low = 0, high = n.gainCount
            while low < high {
                let middle = (low + high) >> 1
                if n.gainKnots[middle] <= level { low = middle + 1 } else { high = middle }
            }
            let index = Swift.min(low - 1, n.gainCount - 2)
            v[lane] = level
            values[lane] = n.gainValues[index]
            steps[lane] = n.gainSteps[index]
            knots[lane] = n.gainKnots[index]
        }
        x *= values + steps * (v - knots)
        for index in 0..<sections { x = biquad(sections + index, x, n.inverse[index]) }
        x *= n.midScale
        for index in 0..<n.linSections { x = biquad(2 * sections + index, x, n.lin[index]) }
        let taps = n.taps
        var at = lanes.pointee.at
        at = (at == 0 ? taps : at) - 1
        lanes.pointee.at = at
        history[at] = x
        history[at + taps] = x
        var y = SIMD4<Double>(repeating: 0)
        let h = history + at
        for k in 0..<taps { y += n.fir[k] * h[k] }
        return y * n.outScale
    }

    /// One section in every lane: `BiquadState.step`'s arithmetic.
    @_noAllocation @_noLocks
    @inlinable @inline(__always) func biquad(_ index: Int, _ x: SIMD4<Double>, _ c: BiquadCoefficients) -> SIMD4<Double> {
        let y = c.b0 * x + z[2 * index]
        z[2 * index] = c.b1 * x - c.a1 * y + z[2 * index + 1]
        z[2 * index + 1] = c.b2 * x - c.a2 * y
        return y
    }

    /// One channel by its own core, as `process` promises it.
    @_noAllocation @_noLocks
    @inlinable func single(_ n: TapeNumbers, _ core: TapeCore, _ input: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>, frames: Int, chunk: Int,
                drives: UnsafePointer<Double>, lane: Int, runs: UnsafePointer<Int>, clears: Bool) {
        for run in 0..<2 {
            let from = min(max(runs[2 * run], 0), frames), to = min(max(runs[2 * run + 1], 0), frames)
            if run == 1, from < min(max(runs[1], 0), frames) { continue }
            var start = 0
            while start < frames {
                let end = min(start + chunk, frames)
                let low = max(start, from), high = min(end, to)
                if low < high { core.process(n, input + low, output + low, frames: high - low, drive: drives[(start / chunk) * Self.width + lane]) }
                start = end
            }
            if run == 0, clears, from < to { core.reset() }
        }
        let a = min(max(runs[0], 0), frames), b = min(max(runs[1], 0), frames), c = min(max(runs[2], 0), frames), d = min(max(runs[3], 0), frames)
        for frame in 0..<frames where !(frame >= a && frame < b) && !(frame >= c && frame < d && c >= b) { output[frame] = 0 }
    }
}
