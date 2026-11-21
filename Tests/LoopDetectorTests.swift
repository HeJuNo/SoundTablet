import Foundation
import Testing
@testable import SoundTablet

struct LoopDetectorTests {
    let sr = 44100.0

    /// Decaying 1 kHz click every `beat` seconds.
    func clickTrack(bpm: Double, seconds: Double) -> [Float] {
        var s = [Float](repeating: 0, count: Int(seconds * sr))
        let beat = 60 / bpm
        var t = 0.0
        while t < seconds - 0.05 {
            let i0 = Int(t * sr)
            for k in 0..<Int(0.03 * sr) where i0 + k < s.count {
                s[i0 + k] = 0.9 * sinf(2 * .pi * 1000 * Float(k) / Float(sr)) * expf(-Float(k) / Float(0.008 * sr))
            }
            t += beat
        }
        return s
    }

    func bursts(starts: [Double], length: Double, total: Double) -> [Float] {
        var s = [Float](repeating: 0, count: Int(total * sr))
        for st in starts { for k in 0..<Int(length * sr) { s[Int(st * sr) + k] = 0.5 * sinf(2 * .pi * 440 * Float(k) / Float(sr)) } }
        return s
    }

    /// The loop may start on any beat (the best seam decides); it must sit on the 0.5 s beat grid.
    func onBeat(_ t: Double) -> Bool { abs(t / 0.5 - (t / 0.5).rounded()) * 0.5 < 0.004 }

    @Test func detectsTempoAndOffersBarLengthLoops() throws {
        let c = LoopDetector.analyze(samples: clickTrack(bpm: 120, seconds: 17), sampleRate: sr)
        let twoBars = try #require(c.first { $0.bars == 2 })
        #expect(abs((twoBars.bpm ?? 0) - 120) < 1.5)
        #expect(onBeat(twoBars.start))
        #expect(abs((twoBars.end - twoBars.start) - 4.0) < 0.03)   // 2 bars x 4 beats x 0.5 s
        #expect(c.contains { $0.bars == 1 } && c.contains { $0.bars == 4 })
    }

    @Test func loopBoundariesLandOnTheBeatNotJustNearIt() throws {
        let c = LoopDetector.analyze(samples: clickTrack(bpm: 120, seconds: 17), sampleRate: sr)
        for bars in [1, 2, 4, 8] {
            let l = try #require(c.first { $0.bars == bars })
            #expect(onBeat(l.start) && onBeat(l.end), "boundaries of \(bars) bars: \(l.start)–\(l.end)")
            #expect(abs((l.end - l.start) - Double(bars * 2)) < 0.004, "length of \(bars) bars: \(l.end - l.start)")
            #expect(l.score > 0.9, "seamless score of \(bars) bars: \(l.score)")
        }
    }

    @Test func skipsAnIntroThatWouldMakeABadSeam() throws {
        var s = clickTrack(bpm: 120, seconds: 17)
        for i in 0..<Int(0.3 * sr) { s[i] = 0.9 * sinf(2 * .pi * 123 * Float(i) / Float(sr)) }  // loud non-matching intro
        let c = LoopDetector.analyze(samples: s, sampleRate: sr)
        let twoBars = try #require(c.first { $0.bars == 2 })
        #expect(twoBars.start > 0.3)                             // loop starts after the crash, at a clean beat
        #expect(abs((twoBars.end - twoBars.start) - 4.0) < 0.03)  // length stays 2 bars
    }

    @Test func splitsAtSilenceIntoSections() {
        let c = LoopDetector.analyze(samples: bursts(starts: [0.5, 2.5, 4.5], length: 1, total: 6), sampleRate: sr)
        let sections = c.filter { $0.bars == nil }.sorted { $0.start < $1.start }
        #expect(sections.count == 3)
        #expect(abs(sections[1].start - 2.5) < 0.03 && abs(sections[1].end - 3.5) < 0.03)
    }

    @Test func silenceYieldsNothing() {
        #expect(LoopDetector.analyze(samples: [Float](repeating: 0, count: 44100 * 3), sampleRate: sr).isEmpty)
    }

    @Test func zeroCrossingSnapsToNearestRisingCrossing() {
        // sine at 100 Hz: rising crossings every 10 ms (441 samples)
        let s = (0..<44100).map { sinf(2 * .pi * 100 * Float($0) / 44100) }
        let i = ZeroCrossing.nearest(in: s, to: 1000, radius: 441)
        #expect(abs(i - 882) <= 1 || abs(i - 1323) <= 1)
        #expect(i != 1000)
    }
}
