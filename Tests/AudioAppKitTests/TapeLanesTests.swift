import AudioAppKit
import AudioAppTesting
import Darwin
import Foundation
import Testing

/// Tape models stepped in lanes (`TapeLanes`) are each channel's own core (`TapeCore`) to the bit, whatever the lanes,
/// the drives, the stretches and where each channel runs.
@Suite struct TapeLanesTests {
    /// A character with every stage at work: sections either side of a curved saturation, a gain that follows the low end, a FIR.
    static func made() -> TapeCharacter {
        let rate: SampleRate = 44_100
        let a: [BiquadCoefficients] = [.design(.peak, frequency: 60, gain: 6, q: 0.7, sampleRate: rate), .design(.highShelf, frequency: 3_000, gain: 4, q: 0.7, sampleRate: rate)]
        let lin: [BiquadCoefficients] = [.design(.lowShelf, frequency: 120, gain: 2, q: 0.7, sampleRate: rate), .design(.peak, frequency: 8_000, gain: -3, q: 1, sampleRate: rate)]
        let fir = (0..<24).map { $0 == 4 ? 0.9 : 0.1 * exp(-Double($0)) * (Double($0 % 3) - 1) }
        return TapeCharacter(sampleRate: 44_100, latency: 4, scale: 0.25, gainA: 0.4, a: a, gainLin: 0.5, lin: lin,
                             saturationKnots: [0, 0.2, 0.5, 0.9, 1.4, 2.5], saturationSlopes: [1, 0.95, 0.8, 0.6, 0.3, 0.1],
                             gainPole: 0.997, gainKnots: [-1, -0.2, 0, 0.3, 1], gainValues: [0.8, 0.95, 1, 0.93, 0.7], fir: fir)
    }

    /// The desk's trained model, when this machine has it.
    static func trained() -> TapeCharacter? {
        guard let data = FileManager.default.contents(atPath: "/Volumes/External2/heart_app_cache/models/v1/tape.json") else { return nil }
        return try? JSONDecoder().decode(TapeCharacter.self, from: data)
    }

    static var characters: [TapeCharacter] { [made()] + (trained().map { [$0] } ?? []) }

    /// Numbers drawn the same way every time.
    struct Draw {
        var state: UInt64
        mutating func next(_ below: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state >> 33) % max(below, 1)
        }
    }

    /// One channel's signal: tone and noise at a level of its own, with stretches of digital silence.
    static func signal(_ channel: Int, frames: Int, silences: Bool = true) -> [Float] {
        let noise = TestSignal.noise(frames: frames, amplitude: 0.15, seed: UInt64(100 + channel))
        return (0..<frames).map { frame in
            let t = Double(frame) / 44_100
            if silences, (frame / 9_000 + channel) % 4 == 0 { return 0 }
            return Float(Double(0.2 + 0.1 * Double(channel)) * sin(2 * .pi * (55 + 31 * Double(channel)) * t)) + noise[frame]
        }
    }

    /// A stretch of each channel: what the scalar cores make, call by call as `process` promises; and what the lanes make.
    /// `plan` gives, per call, its frames and per channel its lane (or nil: not in this call), its run and its drives.
    struct Call {
        /// Where the call's stretch starts, and how long it is.
        var start: Int
        var frames: Int
        /// Per channel: its lane in the call, or nil when it is left out of it.
        var lane: [Int?]
        /// Per channel its runs: first from, to, then second from, to; and whether its core is cleared after the first.
        var runs: [[Int]]
        var clears: [Bool]
        /// Per channel, its drive for each chunk.
        var drives: [[Double]]
    }

    static func compare(_ character: TapeCharacter, channels: Int, calls: [Call], chunk: Int, inputs: [[Float]]) throws -> Int {
        let tables = try #require(TapeTables(character))
        defer { withExtendedLifetime(tables) {} }
        let n = tables.numbers
        let scalar = (0..<channels).map { _ in TapeCore(fitting: n) }, laned = (0..<channels).map { _ in TapeCore(fitting: n) }
        defer { (scalar + laned).forEach { $0.free() } }
        let lanes = TapeLanes(fitting: n)
        defer { lanes.free() }
        let total = calls.map { $0.start + $0.frames }.max() ?? 0
        var expected = (0..<channels).map { _ in [Float](repeating: .nan, count: total) }
        var got = expected
        for call in calls {
            let start = call.start
            // The scalar way, channel by channel: chunk by chunk over each run, the core cleared after the first when asked,
            // zeros outside them.
            for channel in 0..<channels where call.lane[channel] != nil {
                let r = call.runs[channel]
                for run in 0..<2 {
                    let from = r[2 * run], to = r[2 * run + 1]
                    var chunkStart = 0
                    while chunkStart < call.frames {
                        let end = min(chunkStart + chunk, call.frames)
                        let low = max(chunkStart, from), high = min(end, to)
                        if low < high {
                            inputs[channel].withUnsafeBufferPointer { input in
                                expected[channel].withUnsafeMutableBufferPointer { output in
                                    scalar[channel].process(n, input.baseAddress! + start + low, output.baseAddress! + start + low, frames: high - low,
                                                            drive: call.drives[channel][chunkStart / chunk])
                                }
                            }
                        }
                        chunkStart = end
                    }
                    if run == 0, call.clears[channel], from < to { scalar[channel].reset() }
                }
                for frame in 0..<call.frames where !(frame >= r[0] && frame < r[1]) && !(frame >= r[2] && frame < r[3]) { expected[channel][start + frame] = 0 }
            }
            // The lanes: the call's channels in the lanes it gives them.
            let members = (0..<channels).filter { call.lane[$0] != nil }.sorted { call.lane[$0]! < call.lane[$1]! }
            if !members.isEmpty {
                let count = members.count
                let cores = UnsafeMutablePointer<TapeCore>.allocate(capacity: count)
                let ins = UnsafeMutablePointer<UnsafePointer<Float>>.allocate(capacity: count)
                let outs = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: count)
                let runs = UnsafeMutablePointer<Int>.allocate(capacity: 4 * count), clears = UnsafeMutablePointer<Bool>.allocate(capacity: count)
                let chunks = (call.frames + chunk - 1) / chunk
                let drives = UnsafeMutablePointer<Double>.allocate(capacity: chunks * TapeLanes.width)
                drives.initialize(repeating: 1, count: chunks * TapeLanes.width)
                let inputCopies = members.map { channel in Array(inputs[channel][start..<(start + call.frames)]) }
                var outputCopies = members.map { _ in [Float](repeating: .nan, count: call.frames) }
                let inPointers = inputCopies.map { copy in UnsafeMutablePointer<Float>.allocate(capacity: copy.count) }
                let outPointers = outputCopies.map { copy in UnsafeMutablePointer<Float>.allocate(capacity: copy.count) }
                for (slot, channel) in members.enumerated() {
                    (cores + slot).initialize(to: laned[channel])
                    inPointers[slot].initialize(from: inputCopies[slot], count: call.frames)
                    outPointers[slot].initialize(repeating: .nan, count: call.frames)
                    ins[slot] = UnsafePointer(inPointers[slot])
                    outs[slot] = outPointers[slot]
                    for index in 0..<4 { runs[4 * slot + index] = call.runs[channel][index] }
                    clears[slot] = call.clears[channel]
                    for c in 0..<chunks { drives[c * TapeLanes.width + slot] = call.drives[channel][c] }
                }
                lanes.process(n, count: count, cores: cores, inputs: ins, outputs: outs, frames: call.frames, chunk: chunk, drives: drives, runs: runs, clears: clears)
                for (slot, channel) in members.enumerated() {
                    outputCopies[slot] = Array(UnsafeBufferPointer(start: outPointers[slot], count: call.frames))
                    got[channel].replaceSubrange(start..<(start + call.frames), with: outputCopies[slot])
                }
                inPointers.forEach { $0.deallocate() }
                outPointers.forEach { $0.deallocate() }
                cores.deinitialize(count: count)
                [cores].forEach { $0.deallocate() }
                ins.deallocate(); outs.deallocate(); runs.deallocate(); clears.deallocate(); drives.deallocate()
            }
        }
        var differ = 0
        for channel in 0..<channels {
            for frame in 0..<total where expected[channel][frame].bitPattern != got[channel][frame].bitPattern && !(expected[channel][frame].isNaN && got[channel][frame].isNaN) { differ += 1 }
        }
        return differ
    }

    /// Calls of random sizes over every channel, each call in lanes of a random order: the channels shared out among calls
    /// of at most `width` at random, each running throughout unless `rests` says when it stops and starts.
    static func plan(channels: Int, frames: Int, chunk: Int, seed: UInt64, perCall: Int, drives: (Int, Int) -> Double,
                     runs: ((Int, Int, Int) -> ([Int], Bool))? = nil) -> [Call] {
        var draw = Draw(state: seed)
        var calls: [Call] = []
        var done = 0
        while done < frames {
            let count = min(1 + draw.next(1_500), frames - done)
            // The channels split into groups of at most perCall, in a shuffled order, each group a call over the same stretch.
            var order = Array(0..<channels)
            for index in stride(from: order.count - 1, to: 0, by: -1) { order.swapAt(index, draw.next(index + 1)) }
            var at = 0
            while at < order.count {
                let group = Array(order[at..<min(at + perCall, order.count)])
                var lanes = Array(0..<group.count)
                for index in stride(from: lanes.count - 1, to: 0, by: -1) { lanes.swapAt(index, draw.next(index + 1)) }
                var lane = [Int?](repeating: nil, count: channels)
                for (slot, channel) in group.enumerated() { lane[channel] = lanes[slot] }
                let chunks = (count + chunk - 1) / chunk
                var runList = [[Int]](repeating: [0, count, count, count], count: channels), clears = [Bool](repeating: false, count: channels)
                if let runs { for channel in group { (runList[channel], clears[channel]) = runs(channel, done, count) } }
                calls.append(Call(start: done, frames: count, lane: lane, runs: runList, clears: clears,
                                  drives: (0..<channels).map { channel in (0..<chunks).map { drives(channel, (done / chunk) + $0) } }))
                at += perCall
            }
            done += count
        }
        return calls
    }

    @Test func everyLaneIsItsOwnCoreOnNoiseAndTone() throws {
        for character in Self.characters {
            for width in 1...4 {
                let channels = width == 1 ? 3 : 6, frames = 30_000
                let inputs = (0..<channels).map { Self.signal($0, frames: frames) }
                // Different drives per channel, gliding chunk by chunk for some.
                let calls = Self.plan(channels: channels, frames: frames, chunk: 32, seed: UInt64(width), perCall: width) { channel, chunk in
                    channel % 2 == 0 ? 0.5 + 0.4 * Double(channel) : 1 + 0.5 * sin(Double(chunk) * 0.01 + Double(channel))
                }
                #expect(try Self.compare(character, channels: channels, calls: calls, chunk: 32, inputs: inputs) == 0, "\(width) lanes")
            }
        }
    }

    @Test func soOnRealAudio() throws {
        let folder = "/Volumes/External2/cambridge-mt/TheTravellingBand_Quicksand_Full/TheTravellingBand_Quicksand_Full"
        let names = ["01_KickClose.wav", "05_SnareDown.wav", "13_ElecGtr1.wav", "17_LeadVox.wav"]
        let present = names.filter { FileManager.default.fileExists(atPath: folder + "/" + $0) }
        guard present.count >= 2, let character = Self.trained() else { return }
        let inputs = try present.map { name -> [Float] in
            let file = try AudioFileReader(url: URL(fileURLWithPath: folder + "/" + name))
            file.seek(to: 30 * 44_100)
            return try file.read(frames: 6 * 44_100).samples(channel: 0)
        }
        let calls = Self.plan(channels: inputs.count, frames: inputs[0].count, chunk: 32, seed: 77, perCall: 4) { channel, _ in 0.7 + 0.3 * Double(channel) }
        #expect(try Self.compare(character, channels: inputs.count, calls: calls, chunk: 32, inputs: inputs) == 0)
    }

    @Test func aLaneRestingWakingOrStoppingInsideACallIsItsCore() throws {
        // Per call, each channel: running throughout, resting throughout, stopping part way (its core then cleared, as the
        // desk's rest does), or starting part way from a cleared core: chosen at random, in calls of random sizes and lanes.
        for character in Self.characters {
            let channels = 7, frames = 40_000
            let inputs = (0..<channels).map { Self.signal($0, frames: frames) }
            var draw = Draw(state: 5)
            let calls = Self.plan(channels: channels, frames: frames, chunk: 32, seed: 11, perCall: 4, drives: { c, _ in 0.6 + 0.2 * Double(c) }) { channel, start, count in
                switch draw.next(6) {
                case 0: return ([0, count, count, count], false)                      // running throughout
                case 1: return ([0, 0, 0, 0], false)                                  // resting throughout
                case 2:                                                               // reaching rest part way: cleared there
                    let stop = draw.next(count + 1)
                    return ([0, stop, stop, stop], true)
                case 3:                                                               // waking part way, from a cleared core
                    let wake = draw.next(count + 1)
                    return ([wake, count, count, count], false)
                case 4:                                                               // reaching rest, then waking again
                    let stop = draw.next(count + 1), wake = stop + draw.next(count - stop + 1)
                    return ([0, stop, wake, count], true)
                default:                                                              // stopping without a clear, starting again
                    let stop = draw.next(count + 1), wake = stop + draw.next(count - stop + 1)
                    return ([0, stop, wake, count], false)
                }
            }
            #expect(try Self.compare(character, channels: channels, calls: calls, chunk: 32, inputs: inputs) == 0)
        }
    }

    @Test func aLaneStoppingInsideAChunkLeavesItsCoreSettledAsTheCoreWould() throws {
        // A burst, then a long silence through which the cores' memory dies away below 1e-30, where a core's own call
        // drops it to nothing when it ends: channels stopping inside chunks (no clear) and starting again, all the way.
        let frames = 160_000
        let inputs = (0..<4).map { channel in (0..<frames).map { $0 < 1_500 ? Float(0.5 * sin(Double($0) * 0.05 * Double(channel + 1))) : 0 } }
        var draw = Draw(state: 21)
        let calls = Self.plan(channels: 4, frames: frames, chunk: 32, seed: 31, perCall: 4, drives: { c, _ in 0.9 + 0.3 * Double(c) }) { _, _, count in
            let stop = draw.next(count + 1), wake = stop + draw.next(count - stop + 1)
            return ([0, stop, wake, count], false)
        }
        for character in Self.characters {
            #expect(try Self.compare(character, channels: 4, calls: calls, chunk: 32, inputs: inputs) == 0)
        }
    }

    @Test func theLanesAreRealTimeSafe() throws {
        let tables = try #require(TapeTables(Self.made()))
        defer { withExtendedLifetime(tables) {} }
        let n = tables.numbers
        let lanes = TapeLanes(fitting: n)
        let cores = (0..<4).map { _ in TapeCore(fitting: n) }
        defer {
            lanes.free()
            cores.forEach { $0.free() }
        }
        let frames = 512
        let buffers = (0..<4).map { channel -> UnsafeMutablePointer<Float> in
            let pointer = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            pointer.initialize(from: Self.signal(channel, frames: frames, silences: false), count: frames)
            return pointer
        }
        defer { buffers.forEach { $0.deallocate() } }
        try cores.withUnsafeBufferPointer { coreList in
            let ins = buffers.map { UnsafePointer($0) }, drives = [Double](repeating: 1.3, count: 16 * 4)
            let runs = [0, 512, 512, 512, 10, 512, 512, 512, 0, 300, 400, 512, 0, 0, 0, 0], clears = [false, false, true, false]
            try ins.withUnsafeBufferPointer { i in try buffers.withUnsafeBufferPointer { o in try drives.withUnsafeBufferPointer { d in
                try runs.withUnsafeBufferPointer { f in try clears.withUnsafeBufferPointer { t in
                    let report = RealtimeProbe.measure {
                        lanes.process(n, count: 4, cores: coreList.baseAddress!, inputs: i.baseAddress!, outputs: o.baseAddress!, frames: frames, chunk: 32,
                                      drives: d.baseAddress!, runs: f.baseAddress!, clears: t.baseAddress!)
                    }
                    try #require(report.allocations == 0)
                } }
            } } }
        }
    }

    /// What lanes cost against the cores one by one, per channel, on one thread. Printed, not checked.
    @Test func whatTheLanesCost() throws {
        guard let character = Self.trained() else { return }
        let tables = try #require(TapeTables(character))
        defer { withExtendedLifetime(tables) {} }
        let n = tables.numbers
        let frames = 44_100 * 5, channels = 8
        let inputs = (0..<channels).map { Self.signal($0, frames: frames, silences: false) }
        func seconds(_ body: () -> Void) -> Double {
            var best = Double.infinity
            for _ in 0..<3 {
                let began = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                body()
                best = min(best, Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - began) / 1e9)
            }
            return best
        }
        var out = [Float](repeating: 0, count: frames)
        let scalar = seconds {
            for channel in 0..<channels {
                let core = TapeCore(fitting: n)
                inputs[channel].withUnsafeBufferPointer { i in out.withUnsafeMutableBufferPointer { o in
                    var done = 0
                    while done < frames {
                        core.process(n, i.baseAddress! + done, o.baseAddress! + done, frames: min(32, frames - done), drive: 1.2)
                        done += 32
                    }
                } }
                core.free()
            }
        }
        let laned = seconds {
            let lanes = TapeLanes(fitting: n)
            let cores = (0..<channels).map { _ in TapeCore(fitting: n) }
            let outs = (0..<channels).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: frames) }
            let ins = inputs.map { input -> UnsafeMutablePointer<Float> in
                let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
                p.initialize(from: input, count: frames)
                return p
            }
            let drives = [Double](repeating: 1.2, count: (512 / 32) * 4), runs = [Int]((0..<4).flatMap { _ in [0, 512, 512, 512] }), clears = [Bool](repeating: false, count: 4)
            for group in stride(from: 0, to: channels, by: 4) {
                cores[group..<(group + 4)].withUnsafeBufferPointer { c in drives.withUnsafeBufferPointer { d in runs.withUnsafeBufferPointer { f in clears.withUnsafeBufferPointer { t in
                    var done = 0
                    while done < frames {
                        let count = min(512, frames - done)
                        let i = (0..<4).map { UnsafePointer(ins[group + $0] + done) }, o = (0..<4).map { outs[group + $0] + done }
                        i.withUnsafeBufferPointer { ip in o.withUnsafeBufferPointer { op in
                            lanes.process(n, count: 4, cores: c.baseAddress!, inputs: ip.baseAddress!, outputs: op.baseAddress!, frames: count, chunk: 32,
                                          drives: d.baseAddress!, runs: f.baseAddress!, clears: t.baseAddress!)
                        } }
                        done += count
                    }
                } } } }
            }
            lanes.free()
            cores.forEach { $0.free() }
            (outs + ins).forEach { $0.deallocate() }
        }
        let audio = Double(frames * channels) / 44_100
        print(String(format: "tape, one thread, per channel: cores one by one %.3f %% of a core, in lanes of four %.3f %% (%.2fx)", 100 * scalar / audio, 100 * laned / audio, scalar / laned))
    }
}
