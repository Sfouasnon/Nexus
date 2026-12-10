import Foundation

/// Video standard names as the HyperDeck Ethernet Protocol spells them, by model.
///
/// From Blackmagic's HyperDeck Ethernet Protocol manual. Decks use two spellings for
/// UHD (`2160p23.98` and `4Kp23976`); both are listed where the manual lists both,
/// and the deck's own current value is always offered so nothing is lost.
public enum HyperDeckVideoStandard {
    static let hd = [
        "720p50", "720p5994", "720p60",
        "1080i50", "1080i5994", "1080i60",
        "1080p23976", "1080p24", "1080p25", "1080p2997", "1080p30", "1080p50", "1080p5994", "1080p60",
    ]
    static let sd = ["NTSC", "PAL", "NTSCp", "PALp"]
    static let uhd = [
        "2160p23.98", "2160p24", "2160p25", "2160p29.97", "2160p30", "2160p50", "2160p59.94", "2160p60",
        "4Kp23976", "4Kp24", "4Kp25", "4Kp2997", "4Kp30", "4Kp50", "4Kp5994", "4Kp60",
    ]
    static let eightK = [
        "4320p23.98", "4320p24", "4320p25", "4320p29.97", "4320p30", "4320p50", "4320p59.94", "4320p60",
        "8Kp23976", "8Kp24", "8Kp25",
    ]
    static let studio4K = ["4Kp23976", "4Kp24", "4Kp25", "4Kp2997", "4Kp30"]
    static let studio4KPro = ["4Kp50", "4Kp5994", "4Kp60"]

    /// Standards to offer for a model, plus `current` if the deck reports one not listed.
    public static func options(model: String?, current: String? = nil) -> [String] {
        let model = (model ?? "").lowercased()
        var list = hd
        if model.contains("extreme") && model.contains("hdr") {
            list = sd + hd + uhd
            if model.contains("8k") { list += eightK }
        } else if model.contains("studio 4k pro") {
            list = hd + studio4K + studio4KPro
        } else if model.contains("studio") && (model.contains("pro") || model.contains("plus")) {
            list = hd + studio4K
        }
        if let current, !current.isEmpty, !list.contains(current) { list.insert(current, at: 0) }
        return list
    }
}
