import AVFoundation
import Foundation
import Testing
@testable import SoundTablet

/// 1 s (default) 440 Hz mono tone written to a temp wav.
func makeTone(seconds: Double = 1, amplitude: Float = 0.5) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
    let fmt = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
    let frames = AVAudioFrameCount(44100 * seconds)
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
    buf.frameLength = frames
    for i in 0..<Int(frames) { buf.floatChannelData![0][i] = amplitude * sinf(2 * .pi * 440 * Float(i) / 44100) }
    try AVAudioFile(forWriting: url, settings: fmt.settings).write(from: buf)
    return url
}

@MainActor final class EventLog { var events: [PlaybackEvent] = [] }

@MainActor @Suite struct AudioEngineTests {
    func track(solo: Bool = false, loop: Bool = false) -> Track {
        var t = Track(id: UUID(), name: "t", fileName: "t.wav", colorHex: "#000000")
        t.settings.solo = solo; t.settings.loop = loop; return t
    }
    func makeEngine() -> (AudioEngine, EventLog) {
        let log = EventLog()
        return (AudioEngine(onEvent: { log.events.append($0) }, manualRendering: true), log)
    }
    func waitFor(_ cond: () -> Bool) async {
        for _ in 0..<100 where !cond() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func clampedTrimHandlesOutBeforeIn() {
        #expect(AudioEngine.clampedTrim(inTime: 5, out: 2, duration: 10) == 5...10)
    }
    @Test func clampedTrimBeyondDuration() {
        #expect(AudioEngine.clampedTrim(inTime: 2, out: 99, duration: 10) == 2...10)
        #expect(AudioEngine.clampedTrim(inTime: -3, out: nil, duration: 10) == 0...10)
    }

    @Test func playEmitsStartedThenEnded() async throws {
        let (e, log) = makeEngine(); let t = track()
        try e.load(t, url: try makeTone())
        e.play(t.id)
        #expect(e.isPlaying(t.id))
        try e.renderOffline(seconds: 1.5)
        await waitFor { log.events.count == 2 }
        #expect(log.events == [.started(t.id), .ended(t.id)])
        #expect(!e.isPlaying(t.id))
    }

    @Test func pauseKeepsPositionAndResumeContinues() throws {
        let (e, log) = makeEngine(); let t = track()
        try e.load(t, url: try makeTone(seconds: 4))
        e.play(t.id)
        try e.renderOffline(seconds: 1)
        e.pause(t.id)
        let at = try #require(e.position(t.id))
        #expect(at > 0.9 && at < 1.1)
        try e.renderOffline(seconds: 1)
        #expect(e.position(t.id) == at)          // frozen while paused
        #expect(e.isPlaying(t.id))               // voice is kept for resuming
        e.resume(t.id)
        try e.renderOffline(seconds: 1)
        let after = try #require(e.position(t.id))
        #expect(after > at + 0.9)
        #expect(log.events == [.started(t.id), .stopped(t.id), .started(t.id)])
    }

    @Test func releaseDropsPausedVoiceSilently() throws {
        let (e, log) = makeEngine(); let t = track()
        try e.load(t, url: try makeTone(seconds: 4))
        e.play(t.id); e.pause(t.id); e.release(t.id)
        #expect(!e.isPlaying(t.id) && e.activeVoiceCount == 0)
        #expect(log.events == [.started(t.id), .stopped(t.id)])
    }

    @Test func resumeAllSkipsTrackPausedVoices() throws {
        let (e, _) = makeEngine(); let t = track()
        try e.load(t, url: try makeTone(seconds: 4))
        e.play(t.id); try e.renderOffline(seconds: 0.5); e.pause(t.id)
        let at = e.position(t.id)
        e.pauseAll(); e.resumeAll()
        try e.renderOffline(seconds: 0.5)
        #expect(e.position(t.id) == at)
    }

    @Test func pauseWithFadeOutRampsDownThenFreezes() async throws {
        let (e, _) = makeEngine(); var t = track()
        t.settings.fadeOut = 0.2
        try e.load(t, url: try makeTone(seconds: 4))
        e.play(t.id)
        try e.renderOffline(seconds: 0.5)
        e.pause(t.id)
        try await Task.sleep(for: .milliseconds(100))
        let mid = try #require(e.volume(t.id))
        #expect(mid < t.settings.volume)         // fading, not yet silent-and-paused
        try await Task.sleep(for: .milliseconds(300))
        e.resume(t.id)
        #expect(e.volume(t.id) == t.settings.volume)  // full volume again after resume
    }

    @Test func retapRestartsSingleNode() throws {
        let (e, log) = makeEngine(); let t = track()
        try e.load(t, url: try makeTone())
        e.play(t.id); e.play(t.id)
        #expect(e.activeVoiceCount == 1)
        #expect(log.events == [.started(t.id), .stopped(t.id), .started(t.id)])
    }

    @Test func soloStopsOthers() throws {
        let (e, log) = makeEngine(); let a = track(), b = track(solo: true)
        try e.load(a, url: try makeTone()); try e.load(b, url: try makeTone())
        e.play(a.id); e.play(b.id)
        #expect(!e.isPlaying(a.id) && e.isPlaying(b.id))
        #expect(log.events == [.started(a.id), .stopped(a.id), .started(b.id)])
    }

    @Test func loopRepeats() async throws {
        let (e, log) = makeEngine(); let t = track(loop: true)
        try e.load(t, url: try makeTone())
        e.play(t.id)
        try e.renderOffline(seconds: 2.5)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(e.isPlaying(t.id))
        #expect(log.events == [.started(t.id)])
        e.stop(t.id)
        #expect(log.events.last == .stopped(t.id))
    }

    @Test func crossfadedLoopHidesTheSeamAndKeepsTheLength() throws {
        let url = try makeTone(seconds: 2)
        let file = try AVAudioFile(forReading: url)
        let range = 0.13...1.37
        let buf = try #require(AudioEngine.crossfadedLoop(file: file, range: range))
        let sr = file.processingFormat.sampleRate
        let total = Int(((range.upperBound - range.lowerBound) * sr).rounded())
        let fade = Int(0.03 * sr)
        #expect(Int(buf.frameLength) == total - fade)

        // Read the same range from the file for reference.
        file.framePosition = AVAudioFramePosition(range.lowerBound * sr)
        let src = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(total))!
        try file.read(into: src, frameCount: AVAudioFrameCount(total))

        let out = buf.floatChannelData![0], input = src.floatChannelData![0]
        // The buffer starts one sample after its own end (no repeated tail), so the wrap is continuous.
        #expect(abs(out[0] - input[total - fade]) < 0.0001)
        #expect(abs(out[Int(buf.frameLength) - 1] - input[total - fade - 1]) < 0.0001)
        #expect(abs(Double(out[0]) - Double(out[Int(buf.frameLength) - 1])) < 0.1)  // one sine step, not a jump
        // After the crossfade the audio is the untouched head again.
        #expect(abs(out[fade] - input[fade]) < 0.0001)
        #expect(abs(out[fade - 1] - input[fade - 1]) < 0.02)  // last blend step lands on the head
    }

    @Test func loopWithBufferedSeamKeepsPlaying() async throws {
        let (e, log) = makeEngine(); var t = track(loop: true)
        t.settings.trimIn = 0.1; t.settings.trimOut = 0.9
        try e.load(t, url: try makeTone(seconds: 2))
        e.play(t.id)
        try e.renderOffline(seconds: 3)
        try? await Task.sleep(for: .milliseconds(300))
        #expect(e.isPlaying(t.id))
        #expect(log.events == [.started(t.id)])
        let p = try #require(e.position(t.id))
        #expect(p >= 0.1 && p < 0.9)
        e.stop(t.id)
        #expect(log.events.last == .stopped(t.id))
    }

    func interruption(_ type: AVAudioSession.InterruptionType) {
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
                                        userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
    }

    @Test func interruptionStopsAndEngineRestarts() throws {
        let (e, log) = makeEngine(); let t = track()
        try e.load(t, url: try makeTone())
        e.play(t.id)
        interruption(.began)
        #expect(!e.isPlaying(t.id) && e.activeVoiceCount == 0)
        #expect(log.events == [.started(t.id), .stopped(t.id)])
        interruption(.ended)
        e.play(t.id)
        #expect(e.isPlaying(t.id))
    }

    @Test func configurationChangeResetsVoicesAndRestartsEngine() throws {
        let (e, log) = makeEngine(); let t = track()
        try e.load(t, url: try makeTone())
        e.play(t.id)
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: e.avEngine)
        #expect(log.events == [.started(t.id), .stopped(t.id)])
        e.play(t.id)
        #expect(e.isPlaying(t.id))
    }

    struct StartFailure: Error {}

    @Test func playWhenEngineCannotStartDoesNotCrash() throws {
        let (e, log) = makeEngine(); let t = track()
        try e.load(t, url: try makeTone())
        e.startEngine = { throw StartFailure() }   // e.g. during a phone call
        e.play(t.id)
        #expect(!e.isPlaying(t.id) && e.activeVoiceCount == 0)
        #expect(log.events.isEmpty)
        e.resumeAll()   // must not crash either
    }

    @Test func seekToEndEndsTrack() throws {
        let (e, log) = makeEngine(); let t = track()
        try e.load(t, url: try makeTone())
        e.play(t.id)
        e.seek(t.id, to: 99)
        #expect(!e.isPlaying(t.id))
        #expect(log.events == [.started(t.id), .ended(t.id)])
    }

    @Test func playFromStartsAtThatPositionAndFallsBackOutsideTheRange() throws {
        let (e, _) = makeEngine(); let t = track()
        try e.load(t, url: try makeTone(seconds: 4))
        e.play(t.id, from: 2.5)
        try e.renderOffline(seconds: 0.1)
        #expect(abs(try #require(e.position(t.id)) - 2.6) < 0.05)
        e.play(t.id, from: 99)                                  // outside the file: normal start
        try e.renderOffline(seconds: 0.1)
        #expect(try #require(e.position(t.id)) < 0.3)
    }

    @Test func seekRestartsTheFadeOutForTheNewPosition() throws {
        let (e, _) = makeEngine()
        var t = track(); t.settings.fadeOut = 1
        try e.load(t, url: try makeTone(seconds: 4))
        e.play(t.id)
        e.seek(t.id, to: 3.5)                                   // inside the last second: starts already faded
        #expect(abs(try #require(e.volume(t.id)) - 0.5) < 0.01)
        e.seek(t.id, to: 1)                                     // back out of it: full volume again
        #expect(abs(try #require(e.volume(t.id)) - 1) < 0.01)
    }
}
