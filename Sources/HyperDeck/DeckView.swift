import SwiftUI

struct DeckView: View {
    @Bindable var deck: DeckStore
    let onRemove: () -> Void
    let onChange: () -> Void
    /// The tech pressed Connect (true) or Disconnect (false): whether to connect at launch.
    var onConnectChoice: (Bool) -> Void = { _ in }
    @State private var shuttle = 0.0
    @State private var pendingStandard: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if deck.recordSource == .elsewhere {
                banner("Recording started by another controller (REDConductor, Companion or the front panel).",
                       color: .red, icon: "record.circle.fill")
            }
            if deck.remoteEnabled == false {
                banner("Remote control is off on this deck. Commands are refused until it is turned on.",
                       color: .orange, icon: "hand.raised.fill")
            }
            HSplitView {
                VStack(alignment: .leading, spacing: 22) {
                    statusGrid
                    transportBar
                    options
                    standardRow
                    Spacer(minLength: 0)
                    errorLine
                }
                .padding(22)
                .frame(minWidth: 560, maxHeight: .infinity, alignment: .top)
                clipList.frame(minWidth: 300)
            }
        }
        .background(Color(red: 0.035, green: 0.05, blue: 0.07))
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                TextField("Deck name", text: $deck.name)
                    .textFieldStyle(.plain)
                    .font(.title2.bold())
                    .frame(maxWidth: 300)
                    .onSubmit(onChange)
                HStack(spacing: 6) {
                    Circle().fill(deck.connectionColor).frame(width: 8, height: 8)
                    Text(deck.connectionText)
                    if let model = deck.device.model {
                        Text("·")
                        Text(model)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            TextField("HyperDeck IP address", text: $deck.host)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospacedDigit())
                .frame(width: 180)
                .onSubmit { onChange(); deck.connect(); onConnectChoice(true) }
            Button(deck.connection == .offline ? "Connect" : "Disconnect") {
                onChange()
                let connecting = deck.connection == .offline
                connecting ? deck.connect() : deck.disconnect()
                onConnectChoice(connecting)
            }
            .buttonStyle(.borderedProminent)
            .disabled(deck.isDemo)
            Menu {
                Button("Remove \(deck.name)", role: .destructive, action: onRemove)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .frame(width: 28)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
    }

    private func banner(_ text: String, color: Color, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
            Text(text)
            Spacer()
        }
        .font(.callout.weight(.medium))
        .padding(.horizontal, 22).padding(.vertical, 8)
        .background(color.opacity(0.22))
        .foregroundStyle(color)
    }

    // MARK: Status

    private var statusGrid: some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            GridRow {
                tile("STATUS", deck.transport.status.label, color: deck.transport.status.color)
                tile("TIMECODE", deck.transport.displayTimecode, mono: true)
                tile("SPEED", "\(deck.transport.speed)%", mono: true)
            }
            GridRow {
                tile("CLIP", deck.currentClip?.name ?? deck.transport.clipID.map { "ID \($0)" } ?? "—")
                tile("SLOT", slotText)
                tile("RECORD TIME LEFT", deck.activeSlot?.recordingTime.map(Self.hms) ?? "—", mono: true)
            }
            GridRow {
                tile("FORMAT", deck.transport.videoFormat ?? "—", mono: true)
                tile("INPUT", deck.transport.inputVideoFormat ?? "—", mono: true)
                tile("RECORD PREFIX", deck.configuration["record prefix"].flatMap { $0.isEmpty ? nil : $0 } ?? "—")
            }
        }
    }

    private var slotText: String {
        guard let id = deck.transport.slotID else { return "—" }
        let name = deck.slots[id]?.volumeName.flatMap { $0.isEmpty ? nil : $0 }
        return name.map { "\(id) · \($0)" } ?? "\(id)"
    }

    private func tile(_ label: String, _ value: String, mono: Bool = false, color: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.caption2.bold()).foregroundStyle(.secondary)
            Text(value)
                .font(mono ? .system(size: 18, weight: .semibold, design: .monospaced) : .system(size: 15, weight: .semibold))
                .foregroundStyle(color)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .padding(12)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.09)))
    }

    // MARK: Transport

    private var transportBar: some View {
        HStack(spacing: 10) {
            Button { deck.previousClip() } label: { Image(systemName: "backward.end.fill") }
                .help("Previous clip")
            Button { deck.jog(frames: -1) } label: { Text("−1f").monospacedDigit() }
                .help("Back one frame")
            Button { deck.stop() } label: { Label("Stop", systemImage: "stop.fill") }
            Button { deck.play() } label: { Label("Play", systemImage: "play.fill") }
                .buttonStyle(.borderedProminent).tint(.green)
            Button { deck.record() } label: { Label("Record", systemImage: "record.circle") }
                .buttonStyle(.borderedProminent).tint(.red)
                .disabled(deck.recordLocked)
                .help(deck.recordLocked ? "Record is locked for this deck" : "Start recording")
            Button { deck.jog(frames: 1) } label: { Text("+1f").monospacedDigit() }
                .help("Forward one frame")
            Button { deck.nextClip() } label: { Image(systemName: "forward.end.fill") }
                .help("Next clip")
        }
        .controlSize(.large)
        .disabled(deck.connection != .connected)
    }

    private var options: some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("SHUTTLE \(Int(shuttle))%").font(.caption2.bold()).foregroundStyle(.secondary)
                Slider(value: $shuttle, in: -400...400, step: 25, onEditingChanged: { editing in
                    if !editing { deck.shuttle(speed: Int(shuttle)) }
                })
                .frame(width: 220)
            }
            Toggle("Loop on Play", isOn: $deck.loopOnPlay)
                .help("Play loops the clip or timeline. The deck's loop setting travels with the Play command.")
            Toggle("Lock Record", isOn: Binding(get: { deck.recordLocked }, set: { deck.recordLocked = $0; onChange() }))
                .help("Optional. Off by default so this app can record alongside REDConductor.")
        }
        .toggleStyle(.checkbox)
        .disabled(deck.connection != .connected)
    }

    private var standardRow: some View {
        HStack(spacing: 10) {
            Text("VIDEO STANDARD").font(.caption2.bold()).foregroundStyle(.secondary)
            Menu(deck.defaultStandard ?? "—") {
                ForEach(HyperDeckVideoStandard.options(model: deck.device.model, current: deck.defaultStandard),
                        id: \.self) { format in
                    Button(format) { pendingStandard = format }
                        .disabled(format == deck.defaultStandard)
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(!deck.canChangeStandard)
            .help(deck.canChangeStandard
                  ? "The deck's base standard. Changing it reloads the timeline with that standard's clips."
                  : "Stop the deck to change its video standard.")
            if let playing = deck.transport.videoFormat, playing != deck.defaultStandard {
                Text("timeline is \(playing)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .confirmationDialog(
            "Set \(deck.name) to \(pendingStandard ?? "")?",
            isPresented: Binding(get: { pendingStandard != nil }, set: { if !$0 { pendingStandard = nil } })
        ) {
            Button("Set \(pendingStandard ?? "")") {
                if let format = pendingStandard { Task { await deck.setVideoStandard(format) } }
                pendingStandard = nil
            }
            Button("Cancel", role: .cancel) { pendingStandard = nil }
        } message: {
            Text("The deck reloads its timeline with \(pendingStandard ?? "") clips. Recording still follows the input signal.")
        }
    }

    @ViewBuilder private var errorLine: some View {
        if let error = deck.lastError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .lineLimit(2)
        }
    }

    // MARK: Clips

    private var clipList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("CLIPS").font(.caption.bold()).foregroundStyle(.secondary)
                Text("\(deck.clips.count)").font(.caption).foregroundStyle(.tertiary)
                Spacer()
                Button { deck.refreshClips() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Reload the clip list")
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            List(deck.clips, id: \.id) { clip in
                Button {
                    deck.cue(clipID: clip.id)
                } label: {
                    HStack {
                        Text("\(clip.id)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 24, alignment: .trailing)
                        Text(clip.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(clip.duration ?? "").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(clip.id == deck.transport.clipID ? Color.accentColor.opacity(0.25) : Color.clear)
                .help("Cue \(clip.name)")
            }
            .scrollContentBackground(.hidden)
        }
        .background(Color.white.opacity(0.03))
    }

    static func hms(_ seconds: Int) -> String {
        String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
    }
}

extension HyperDeckTransportStatus {
    var label: String {
        switch self {
        case .preview: return "PREVIEW"
        case .stopped: return "STOPPED"
        case .play: return "PLAY"
        case .forward: return "FORWARD"
        case .rewind: return "REWIND"
        case .jog: return "JOG"
        case .shuttle: return "SHUTTLE"
        case .record: return "RECORD"
        case .unknown(let raw): return raw.isEmpty ? "—" : raw.uppercased()
        }
    }

    var color: Color {
        switch self {
        case .record: return .red
        case .play, .forward, .shuttle, .jog: return .green
        default: return .primary
        }
    }
}

extension DeckStore {
    var connectionColor: Color {
        switch connection {
        case .connected: return .green
        case .connecting: return .orange
        case .refused: return .red
        case .offline: return host.isEmpty ? .gray : .red
        }
    }

    var connectionText: String {
        if isDemo { return "Demo" }
        switch connection {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .refused: return "Refused: deck is full"
        case .offline: return host.isEmpty ? "Not configured" : "Offline"
        }
    }
}
