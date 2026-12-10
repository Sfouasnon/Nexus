import SwiftUI

/// Review and apply one video standard across every ATEM and HyperDeck tab.
///
/// Defaults to Cancel: a new standard drops the outputs while each device re-syncs.
struct VideoStandardSheet: View {
    @Bindable var switcher: VideoStandardSwitcher
    /// Ticks once a second so the review follows live device state.
    let refreshToken: Int
    let onClose: () -> Void
    @State private var selection: VideoStandard?

    var body: some View {
        let _ = refreshToken
        let devices = switcher.devices()
        let choices = StandardPlan.choices(devices: devices)
        let project = switcher.projectStandard()
        let standard = selection ?? initialStandard(choices: choices, devices: devices, project: project?.standard)
        let plan = StandardPlan.make(standard ?? VideoStandard.common[0], devices: devices, showLive: switcher.showLive)

        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Video Standard", systemImage: "film.stack").font(.title2.bold())
                Spacer()
            }
            switch switcher.phase {
            case .idle:
                review(plan: plan, choices: choices, project: project)
            case .running(let text):
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(text)
                }
                Text("Outputs drop for a few seconds while each device re-syncs. ATEMs can take up to 15 s to confirm.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            case .finished:
                report
            }
        }
        .padding(24)
        .frame(width: 640, height: 520, alignment: .topLeading)
        .preferredColorScheme(.dark)
    }

    // MARK: Review

    @ViewBuilder
    private func review(plan: StandardPlan, choices: [VideoStandard], project: (project: String, standard: VideoStandard)?) -> some View {
        HStack(spacing: 12) {
            Text("Set every ATEM and HyperDeck to").foregroundStyle(.secondary)
            Picker("", selection: Binding(get: { plan.standard }, set: { selection = $0 })) {
                ForEach(choices.contains(plan.standard) ? choices : [plan.standard] + choices, id: \.self) { option in
                    Text(option.name).tag(option)
                }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("video-standard-picker")
        }
        if let project {
            Text(project.standard == plan.standard
                 ? "Project \(project.project) uses \(project.standard.name)."
                 : "Project \(project.project) uses \(project.standard.name), not \(plan.standard.name).")
                .font(.callout)
                .foregroundStyle(project.standard == plan.standard ? Color.secondary : Color.orange)
        }

        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(plan.rows, id: \.device.id) { row in
                    planRow(row, standard: plan.standard)
                    Divider().opacity(0.4)
                }
                if plan.rows.isEmpty {
                    Text("No ATEM or HyperDeck tabs. Add hardware first.").foregroundStyle(.secondary).padding(12)
                }
            }
        }
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))

        if !plan.blockers.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(plan.blockers, id: \.self) { blocker in
                    Label(blocker, systemImage: "hand.raised.fill")
                }
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(.red)
        } else {
            Text("Outputs drop for a few seconds while each device re-syncs. The Videohub is format-agnostic and isn't touched.")
                .font(.callout).foregroundStyle(.secondary)
        }

        HStack {
            Spacer()
            Button("Cancel", action: onClose)
                .keyboardShortcut(.defaultAction)
            Button(plan.changes == 0 ? "Nothing to change" : "Switch \(plan.changes) device\(plan.changes == 1 ? "" : "s") to \(plan.standard.name)",
                   role: .destructive) {
                let standard = plan.standard
                Task { await switcher.apply(standard) }
            }
            .disabled(!plan.canApply)
            .accessibilityIdentifier("video-standard-apply")
        }
    }

    private func planRow(_ row: StandardPlan.Row, standard: VideoStandard) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: row.device.kind == .atem ? HardwareKind.atem.icon : HardwareKind.hyperdeck.icon)
                .foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.device.name).font(.system(size: 13, weight: .semibold))
                if let note = row.note { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                switch row.action {
                case .change:
                    Text("\(row.currentText)  →  \(standard.name)").font(.system(.body, design: .monospaced))
                case .unchanged:
                    Text("\(standard.name), no change").font(.system(.body, design: .monospaced)).foregroundStyle(.secondary)
                case .skip(let why):
                    Text(why).foregroundStyle(.orange)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    // MARK: Report

    private var report: some View {
        VStack(alignment: .leading, spacing: 12) {
            let failed = switcher.results.filter { $0.status == .failed }.count
            if !switcher.blocked.isEmpty {
                Text("Nothing was sent.").font(.headline).foregroundStyle(.red)
                ForEach(switcher.blocked, id: \.self) { Label($0, systemImage: "hand.raised.fill").foregroundStyle(.red) }
            } else {
                Text(failed == 0 ? "Done." : "\(failed) device\(failed == 1 ? "" : "s") didn't confirm.")
                    .font(.headline)
                    .foregroundStyle(failed == 0 ? Color.green : Color.orange)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(switcher.results, id: \.device.id) { result in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: icon(result.status)).foregroundStyle(color(result.status)).frame(width: 18)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(result.device.name).font(.system(size: 13, weight: .semibold))
                                Text(result.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 12).padding(.vertical, 9)
                        Divider().opacity(0.4)
                    }
                }
            }
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))
            HStack {
                Spacer()
                Button("Done") { switcher.reset(); onClose() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private func icon(_ status: StandardResult.Status) -> String {
        switch status {
        case .confirmed: return "checkmark.circle.fill"
        case .unchanged: return "equal.circle"
        case .failed: return "exclamationmark.triangle.fill"
        case .skipped: return "minus.circle"
        }
    }

    private func color(_ status: StandardResult.Status) -> Color {
        switch status {
        case .confirmed: return .green
        case .unchanged, .skipped: return .secondary
        case .failed: return .orange
        }
    }

    private func initialStandard(choices: [VideoStandard], devices: [StandardDevice], project: VideoStandard?) -> VideoStandard? {
        if let project { return project }
        let atemCurrent = devices.first { $0.kind == .atem && $0.online }?.current.flatMap(VideoStandard.init)
        return atemCurrent ?? choices.first
    }
}
