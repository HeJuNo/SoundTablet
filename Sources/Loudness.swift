import AVFoundation
import Accelerate

struct LoudnessMeasurement: Sendable, Equatable {
    var loudnessDB: Double
    var peakDB: Double
}

/// Gated loudness of the whole file (dBFS), plus its sample peak (dBFS), streamed so long files never load fully.
/// 400 ms blocks, blocks below -70 dBFS and below (mean - 10 dB) are ignored, so silence and quiet passages do not
/// drag a short loud clip down. shortcut: RMS per block, no K-weighting; upgrade if bass-heavy and treble-heavy
/// material still ends up at different perceived volumes.
func measureLoudness(url: URL) async throws -> LoudnessMeasurement {
    try await Task.detached {
        let file = try AVAudioFile(forReading: url)
        let fmt = file.processingFormat
        let channels = Int(fmt.channelCount)
        guard file.length > 0, channels > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 16384) else {
            return LoudnessMeasurement(loudnessDB: -120, peakDB: -120)
        }
        let hopFrames = max(1, Int(0.1 * fmt.sampleRate))
        var hopSum = 0.0, hopDone = 0
        var hops: [Double] = []        // mean square per 100 ms
        var peak: Float = 0
        while file.framePosition < file.length {
            try file.read(into: buf, frameCount: 16384)
            let n = Int(buf.frameLength)
            if n == 0 { break }
            for c in 0..<channels {
                var p: Float = 0
                vDSP_maxmgv(buf.floatChannelData![c], 1, &p, vDSP_Length(n))
                peak = max(peak, p)
            }
            var offset = 0
            while offset < n {  // split the chunk at hop boundaries
                let take = min(n - offset, hopFrames - hopDone)
                var channelSum: Float = 0, part: Float = 0
                for c in 0..<channels {
                    vDSP_svesq(buf.floatChannelData![c] + offset, 1, &part, vDSP_Length(take))
                    channelSum += part
                }
                hopSum += Double(channelSum)
                hopDone += take
                if hopDone == hopFrames {
                    hops.append(hopSum / Double(hopFrames * channels))
                    hopSum = 0; hopDone = 0
                }
                offset += take
            }
        }
        if hopDone > 0 { hops.append(hopSum / Double(hopDone * channels)) }

        let blockHops = 4
        var blocks: [Double] = []
        for i in stride(from: 0, to: max(hops.count - blockHops + 1, 0), by: 1) {
            blocks.append(hops[i..<(i + blockHops)].reduce(0, +) / Double(blockHops))
        }
        if blocks.isEmpty { blocks = [hops.reduce(0, +) / Double(max(hops.count, 1))] }
        let floorMS = pow(10, -70.0 / 10)
        var gated = blocks.filter { $0 > floorMS }
        if gated.isEmpty { gated = blocks }
        let mean = gated.reduce(0, +) / Double(max(gated.count, 1))
        let relative = mean * pow(10, -10.0 / 10)
        let final = gated.filter { $0 > max(floorMS, relative) }
        let ms = final.isEmpty ? mean : final.reduce(0, +) / Double(final.count)
        return LoudnessMeasurement(loudnessDB: ms > 0 ? 10 * log10(ms) : -120,
                                   peakDB: peak > 0 ? 20 * log10(Double(peak)) : -120)
    }.value
}

/// Linear gain that brings a track to the reference loudness, for quieter tracks a boost too. Capped by the
/// track's peak so the boost cannot push above -1 dBFS, and by the +24 dB of the EQ gain stage.
func normalizationGain(trackDB: Double, peakDB: Double?, referenceDB: Double) -> Float {
    var db = referenceDB - trackDB
    if let peakDB { db = min(db, -1 - peakDB) }
    return Float(pow(10, min(db, 24) / 20))
}

/// Quietest measured button: every other button is turned down to it, so all really play at the same volume and no
/// boost can clip. (Turning the quiet ones up instead would need a limiter; see normalizationGain.)
func referenceLoudness(_ values: [Double]) -> Double? {
    values.filter { $0 > -50 }.min()  // near-silent files must not make the whole library inaudible
}
