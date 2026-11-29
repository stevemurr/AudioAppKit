import AudioAppCore
import AudioAppRealtime
import Darwin

// How much each of N streams that sum to a mix gives so that a sample of the mix lands on a threshold T. At a sample
// where |x| > T, with s the sign of the peak, each stream's contribution in the direction of the peak is p_k = s c_k.
// A share `glue` of the dip, in dB, comes off every stream alike: u = (T / |x|)^glue. The rest comes off the streams
// pushing the peak, by the smallest least-squares change of their gains that lands it:
//
//     a_k = u (1 - lam w_k p_k)   for p_k > 0,      a_k = u   for p_k <= 0,
//     sum_k a_k p_k = T   =>   lam = (|x| - T / u) / sum_{p_k > 0} w_k p_k^2
//
// so a stream that put in little dips little, and one pulling against the peak is left alone (dipping it would raise
// the peak). A stream that would go under the floor is held there and lam is solved again over the rest. Each channel
// is solved by itself and a stream takes the lower of its gains: linked across the channels. With glue 1 every
// stream gets T / |x|, a bus limiter's gain. The arithmetic is `heart/peaks.py`'s `required_gains`, in its order.

/// The split as the audio thread runs it: room for the working values of up to `capacity` streams. Made of pointers.
public struct SourceSplit: @unchecked Sendable {
    public let capacity: Int
    let pushes: UnsafeMutablePointer<Double>
    let solved: UnsafeMutablePointer<Double>
    let isFree: UnsafeMutablePointer<Bool>
    let fixed: UnsafeMutablePointer<Bool>

    public init(capacity: Int) {
        self.capacity = max(capacity, 1)
        pushes = .allocate(capacity: self.capacity)
        pushes.initialize(repeating: 0, count: self.capacity)
        solved = .allocate(capacity: self.capacity)
        solved.initialize(repeating: 1, count: self.capacity)
        isFree = .allocate(capacity: self.capacity)
        isFree.initialize(repeating: false, count: self.capacity)
        fixed = .allocate(capacity: self.capacity)
        fixed.initialize(repeating: false, count: self.capacity)
    }

    public func free() {
        pushes.deallocate()
        solved.deallocate()
        isFree.deallocate()
        fixed.deallocate()
    }

    /// Per stream, the gain that lands this sample of the mix on the threshold; 1 for every stream where the mix is not over it.
    /// - Parameters:
    ///   - contributions: the sample of each stream, two sides each: stream k's at `2 k` and `2 k + 1`.
    ///   - count: how many streams (no more than `capacity`).
    ///   - floor: the lowest gain a stream is given (a factor).
    ///   - weights: per stream how readily it gives (1 for all when nil).
    /// - Returns: whether any stream's gain is under 1.
    @_noAllocation @_noLocks
    @discardableResult
    public func gains(_ contributions: UnsafePointer<Double>, count: Int, threshold: Double, glue: Double, floor: Double,
                      weights: UnsafePointer<Double>?, into gains: UnsafeMutablePointer<Double>) -> Bool {
        let streams = min(count, capacity)
        for k in 0..<streams { gains[k] = 1 }
        var any = false
        for side in 0..<2 {
            var x = 0.0
            for k in 0..<streams { x += contributions[2 * k + side] }
            let magnitude = abs(x)
            guard magnitude > threshold else { continue }
            any = true
            let sign: Double = x > 0 ? 1 : x < 0 ? -1 : 0
            for k in 0..<streams {
                pushes[k] = contributions[2 * k + side] * sign
                fixed[k] = false
            }
            let u = RealtimeMath.pow(threshold / magnitude, glue)
            let target = threshold / u
            for _ in 0..<(streams + 1) {
                var q = 0.0, onFree = 0.0, rest = 0.0
                for k in 0..<streams {
                    let p = pushes[k], w = weights?[k] ?? 1
                    isFree[k] = p > 0 && !fixed[k]
                    if isFree[k] {
                        q += w * (p * p)
                        onFree += p
                    } else {
                        rest += p * (fixed[k] ? floor : 1)
                    }
                }
                var lam = q > 0 ? (onFree + rest - target) / max(q, 1e-30) : 0
                if lam < 0 { lam = 0 }
                var low = false
                for k in 0..<streams {
                    let w = weights?[k] ?? 1
                    if isFree[k] {
                        solved[k] = 1 - lam * w * pushes[k]
                        if solved[k] < floor { low = true }
                    } else {
                        solved[k] = fixed[k] ? floor : 1
                    }
                }
                if !low { break }
                for k in 0..<streams where isFree[k] && solved[k] < floor { fixed[k] = true }
            }
            for k in 0..<streams {
                let gain = min(max(solved[k], floor), 1) * u
                if gain < gains[k] { gains[k] = gain }
            }
        }
        return any
    }
}
