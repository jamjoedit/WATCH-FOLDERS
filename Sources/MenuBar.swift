// The menu bar drop-down: every workflow with start / pause / stop, its drives, mounted drives,
// recent activity and quick actions.
import SwiftUI
import AppKit

struct MenuBarPanel: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            UpdateBanner(outer: EdgeInsets(top: 0, leading: 14, bottom: 14, trailing: 14))
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    workflowsSection
                    drivesSection
                    activitySection
                }
                .padding(14)
            }
            .frame(maxHeight: 560)
            Divider()
            footer
        }
        .frame(width: 380)
        .onAppear {
            model.refreshVolumes()
            Updater.shared.checkIfStale()
        }
    }

    private func openMainWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: Header

    private var header: some View {
        let running = model.running.count
        let paused = model.paused.count
        let active = running - paused
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "folder.fill.badge.gearshape").foregroundStyle(Color.accentColor)
                Text("Watch Folders").font(.headline)
                Spacer()
                Text(summary(active: active, paused: paused))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                Button { model.startAll() } label: { Label("Start All", systemImage: "play.fill") }
                    .disabled(active == model.workflows.count)
                Button { model.pauseAll() } label: { Label("Pause All", systemImage: "pause.fill") }
                    .disabled(active == 0)
                Button { model.stopAll() } label: { Label("Stop All", systemImage: "stop.fill") }
                    .disabled(running == 0)
                Spacer()
                Button { model.scanAll() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Check every running watch folder now")
                    .disabled(active == 0)
            }
            .controlSize(.small)
        }
        .padding(14)
    }

    private func summary(active: Int, paused: Int) -> String {
        var parts: [String] = []
        if active > 0 { parts.append("\(active) running") }
        if paused > 0 { parts.append("\(paused) paused") }
        return parts.isEmpty ? "Nothing running" : parts.joined(separator: " · ")
    }

    // MARK: Workflows

    private var workflowsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Workflows")
            if model.workflows.isEmpty {
                Text("No workflows yet").foregroundStyle(.secondary).font(.callout)
            }
            ForEach(model.workflows) { wf in
                MenuWorkflowCard(workflow: wf) {
                    model.selection = wf.id
                    openMainWindow()
                } review: {
                    model.selection = wf.id
                    model.conflictSheetFor = wf.id
                    openMainWindow()
                }
            }
        }
    }

    // MARK: Drives

    private var drivesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Drives")
            ForEach(model.volumes) { vol in
                let uses = model.assignments(onVolumeNamed: vol.name, path: vol.path)
                if !vol.isRoot || !uses.isEmpty {
                    DriveCard(name: vol.name, volume: vol, uses: uses) { model.eject(vol) }
                }
            }
            ForEach(model.missingDrives, id: \.self) { name in
                DriveCard(name: name, volume: nil, uses: model.assignments(onVolumeNamed: name, path: nil), eject: nil)
            }
            if model.volumes.allSatisfy(\.isRoot) && model.missingDrives.isEmpty {
                Text("No external drives connected").foregroundStyle(.secondary).font(.callout)
            }
        }
    }

    // MARK: Activity

    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private var activitySection: some View {
        let recent = Array(model.log.suffix(5).reversed())
        return VStack(alignment: .leading, spacing: 6) {
            SectionTitle("Recent Activity")
            if recent.isEmpty {
                Text("Nothing yet").foregroundStyle(.secondary).font(.callout)
            }
            ForEach(recent) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: entry.level.symbol).foregroundStyle(entry.level.color).font(.caption)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.message).font(.caption).lineLimit(2)
                        Text("\(Self.time.string(from: entry.date)) · \(entry.workflowName)")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Open at Login", isOn: Binding(get: { model.opensAtLogin }, set: { model.setOpensAtLogin($0) }))
                .toggleStyle(.checkbox)
                .font(.callout)
            HStack {
                Button("Open Watch Folders") { openMainWindow() }
                Button("Log File") { model.revealLogFile() }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .controlSize(.small)
        }
        .padding(14)
    }
}

// MARK: - Pieces

struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .tracking(0.6)
    }
}

struct MenuWorkflowCard: View {
    @EnvironmentObject var model: AppModel
    let workflow: Workflow
    let open: () -> Void
    let review: () -> Void

    var body: some View {
        let id = workflow.id
        let isRunning = model.running.contains(id)
        let isPaused = model.paused.contains(id)
        let snap = model.snapshots[id]
        let conflicts = model.conflicts(id).count

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(isPaused ? Color.yellow : isRunning ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 8, height: 8)
                Button(action: open) {
                    Text(workflow.name).fontWeight(.semibold).lineLimit(1)
                }
                .buttonStyle(.plain)
                .help("Open in Watch Folders")
                Spacer()
                if isRunning && !isPaused {
                    IconButton("pause.fill", "Pause") { model.pause(id) }
                } else {
                    IconButton("play.fill", isPaused ? "Resume" : "Start") { model.play(id) }
                }
                IconButton("stop.fill", "Stop") { model.stop(id) }
                    .disabled(!isRunning)
            }
            Text(model.status(id))
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)

            VStack(alignment: .leading, spacing: 3) {
                if !workflow.watchFolder.isEmpty {
                    DriveLine(role: "Watch", name: model.driveName(for: workflow.watchFolder),
                              connected: snap?.watchConnected ?? (model.volume(for: workflow.watchFolder) != nil
                                                                 && Paths.isDirectory(workflow.watchFolder)),
                              waiting: nil, folder: workflow.watchFolder)
                }
                ForEach(workflow.destinations, id: \.self) { dest in
                    let live = snap?.destinations[dest]
                    DriveLine(role: "To", name: model.driveName(for: dest),
                              connected: live?.connected ?? Paths.isDirectory(dest),
                              waiting: isRunning ? live?.waiting : nil, folder: dest)
                }
            }

            if conflicts > 0 {
                Button(action: review) {
                    Label("\(conflicts) file\(conflicts == 1 ? "" : "s") need a decision", systemImage: "exclamationmark.triangle.fill")
                }
                .controlSize(.small)
                .tint(.orange)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
    }
}

struct DriveLine: View {
    let role: String
    let name: String
    let connected: Bool
    let waiting: Int?
    let folder: String

    var body: some View {
        HStack(spacing: 6) {
            Text(role)
                .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                .frame(width: 34, alignment: .leading)
            Image(systemName: connected ? "externaldrive.fill" : "externaldrive.badge.xmark")
                .font(.caption)
                .foregroundStyle(connected ? Color.accentColor : Color.orange)
            Text(name).font(.caption).lineLimit(1)
            Spacer()
            if !connected {
                Text("Not connected").font(.caption2).foregroundStyle(.orange)
            } else if let waiting {
                if waiting > 0 {
                    Text("\(waiting) waiting").font(.caption2).foregroundStyle(.secondary)
                } else {
                    Image(systemName: "checkmark").font(.caption2).foregroundStyle(.green)
                }
            }
        }
        .help(folder)
    }
}

struct DriveCard: View {
    @EnvironmentObject var model: AppModel
    let name: String
    let volume: Volume?
    let uses: [DriveAssignment]
    let eject: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: volume == nil ? "externaldrive.badge.xmark"
                      : volume!.isRoot ? "internaldrive.fill" : "externaldrive.fill")
                    .foregroundStyle(volume == nil ? Color.secondary : Color.accentColor)
                Text(name).fontWeight(.medium).lineLimit(1)
                Spacer()
                if let volume {
                    Text("\(ByteCountFormatter.string(fromByteCount: volume.free, countStyle: .file)) free")
                        .font(.caption).foregroundStyle(.secondary)
                    if volume.canEject, let eject {
                        IconButton("eject.fill", "Eject \(name)", action: eject)
                    }
                } else {
                    Text("Not connected").font(.caption).foregroundStyle(.orange)
                }
            }
            if let volume, volume.total > 0 {
                let used = 1 - Double(volume.free) / Double(volume.total)
                ProgressView(value: min(max(used, 0), 1))
                    .tint(used > 0.9 ? .red : used > 0.75 ? .orange : .accentColor)
                    .controlSize(.small)
            }
            if uses.isEmpty {
                Text("Not used by any workflow").font(.caption2).foregroundStyle(.secondary)
            } else {
                ForEach(uses) { use in
                    HStack(spacing: 4) {
                        Circle()
                            .fill(model.paused.contains(use.workflowID) ? Color.yellow
                                  : model.running.contains(use.workflowID) ? Color.green : Color.secondary.opacity(0.4))
                            .frame(width: 6, height: 6)
                        Text(use.isWatch ? "Watch folder for" : "Destination for")
                            .foregroundStyle(.secondary)
                        Text(use.workflowName).lineLimit(1)
                    }
                    .font(.caption2)
                    .help(use.folder)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    init(_ symbol: String, _ help: String, action: @escaping () -> Void) {
        self.symbol = symbol
        self.help = help
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 22, height: 20)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help(help)
    }
}
