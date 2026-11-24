import AVFoundation
import Foundation
import Testing
@testable import SoundTablet

/// 1 s tone followed by `silence` seconds of digital silence.
func makeToneThenSilence(amplitude: Float = 0.5, silence: Double = 3) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
    let fmt = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
    let frames = AVAudioFrameCount(44100 * (1 + silence))
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
    buf.frameLength = frames
    for i in 0..<Int(frames) { buf.floatChannelData![0][i] = i < 44100 ? amplitude * sinf(2 * .pi * 440 * Float(i) / 44100) : 0 }
    try AVAudioFile(forWriting: url, settings: fmt.settings).write(from: buf)
    return url
}

@MainActor @Suite struct NormalizeTests {
    @Test func loudnessIsGatedRMSAndTracksPeak() async throws {
        let half = try await measureLoudness(url: try makeTone(amplitude: 0.5))
        let quarter = try await measureLoudness(url: try makeTone(amplitude: 0.25))
        #expect(abs(half.loudnessDB - -9.03) < 0.1)       // 0.5/sqrt2
        #expect(abs((half.loudnessDB - quarter.loudnessDB) - 6.02) < 0.1)
        #expect(abs(half.peakDB - -6.02) < 0.1)           // 20 log10(0.5)
    }

    @Test func gatingIgnoresSilence() async throws {
        let tone = try await measureLoudness(url: try makeTone(amplitude: 0.5))
        let padded = try await measureLoudness(url: try makeToneThenSilence(amplitude: 0.5))
        #expect(abs(padded.loudnessDB - tone.loudnessDB) < 1.0)  // silence must not drag the level down
        #expect(abs(padded.peakDB - tone.peakDB) < 0.01)
    }

    @Test func gainBoostsTooButNeverClips() {
        #expect(abs(normalizationGain(trackDB: -9, peakDB: -6, referenceDB: -15) - 0.5) < 0.01)
        #expect(abs(normalizationGain(trackDB: -20, peakDB: -24, referenceDB: -15) - 1.778) < 0.01)  // +5 dB
        // A quiet track with a hot peak is capped at -1 dBFS instead of the full +10 dB.
        #expect(abs(normalizationGain(trackDB: -20, peakDB: -3, referenceDB: -10) - 1.259) < 0.01)
    }

    @Test func referenceIsTheQuietestAudibleButton() {
        #expect(referenceLoudness([-20, -8, -14, -12, -30]) == -30)
        #expect(referenceLoudness([]) == nil)
        #expect(referenceLoudness([-120, -120]) == nil)  // near-silence must not set the level
        #expect(referenceLoudness([-120, -14, -8]) == -14)
    }

    @Test func aQuieterNewButtonLowersTheWholeLibrary() async throws {
        let s = try LocalBoardStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let m = AppModel(store: s, manualRendering: true, userDefaults: UserDefaults(suiteName: UUID().uuidString)!)
        await m.addBoard(name: "Show")
        await m.importTracks([try makeTone(amplitude: 0.5)])
        await m.scanLibrary()
        #expect(abs((m.referenceDB ?? 0) - -9.03) < 0.3)
        await m.importTracks([try makeTone(amplitude: 0.25)])   // joins automatically
        #expect(abs((m.referenceDB ?? 0) - -15.05) < 0.3)
        let added = try #require(m.boards[0].tracks.last)
        #expect(added.settings.normalize && added.settings.loudnessDB != nil && added.settings.peakDB != nil)
    }

    @Test func oldBoardJSONWithoutNewFieldsStillDecodes() throws {
        let s = try JSONDecoder().decode(TrackSettings.self, from: Data(#"{"volume":0.8,"loop":true}"#.utf8))
        #expect(s.volume == 0.8 && s.loop && !s.normalize && s.loudnessDB == nil && s.peakDB == nil)
    }

    @Test func trackJSONWithoutPlayedAtStillDecodes() throws {
        let json = ##"{"id":"6A0F1E58-2B3C-4D5E-8F90-123456789ABC","name":"t","fileName":"t.wav","colorHex":"#000000","settings":{},"automations":[]}"##
        let t = try JSONDecoder().decode(Track.self, from: Data(json.utf8))
        #expect(t.playedAt == nil && t.automations.isEmpty)
    }

    @Test func effectiveLevelFollowsMatchingAndVolume() {
        var s = TrackSettings()
        s.normalize = true; s.loudnessDB = -9; s.peakDB = -6
        #expect(abs(s.matchedGain(referenceDB: -15) - 0.5) < 0.01)
        #expect(abs(s.effectiveLevel(referenceDB: -15) - 0.5) < 0.01)
        s.setEffectiveLevel(1, referenceDB: -15)
        #expect(abs(Double(s.volume) - 2) < 0.01)
        #expect(abs(s.effectiveLevel(referenceDB: -15) - 1) < 0.01)
        #expect(s.matchedGain(referenceDB: nil) == 1)
    }

    @Test func engineAppliesGainWithoutLosingUserVolume() throws {
        let e = AudioEngine(onEvent: { _ in }, manualRendering: true)
        e.referenceDB = -15
        var t = Track(id: UUID(), name: "t", fileName: "t.wav", colorHex: "#000000")
        t.settings.normalize = true; t.settings.loudnessDB = -9; t.settings.peakDB = -6
        try e.load(t, url: try makeTone())
        e.play(t.id)
        #expect(abs((e.volume(t.id) ?? 0) - 0.5) < 0.01)   // boosted down 6 dB by the EQ stage
        e.setVolume(t.id, 0.5)
        #expect(abs((e.volume(t.id) ?? 0) - 0.25) < 0.01)
        t.settings.volume = 0.25
        e.applySettings(t)
        #expect(abs((e.volume(t.id) ?? 0) - 0.125) < 0.01)  // live edit, while playing
        e.setVolume(t.id, 2)
        #expect(abs((e.volume(t.id) ?? 0) - 1.0) < 0.01)    // above the match: EQ carries the boost
    }

    @Test func scanLibraryTurnsEveryButtonDownToTheQuietest() async throws {
        let s = try LocalBoardStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let m = AppModel(store: s, manualRendering: true, userDefaults: UserDefaults(suiteName: UUID().uuidString)!)
        await m.addBoard(name: "Show")
        await m.importTracks([try makeTone(amplitude: 0.5), try makeTone(amplitude: 0.25)])
        let ids = m.boards[0].tracks.map(\.id)
        await m.scanLibrary()
        let tracks = try ids.map { try #require(m.track($0)) }
        #expect(tracks.allSatisfy { $0.settings.normalize && $0.settings.loudnessDB != nil && $0.settings.peakDB != nil })
        #expect(abs((m.referenceDB ?? 0) - -15.05) < 0.6)  // the quieter tone sets the level
        // Only attenuation: the quiet tone stays at 1, the loud one is turned down by 6 dB; no peak can clip.
        m.tap(ids[0]); m.tap(ids[1])
        let loud = try #require(m.engine.volume(ids[0])), quiet = try #require(m.engine.volume(ids[1]))
        #expect(abs(loud - 0.5) < 0.05 && abs(quiet - 1) < 0.001)
    }
}
