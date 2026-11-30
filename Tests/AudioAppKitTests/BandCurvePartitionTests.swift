import AudioAppKit
import AudioAppTesting
import Darwin
import Foundation
import Testing

/// The band-curve filter with its taps past the head applied through the FFT in partitions, against the same filter
/// applied directly: the same output but for the FFT's rounding, however it is called.
@Suite struct BandCurvePartitionTests {
    let layout = BandCurveLayout.erb(bands: 32, from: 30, to: 20_000)
    let rate: SampleRate = 44_100

    func makeFilter(_ convolution: BandCurveConvolution, hop: Int = 1_024, taps: Int = 2_048) -> BandCurveFilter {
        BandCurveFilter(layout: layout, sampleRate: rate, hop: hop, taps: taps, designSize: 8_192, fade: 256, convolution: convolution)
    }

    /// A curve for hop `index`: broad and narrow moves within 12 dB either way, a new one every hop.
    func curve(_ index: Int) -> [Float] {
        let seed = Float(index) * 0.73
        return (0..<32).map { 7 * sin(Float($0) * 0.45 + seed) + 4 * cos(Float($0) * 1.3 - 2 * seed) + (index % 5 == 0 ? 1 : 0) }
    }

    /// Call sizes from 1 to 4096 frames, drawn the same way every time.
    func sizes(_ count: Int, seed: UInt64) -> [Int] {
        var state = seed
        return (0..<count).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let pick = Int(state >> 33)
            // Mostly small and odd, some whole blocks, some long.
            switch pick % 4 {
            case 0: return 1 + pick % 37
            case 1: return 1 + pick % 700
            case 2: return [64, 256, 512, 1_024, 333][pick % 5]
            default: return 1 + pick % 4_096
            }
        }
    }

    /// Runs the filter with `pass` and `turn` as a caller that works its curve out as it goes: the call sizes in turn,
    /// a stretch that reaches the end of a hop cut there, and at each hop's end the next curve (`nothing` says which
    /// hops ask for none).
    func drive(_ filter: borrowing BandCurveFilter, _ left: inout [Float], _ right: inout [Float], sizes: [Int], nothing: (Int) -> Bool = { _ in false }) {
        var done = 0, turn = 0, hop = 0
        while done < left.count {
            var count = min(sizes[turn % sizes.count], left.count - done)
            turn += 1
            while count > 0 {
                let stretch = min(count, filter.room)
                let ended = left.withUnsafeMutableBufferPointer { l in
                    right.withUnsafeMutableBufferPointer { r in filter.pass(l.baseAddress! + done, r.baseAddress! + done, frames: stretch) }
                }
                done += stretch
                count -= stretch
                if ended {
                    hop += 1
                    if nothing(hop) {
                        filter.turn(to: nil)
                    } else {
                        curve(hop).withUnsafeBufferPointer { filter.turn(to: $0.baseAddress!) }
                    }
                }
            }
        }
    }

    /// The difference between two renders: its level against the signal's, and its largest sample against the largest of the signal's, in dB.
    func residual(_ a: [Float], _ b: [Float]) -> (rms: Double, peak: Double) {
        var difference = 0.0, signal = 0.0, top = 0.0, largest = 0.0
        for index in a.indices {
            let d = Double(a[index]) - Double(b[index])
            difference += d * d
            signal += Double(a[index]) * Double(a[index])
            top = max(top, abs(d))
            largest = max(largest, abs(Double(a[index])))
        }
        return (10 * log10(max(difference, 1e-300) / max(signal, 1e-300)), 20 * log10(max(top, 1e-300) / max(largest, 1e-300)))
    }

    /// Both ways over the same signal and calls, from a curve started on: the residual, worst of the two sides.
    func compare(_ left: [Float], _ right: [Float], sizes: [Int], part: Int = 256, hop: Int = 1_024, taps: Int = 2_048, nothing: (Int) -> Bool = { _ in false },
                 starts: Bool = true) -> (rms: Double, peak: Double) {
        var results: [[Float]] = []
        for convolution in [BandCurveConvolution.direct, .partitioned(part)] {
            let filter = makeFilter(convolution, hop: hop, taps: taps)
            if starts { curve(0).withUnsafeBufferPointer { filter.start(with: $0.baseAddress!) } }
            var l = left, r = right
            drive(filter, &l, &r, sizes: sizes, nothing: nothing)
            results.append(l)
            results.append(r)
        }
        let a = residual(results[0], results[2]), b = residual(results[1], results[3])
        return (max(a.rms, b.rms), max(a.peak, b.peak))
    }

    @Test func partitionsAreUsedOnlyWhereTheyFit() {
        #expect(makeFilter(.partitioned(256)).convolution == .partitioned(256))
        #expect(makeFilter(.direct).convolution == .direct)
        // Not a power of two, not dividing the hop, or not shorter than the filter: direct.
        #expect(makeFilter(.partitioned(300)).convolution == .direct)
        #expect(makeFilter(.partitioned(256), hop: 1_000).convolution == .direct)
        #expect(makeFilter(.partitioned(4_096)).convolution == .direct)
        #expect(BandCurveConvolution.standard == .partitioned(128))
    }

    @Test func onNoiseTheyAreTheDirectFilterButForRounding() {
        let left = TestSignal.noise(frames: 44_100 * 6, amplitude: 0.3, seed: 71), right = TestSignal.noise(frames: 44_100 * 6, amplitude: 0.3, seed: 72)
        var worst = -400.0
        for (seed, part) in [(1, 256), (2, 256), (3, 128), (4, 64), (5, 512)] as [(UInt64, Int)] {
            let found = compare(left, right, sizes: sizes(4_000, seed: seed), part: part)
            print(String(format: "noise, partitions of %d, calls %d: residual %.1f dB re signal, peak %.1f dB re the signal's", part, Int(seed), found.rms, found.peak))
            #expect(found.rms < -110 && found.peak < -100, "partitions of \(part)")
            worst = max(worst, found.rms)
        }
        print(String(format: "noise: worst residual %.1f dB", worst))
    }

    @Test func soTheyAreOnRealAudio() throws {
        let folder = "/Volumes/External2/cambridge-mt/TheTravellingBand_Quicksand_Full/TheTravellingBand_Quicksand_Full"
        let names = ["01_KickClose.wav", "05_SnareDown.wav"]
        guard names.allSatisfy({ FileManager.default.fileExists(atPath: folder + "/" + $0) }) else { return }
        let files = try names.map { try AudioFileReader(url: URL(fileURLWithPath: folder + "/" + $0)) }
        // Eight seconds from 40 s in, one file a side.
        let sides = try files.map { file -> [Float] in
            file.seek(to: 40 * 44_100)
            return try file.read(frames: 8 * 44_100).samples(channel: 0)
        }
        for (seed, part) in [(11, 256), (12, 128)] as [(UInt64, Int)] {
            let found = compare(sides[0], sides[1], sizes: sizes(4_000, seed: seed), part: part)
            print(String(format: "real audio, partitions of %d: residual %.1f dB re signal, peak %.1f dB re the signal's", part, found.rms, found.peak))
            #expect(found.rms < -110 && found.peak < -100)
        }
    }

    @Test func soTheyAreThroughWiresAndBack() {
        // Every third hop asks for nothing, and it starts as a wire: the filters fade to and from a wire, and the
        // delay line is made whole again whenever filtering starts after a stretch with none.
        let left = TestSignal.noise(frames: 44_100 * 4, amplitude: 0.3, seed: 81), right = TestSignal.noise(frames: 44_100 * 4, amplitude: 0.2, seed: 82)
        let found = compare(left, right, sizes: sizes(2_000, seed: 9), nothing: { $0 % 3 == 0 || ($0 / 7) % 4 == 1 }, starts: false)
        print(String(format: "wires: residual %.1f dB, peak %.1f dB", found.rms, found.peak))
        #expect(found.rms < -110 && found.peak < -100)
        // A filter that stays a wire leaves the signal exactly alone.
        let filter = makeFilter(.partitioned(256))
        var l = left, r = right
        drive(filter, &l, &r, sizes: sizes(500, seed: 10), nothing: { _ in true })
        #expect(l == left && r == right)
    }

    @Test func soTheyAreAfterAResetAnywhereInAHop() {
        let left = TestSignal.noise(frames: 44_100 * 3, amplitude: 0.3, seed: 91), right = TestSignal.noise(frames: 44_100 * 3, amplitude: 0.3, seed: 92)
        for phase in [0, 1, 255, 256, 700, 1_023] {
            var results: [[Float]] = []
            for convolution in [BandCurveConvolution.direct, .partitioned(256)] {
                let filter = makeFilter(convolution)
                // Heard something first, then reset into the middle of a hop and started on a curve.
                var l = left, r = right
                curve(0).withUnsafeBufferPointer { filter.start(with: $0.baseAddress!) }
                drive(filter, &l, &r, sizes: sizes(300, seed: 3))
                filter.reset(phase: phase)
                curve(5).withUnsafeBufferPointer { filter.start(with: $0.baseAddress!) }
                l = left
                r = right
                drive(filter, &l, &r, sizes: sizes(900, seed: UInt64(phase + 20)))
                results.append(l)
                results.append(r)
            }
            let a = residual(results[0], results[2]), b = residual(results[1], results[3])
            #expect(max(a.rms, b.rms) < -110 && max(a.peak, b.peak) < -100, "reset at \(phase)")
        }
    }

    @Test func soTheyAreThroughProcessWithRowsAndAStopInTheMiddle() {
        // `process` with a timeline of rows, at any call size; then a stretch at nothing (it fades to a wire and stops),
        // then the rows again from wherever in the hop it had got to.
        let frames = 44_100 * 5
        let left = TestSignal.noise(frames: frames, amplitude: 0.3, seed: 101), right = TestSignal.noise(frames: frames, amplitude: 0.25, seed: 102)
        let rowCount = frames / 1_024 + 1
        let rows = (0..<rowCount).flatMap { curve($0) }
        var results: [[Float]] = []
        for convolution in [BandCurveConvolution.direct, .partitioned(256)] {
            let filter = makeFilter(convolution)
            var l = left, r = right
            let calls = sizes(3_000, seed: 33)
            var done = 0, turn = 0
            while done < frames {
                let count = min(calls[turn % calls.count], frames - done)
                // Nothing asked for between 1.5 s and 2.5 s.
                let amount: Float = done > 66_150 && done < 110_250 ? 0 : 1
                l.withUnsafeMutableBufferPointer { a in r.withUnsafeMutableBufferPointer { b in rows.withUnsafeBufferPointer { row in
                    filter.process(a.baseAddress! + done, b.baseAddress! + done, frames: count, rows: row.baseAddress, rowCount: rowCount, position: done, amount: amount)
                } } }
                done += count
                turn += 1
            }
            results.append(l)
            results.append(r)
        }
        let a = residual(results[0], results[2]), b = residual(results[1], results[3])
        print(String(format: "process with rows: residual %.1f dB, peak %.1f dB", max(a.rms, b.rms), max(a.peak, b.peak)))
        #expect(max(a.rms, b.rms) < -110 && max(a.peak, b.peak) < -100)
    }

    @Test func soTheyAreForOtherShapes() {
        // A filter whose taps are not a whole number of partitions, a shorter hop, and the reference EQ's shape.
        let left = TestSignal.noise(frames: 44_100 * 3, amplitude: 0.3, seed: 111), right = TestSignal.noise(frames: 44_100 * 3, amplitude: 0.3, seed: 112)
        for (part, hop, taps) in [(256, 1_024, 2_000), (128, 512, 1_024), (64, 256, 700)] {
            let found = compare(left, right, sizes: sizes(2_000, seed: UInt64(taps)), part: part, hop: hop, taps: taps)
            #expect(found.rms < -110 && found.peak < -100, "\(part) \(hop) \(taps): \(found)")
        }
    }

    /// What each way costs on one thread, for sixty seconds of stereo with a new curve every hop, in blocks of 512; and
    /// what a turn costs. Printed, not checked: the partitions were sized from this.
    @Test func whatEachWayCosts() {
        let frames = 44_100 * 20
        let left = TestSignal.noise(frames: frames, amplitude: 0.3, seed: 121), right = TestSignal.noise(frames: frames, amplitude: 0.3, seed: 122)
        func seconds(_ body: () -> Void) -> Double {
            let began = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            body()
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - began) / 1e9
        }
        for convolution in [BandCurveConvolution.direct, .partitioned(64), .partitioned(128), .partitioned(256), .partitioned(512)] {
            var best = Double.infinity, bestTurns = Double.infinity
            for _ in 0..<3 {
                let filter = makeFilter(convolution)
                curve(0).withUnsafeBufferPointer { filter.start(with: $0.baseAddress!) }
                var l = left, r = right
                best = min(best, seconds { drive(filter, &l, &r, sizes: [512]) })
                let turns = seconds { for index in 0..<200 { curve(index).withUnsafeBufferPointer { filter.turn(to: $0.baseAddress!) } } }
                bestTurns = min(bestTurns, turns / 200)
            }
            let hops = Double(frames) / 1_024
            print(String(format: "%@: %.2f %% of a core in all, of which turns %.2f %% (a turn %.0f µs)", "\(convolution)",
                         100 * best / (Double(frames) / 44_100), 100 * bestTurns * hops / (Double(frames) / 44_100), 1e6 * bestTurns))
        }
    }
}
