import AudioAppKit
import Foundation
import Testing

/// A tape machine whose character is data: the stages in their order, the model file's form, and the trained model
/// against the reference its training run wrote.
@Suite struct TapeTests {
    /// A character that does nothing: no sections, a straight curve, a gain of one, an FIR that only delays.
    func plain(delay: Int = 0, a: [BiquadCoefficients] = [], lin: [BiquadCoefficients] = []) -> TapeCharacter {
        var fir = [Double](repeating: 0, count: delay + 1)
        fir[delay] = 1
        return TapeCharacter(sampleRate: 44_100, latency: delay, scale: 0.25, gainA: 0.5, a: a, gainLin: 1, lin: lin, saturationKnots: [0], saturationSlopes: [1],
                             gainPole: 0.99, gainKnots: [-1, 1], gainValues: [1, 1], fir: fir)
    }

    func noise(_ count: Int, seed: UInt64 = 7) -> [Double] {
        var state = seed
        return (0..<count).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(Int64(bitPattern: state >> 11) % 2_000_000) / 2_000_000 - 0.5
        }
    }

    @Test func aCharacterThatDoesNothingLeavesTheSignalAloneButLate() throws {
        let x = noise(1_000)
        let straight = try #require(TapeTables(plain()))
        #expect(straight.process(x) == x)
        let late = try #require(TapeTables(plain(delay: 16)))
        let y = late.process(x)
        #expect(Array(y[16...]) == Array(x[..<(x.count - 16)]) && y[..<16].allSatisfy { $0 == 0 })
        #expect(late.numbers.latency == 16)
    }

    @Test func theInverseOfAUndoesAExactlyEnough() throws {
        let rate: SampleRate = 44_100
        let a = [BiquadCoefficients.design(.peak, frequency: 23, gain: 10, q: 0.41, sampleRate: rate), .design(.lowShelf, frequency: 31, gain: -16, q: 0.23, sampleRate: rate),
                 .design(.highShelf, frequency: 65, gain: 13, q: 0.1, sampleRate: rate), .design(.peak, frequency: 4_000, gain: 2.7, q: 0.1, sampleRate: rate)]
        let tables = try #require(TapeTables(plain(a: a)))
        let x = noise(20_000)
        let y = tables.process(x)
        let error = zip(x, y).map { abs($0 - $1) }.max() ?? 1
        #expect(error < 1e-11)
    }

    @Test func driveIsTakenBackOutAndBlocksJoinWithoutASeam() throws {
        // Through a straight curve, driving harder changes nothing but rounding.
        let rate: SampleRate = 44_100
        let tables = try #require(TapeTables(plain(delay: 3, a: [.design(.peak, frequency: 50, gain: 6, q: 0.5, sampleRate: rate)],
                                                   lin: [.design(.highPass, frequency: 10, q: 0.7, sampleRate: rate)])))
        let x = noise(4_000)
        let plainRun = tables.process(x), driven = tables.process(x, drive: 4)
        #expect(zip(plainRun, driven).allSatisfy { abs($0 - $1) < 1e-12 })
        // In blocks of odd sizes, in place, in single precision: the same as at once, rounded.
        let core = TapeCore(fitting: tables.numbers)
        defer { core.free() }
        var samples = x.map(Float.init)
        samples.withUnsafeMutableBufferPointer { buffer in
            var done = 0, size = 1
            while done < buffer.count {
                let count = min(size, buffer.count - done)
                core.process(tables.numbers, UnsafePointer(buffer.baseAddress! + done), buffer.baseAddress! + done, frames: count)
                done += count
                size = size * 3 % 509 + 1
            }
        }
        let whole = tables.process(x.map { Double(Float($0)) })
        #expect(zip(samples, whole).allSatisfy { $0 == Float($1) })
        // A core too small for the numbers leaves the signal alone.
        let small = TapeCore(sections: 0, linSections: 0, taps: 1)
        defer { small.free() }
        var kept = x
        kept.withUnsafeMutableBufferPointer { small.process(tables.numbers, UnsafePointer($0.baseAddress!), $0.baseAddress!, frames: $0.count) }
        #expect(kept == x)
    }

    @Test func theSaturationAndTheGainAreTheirCurves() throws {
        // Slope 1 up to 1, falling to 0 at 2 and flat after: the curve is x, then eases to 1.5 and stays there.
        var character = plain()
        character.saturationKnots = [0, 1, 2]
        character.saturationSlopes = [1, 1, 0]
        character.gainKnots = [-1, 0, 1]
        character.gainValues = [0.5, 1, 0.5]
        // The numbers point into the tables: they are kept for as long as the numbers are read.
        let tables = try #require(TapeTables(character))
        defer { withExtendedLifetime(tables) {} }
        let n = tables.numbers
        #expect(n.saturate(0.5) == 0.5 && n.saturate(-0.5) == -0.5)
        #expect(abs(n.saturate(1.5) - (1 + 1.5 - 0.5 * 0.25 - 1)) < 1e-15)
        #expect(n.saturate(2) == 1.5 && n.saturate(-10) == -1.5)
        #expect(n.gain(0) == 1 && n.gain(0.5) == 0.75 && n.gain(-0.5) == 0.75 && n.gain(3) == 0.5 && n.gain(-3) == 0.5)
    }

    @Test func aCharacterIsKeptAsJSONAndRefusedWhenItCannotRun() throws {
        let rate: SampleRate = 44_100
        let character = plain(delay: 2, a: [.design(.peak, frequency: 80, gain: 3, q: 1, sampleRate: rate)])
        let data = try JSONEncoder().encode(character)
        #expect(try JSONDecoder().decode(TapeCharacter.self, from: data) == character)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"latency_samples\":2") && text.contains("\"saturation_knots\""))
        var broken = character
        broken.saturationKnots = [0.1]
        #expect(TapeTables(broken) == nil && broken.problem != nil)
        broken = character
        broken.latency = 5
        #expect(TapeTables(broken) == nil)
    }

    // MARK: The trained model

    /// The folder the trained model was exported to, with its constants and the reference pairs; the test is skipped without it.
    static let modelFolder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TAPE_MODEL_DIR"] ?? "/Volumes/External/Code/github.com/stevemurr/tape-model/realtime")
    static var hasModel: Bool { FileManager.default.fileExists(atPath: modelFolder.appendingPathComponent("test/names.txt").path) }

    /// The constants of the exported header (`atr102_params.h`) read into a character: each named constant's numbers in order.
    static func character(header: String) throws -> TapeCharacter {
        let code = header.split(separator: "\n").map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line) }.joined(separator: "\n")
        func numbers(_ name: String) throws -> [Double] {
            guard let start = code.range(of: " \(name)") else { throw CocoaError(.fileReadCorruptFile) }
            let rest = code[start.upperBound...]
            guard let equals = rest.firstIndex(of: "="), let end = rest.firstIndex(of: ";") else { throw CocoaError(.fileReadCorruptFile) }
            // Past the name's `[N]`, up to the semicolon.
            return rest[rest.index(after: equals)..<end].split(whereSeparator: { " \n{},".contains($0) }).compactMap { Double($0) }
        }
        func sections(_ name: String) throws -> [BiquadCoefficients] {
            let all = try numbers(name)
            return stride(from: 0, to: all.count, by: 5).map { BiquadCoefficients(b0: all[$0], b1: all[$0 + 1], b2: all[$0 + 2], a1: all[$0 + 3], a2: all[$0 + 4]) }
        }
        return TapeCharacter(sampleRate: try numbers("kSampleRate")[0], latency: Int(try numbers("kLatencySamples")[0]), scale: try numbers("kScale")[0],
                             gainA: try numbers("kGainA")[0], a: try sections("kA"), gainLin: try numbers("kGainLin")[0], lin: try sections("kLin"),
                             saturationKnots: try numbers("kSatKnots"), saturationSlopes: try numbers("kSatSlopes"), gainPole: try numbers("kGainPole")[0],
                             gainKnots: try numbers("kGainKnots"), gainValues: try numbers("kGainVals"), fir: try numbers("kFir"))
    }

    static func read(_ url: URL) throws -> [Double] {
        let data = try Data(contentsOf: url)
        return data.withUnsafeBytes { Array($0.bindMemory(to: Double.self)) }
    }

    /// What `check_atr102.cpp` checks: every pair the export wrote, through the model from silence, within -80 dB of the
    /// reference's output; and how fast, as a share of one core per channel.
    @Test(.enabled(if: hasModel)) func theTrainedModelIsItsReference() throws {
        let header = try String(contentsOf: Self.modelFolder.appendingPathComponent("atr102_params.h"), encoding: .utf8)
        let character = try Self.character(header: header)
        #expect(character.a.count == 12 && character.lin.count == 12 && character.saturationKnots.count == 62 && character.gainKnots.count == 41 && character.fir.count == 64)
        #expect(character.latency == 16 && character.sampleRate == 44_100 && character.scale == 0.25)
        let tables = try #require(TapeTables(character))
        let core = TapeCore(fitting: tables.numbers)
        defer { core.free() }
        let names = try String(contentsOf: Self.modelFolder.appendingPathComponent("test/names.txt"), encoding: .utf8).split(separator: "\n").map(String.init)
        var audio = 0.0, seconds = 0.0
        for name in names where !name.isEmpty {
            let x = try Self.read(Self.modelFolder.appendingPathComponent("test/\(name)_in.f64"))
            let reference = try Self.read(Self.modelFolder.appendingPathComponent("test/\(name)_ref.f64"))
            var y = [Double](repeating: 0, count: x.count)
            core.reset()
            let began = Date()
            x.withUnsafeBufferPointer { input in
                y.withUnsafeMutableBufferPointer { output in core.process(tables.numbers, input.baseAddress!, output.baseAddress!, frames: x.count) }
            }
            seconds += Date().timeIntervalSince(began)
            audio += Double(x.count) / character.sampleRate
            var most = 0.0, error = 0.0, power = 0.0, tail = 0.0
            for index in x.indices {
                let d = y[index] - reference[index]
                most = max(most, abs(d))
                error += d * d
                power += reference[index] * reference[index]
                if index + 1_000 >= x.count { tail = max(tail, abs(y[index])) }
            }
            let relative = 10 * log10(error / (power + 1e-300) + 1e-300)
            print(String(format: "tape %-20@ %7d samples  error %7.1f dB re output  max |err| %.2e  last 1000 peak %.2e", name as NSString, x.count, relative, most, tail))
            #expect(relative < -80, "\(name)")
        }
        withExtendedLifetime(tables) {}
        print(String(format: "tape speed: %.0fx realtime for one channel (%.2f%% of one core per channel at 44.1 kHz)", audio / seconds, 100 * seconds / audio))
    }
}
