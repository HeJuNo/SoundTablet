import Foundation
import Testing
import UIKit
@testable import SoundTablet

@MainActor @Suite struct AppModelTests {
    func makeModel(store: LocalBoardStore? = nil) throws -> (AppModel, LocalBoardStore) {
        let s = try store ?? LocalBoardStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        // Own defaults suite: the host app's standard defaults can carry a loudness reference from a previous run.
        return (AppModel(store: s, manualRendering: true, userDefaults: UserDefaults(suiteName: UUID().uuidString)!), s)
    }

    @Test func importCreatesTracksWithDefaults() async throws {
        let (m, store) = try makeModel()
        await m.addBoard(name: "Show")
        await m.importTracks([try makeTone()])
        let t = try #require(m.boards.first?.tracks.first)
        #expect(t.settings == .default)
        #expect(try await store.audioURL(board: m.boards[0].id, fileName: t.fileName) != nil)
        #expect(m.unavailable.isEmpty)
    }

    @Test func tapPlaysAndAutomationFires() async throws {
        let (m, _) = try makeModel()
        await m.addBoard(name: "Show")
        await m.importTracks([try makeTone(), try makeTone()])
        var a = m.boards[0].tracks[0]; let b = m.boards[0].tracks[1]
        a.automations = [Automation(trigger: .started, action: .play, target: b.id)]
        await m.update(a)
        m.tap(a.id)
        #expect(m.playing == [a.id, b.id])
        m.tap(a.id)  // second tap stops
        #expect(!m.playing.contains(a.id))
    }

    func twoTracks(_ m: AppModel) async throws -> (Track, Track) {
        await m.addBoard(name: "Show"); await m.importTracks([try makeTone(seconds: 4), try makeTone(seconds: 4)])
        m.doubleTapWindow = .zero
        return (m.boards[0].tracks[0], m.boards[0].tracks[1])
    }

    @Test func tapPausesAndNextTapResumes() async throws {
        let (m, _) = try makeModel()
        let (a, _) = try await twoTracks(m)
        m.tap(a.id)
        m.tap(a.id)
        #expect(!m.playing.contains(a.id) && m.paused == [a.id])
        #expect(m.engine.isPlaying(a.id))
        m.tap(a.id)
        #expect(m.playing.contains(a.id) && m.paused.isEmpty)
    }

    @Test func skipJumpsForwardAndBackWithinTheTrack() async throws {
        let (m, _) = try makeModel()
        let (a, _) = try await twoTracks(m)                      // 4 s tracks
        m.skip(a.id, by: 1)                                      // not playing: ignored
        m.tap(a.id); try m.engine.renderOffline(seconds: 0.1)
        m.skip(a.id, by: 2); try m.engine.renderOffline(seconds: 0.1)
        #expect(abs(try #require(m.engine.position(a.id)) - 2.2) < 0.05)
        m.skip(a.id, by: -5); try m.engine.renderOffline(seconds: 0.1)
        #expect(try #require(m.engine.position(a.id)) < 0.2)     // clamped to the start
        #expect(m.playing.contains(a.id))
    }

    @Test func playFromCueResetsPausedButtons() async throws {
        let (m, _) = try makeModel()
        let (a, b) = try await twoTracks(m)
        m.tap(a.id); m.tap(a.id)                                  // a paused
        m.play(b.id, from: 2)
        try m.engine.renderOffline(seconds: 0.1)
        let p = try #require(m.engine.position(b.id))
        #expect(m.paused.isEmpty && !m.engine.isPlaying(a.id) && abs(p - 2.1) < 0.05)
    }

    @Test func singleTapOnPausedResumesAfterTheWindow() async throws {
        let (m, _) = try makeModel()
        let (a, _) = try await twoTracks(m)
        m.doubleTapWindow = .milliseconds(50)
        m.tap(a.id); try m.engine.renderOffline(seconds: 0.1)   // play
        m.tap(a.id)                                             // pause
        try await Task.sleep(for: .milliseconds(120))           // pause is older than the window
        m.tap(a.id)                                             // schedules the resume
        #expect(m.paused == [a.id] && !m.playing.contains(a.id))
        try await Task.sleep(for: .milliseconds(120))
        #expect(m.playing.contains(a.id) && m.paused.isEmpty)
    }

    @Test func doubleTapOnPausedRestartsWithoutResuming() async throws {
        let (m, _) = try makeModel()
        let (a, _) = try await twoTracks(m)
        m.doubleTapWindow = .milliseconds(50)
        m.tap(a.id); try m.engine.renderOffline(seconds: 1); m.tap(a.id)   // play, pause at ~1 s
        try await Task.sleep(for: .milliseconds(120))
        m.tap(a.id)                                             // schedules resume
        #expect(m.paused == [a.id])
        m.tap(a.id)                                             // second tap: restart, no resume
        try m.engine.renderOffline(seconds: 0.1)
        #expect(m.playing.contains(a.id) && m.paused.isEmpty)
        #expect(try #require(m.engine.position(a.id)) < 0.3)
    }

    @Test func doubleTapWhilePlayingRestartsFromTrimStart() async throws {
        let (m, _) = try makeModel()
        let (a, _) = try await twoTracks(m)
        m.doubleTapWindow = .milliseconds(50)
        m.tap(a.id); try m.engine.renderOffline(seconds: 1)
        m.tap(a.id)                                             // pause
        m.tap(a.id)                                             // restart
        try m.engine.renderOffline(seconds: 0.1)
        #expect(m.playing.contains(a.id) && m.paused.isEmpty)
        #expect(try #require(m.engine.position(a.id)) < 0.3)
    }

    @Test func pendingResumeNeverFiresAfterAnotherButton() async throws {
        let (m, _) = try makeModel()
        let (a, b) = try await twoTracks(m)
        m.doubleTapWindow = .milliseconds(50)
        m.tap(a.id); m.tap(a.id)                                // play, pause
        try await Task.sleep(for: .milliseconds(120))
        m.tap(a.id)                                             // schedules resume
        m.tap(b.id)                                             // another button drops it
        try await Task.sleep(for: .milliseconds(120))
        #expect(!m.playing.contains(a.id) && m.paused.isEmpty)
        #expect(m.playing == [b.id])
    }

    @Test func pendingResumeNeverFiresAfterStopAll() async throws {
        let (m, _) = try makeModel()
        let (a, _) = try await twoTracks(m)
        m.doubleTapWindow = .milliseconds(50)
        m.tap(a.id); m.tap(a.id)                                // play, pause
        try await Task.sleep(for: .milliseconds(120))
        m.tap(a.id)                                             // schedules resume
        m.stopAll()
        try await Task.sleep(for: .milliseconds(120))
        #expect(!m.playing.contains(a.id) && m.paused.isEmpty)
        #expect(m.engine.activeVoiceCount == 0)
    }

    @Test func pendingResumeNeverFiresAfterDelete() async throws {
        let (m, _) = try makeModel()
        let (a, _) = try await twoTracks(m)
        m.doubleTapWindow = .milliseconds(50)
        m.tap(a.id); m.tap(a.id)                                // play, pause
        try await Task.sleep(for: .milliseconds(120))
        m.tap(a.id)                                             // schedules resume
        await m.deleteTrack(a.id)
        try await Task.sleep(for: .milliseconds(120))
        #expect(!m.playing.contains(a.id) && m.paused.isEmpty)
        #expect(m.track(a.id) == nil)
        #expect(m.engine.activeVoiceCount == 0)
    }

    @Test func tappingAnotherButtonResetsPausedTrack() async throws {
        let (m, _) = try makeModel()
        let (a, b) = try await twoTracks(m)
        m.tap(a.id); m.tap(a.id)
        m.tap(b.id)
        #expect(m.paused.isEmpty && !m.engine.isPlaying(a.id))
        #expect(m.playing == [b.id])
        m.tap(a.id)                                // starts from the beginning, not resumed
        #expect(m.playing == [a.id, b.id])
    }

    @Test func stopAllClearsPausedTracks() async throws {
        let (m, _) = try makeModel()
        let (a, _) = try await twoTracks(m)
        m.tap(a.id); m.tap(a.id)
        m.stopAll()
        #expect(m.paused.isEmpty && m.engine.activeVoiceCount == 0)
    }

    @Test func moveTrackToOtherBoardMovesFilesAndPersists() async throws {
        let (m, store) = try makeModel()
        await m.addBoard(name: "A"); await m.importTracks([try makeTone()])
        let a = m.boards[0].id, t = m.boards[0].tracks[0]
        await m.addBoard(name: "B"); let b = m.boards[1].id
        m.activeBoardID = a
        await m.moveTrack(t.id, toBoard: b)
        #expect(m.boards[0].tracks.isEmpty && m.boards[1].tracks.map(\.id) == [t.id])
        #expect(try await store.audioURL(board: b, fileName: t.fileName) != nil)
        #expect(try await store.audioURL(board: a, fileName: t.fileName) == nil)   // moved, not copied
        #expect(m.unavailable.isEmpty)
        let (m2, _) = try makeModel(store: store); await m2.load()
        #expect(m2.boards[1].tracks.map(\.id) == [t.id] && m2.boards[0].tracks.isEmpty)
        m.tap(t.id)
        #expect(m.playing == [t.id])
    }

    @Test func moveTrackToSameBoardIsNoOp() async throws {
        let (m, _) = try makeModel()
        let t = try await oneTrack(m)
        await m.moveTrack(t.id, toBoard: m.boards[0].id)
        #expect(m.boards[0].tracks.map(\.id) == [t.id])
    }

    @Test func copyTrackToOtherBoardCopiesFilesAndKeepsSource() async throws {
        let (m, store) = try makeModel()
        await m.addBoard(name: "A"); await m.importTracks([try makeTone()])
        let srcBoard = m.boards[0].id, t = m.boards[0].tracks[0]
        await m.addBoard(name: "B"); let dst = m.boards[1].id
        m.activeBoardID = srcBoard
        await m.copyTrack(t.id, toBoard: dst)
        let copy = try #require(m.boards[1].tracks.first)
        #expect(copy.id != t.id)
        #expect(copy.name == t.name && copy.settings == t.settings && copy.automations.isEmpty)
        #expect(try await store.audioURL(board: dst, fileName: copy.fileName) != nil)
        #expect(try await store.audioURL(board: srcBoard, fileName: t.fileName) != nil)
        #expect(m.boards[0].tracks.map(\.id) == [t.id])
        #expect(!m.unavailable.contains(copy.id))
    }

    @Test func playedMarkerIsSetOnStartAndPersists() async throws {
        let (m, store) = try makeModel()
        let t = try await oneTrack(m)
        m.tap(t.id)
        #expect(m.track(t.id)?.playedAt != nil)
        try await Task.sleep(for: .milliseconds(50))            // markPlayed persists in a Task
        let (m2, _) = try makeModel(store: store); await m2.load()
        #expect(m2.track(t.id)?.playedAt != nil)
    }

    @Test func clearPlayedPerButtonAndPerBoard() async throws {
        let (m, _) = try makeModel()
        await m.addBoard(name: "Show"); await m.importTracks([try makeTone(), try makeTone()])
        let ids = m.boards[0].tracks.map(\.id)
        m.tap(ids[0]); m.tap(ids[1])
        #expect(m.boards[0].tracks.allSatisfy { $0.playedAt != nil })
        await m.clearPlayed(ids[0])
        #expect(m.track(ids[0])?.playedAt == nil && m.track(ids[1])?.playedAt != nil)
        await m.clearPlayed(in: m.boards[0].id)
        #expect(m.boards[0].tracks.allSatisfy { $0.playedAt == nil })
    }

    @Test func moveTracksPersistsOrder() async throws {
        let (m, store) = try makeModel()
        await m.addBoard(name: "Show")
        await m.importTracks([try makeTone(), try makeTone(), try makeTone()])
        let ids = m.boards[0].tracks.map(\.id)
        await m.moveTrack(ids[2], before: ids[0])
        let (m2, _) = try makeModel(store: store)
        await m2.load()
        #expect(m2.boards[0].tracks.map(\.id) == [ids[2], ids[0], ids[1]])
    }

    @Test func moveTrackToEndPersistsOrder() async throws {
        let (m, store) = try makeModel()
        await m.addBoard(name: "Show"); await m.importTracks([try makeTone(), try makeTone(), try makeTone()])
        let ids = m.boards[0].tracks.map(\.id)
        await m.moveTrackToEnd(ids[0])
        #expect(m.boards[0].tracks.map(\.id) == [ids[1], ids[2], ids[0]])
        let (m2, _) = try makeModel(store: store); await m2.load()
        #expect(m2.boards[0].tracks.map(\.id) == [ids[1], ids[2], ids[0]])
    }

    @Test func moveTrackByOffsetPersistsOrder() async throws {
        let (m, store) = try makeModel()
        await m.addBoard(name: "Show"); await m.importTracks([try makeTone(), try makeTone(), try makeTone()])
        let ids = m.boards[0].tracks.map(\.id)
        await m.moveTrack(ids[2], by: -1)
        #expect(m.boards[0].tracks.map(\.id) == [ids[0], ids[2], ids[1]])
        await m.moveTrack(ids[0], by: -1)                       // already first: no-op
        #expect(m.boards[0].tracks.map(\.id) == [ids[0], ids[2], ids[1]])
        let (m2, _) = try makeModel(store: store); await m2.load()
        #expect(m2.boards[0].tracks.map(\.id) == [ids[0], ids[2], ids[1]])
    }

    @Test func moveBoardPersistsOrder() async throws {
        let (m, store) = try makeModel()
        await m.addBoard(name: "A"); await m.addBoard(name: "B")
        await m.moveBoard(m.boards[1].id, before: m.boards[0].id)
        let (m2, _) = try makeModel(store: store)
        await m2.load()
        #expect(m2.boards.map(\.name) == ["B", "A"])
    }

    @Test func missingAudioTapIsNoOp() async throws {
        let (m, store) = try makeModel()
        let t = Track(id: UUID(), name: "x", fileName: "gone.wav", colorHex: "#000000")
        try await store.save(Board(id: UUID(), name: "Show", colorHex: "#000000", tracks: [t]))
        await m.load()
        m.tap(t.id)
        #expect(m.unavailable == [t.id])
        #expect(m.playing.isEmpty)
        #expect(m.engine.activeVoiceCount == 0)
    }

    func makeUD() -> UserDefaults { UserDefaults(suiteName: UUID().uuidString)! }
    func oneTrack(_ m: AppModel) async throws -> Track {
        await m.addBoard(name: "Show"); await m.importTracks([try makeTone()]); return m.boards[0].tracks[0]
    }

    @Test func updateSettingsPersists() async throws {
        let (m, store) = try makeModel()
        var t = try await oneTrack(m)
        t.settings.volume = 0.4; t.settings.loop = true; t.colorHex = "#123456"
        await m.update(t)
        let (m2, _) = try makeModel(store: store); await m2.load()
        #expect(m2.boards[0].tracks[0] == t)
    }

    @Test func defaultsAppliedToNewImports() async throws {
        let ud = makeUD()
        let s = try LocalBoardStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let m = AppModel(store: s, manualRendering: true, userDefaults: ud)
        var d = TrackSettings.default; d.volume = 0.5; d.fadeIn = 1
        m.defaults = d
        let t = try await oneTrack(m)
        #expect(t.settings.volume == 0.5 && t.settings.fadeIn == 1)
        #expect(AppModel(store: s, manualRendering: true, userDefaults: ud).defaults == d)  // persisted
    }

    @Test func trimChangeClampsAndPersists() async throws {
        let (m, store) = try makeModel()
        let t = try await oneTrack(m)   // 1 s tone
        await m.setTrim(t.id, trimIn: 0.2, trimOut: 0.1)   // out before in -> ignored
        #expect(m.boards[0].tracks[0].settings.trimIn == 0.2 && m.boards[0].tracks[0].settings.trimOut == nil)
        await m.setTrim(t.id, trimIn: 5, trimOut: 99)      // beyond the file -> clamped
        let s = m.boards[0].tracks[0].settings
        #expect(s.trimIn < 1 && s.trimIn > 0.9 && s.trimOut == nil)
        let (m2, _) = try makeModel(store: store); await m2.load()
        #expect(m2.boards[0].tracks[0].settings == s)
    }

    @Test func addAndRemoveAutomation() async throws {
        let (m, _) = try makeModel()
        await m.addBoard(name: "Show"); await m.importTracks([try makeTone(), try makeTone()])
        let a = m.boards[0].tracks[0], b = m.boards[0].tracks[1]
        await m.addAutomation(to: a.id, Automation(trigger: .ended, action: .play, target: b.id))
        await m.addAutomation(to: a.id, Automation(trigger: .ended, action: .play, target: a.id))      // self: rejected
        await m.addAutomation(to: a.id, Automation(trigger: .ended, action: .play, target: UUID()))    // unknown: rejected
        #expect(m.boards[0].tracks[0].automations.count == 1)
        await m.removeAutomation(from: a.id, at: 0)
        #expect(m.boards[0].tracks[0].automations.isEmpty)
    }

    @Test func deleteTrackRemovesTileAndReferences() async throws {
        let (m, _) = try makeModel()
        await m.addBoard(name: "Show"); await m.importTracks([try makeTone(), try makeTone()])
        let a = m.boards[0].tracks[0], b = m.boards[0].tracks[1]
        await m.addAutomation(to: a.id, Automation(trigger: .ended, action: .play, target: b.id))
        m.tap(b.id)
        await m.deleteTrack(b.id)
        #expect(m.boards[0].tracks.map(\.id) == [a.id])
        #expect(m.boards[0].tracks[0].automations.isEmpty)
        #expect(m.playing.isEmpty)
    }

    @Test func setImageStoresFileAndName() async throws {
        let (m, store) = try makeModel()
        let t = try await oneTrack(m)
        let img = UIGraphicsImageRenderer(size: CGSize(width: 800, height: 600)).image { c in
            UIColor.red.setFill(); c.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
        }
        await m.setImage(t.id, data: img.pngData()!)
        let name = try #require(m.boards[0].tracks[0].imageFileName)
        #expect(try await store.audioURL(board: m.boards[0].id, fileName: name) != nil)
        await m.setImage(t.id, data: nil)
        #expect(m.boards[0].tracks[0].imageFileName == nil)
    }

    @Test func editAppliesImmediately() async throws {
        let (m, _) = try makeModel()
        let t = try await oneTrack(m)
        m.edit(t.id) { $0.name = "Renamed"; $0.settings.solo = true }
        #expect(m.track(t.id)?.name == "Renamed" && m.track(t.id)?.settings.solo == true)  // synchronous
    }

    @Test func volumeSliderIsHeardWhileTheButtonPlays() async throws {
        let (m, _) = try makeModel()
        let t = try await oneTrack(m)
        m.tap(t.id)
        #expect(abs((m.engine.volume(t.id) ?? 0) - 1) < 0.01)
        m.edit(t.id) { $0.settings.volume = 0.25 }   // what the settings slider does
        #expect(abs((m.engine.volume(t.id) ?? 0) - 0.25) < 0.01)
    }

    @Test func syncNowCopiesBoardToCloud() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (local, cloud) = (base.appendingPathComponent("l"), base.appendingPathComponent("c"))
        let m = AppModel(store: LocalBoardStore(root: local), manualRendering: true, userDefaults: makeUD(),
                         sync: SyncConfig(local: local, cloud: { cloud }))
        await m.addBoard(name: "Show")
        await m.syncNow()
        #expect(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("Show/board.json").path))
        #expect(m.syncStatus.contains("Synced"))
    }

    @Test func syncNowWithoutICloudSaysSo() async throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let m = AppModel(store: LocalBoardStore(root: local), manualRendering: true, userDefaults: makeUD(),
                         sync: SyncConfig(local: local, cloud: { nil }))
        await m.addBoard(name: "Show")
        await m.syncNow()
        #expect(m.syncStatus.contains("not available"))
        #expect(m.boards.count == 1)   // playback/editing unaffected
    }

    @Test func syncReloadsEvenWhilePlaying() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (local, cloud) = (base.appendingPathComponent("l"), base.appendingPathComponent("c"))
        let m = AppModel(store: LocalBoardStore(root: local), manualRendering: true, userDefaults: makeUD(),
                         sync: SyncConfig(local: local, cloud: { cloud }))
        await m.addBoard(name: "Show"); await m.importTracks([try makeTone()])
        var t = m.boards[0].tracks[0]; t.settings.loop = true   // keeps playing for the whole test
        await m.update(t)
        await m.syncNow()
        // another device changes the board colour in iCloud (newer mtime)
        let url = cloud.appendingPathComponent("Show/board.json")
        var b = try JSONDecoder().decode(Board.self, from: Data(contentsOf: url))
        b.colorHex = "#ABCDEF"
        try JSONEncoder().encode(b).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: url.path)
        m.tap(m.boards[0].tracks[0].id)
        #expect(!m.playing.isEmpty)
        await m.syncNow()
        #expect(!m.playing.isEmpty)   // still playing: the reload must happen anyway
        #expect(m.boards[0].colorHex == "#ABCDEF")   // a stale in-memory board must never overwrite synced data
    }
}

@MainActor @Suite struct SharedFileTests {
    @Test func buttonsFromOneFileShareIt() async throws {
        let s = try LocalBoardStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let m = AppModel(store: s, manualRendering: true, userDefaults: UserDefaults(suiteName: UUID().uuidString)!)
        await m.addBoard(name: "Show")
        await m.importTracks([try makeTone(seconds: 4)])
        let src = m.boards[0].tracks[0]
        let ids = await m.addExcerpts(from: src.id, [(name: "A", subtitle: "2 bars", start: 0.5, end: 1.5), (name: "B", subtitle: nil, start: 2, end: 3)])
        let tracks = m.boards[0].tracks
        #expect(tracks.count == 3 && ids.count == 2)
        #expect(tracks.allSatisfy { $0.fileName == src.fileName })       // one audio file, three buttons
        let a = try #require(m.track(ids[0]))
        #expect(a.settings.trimIn == 0.5 && a.settings.trimOut == 1.5 && a.settings.loop)
        #expect(a.subtitle == "2 bars")
        #expect(m.unavailable.isEmpty)
        #expect(m.engine.playRange(a.id) == 0.5...1.5)
    }

    @Test func previewPlaysARangeWithoutChangingTheTrack() async throws {
        let s = try LocalBoardStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let m = AppModel(store: s, manualRendering: true, userDefaults: UserDefaults(suiteName: UUID().uuidString)!)
        await m.addBoard(name: "Show")
        await m.importTracks([try makeTone(seconds: 4)])
        let src = m.boards[0].tracks[0]
        await m.preview(src.id, start: 1, end: 2)
        #expect(m.playing.count == 1 && !m.playing.contains(src.id))
        #expect(m.track(src.id) == src && m.boards[0].tracks.count == 1)
        m.stopPreview()
        #expect(m.playing.isEmpty)
    }
}

@MainActor @Suite struct DisplaySettingsTests {
    func make(_ ud: UserDefaults) throws -> AppModel {
        AppModel(store: try LocalBoardStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                 manualRendering: true, userDefaults: ud)
    }

    @Test func buttonSizeAndTransportStylePersist() throws {
        let ud = UserDefaults(suiteName: UUID().uuidString)!
        let a = try make(ud)
        #expect(a.tileMinWidth == 150 && a.transportStyle == .toolbar)   // defaults
        a.tileMinWidth = 200; a.transportStyle = .floating
        let b = try make(ud)
        #expect(b.tileMinWidth == 200 && b.transportStyle == .floating)
    }

    @Test func buttonSizeStaysWithinUsableBounds() throws {
        let a = try make(UserDefaults(suiteName: UUID().uuidString)!)
        a.tileMinWidth = 10;  #expect(a.tileMinWidth == AppModel.tileWidthRange.lowerBound)
        a.tileMinWidth = 999; #expect(a.tileMinWidth == AppModel.tileWidthRange.upperBound)
    }
}

@MainActor @Suite struct BoardEditingTests {
    private func model() throws -> AppModel {
        let s = try LocalBoardStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        return AppModel(store: s, manualRendering: true, userDefaults: UserDefaults(suiteName: UUID().uuidString)!)
    }

    @Test func emptyBoardNameGetsDefaultTitle() async throws {
        let m = try model()
        await m.addBoard(name: "   ")
        await m.addBoard(name: "")
        #expect(m.boards.map(\.name) == ["Board 1", "Board 2"])
    }

    @Test func updateRenamesRecolorsAndPersists() async throws {
        let m = try model()
        await m.addBoard(name: "Show")
        let id = m.boards[0].id
        await m.updateBoard(id, name: "  Act 1 ", colorHex: "#30A46C")
        #expect(m.boards[0].name == "Act 1" && m.boards[0].colorHex == "#30A46C")
        await m.updateBoard(id, name: "  ", colorHex: "#E5484D")  // blank name keeps the old one
        #expect(m.boards[0].name == "Act 1" && m.boards[0].colorHex == "#E5484D")
        await m.load()
        #expect(m.boards.first?.name == "Act 1")
    }

    @Test func deleteRemovesBoardAndMovesSelection() async throws {
        let m = try model()
        await m.addBoard(name: "A"); await m.addBoard(name: "B")
        let a = m.boards[0].id, b = m.boards[1].id
        #expect(m.activeBoardID == b)
        await m.deleteBoard(b)
        #expect(m.boards.map(\.id) == [a] && m.activeBoardID == a)
        await m.load()
        #expect(m.boards.map(\.name) == ["A"])
    }
}
