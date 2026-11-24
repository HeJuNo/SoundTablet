import Foundation

struct TrackSettings: Codable, Equatable, Sendable {
    var volume: Float = 1
    var loop = false
    var solo = false
    var fadeIn: Double = 0
    var fadeOut: Double = 0
    var trimIn: Double = 0
    var trimOut: Double? = nil  // nil = end of file
    var normalize = false       // play at the library's reference loudness (set by the library scan)
    var loudnessDB: Double? = nil  // cached gated loudness of this track's file
    var peakDB: Double? = nil      // cached sample peak, so a boost never clips

    static let `default` = TrackSettings()

    init() {}
    /// Tolerant decoding: boards saved before a field existed still load.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        volume = try c.decodeIfPresent(Float.self, forKey: .volume) ?? 1
        loop = try c.decodeIfPresent(Bool.self, forKey: .loop) ?? false
        solo = try c.decodeIfPresent(Bool.self, forKey: .solo) ?? false
        fadeIn = try c.decodeIfPresent(Double.self, forKey: .fadeIn) ?? 0
        fadeOut = try c.decodeIfPresent(Double.self, forKey: .fadeOut) ?? 0
        trimIn = try c.decodeIfPresent(Double.self, forKey: .trimIn) ?? 0
        trimOut = try c.decodeIfPresent(Double.self, forKey: .trimOut)
        normalize = try c.decodeIfPresent(Bool.self, forKey: .normalize) ?? false
        loudnessDB = try c.decodeIfPresent(Double.self, forKey: .loudnessDB)
        peakDB = try c.decodeIfPresent(Double.self, forKey: .peakDB)
    }

    /// Linear gain the library scan applies to this track (1 when it is not normalized).
    func matchedGain(referenceDB: Double?) -> Double {
        guard normalize, let referenceDB, let loudnessDB else { return 1 }
        return Double(normalizationGain(trackDB: loudnessDB, peakDB: peakDB, referenceDB: referenceDB))
    }

    /// Output level 0…1 (1 = full scale), including the matched gain and the user volume.
    func effectiveLevel(referenceDB: Double?) -> Double {
        Double(volume) * matchedGain(referenceDB: referenceDB)
    }

    /// Sets the user volume so the output level becomes `level`; above the match this stores volume > 1.
    /// shortcut: volume is capped at 64 (about +36 dB); the EQ stage caps at +24 dB anyway.
    mutating func setEffectiveLevel(_ level: Double, referenceDB: Double?) {
        let gain = max(matchedGain(referenceDB: referenceDB), 0.0001)
        volume = Float(min(min(max(level, 0), 1) / gain, 64))
    }
}

enum AutomationTrigger: String, Codable, Sendable { case started, stopped, ended }

enum AutomationAction: Codable, Equatable, Sendable {
    case play, stop, setVolume(Float)
}

struct Automation: Codable, Equatable, Sendable {
    var trigger: AutomationTrigger
    var action: AutomationAction
    var target: Track.ID
}

struct Track: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var subtitle: String? = nil  // optional second tile line (smaller, regular weight)
    var fileName: String
    var colorHex: String
    var imageFileName: String? = nil
    var settings: TrackSettings = .default
    var automations: [Automation] = []
    var playedAt: Date? = nil    // first start since the marker was cleared
}

struct Board: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var colorHex: String
    var tracks: [Track] = []  // order = tile order
    var sortIndex = 0         // board order
}
