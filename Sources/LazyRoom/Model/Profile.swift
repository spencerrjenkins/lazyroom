import Foundation

enum HatStyle: String, Codable, CaseIterable, Identifiable {
    case none, cap, beanie, topHat, party, crown, headphones
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "None"
        case .cap: return "Cap"
        case .beanie: return "Beanie"
        case .topHat: return "Top hat"
        case .party: return "Party hat"
        case .crown: return "Crown"
        case .headphones: return "Headphones"
        }
    }
}

enum FaceStyle: String, Codable, CaseIterable, Identifiable {
    case dots, wide, sleepy, visor
    var id: String { rawValue }
    var label: String {
        switch self {
        case .dots: return "Dots"
        case .wide: return "Wide eyes"
        case .sleepy: return "Sleepy"
        case .visor: return "Visor"
        }
    }
}

struct AvatarProfile: Codable, Equatable {
    var name: String
    var bodyColor: RGB
    var headColor: RGB
    var hatColor: RGB
    var hat: HatStyle
    var face: FaceStyle
    var statusEmoji: String
    var statusText: String
    var cat: CatProfile? = nil   // a companion that follows you around

    static let palette: [UInt32] = [0xE2574C, 0x4C8DE2, 0x52B865, 0xE2A93B, 0x9B5DE5, 0x2EC4B6, 0xF15BB5, 0x6C757D]
    static let skin: [UInt32] = [0xF5D3B5, 0xE0AC85, 0xC68B59, 0x8D5524, 0x5C3A21, 0xFFE0BD]
    static let statusChoices = ["💻", "🎮", "📺", "📚", "🎧", "🍕", "😴", "🏃", "🛁", "💤"]

    static func random() -> AvatarProfile {
        let name = Host.current().localizedName?
            .replacingOccurrences(of: "’s MacBook Air", with: "")
            .replacingOccurrences(of: "’s MacBook Pro", with: "")
            .replacingOccurrences(of: "'s MacBook Air", with: "")
            .replacingOccurrences(of: "'s MacBook Pro", with: "")
            .limited(20) ?? "Housemate"
        return AvatarProfile(
            name: name.isEmpty ? "Housemate" : name,
            bodyColor: RGB(hex: palette.randomElement()!),
            headColor: RGB(hex: skin.randomElement()!),
            hatColor: RGB(hex: palette.randomElement()!),
            hat: HatStyle.allCases.randomElement()!,
            face: .dots,
            statusEmoji: "💻",
            statusText: "around"
        )
    }

    func sanitized() -> AvatarProfile {
        var p = self
        p.name = name.limited(20)
        if p.name.isEmpty { p.name = "Housemate" }
        p.statusEmoji = statusEmoji.limited(2)
        p.statusText = statusText.limited(32)
        p.bodyColor = bodyColor.sanitized()
        p.headColor = headColor.sanitized()
        p.hatColor = hatColor.sanitized()
        p.cat = cat?.sanitized()
        return p
    }

    private static let key = "lazyroom.profile"

    static func load() -> AvatarProfile {
        if let d = UserDefaults.standard.data(forKey: key),
           let p = try? JSONDecoder().decode(AvatarProfile.self, from: d) {
            return p
        }
        return random()
    }

    func save() {
        if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: Self.key) }
    }
}

struct PeerInfo: Codable, Equatable, Identifiable {
    var id: UInt32
    var profile: AvatarProfile
    var roomID: UInt32
    var pose: Pose
    var bot: Bool? = nil     // a CPU player in a laser tag match, run by the host

    var isBot: Bool { bot == true }
}
