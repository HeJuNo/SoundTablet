import AVFoundation

/// A suggested excerpt of an audio file: a loop of N bars at the detected tempo, or a section between silences.
struct LoopCandidate: Identifiable, Equatable, Sendable {
    let id = UUID()
    var title: String
    var detail: String
    var start: Double
    var end: Double
    var bpm: Double? = nil
    var bars: Int? = nil   // nil = a section found by silence
    var score: Double      // 0...1, how well the end flows back into the start (higher = more seamless)
}

enum ZeroCrossing {
    /// Index of the rising zero crossing nearest to `index` (within `radius` samples); `index` itself if there is none.
    static func nearest(in s: [Float], to index: Int, radius: Int) -> Int {
        var best: Int?
        let lo = max(1, index - radius), hi = min(s.count - 1, index + radius)
        guard lo <= hi else { return index }
        for i in lo...hi where s[i - 1] < 0 && s[i] >= 0 {
            if best == nil || abs(i - index) < abs(best! - index) { best = i }
        }
        return best ?? index
    }

    /// Time (s) of the nearest rising zero crossing around `time`, read from the file; unchanged if none within 10 ms.
    static func nearestTime(url: URL, to time: Double) async -> Double {
        await Task.detached {
            guard let f = try? AVAudioFile(forReading: url) else { return time }
            let sr = f.processingFormat.sampleRate, r = Int(0.01 * sr)
            let center = Int(time * sr), from = max(0, center - r)
            let count = min(2 * r + 1, Int(f.length) - from)
            guard count > 2, let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(count)) else { return time }
            f.framePosition = AVAudioFramePosition(from)
            guard (try? f.read(into: buf, frameCount: AVAudioFrameCount(count))) != nil, let ch = buf.floatChannelData?[0] else { return time }
            let s = Array(UnsafeBufferPointer(start: ch, count: Int(buf.frameLength)))
            return Double(from + nearest(in: s, to: center - from, radius: r)) / sr
        }.value
    }
}

enum LoopDetector {
    /// shortcut: analyses only the first 5 minutes (keeps memory at ~50 MB); raise if long mixes need loop suggestions.
    static let maxSeconds = 300.0

    static func candidates(url: URL) async throws -> [LoopCandidate] {
        try await Task.detached {
            let file = try AVAudioFile(forReading: url)
            let sr = file.processingFormat.sampleRate
            let total = min(Int(file.length), Int(maxSeconds * sr))
            guard total > 0, let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16384) else { return [] }
            var mono = [Float](); mono.reserveCapacity(total)
            let channels = Int(file.processingFormat.channelCount)
            while mono.count < total {
                try file.read(into: buf, frameCount: 16384)
                let n = min(Int(buf.frameLength), total - mono.count)
                if n == 0 { break }
                for i in 0..<n {
                    var v: Float = 0
                    for c in 0..<channels { v += buf.floatChannelData![c][i] }
                    mono.append(v / Float(channels))
                }
            }
            return analyze(samples: mono, sampleRate: sr)
        }.value
    }

    /// Pure analysis (testable without files): tempo-based bar loops first, then sections between silences.
    static func analyze(samples: [Float], sampleRate sr: Double) -> [LoopCandidate] {
        let hop = 512, n = samples.count / hop
        guard n > 8 else { return [] }
        var env = [Float](repeating: 0, count: n)
        for i in 0..<n {
            var sum: Float = 0
            for j in (i * hop)..<((i + 1) * hop) { sum += samples[j] * samples[j] }
            env[i] = (sum / Float(hop)).squareRoot()
        }
        guard let peak = env.max(), peak > 0.002 else { return [] }  // silence
        let hopSec = Double(hop) / sr
        return tempoCandidates(samples, env, hop, sr, hopSec) + sectionCandidates(samples, env, peak, hop, sr, hopSec)
    }

    // MARK: tempo

    private static func tempoCandidates(_ s: [Float], _ env: [Float], _ hop: Int, _ sr: Double, _ hopSec: Double) -> [LoopCandidate] {
        let n = env.count
        var onset = [Float](repeating: 0, count: n)
        onset[0] = env[0]
        for i in 1..<n { onset[i] = max(0, env[i] - env[i - 1]) }

        func at(_ x: Double) -> Float {  // linear interpolation
            let i = Int(x), f = Float(x - Double(i))
            return i + 1 < n ? onset[i] * (1 - f) + onset[i + 1] * f : 0
        }
        func acr(_ lag: Double) -> Float {
            var sum: Float = 0, c = 0
            var i = 0
            while Double(i) + lag < Double(n - 1) { sum += onset[i] * at(Double(i) + lag); c += 1; i += 1 }
            return c > 0 ? sum / Float(c) : 0
        }
        let zero = acr(0)
        guard zero > 0 else { return [] }
        var bestBPM = 0.0, bestScore: Float = 0
        for bpm in stride(from: 70.0, through: 170.0, by: 0.25) {
            let lag = 60 / bpm / hopSec
            guard lag * 8 < Double(n) else { continue }  // need a few beats to judge
            let sc = acr(lag) + 0.5 * acr(2 * lag)
            if sc > bestScore { bestScore = sc; bestBPM = bpm }
        }
        guard bestBPM > 0, bestScore > 0.3 * zero else { return [] }  // not rhythmic

        let beat = 60 / bestBPM / hopSec  // hops per beat
        var phase = 0, phaseScore: Float = -1
        for p in 0..<Int(beat.rounded(.up)) {
            var sum: Float = 0, k = 0
            while Int((Double(p) + Double(k) * beat).rounded()) < n { sum += onset[Int((Double(p) + Double(k) * beat).rounded())]; k += 1 }
            if sum > phaseScore { phaseScore = sum; phase = p }
        }
        func snapOnset(_ h: Double) -> Double {  // nearest strong onset within 2 hops
            let c = min(max(Int(h.rounded()), 0), n - 1); var best = c
            for i in max(0, c - 2)...min(n - 1, c + 2) where onset[i] > onset[best] { best = i }
            return Double(best)
        }
        // The BPM grid is coarse (0.25) and onsets sit on an 11 ms grid, so a bar count x beat length drifts by tens of
        // ms after a few seconds. Fit the real beat period (least squares through the onset nearest each predicted beat).
        var t0 = snapOnset(Double(phase)), period = beat
        var ks: [Double] = [0], ts: [Double] = [t0]
        var k = 1
        while Int((t0 + Double(k) * period).rounded()) + 2 < n {
            ks.append(Double(k)); ts.append(snapOnset(t0 + Double(k) * period))
            if ks.count >= 3 {
                let mk = ks.reduce(0, +) / Double(ks.count), mt = ts.reduce(0, +) / Double(ts.count)
                var num = 0.0, den = 0.0
                for i in 0..<ks.count { num += (ks[i] - mk) * (ts[i] - mt); den += (ks[i] - mk) * (ks[i] - mk) }
                if den > 0 { period = num / den; t0 = mt - period * mk }
            }
            k += 1
        }
        let w = Int(0.04 * sr)
        // Every beat is a possible loop start: intros, pickups and fades often make the first beat a bad seam.
        var starts: [Double] = []
        var beatIndex = 0
        while true {
            let raw = t0 + Double(beatIndex) * period
            guard (raw + 4 * period) * Double(hop) + Double(w) < Double(s.count) else { break }
            let h = max(0, raw)  // the fitted first beat can sit a few ms before the file start
            if h != starts.last { starts.append(h) }
            beatIndex += 1
        }
        guard !starts.isEmpty else { return [] }
        var out: [LoopCandidate] = []
        for bars in [1, 2, 4, 8] {
            let barHops = Double(bars * 4) * period
            var ranked: [(score: Double, a: Int, b: Int)] = []
            for h in starts {
                // Snap both boundaries to their attack before comparing: the beat grid is off by a few ms and
                // similarity is phase-sensitive, so an unsnapped window can score the right start badly.
                let a0 = refineOnset(s, Int((h * Double(hop)).rounded()), radius: hop)
                let b0 = refineOnset(s, Int(((h + barHops) * Double(hop)).rounded()), radius: hop)
                guard a0 >= 0, b0 + w < s.count, b0 > a0 else { continue }
                let sc = 0.75 * envelopeSimilarity(s, a0, b0, w) + 0.25 * continuity(s, a0, b0, w)
                ranked.append((sc, a0, b0))
            }
            // Refine the three best starts to an exact seam and take the winner; one coarse guess can be misled.
            var best: (score: Double, a: Int, b: Int)? = nil
            let top = ranked.sorted {
                abs($0.score - $1.score) < 1e-6 ? $0.a < $1.a : $0.score > $1.score
            }.prefix(3)
            for cand in top {
                let a = ZeroCrossing.nearest(in: s, to: refineOnset(s, cand.a, radius: hop * 3 / 2), radius: Int(0.005 * sr))
                let b = bestSeam(s, a, near: refineOnset(s, cand.b, radius: hop * 3 / 2), radius: Int(0.005 * sr), w)
                guard b > a else { continue }
                let sim = similarity(s, a, b, w)
                let score = 0.75 * sim + 0.25 * continuity(s, a, b, w)
                if best == nil || score > best!.score + 1e-6
                    || (abs(score - best!.score) <= 1e-6 && a < best!.a) { best = (score, a, b) }
            }
            guard let best else { continue }
            let st = Double(best.a) / sr, en = Double(best.b) / sr
            out.append(LoopCandidate(title: "\(bars) \(bars == 1 ? "bar" : "bars") · \(Int((60 / (period * hopSec)).rounded())) BPM",
                                     detail: "\(clock(st))–\(clock(en)) · seamless \(Int(best.score * 100)) %",
                                     start: st, end: en, bpm: 60 / (period * hopSec), bars: bars, score: best.score))
        }
        return out
    }

    /// 0...1 similarity of the loudness envelopes of the two 40 ms windows, phase-insensitive: the coarse search
    /// must compare hundreds of starts, and raw waveform similarity would favour a start only because its beat
    /// happened to land closer to a zero crossing. The final three are compared sample-accurately below.
    private static func envelopeSimilarity(_ s: [Float], _ a: Int, _ b: Int, _ w: Int) -> Double {
        let steps = 8, size = max(1, w / steps)
        var ea = [Double](repeating: 0, count: steps), eb = ea
        for k in 0..<steps {
            let lo = k * size, hi = k == steps - 1 ? w : (k + 1) * size
            for i in lo..<hi {
                ea[k] += Double(s[a + i] * s[a + i])
                eb[k] += Double(s[b + i] * s[b + i])
            }
        }
        var dot = 0.0, na = 0.0, nb = 0.0
        for k in 0..<steps { dot += ea[k] * eb[k]; na += ea[k] * ea[k]; nb += eb[k] * eb[k] }
        let d = (na * nb).squareRoot()
        return d > 0 ? (dot / d + 1) / 2 : 0.5
    }

    /// 0...1: how close the energy just before the loop end is to the energy just before its start, so the jump
    /// back does not make a loud-to-quiet step. 1 when there is no room before the start (nothing to compare).
    private static func continuity(_ s: [Float], _ a: Int, _ b: Int, _ w: Int) -> Double {
        guard a >= w, b >= w else { return 1 }
        var ea: Float = 0, eb: Float = 0
        for i in (a - w)..<a { ea += s[i] * s[i] }
        for i in (b - w)..<b { eb += s[i] * s[i] }
        if ea <= 0, eb <= 0 { return 1 }       // both sides silent: no loud-to-quiet step
        guard ea > 0, eb > 0 else { return 0 }
        return Double((min(ea, eb) / max(ea, eb)).squareRoot())
    }

    /// The analysis grid is one hop (~11 ms) wide. If a clear attack lies within `radius` samples of `index` (quiet
    /// before it, loud after), move to its first sample; otherwise (sustained sound) keep `index`.
    private static func refineOnset(_ s: [Float], _ index: Int, radius: Int) -> Int {
        let lo = max(0, index - radius), hi = min(s.count - 1, index + radius)
        guard lo < hi else { return index }
        var peak: Float = 0
        for i in lo...hi { peak = max(peak, abs(s[i])) }
        guard peak > 0 else { return index }
        let quietEnd = lo + (hi - lo) / 3
        var before: Float = 0
        for i in lo..<quietEnd { before = max(before, abs(s[i])) }
        guard before < 0.25 * peak else { return index }  // not an attack out of quiet
        for i in lo...hi where abs(s[i]) >= 0.25 * peak { return i }
        return index
    }

    /// Among the rising zero crossings around `b`, the one where the audio that follows resembles the start `a` most
    /// (same phase and shape), so the jump back from the end to the start is as inaudible as possible.
    private static func bestSeam(_ s: [Float], _ a: Int, near b: Int, radius: Int, _ w: Int) -> Int {
        var best = b, bestScore = -1.0
        let lo = max(1, b - radius), hi = min(s.count - w - 1, b + radius)
        guard lo <= hi else { return b }
        for i in lo...hi where s[i - 1] < 0 && s[i] >= 0 {
            let sc = similarity(s, a, i, w)
            if sc > bestScore { bestScore = sc; best = i }
        }
        return bestScore < 0 ? ZeroCrossing.nearest(in: s, to: b, radius: radius) : best
    }

    /// 0...1: how much the audio right after `b` (where a loop would jump back from) resembles the audio at `a`.
    private static func similarity(_ s: [Float], _ a: Int, _ b: Int, _ w: Int) -> Double {
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in 0..<w { dot += s[a + i] * s[b + i]; na += s[a + i] * s[a + i]; nb += s[b + i] * s[b + i] }
        let d = (na * nb).squareRoot()
        return d > 0 ? Double((dot / d + 1) / 2) : 0
    }

    // MARK: sections

    private static func sectionCandidates(_ s: [Float], _ env: [Float], _ peak: Float, _ hop: Int, _ sr: Double, _ hopSec: Double) -> [LoopCandidate] {
        let thr = max(0.05 * peak, 0.002), maxGap = Int(0.25 / hopSec), minLen = Int(0.4 / hopSec)
        var regions: [(Int, Int)] = []
        for (i, e) in env.enumerated() where e > thr {
            if let last = regions.last, i - last.1 <= maxGap + 1 { regions[regions.count - 1].1 = i } else { regions.append((i, i)) }
        }
        regions = regions.filter { $0.1 - $0.0 + 1 >= minLen }
        guard regions.count >= 2 else { return [] }  // one region is just "the whole file"
        let w = Int(0.04 * sr)
        return regions.prefix(8).enumerated().map { k, r in
            var a = r.0 * hop, b = min((r.1 + 1) * hop, s.count - 1)
            a = refineOnset(s, a, radius: hop)
            a = ZeroCrossing.nearest(in: s, to: a, radius: Int(0.005 * sr))
            b = ZeroCrossing.nearest(in: s, to: b, radius: Int(0.005 * sr))
            let st = Double(a) / sr, en = Double(b) / sr
            let sim = b + w <= s.count ? similarity(s, a, b, w) : 0
            return LoopCandidate(title: "Section \(k + 1)", detail: "\(clock(st))–\(clock(en)) · \(String(format: "%.1f", en - st)) s",
                                 start: st, end: en, score: sim)
        }
    }

    static func clock(_ t: Double) -> String {
        let m = Int(t) / 60
        return String(format: "%d:%05.2f", m, t - Double(m * 60))
    }
}
