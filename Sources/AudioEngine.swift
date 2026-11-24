import AVFoundation
import Foundation

/// Latest RMS per voice, written from the audio thread, read by the UI.
private final class LevelStore: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: Float] = [:]
    func set(_ id: UUID, _ v: Float) { lock.withLock { values[id] = v } }
    func get(_ id: UUID) -> Float { lock.withLock { values[id] ?? 0 } }
    func clear(_ id: UUID) { lock.withLock { values[id] = nil } }
}

@MainActor final class AudioEngine: TrackControl {
    private struct Loaded { var track: Track; var url: URL; var sampleRate: Double; var duration: Double }

    private final class Voice: @unchecked Sendable {
        let node = AVAudioPlayerNode()
        let eq = AVAudioUnitEQ(numberOfBands: 0)   // loudness gain, can boost where node.volume cannot
        var offset: Double          // file time where the current schedule started
        var epoch = 0               // bumped on seek/stop so stale completions are ignored
        var fadeTask: Task<Void, Never>?
        var paused = false          // paused by a tap: voice is kept so the next tap can continue
        var pausedAt: Double?       // file time at the pause (playerTime is not reliable on a paused node)
        var loopBuffer: AVAudioPCMBuffer?  // crossfaded loop, longer loops fall back to file segments
        var loopLength: Double?            // audible loop length of loopBuffer (crossfade is shorter than the trim)
        init(offset: Double) { self.offset = offset }
    }

    /// 30 ms crossfade across the loop seam: enough to hide boundary and phase errors, too short to smear rhythm.
    private static let loopCrossfade = 0.03
    /// Longer loops would hold too much audio in memory; those use file segments (possible seam click).
    private static let maxBufferedLoop = 20.0

    private let engine = AVAudioEngine()
    private let onEvent: @MainActor (PlaybackEvent) -> Void
    private let manualRendering: Bool
    private let levels = LevelStore()
    private var loaded: [Track.ID: Loaded] = [:]
    private var voices: [Track.ID: Voice] = [:]

    init(onEvent: @escaping @MainActor (PlaybackEvent) -> Void, manualRendering: Bool = false) {
        self.onEvent = onEvent
        self.manualRendering = manualRendering
        if manualRendering {
            let fmt = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
            try? engine.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: 4096)
        } else {
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            try? AVAudioSession.sharedInstance().setActive(true)
        }
        // Weak self + main queue: tokens are intentionally not removed, the engine lives as long as the app.
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            let type = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            MainActor.assumeIsolated { self?.handleInterruption(type) }
        }
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resetAndRestart() }
        }
    }

    /// A call, Siri or another app took the audio: playing state is reset (honest tiles), playback resumes only on the next tap.
    private func handleInterruption(_ type: AVAudioSession.InterruptionType?) {
        switch type {
        case .began: for (id, v) in voices { finish(id, v, event: .stopped(id)) }
        case .ended:
            // No eager engine.start(): with no node attached it raises an ObjC exception; play() restarts it lazily.
            if !manualRendering { try? AVAudioSession.sharedInstance().setActive(true) }
        default: break
        }
    }

    /// The system tore the engine down (route/format change): drop all voices; the next play() restarts the engine.
    private func resetAndRestart() {
        for (id, v) in voices { finish(id, v, event: .stopped(id)) }
    }

    /// Overridable so tests can simulate a failing start (e.g. during a phone call).
    lazy var startEngine: () throws -> Void = { [engine] in try engine.start() }
    var activeVoiceCount: Int { voices.count }
    var avEngine: AVAudioEngine { engine }  // exposed for tests (configuration-change notification)

    // MARK: loading

    func load(_ track: Track, url: URL) throws {
        let f = try AVAudioFile(forReading: url)
        loaded[track.id] = Loaded(track: track, url: url, sampleRate: f.processingFormat.sampleRate,
                                  duration: Double(f.length) / f.processingFormat.sampleRate)
        applySettings(track)
    }

    /// Refreshes a playing voice after an edit, so the volume slider and a new loudness gain are heard immediately.
    func applySettings(_ track: Track) {
        guard loaded[track.id] != nil else { return }
        loaded[track.id]?.track = track
        guard let v = voices[track.id] else { return }
        v.eq.globalGain = eqGainDB(track.settings)
        if !v.paused, v.fadeTask == nil { v.node.volume = nodeVolume(track.settings) }
    }

    func duration(_ id: Track.ID) -> Double? { loaded[id]?.duration }
    func unload(_ id: Track.ID) { loaded[id] = nil }

    nonisolated static func clampedTrim(inTime: Double, out: Double?, duration: Double) -> ClosedRange<Double> {
        let lower = min(max(inTime, 0), duration)
        let upper = out.map { min($0, duration) } ?? duration
        return lower...(upper > lower ? upper : duration)  // out <= in: ignore out, play to the end
    }

    // MARK: transport

    /// `from` starts inside the trimmed range (editor playhead); outside of it, or at the very end, playback starts at the trim start.
    func play(_ id: Track.ID) { play(id, from: nil) }
    func play(_ id: Track.ID, from: Double?) {
        guard let l = loaded[id] else { return }
        let s = l.track.settings
        let range = Self.clampedTrim(inTime: s.trimIn, out: s.trimOut, duration: l.duration)
        guard range.upperBound > range.lowerBound, let file = try? AVAudioFile(forReading: l.url) else { return }
        if s.solo { for other in voices.keys where other != id { stop(other) } }
        if voices[id] != nil { stop(id) }
        let start = from.flatMap { range.contains($0) && $0 < range.upperBound - 0.01 ? $0 : nil } ?? range.lowerBound

        let v = Voice(offset: start)
        v.eq.globalGain = eqGainDB(s)
        engine.attach(v.node)
        engine.attach(v.eq)
        engine.connect(v.node, to: v.eq, format: file.processingFormat)
        engine.connect(v.eq, to: engine.mainMixerNode, format: file.processingFormat)
        v.node.volume = s.fadeIn > 0 ? 0 : nodeVolume(s)
        v.node.installTap(onBus: 0, bufferSize: 1024, format: nil) { @Sendable [levels] buf, _ in
            guard let ch = buf.floatChannelData?[0], buf.frameLength > 0 else { return }
            var sum: Float = 0
            for i in 0..<Int(buf.frameLength) { sum += ch[i] * ch[i] }
            levels.set(id, min(1, (sum / Float(buf.frameLength)).squareRoot() * 2))
        }
        voices[id] = v
        if s.loop, start == range.lowerBound, range.upperBound - range.lowerBound <= Self.maxBufferedLoop,
           let loop = Self.crossfadedLoop(file: file, range: range) {
            v.loopBuffer = loop
            v.loopLength = Double(loop.frameLength) / loop.format.sampleRate
            scheduleLoop(id, v, copies: 2)
        } else {
            schedule(id, v, file: file, from: start, range: range, loop: s.loop, copies: s.loop ? 2 : 1)
        }
        if !engine.isRunning { try? startEngine() }
        guard engine.isRunning else {  // e.g. during a call: node.play() would raise an ObjC exception and kill the app
            v.node.removeTap(onBus: 0)
            engine.detach(v.node)
            engine.detach(v.eq)
            voices[id] = nil
            levels.clear(id)
            return
        }
        v.node.play()
        onEvent(.started(id))

        if s.fadeIn > 0 { fade(v, to: nodeVolume(s), over: s.fadeIn) }
        if !s.loop { scheduleFadeOut(v, fadeOut: s.fadeOut, remaining: range.upperBound - start) }
    }

    /// Fades to silence so the track is silent when its range ends. shortcut: wall-clock timer, drifts if the
    /// engine stalls; use a render-synced ramp if it ever matters.
    private func scheduleFadeOut(_ v: Voice, fadeOut out: Double, remaining: Double) {
        guard out > 0 else { return }
        let delay = max(0, remaining - out)
        v.fadeTask = Task { [weak self, weak v] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, let v, !Task.isCancelled else { return }
            self.fade(v, to: 0, over: min(out, remaining))
        }
    }

    private func schedule(_ id: Track.ID, _ v: Voice, file: AVAudioFile, from start: Double,
                          range: ClosedRange<Double>, loop: Bool, copies: Int) {
        let sr = file.processingFormat.sampleRate
        let first = AVAudioFramePosition(start * sr)
        let end = AVAudioFramePosition(range.upperBound * sr)
        guard end > first else { return }
        let epoch = v.epoch  // offline rendering has no output clock, so .dataPlayedBack never fires there
        for i in 0..<copies {
            let from = i == 0 ? first : AVAudioFramePosition(range.lowerBound * sr)
            v.node.scheduleSegment(file, startingFrame: from, frameCount: AVAudioFrameCount(end - from),
                                   at: nil, completionCallbackType: manualRendering ? .dataConsumed : .dataPlayedBack) { @Sendable [weak self] _ in
                Task { @MainActor in
                    guard let self, let cur = self.voices[id], cur === v, cur.epoch == epoch else { return }
                    if loop {  // keep one segment queued ahead for gapless looping
                        self.schedule(id, v, file: file, from: range.lowerBound, range: range, loop: true, copies: 1)
                    } else {
                        self.finish(id, v, event: .ended(id))
                    }
                }
            }
        }
    }

    /// Keeps one crossfaded loop buffer queued ahead; the buffer itself makes the seam gapless and click-free.
    private func scheduleLoop(_ id: Track.ID, _ v: Voice, copies: Int) {
        guard let buf = v.loopBuffer else { return }
        let epoch = v.epoch
        for _ in 0..<copies {
            v.node.scheduleBuffer(buf, at: nil, options: [],
                                  completionCallbackType: manualRendering ? .dataConsumed : .dataPlayedBack) { @Sendable [weak self, weak v] _ in
                Task { @MainActor in
                    guard let self, let v, let cur = self.voices[id], cur === v, cur.epoch == epoch else { return }
                    self.scheduleLoop(id, v, copies: 1)
                }
            }
        }
    }

    /// Reads the trimmed range and moves the seam into the first 30 ms: the tail fades into the head, and the last
    /// sample of the buffer flows straight into its first sample. Linear fades: the sum never exceeds the source peak.
    static func crossfadedLoop(file: AVAudioFile, range: ClosedRange<Double>) -> AVAudioPCMBuffer? {  // internal for tests
        let fmt = file.processingFormat, sr = fmt.sampleRate
        let first = AVAudioFramePosition((range.lowerBound * sr).rounded())
        let end = AVAudioFramePosition((range.upperBound * sr).rounded())
        let len = Int(end - first)
        let fade = min(Int(loopCrossfade * sr), len / 2)
        let outLen = len - fade
        guard len > 2, outLen > 0,
              let src = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(len)),
              let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(outLen)) else { return nil }
        // AVAudioFile.read returns fewer frames than asked for near chunk boundaries, so fill the range in a loop.
        file.framePosition = first
        guard let chunk = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 16384) else { return nil }
        var got = 0
        while got < len {
            let want = min(16384, len - got)
            guard (try? file.read(into: chunk, frameCount: AVAudioFrameCount(want))) != nil, chunk.frameLength > 0 else { return nil }
            let n = Int(chunk.frameLength)
            for c in 0..<Int(fmt.channelCount) {
                src.floatChannelData![c].advanced(by: got).update(from: chunk.floatChannelData![c], count: n)
            }
            got += n
        }
        src.frameLength = AVAudioFrameCount(len)
        guard let channels = src.floatChannelData else { return nil }
        out.frameLength = AVAudioFrameCount(outLen)
        for c in 0..<Int(fmt.channelCount) {
            for i in 0..<outLen {
                if i < fade {
                    let t = Float(i) / Float(fade)
                    out.floatChannelData![c][i] = channels[c][len - fade + i] * (1 - t) + channels[c][i] * t
                } else {
                    out.floatChannelData![c][i] = channels[c][i]
                }
            }
        }
        return out
    }

    private func finish(_ id: Track.ID, _ v: Voice, event: PlaybackEvent?) {
        v.epoch += 1
        v.fadeTask?.cancel()
        v.loopBuffer = nil
        v.node.removeTap(onBus: 0)
        v.node.stop()
        engine.detach(v.node)
        engine.detach(v.eq)
        voices[id] = nil
        levels.clear(id)
        if let event { onEvent(event) }
    }

    /// Pauses at the current position (with the track's fade-out, if any). Emits `.stopped`, like a stop did before.
    func pause(_ id: Track.ID) {
        guard let v = voices[id], !v.paused else { return }
        v.paused = true
        v.fadeTask?.cancel(); v.fadeTask = nil
        onEvent(.stopped(id))
        let out = loaded[id]?.track.settings.fadeOut ?? 0
        let freeze: @MainActor () -> Void = { [weak self, weak v] in
            guard let self, let v, v.paused, self.voices[id] === v else { return }
            v.pausedAt = self.position(id)
            v.node.pause()
        }
        if out > 0 { fade(v, to: 0, over: out, done: freeze) } else { freeze() }
    }

    /// Continues a paused voice where it stopped; if the engine is gone the voice is dropped instead.
    func resume(_ id: Track.ID) {
        guard let v = voices[id], v.paused, let l = loaded[id] else { return }
        if !engine.isRunning { try? startEngine() }
        guard engine.isRunning else { finish(id, v, event: nil); return }
        let s = l.track.settings
        let range = Self.clampedTrim(inTime: s.trimIn, out: s.trimOut, duration: l.duration)
        let from = v.pausedAt ?? position(id) ?? range.lowerBound
        v.paused = false
        v.pausedAt = nil
        v.fadeTask?.cancel(); v.fadeTask = nil
        let remaining = range.upperBound - from
        v.eq.globalGain = eqGainDB(s)
        v.node.volume = nodeVolume(s) * ((s.fadeOut > 0 && !s.loop && remaining < s.fadeOut) ? Float(max(0, remaining) / s.fadeOut) : 1)
        v.node.play()
        onEvent(.started(id))
        if !s.loop { scheduleFadeOut(v, fadeOut: s.fadeOut, remaining: remaining) }
    }

    /// Drops a paused voice without an event (another button was pressed: the paused state is reset).
    func release(_ id: Track.ID) {
        if let v = voices[id], v.paused { finish(id, v, event: nil) }
    }

    func stop(_ id: Track.ID) { stop(id, fadeOut: nil) }

    func stop(_ id: Track.ID, fadeOut: Double?) {
        guard let v = voices[id] else { return }
        guard let d = fadeOut, d > 0 else { finish(id, v, event: .stopped(id)); return }
        v.epoch += 1  // natural end must not fire during the fade
        fade(v, to: 0, over: d) { [weak self] in
            guard let self, self.voices[id] === v else { return }
            self.finish(id, v, event: .stopped(id))
        }
    }

    func setVolume(_ id: Track.ID, _ v: Float) {
        loaded[id]?.track.settings.volume = v
        guard let voice = voices[id], let s = loaded[id]?.track.settings else { return }
        voice.node.volume = nodeVolume(s)
        voice.eq.globalGain = eqGainDB(s)
    }

    /// Reference loudness (dBFS) of the library; nil = normalization off.
    var referenceDB: Double?
    /// AVPlayerNode volume is 0…1, so any level above 1 goes through the EQ stage that already carries the match.
    private func eqGainDB(_ s: TrackSettings) -> Float {
        let match = s.matchedGain(referenceDB: referenceDB)
        let linear = match * Double(max(1, s.volume))
        return Float(min(24, max(-96, 20 * log10(max(linear, 0.0001)))))
    }
    private func nodeVolume(_ s: TrackSettings) -> Float { min(1, max(0, s.volume)) }
    /// Effective linear gain (user volume × loudness), for tests.
    func volume(_ id: Track.ID) -> Float? {
        guard let v = voices[id] else { return nil }
        return v.node.volume * pow(10, v.eq.globalGain / 20)
    }

    func pauseAll() { voices.values.filter { !$0.paused }.forEach { $0.node.pause() } }
    func resumeAll() { if engine.isRunning { voices.values.filter { !$0.paused }.forEach { $0.node.play() } } }
    func stopAll(fadeOut: Double) { for id in Array(voices.keys) { stop(id, fadeOut: fadeOut) } }
    func isPlaying(_ id: Track.ID) -> Bool { voices[id] != nil }
    func level(_ id: Track.ID) -> Float { levels.get(id) }

    /// Trimmed play range in seconds (for scrub sliders); nil when the track is not loaded.
    func playRange(_ id: Track.ID) -> ClosedRange<Double>? {
        guard let l = loaded[id] else { return nil }
        return Self.clampedTrim(inTime: l.track.settings.trimIn, out: l.track.settings.trimOut, duration: l.duration)
    }

    func position(_ id: Track.ID) -> Double? {
        if let v = voices[id], v.paused, let p = v.pausedAt { return p }
        guard let v = voices[id], let l = loaded[id],
              let nt = v.node.lastRenderTime, nt.isSampleTimeValid || nt.isHostTimeValid, let pt = v.node.playerTime(forNodeTime: nt) else { return nil }
        let s = l.track.settings
        let range = Self.clampedTrim(inTime: s.trimIn, out: s.trimOut, duration: l.duration)
        var elapsed = (v.offset - range.lowerBound) + Double(pt.sampleTime) / pt.sampleRate
        if s.loop {
            elapsed = elapsed.truncatingRemainder(dividingBy: max(v.loopLength ?? (range.upperBound - range.lowerBound), 0.01))
        }
        return range.lowerBound + max(0, elapsed)
    }

    func seek(_ id: Track.ID, to time: Double) {
        guard let v = voices[id], !v.paused, let l = loaded[id], let file = try? AVAudioFile(forReading: l.url) else { return }
        let s = l.track.settings
        let range = Self.clampedTrim(inTime: s.trimIn, out: s.trimOut, duration: l.duration)
        guard engine.isRunning else { finish(id, v, event: .stopped(id)); return }
        var t = min(max(time, range.lowerBound), range.upperBound)
        if t >= range.upperBound - 1 / l.sampleRate {  // scrubbed to the very end: nothing left to schedule
            if s.loop { t = range.lowerBound } else { finish(id, v, event: .ended(id)); return }
        }
        v.epoch += 1
        v.node.stop()
        v.offset = t
        // shortcut: a seek during a crossfaded loop drops back to file segments, so that seam can click; rare path.
        v.loopBuffer = nil; v.loopLength = nil
        schedule(id, v, file: file, from: t, range: range, loop: s.loop, copies: s.loop ? 2 : 1)
        v.node.play()
        // The fade timers belong to the old position: restart them for the new one (a fade-in cut short just jumps to full volume).
        v.fadeTask?.cancel(); v.fadeTask = nil
        let remaining = range.upperBound - t
        v.node.volume = nodeVolume(s) * ((s.fadeOut > 0 && !s.loop && remaining < s.fadeOut) ? Float(max(0, remaining) / s.fadeOut) : 1)
        if !s.loop { scheduleFadeOut(v, fadeOut: s.fadeOut, remaining: remaining) }
    }

    // MARK: helpers

    /// shortcut: 20 ms main-actor steps (not sample-accurate); move to a mixer automation if fades need to be exact.
    private func fade(_ v: Voice, to target: Float, over duration: Double, done: (@MainActor () -> Void)? = nil) {
        v.fadeTask?.cancel()
        let from = v.node.volume
        v.fadeTask = Task { @MainActor [weak v, weak self] in
            let steps = max(1, Int(duration / 0.02))
            for i in 1...steps {
                try? await Task.sleep(for: .milliseconds(20))
                guard let v, !Task.isCancelled else { return }
                v.node.volume = from + (target - from) * Float(i) / Float(steps)
            }
            done?()
            if let v, self?.voices.values.contains(where: { $0 === v }) == true { v.fadeTask = nil }
        }
    }

    /// Offline-rendering pump for tests (manualRendering: true only).
    func renderOffline(seconds: Double) throws {
        let buf = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat,
                                   frameCapacity: engine.manualRenderingMaximumFrameCount)!
        var remaining = AVAudioFrameCount(seconds * engine.manualRenderingFormat.sampleRate)
        while remaining > 0 {
            let n = min(remaining, buf.frameCapacity)
            _ = try engine.renderOffline(n, to: buf)
            remaining -= n
        }
    }
}
