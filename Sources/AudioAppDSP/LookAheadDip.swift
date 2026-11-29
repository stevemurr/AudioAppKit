import AudioAppCore
import AudioAppRealtime
import Darwin

// A gain that dips ahead of what needs it, smoothly and never above it: the required gain held at its lowest over the
// next `length` samples, then averaged over the last `length` with a Hann window. Every value averaged at a sample
// was the lowest over a stretch that contains that sample, so the result is never above what the sample required; a
// single required dip comes out as a bell `length` samples either side of it. Live, the next samples are not there
// yet, so the gain comes out `length - 1` samples late and what it is applied to waits as long.
//
// The lowest of the last `length` values is kept by a monotone deque (each value goes in once and comes out once),
// and the window's sum is taken only while some held value in it is under 1: elsewhere the gain is 1.

/// The look-ahead dip of one stream of required gains, as the audio thread runs it. Made of pointers.
public struct LookAheadDip: @unchecked Sendable {
    /// How many samples ahead it looks, and how wide the window it averages with.
    public let length: Int
    /// The window over the last `length` minima, newest first: a Hann of `length + 2` points without its two ends, summing to 1.
    let weights: UnsafeMutablePointer<Double>
    /// The last `length` minima, a ring.
    let minima: UnsafeMutablePointer<Double>
    /// The deque: the times and values of the required gains that can still be the lowest, values rising from its front.
    let times: UnsafeMutablePointer<Int>
    let values: UnsafeMutablePointer<Double>
    let state: UnsafeMutablePointer<LookAheadDipState>

    /// - Parameter length: 1 or more; 1 passes the required gain straight through.
    public init(length: Int) {
        self.length = max(length, 1)
        let window = Self.window(self.length)
        weights = .allocate(capacity: self.length)
        weights.initialize(from: window, count: self.length)
        minima = .allocate(capacity: self.length)
        minima.initialize(repeating: 1, count: self.length)
        times = .allocate(capacity: self.length + 1)
        times.initialize(repeating: 0, count: self.length + 1)
        values = .allocate(capacity: self.length + 1)
        values.initialize(repeating: 1, count: self.length + 1)
        state = .allocate(capacity: 1)
        state.initialize(to: LookAheadDipState())
    }

    public func free() {
        weights.deallocate()
        minima.deallocate()
        times.deallocate()
        values.deallocate()
        state.deallocate()
    }

    /// How many samples late the gain is against the required gain it answers.
    public var latency: Int { length - 1 }

    /// The normalised Hann window of `length` points: numpy's `hanning(length + 2)[1:-1]` over its sum.
    public static func window(_ length: Int) -> [Double] {
        let points = Double(length + 2)
        var window = (1...length).map { index -> Double in
            let n = Double(1 - (length + 2) + 2 * index)
            return 0.5 + 0.5 * cos(Double.pi * n / (points - 1))
        }
        var sum = 0.0
        for value in window { sum += value }
        for index in window.indices { window[index] /= sum }
        return window
    }

    /// Nothing heard: every required gain so far 1.
    @_noAllocation @_noLocks
    public func reset() {
        for index in 0..<length { minima[index] = 1 }
        state.pointee = LookAheadDipState()
    }

    /// Whether the gain is 1 now and stays 1 for as long as nothing under 1 is required: no held value under 1 in the window.
    public var isAtRest: Bool { @_noAllocation @_noLocks get { state.pointee.below == 0 && (state.pointee.count == 0 || values[state.pointee.front] >= 1) } }

    /// Takes the required gain for this sample and gives the gain for the sample `latency` back.
    @_noAllocation @_noLocks
    public func next(_ required: Double) -> Double {
        let span = length + 1
        var s = state.pointee
        // Out of the back go the values the new one is at or under: they can no longer be the lowest.
        while s.count > 0 {
            let back = (s.front + s.count - 1) % span
            if values[back] >= required { s.count -= 1 } else { break }
        }
        let slot = (s.front + s.count) % span
        times[slot] = s.time
        values[slot] = required
        s.count += 1
        // Out of the front goes a value from before the window.
        if times[s.front] <= s.time - length {
            s.front = (s.front + 1) % span
            s.count -= 1
        }
        let lowest = min(values[s.front], 1)
        let old = minima[s.at]
        if old < 1 { s.below -= 1 }
        minima[s.at] = lowest
        if lowest < 1 { s.below += 1 }
        var gain = 1.0
        if s.below > 0 {
            var sum = 0.0
            var at = s.at
            for index in 0..<length {
                sum += weights[index] * minima[at]
                at = at == 0 ? length - 1 : at - 1
            }
            gain = min(sum, 1)
        }
        s.at = s.at + 1 == length ? 0 : s.at + 1
        s.time += 1
        state.pointee = s
        return gain
    }

    /// The same over a whole series offline, aligned with it: before the start, the lowest of the first `length`
    /// values, so a dip there is still covered. For checking the live form against.
    public static func offline(_ required: [Double], length: Int) -> [Double] {
        guard length > 1, !required.isEmpty else { return required }
        let count = required.count
        var minimum = [Double](repeating: 1, count: count)
        for start in 0..<count {
            var lowest = required[start]
            for index in start..<min(start + length, count) { lowest = min(lowest, required[index]) }
            // Past the end the last value is held, as scipy's "nearest" has it.
            if start + length > count { lowest = min(lowest, required[count - 1]) }
            minimum[start] = lowest
        }
        let window = Self.window(length)
        let before = required[..<min(length, count)].min() ?? 1
        return (0..<count).map { t in
            var sum = 0.0
            for index in 0..<length {
                let at = t - index
                sum += window[index] * (at >= 0 ? minimum[at] : before)
            }
            return min(sum, 1)
        }
    }
}

struct LookAheadDipState {
    var time = 0
    var at = 0
    var front = 0
    var count = 0
    /// How many of the minima in the ring are under 1.
    var below = 0
}

/// Reading tables the way numpy's `interp` does: the points' x rising, held at the end values outside them, and
/// between two points the straight line, worked out as numpy works it out so the two agree to the bit.
public enum TableLookup {
    /// The value at `x` of the line through the points (`xs`, `ys`), `count` of them; `left` before the first and `right` past the last.
    @_noAllocation @_noLocks
    @inlinable public static func linear(_ x: Double, _ xs: UnsafePointer<Double>, _ ys: UnsafePointer<Double>, count: Int, left: Double, right: Double) -> Double {
        if x.isNaN { return x }
        if x > xs[count - 1] { return right }
        if x < xs[0] { return left }
        if count == 1 { return ys[0] }
        // The last point at or before x.
        var low = 0, high = count - 1
        if x >= xs[high] { return ys[high] }
        while high - low > 1 {
            let middle = (low + high) / 2
            if xs[middle] <= x { low = middle } else { high = middle }
        }
        if xs[low] == x { return ys[low] }
        let slope = (ys[low + 1] - ys[low]) / (xs[low + 1] - xs[low])
        return slope * (x - xs[low]) + ys[low]
    }
}
