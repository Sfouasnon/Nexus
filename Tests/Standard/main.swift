import Foundation

// Video standard tests. Run with Tools/test-standard.sh (through Quad).

var failures = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok { print("ok   \(what)") } else { failures += 1; print("FAIL \(what) (line \(line))") }
}
func std(_ s: String) -> VideoStandard { VideoStandard(s)! }

// Parsing: ATEM and HyperDeck spellings meet in one value.
check(VideoStandard("2160p23.98")?.name == "2160p23.98", "ATEM UHD name")
check(VideoStandard("4Kp23976") == std("2160p23.98"), "deck 4Kp23976 is 2160p23.98")
check(VideoStandard("1080p23976") == std("1080p23.98"), "deck 1080p23976")
check(VideoStandard("1080p2997") == std("1080p29.97"), "deck 1080p2997")
check(VideoStandard("1080i5994") == std("1080i59.94"), "deck 1080i5994")
check(VideoStandard("720p5994")?.name == "720p59.94", "deck 720p5994")
check(VideoStandard("8Kp24") == std("4320p24"), "deck 8Kp24")
check(VideoStandard("1080p 59.94") == std("1080p59.94"), "spaces ignored")
check(VideoStandard("1080PsF23.98") == std("1080p23.98"), "PsF counts as progressive")
check(VideoStandard("NTSC") == nil && VideoStandard("PAL 16:950") == nil, "SD has no standard value")
check(VideoStandard("1080p") == nil && VideoStandard("1080p17") == nil && VideoStandard("") == nil, "junk rejected")
check(std("1080p60") < std("2160p23.98") && std("2160p23.98") < std("2160p24"), "sort by lines then rate")
check(std("1080i59.94") < std("1080p23.98"), "interlaced before progressive")

// Spelling for a device: the deck's own list decides what is sent.
let extreme = HyperDeckVideoStandard.options(model: "HyperDeck Extreme 8K HDR", current: "1080p30")
check(std("2160p23.98").spelling(in: extreme) == "2160p23.98", "Extreme 8K: first matching spelling")
check(std("1080p29.97").spelling(in: extreme) == "1080p2997", "Extreme 8K: 1080p2997")
check(std("4320p24").spelling(in: extreme) == "4320p24", "Extreme 8K offers 8K")
check(std("1080p59.94").spelling(in: extreme) == "1080p5994" && std("1080p50").spelling(in: extreme) == "1080p50", "Extreme 8K offers 1080p50 and 1080p59.94")
let mini = HyperDeckVideoStandard.options(model: "HyperDeck Studio HD Mini", current: nil)
check(std("2160p23.98").spelling(in: mini) == nil, "HD Mini has no UHD")

// Plans
let atemModes = ["1080p23.98", "1080p24", "1080p59.94", "2160p23.98", "2160p24", "2160p59.94", "4320p23.98", "NTSC 4:359.94"]
func atem(_ name: String, current: String? = "1080p59.94", online: Bool = true, modes: [String] = atemModes) -> StandardDevice {
    StandardDevice(id: "atem:\(name)", kind: .atem, name: name, online: online, current: current, supported: online ? modes : [])
}
func deck(_ name: String, current: String? = "1080p30", output: String? = "1080p60",
          transport: StandardDevice.Transport = .idle, online: Bool = true) -> StandardDevice {
    StandardDevice(id: "hyperdeck:\(name)", kind: .hyperdeck, name: name, online: online, current: current,
                   supported: extreme, transport: transport, outputFormat: output)
}

var plan = StandardPlan.make(std("2160p23.98"), devices: [atem("ATEM 1"), atem("ATEM 2"), deck("hyprdk1"), deck("hyprdk2")], showLive: false)
check(plan.blockers.isEmpty && plan.canApply, "rig plan can apply")
check(plan.changes == 4, "all four change")
check(plan.rows[2].action == .change(to: "2160p23.98"), "deck gets its spelling")
check(plan.rows[2].note?.contains("Plays out 1080p60 now") == true, "deck note says what plays now: \(plan.rows[2].note ?? "")")
check(plan.rows[0].currentText == "1080p59.94", "current text")

plan = StandardPlan.make(std("2160p23.98"), devices: [atem("ATEM 1"), deck("hyprdk1")], showLive: true)
check(!plan.canApply && plan.blockers.count == 1 && plan.blockers[0].contains("Show Is Live"), "show live blocks")

plan = StandardPlan.make(std("2160p23.98"), devices: [atem("ATEM 1"), deck("hyprdk1", transport: .recording)], showLive: false)
check(!plan.canApply && plan.blockers.contains { $0.contains("hyprdk1 is recording") }, "recording deck blocks")

plan = StandardPlan.make(std("2160p23.98"), devices: [atem("ATEM 1"), deck("hyprdk2", transport: .busy("play"))], showLive: false)
check(!plan.canApply && plan.blockers.contains { $0.contains("hyprdk2 is in play") }, "playing deck blocks")

plan = StandardPlan.make(std("2160p23.98"), devices: [atem("ATEM 1"), deck("hyprdk1", transport: .recording, online: false)], showLive: false)
check(plan.canApply, "offline deck can't block")
check(plan.rows[1].action == .skip("Offline, not changed"), "offline deck skipped")

plan = StandardPlan.make(std("2160p60"), devices: [atem("ATEM 1"), atem("ATEM 2", modes: atemModes + ["2160p60"])], showLive: false)
check(!plan.canApply && plan.blockers == ["ATEM 1 doesn't support 2160p60."], "unsupported ATEM blocks: \(plan.blockers)")

plan = StandardPlan.make(std("2160p23.98"), devices: [atem("ATEM 1", current: "2160p23.98"),
    deck("hyprdk1", current: "2160p23.98", output: "2160p23.98"), deck("hyprdk2", current: "2160p23.98", output: "1080p2997")], showLive: false)
check(plan.rows[0].action == .unchanged && plan.rows[1].action == .unchanged, "matching devices unchanged")
check(plan.rows[2].action == .change(to: "2160p23.98"), "deck whose timeline differs still changes")
check(plan.changes == 1 && plan.canApply, "one change")

plan = StandardPlan.make(std("2160p23.98"), devices: [atem("ATEM 1", current: "2160p23.98")], showLive: false)
check(!plan.canApply && plan.blockers.isEmpty, "nothing to change can't apply")

let miniDeck = StandardDevice(id: "hyperdeck:mini", kind: .hyperdeck, name: "mini", online: true, current: "1080p24",
                              supported: mini, transport: .idle, outputFormat: nil)
plan = StandardPlan.make(std("2160p23.98"), devices: [atem("ATEM 1"), miniDeck], showLive: false)
check(plan.canApply && plan.rows[1].action == .skip("Doesn't offer 2160p23.98, not changed"), "deck without the standard is skipped, not blocking")

// Choices
var choices = StandardPlan.choices(devices: [atem("ATEM 1"), atem("ATEM 2", modes: ["1080p59.94", "2160p23.98"]), deck("hyprdk1")])
check(choices == [std("1080p59.94"), std("2160p23.98")], "choices = what every ATEM supports: \(choices)")
choices = StandardPlan.choices(devices: [atem("ATEM 1", online: false), deck("hyprdk1")])
check(choices.contains(std("4320p24")) && choices.first == std("720p50"), "decks decide when no ATEM is online")
choices = StandardPlan.choices(devices: [])
check(choices == VideoStandard.common, "common list when nothing is connected")

print(failures == 0 ? "all passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
