// Watch Folders UI: a list of workflows on the left, the selected one's settings and activity on the right.
import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ServiceManagement

@main
struct WatchFoldersApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        Window("Watch Folders", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 980, minHeight: 600)
        }
        .defaultSize(width: 1200, height: 760)

        MenuBarExtra {
            MenuBarPanel().environmentObject(model)
        } label: {
            Image(systemName: model.menuBarSymbol)
        }
        .menuBarExtraStyle(.window)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { model.checkForUpdatesNow() }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Workflow") { model.addWorkflow() }.keyboardShortcut("n")
                Button("Duplicate Workflow") { model.duplicateSelected() }.keyboardShortcut("d")
                Divider()
                Button("Import Workflows…") { model.importWorkflows() }.keyboardShortcut("i", modifiers: [.command, .shift])
                Button("Export All Workflows…") { model.exportWorkflows() }.keyboardShortcut("e", modifiers: [.command, .shift])
            }
            CommandMenu("Workflows") {
                Button("Start All") { model.startAll() }.keyboardShortcut("r", modifiers: [.command, .shift])
                Button("Pause All") { model.pauseAll() }.keyboardShortcut("p", modifiers: [.command, .shift])
                Button("Stop All") { model.stopAll() }.keyboardShortcut(".", modifiers: [.command, .shift])
                Divider()
                Button("Show Log File") { model.revealLogFile() }
                Button("Show or Hide Activity") {
                    UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: "showActivity"), forKey: "showActivity")
                }
                .keyboardShortcut("a", modifiers: [.command, .option])
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    // Keep copying with the window closed; click the Dock icon to bring it back.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Installing an update: the user already agreed, and running workflows start again after relaunch.
        if MainActor.assumeIsolated({ Updater.shared.relaunching }) { return .terminateNow }
        let running = MainActor.assumeIsolated { AppModel.shared.running.count }
        guard running > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "\(running) workflow\(running == 1 ? " is" : "s are") still watching"
        alert.informativeText = "Quitting stops them. New files won't be copied until you open Watch Folders again."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}

// MARK: - Model

struct Volume: Identifiable, Equatable {
    var id: String { path }
    let path: String
    let name: String
    let total: Int64
    let free: Int64
    let isRoot: Bool
    let canEject: Bool
}

struct DriveAssignment: Identifiable {
    var id: String { workflowID.uuidString + folder + (isWatch ? "w" : "d") }
    let workflowID: UUID
    let workflowName: String
    let isWatch: Bool
    let folder: String
}

struct LogEntry: Identifiable {
    let id = UUID()
    let date = Date()
    let workflowID: UUID
    let workflowName: String
    let level: LogLevel
    let message: String
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var workflows: [Workflow] = [] { didSet { save() } }
    @Published var selection: UUID?
    @Published private(set) var running: Set<UUID> = []
    @Published private(set) var snapshots: [UUID: EngineSnapshot] = [:]
    /// Copy progress for workflows that are copying right now.
    @Published private(set) var progress: [UUID: CopyProgress] = [:]
    @Published var conflictSheetFor: UUID?
    @Published private(set) var paused: Set<UUID> = []
    @Published private(set) var volumes: [Volume] = []
    @Published private(set) var log: [LogEntry] = []
    @Published var alertMessage: String?

    fileprivate var engines: [UUID: WatchEngine] = [:]
    private var activity: NSObjectProtocol?
    private let supportURL: URL
    private let logURL: URL
    private var loaded = false
    private var mountObservers: [NSObjectProtocol] = []
    private var volumeTimer: Timer?

    private init() {
        let fm = FileManager.default
        supportURL = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Watch Folders", isDirectory: true)
        logURL = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Watch Folders/activity.log")
        try? fm.createDirectory(at: supportURL.appendingPathComponent("State"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        if let data = try? Data(contentsOf: workflowsURL),
           let saved = try? JSONDecoder().decode([Workflow].self, from: data) {
            workflows = saved
        }
        loaded = true
        if workflows.isEmpty { addWorkflow() }
        selection = workflows.first?.id
        for wf in workflows where wf.autoStart { start(wf.id) }
        restoreAfterUpdate()

        // A drive was plugged in: check straight away instead of waiting for the next interval.
        let center = NSWorkspace.shared.notificationCenter
        mountObservers.append(center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                AppModel.shared.refreshVolumes()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                AppModel.shared.engines.values.forEach { $0.scanNow() }
            }
        })
        mountObservers.append(center.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in AppModel.shared.refreshVolumes() }
        })
        refreshVolumes()
        // Free space changes as files copy.
        volumeTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            Task { @MainActor in AppModel.shared.refreshVolumes() }
        }
        Updater.shared.start()
    }

    // MARK: Updates

    /// Asks before installing if workflows are running: they stop while the app relaunches,
    /// then start again (paused ones stay paused).
    func installUpdate() {
        let updater = Updater.shared
        guard let version = updater.available?.version else { return }
        if !running.isEmpty && updater.canInstall {
            let copying = running.contains { snapshots[$0]?.status.hasPrefix("Copying") ?? false }
            let alert = NSAlert()
            alert.messageText = "Install Watch Folders \(version) and relaunch?"
            alert.informativeText = "Running workflows stop for a few seconds while Watch Folders relaunches, then start again on their own."
                + (copying ? " A copy in progress is started again from the beginning of that file." : "")
            alert.addButton(withTitle: "Install and Relaunch")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        updater.install { [weak self] in self?.rememberForRelaunch() }
    }

    func checkForUpdatesNow() {
        Task {
            let reached = await Updater.shared.check()
            if let release = Updater.shared.available {
                alertMessage = "Watch Folders \(release.version) is available (you have \(Updater.current)). Use Install and Relaunch in the main window or the menu bar."
            } else {
                alertMessage = reached
                    ? "Watch Folders \(Updater.current) is the latest version."
                    : "Couldn't check for updates. Check your internet connection and try again."
            }
        }
    }

    private func rememberForRelaunch() {
        let defaults = UserDefaults.standard
        defaults.set(running.map(\.uuidString), forKey: "resumeAfterUpdate")
        defaults.set(paused.map(\.uuidString), forKey: "pausedAfterUpdate")
    }

    private func restoreAfterUpdate() {
        let defaults = UserDefaults.standard
        let resume = (defaults.stringArray(forKey: "resumeAfterUpdate") ?? []).compactMap(UUID.init(uuidString:))
        let pause = Set((defaults.stringArray(forKey: "pausedAfterUpdate") ?? []).compactMap(UUID.init(uuidString:)))
        defaults.removeObject(forKey: "resumeAfterUpdate")
        defaults.removeObject(forKey: "pausedAfterUpdate")
        for id in resume {
            start(id)
            if pause.contains(id) { self.pause(id) }
        }
        if !resume.isEmpty, let any = resume.first {
            record(any, .info, "Updated to Watch Folders \(Updater.current). Workflows that were running have started again.")
        }
    }

    private var workflowsURL: URL { supportURL.appendingPathComponent("workflows.json") }
    private func stateURL(_ id: UUID) -> URL { supportURL.appendingPathComponent("State/\(id.uuidString).json") }

    private func save() {
        guard loaded else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(workflows) { try? data.write(to: workflowsURL, options: .atomic) }
    }

    func index(of id: UUID?) -> Int? { workflows.firstIndex { $0.id == id } }

    func status(_ id: UUID) -> String {
        if paused.contains(id) { return "Paused" }
        return running.contains(id) ? (snapshots[id]?.status ?? "Starting…") : "Stopped"
    }

    // MARK: Editing

    func addWorkflow() {
        var wf = Workflow()
        wf.name = uniqueName("New Workflow")
        workflows.append(wf)
        selection = wf.id
    }

    func duplicateSelected() {
        guard let i = index(of: selection) else { return }
        var copy = workflows[i]
        copy.id = UUID()
        copy.name = uniqueName(copy.name + " copy")
        copy.autoStart = false
        workflows.insert(copy, at: i + 1)
        selection = copy.id
    }

    func delete(_ id: UUID) {
        guard let i = index(of: id) else { return }
        let alert = NSAlert()
        alert.messageText = "Delete “\(workflows[i].name)”?"
        alert.informativeText = "This removes the workflow only. No files are deleted."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        stop(id)
        try? FileManager.default.removeItem(at: stateURL(id))
        workflows.remove(at: i)
        if selection == id { selection = workflows.first?.id }
    }

    private func uniqueName(_ base: String) -> String {
        let names = Set(workflows.map(\.name))
        if !names.contains(base) { return base }
        var n = 2
        while names.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    // MARK: Running

    func start(_ id: UUID) {
        guard let wf = workflows.first(where: { $0.id == id }), !running.contains(id) else { return }
        let problems = wf.problems()
        if !problems.isEmpty {
            alertMessage = "“\(wf.name)” can't start:\n\n" + problems.joined(separator: "\n")
            return
        }
        let engine = WatchEngine(workflow: wf, stateURL: stateURL(id))
        engine.onEvent = { [weak self] level, message in
            Task { @MainActor in self?.record(id, level, message) }
        }
        engine.onSnapshot = { [weak self] snap in
            Task { @MainActor in
                guard let self, self.running.contains(id) else { return }
                let hadConflicts = !(self.snapshots[id]?.conflicts.isEmpty ?? true)
                self.snapshots[id] = snap
                if snap.conflicts.isEmpty, self.conflictSheetFor == id { self.conflictSheetFor = nil }
                if !hadConflicts && !snap.conflicts.isEmpty { self.askAboutConflicts(id) }
            }
        }
        // Main queue rather than a Task, so updates arrive in the order they were sent.
        engine.onProgress = { p in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let model = AppModel.shared
                    guard model.running.contains(id) else { return }
                    if model.progress[id] != p { model.progress[id] = p }
                }
            }
        }
        engines[id] = engine
        running.insert(id)
        engine.start()
        updateActivity()
    }

    func stop(_ id: UUID) {
        guard let engine = engines.removeValue(forKey: id) else { return }
        engine.stop()
        running.remove(id)
        paused.remove(id)
        snapshots[id] = nil
        progress[id] = nil
        if conflictSheetFor == id { conflictSheetFor = nil }
        record(id, .info, "Stopped.")
        updateActivity()
    }

    func toggle(_ id: UUID) { running.contains(id) ? stop(id) : start(id) }

    func pause(_ id: UUID) {
        guard let engine = engines[id], !paused.contains(id) else { return }
        engine.pause()
        paused.insert(id)
        record(id, .info, "Paused. Nothing is checked or copied until you resume.")
    }

    func resume(_ id: UUID) {
        guard let engine = engines[id], paused.contains(id) else { return }
        paused.remove(id)
        engine.resume()
        record(id, .info, "Resumed.")
    }

    /// Play button: starts a stopped workflow or resumes a paused one.
    func play(_ id: UUID) { paused.contains(id) ? resume(id) : start(id) }
    func isActive(_ id: UUID) -> Bool { running.contains(id) && !paused.contains(id) }

    func pauseAll() { Array(running).forEach { pause($0) } }
    func resumeAll() { Array(paused).forEach { resume($0) } }
    func scanAll() { engines.values.forEach { $0.scanNow() } }

    func startAll() {
        resumeAll()
        workflows.forEach { start($0.id) }
    }
    func stopAll() { Array(running).forEach { stop($0) } }
    func scanNow(_ id: UUID) { engines[id]?.scanNow() }
    func resync(_ id: UUID) { engines[id]?.resync() }

    // MARK: Drives

    var menuBarSymbol: String {
        if snapshots.values.contains(where: { !$0.conflicts.isEmpty }) { return "exclamationmark.triangle.fill" }
        if running.isEmpty { return "folder" }
        if running.isSubset(of: paused) { return "pause.circle" }
        return "folder.fill.badge.gearshape"
    }

    func refreshVolumes() {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
                                      .volumeAvailableCapacityKey, .volumeIsRootFileSystemKey, .volumeIsEjectableKey,
                                      .volumeIsRemovableKey, .volumeIsInternalKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        let found: [Volume] = urls.compactMap { url in
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            let isRoot = v.volumeIsRootFileSystem ?? (url.path == "/")
            let free = v.volumeAvailableCapacityForImportantUsage ?? Int64(v.volumeAvailableCapacity ?? 0)
            return Volume(path: url.path, name: v.volumeName ?? url.lastPathComponent,
                          total: Int64(v.volumeTotalCapacity ?? 0), free: free, isRoot: isRoot,
                          canEject: !isRoot && ((v.volumeIsEjectable ?? false) || (v.volumeIsRemovable ?? false) || !(v.volumeIsInternal ?? true)))
        }
        .sorted { ($0.isRoot ? 0 : 1, $0.name.lowercased()) < ($1.isRoot ? 0 : 1, $1.name.lowercased()) }
        if found != volumes { volumes = found }
    }

    /// The mounted drive a path lives on, or nil if its drive isn't connected.
    func volume(for path: String) -> Volume? {
        let match = volumes.filter { Paths.isSameOrInside(path, $0.path) }.max { $0.path.count < $1.path.count }
        // "/Volumes/Shuttle/…" with Shuttle unplugged would otherwise look like it's on the boot drive.
        if let match, match.isRoot, path.hasPrefix("/Volumes/") { return nil }
        return match
    }

    /// Drive name for a path that may not be connected: "/Volumes/Shuttle/Day 1" → "Shuttle".
    func driveName(for path: String) -> String {
        if let v = volume(for: path) { return v.name }
        let parts = path.split(separator: "/")
        if parts.count >= 2, parts[0] == "Volumes" { return String(parts[1]) }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    func assignments(onVolumeNamed name: String, path: String?) -> [DriveAssignment] {
        var result: [DriveAssignment] = []
        for wf in workflows {
            let paths = [(wf.watchFolder, true)] + wf.destinations.map { ($0, false) }
            for (p, isWatch) in paths where !p.isEmpty {
                let onIt: Bool
                if let path { onIt = volume(for: p)?.path == path } else { onIt = volume(for: p) == nil && driveName(for: p) == name }
                if onIt { result.append(DriveAssignment(workflowID: wf.id, workflowName: wf.name, isWatch: isWatch, folder: p)) }
            }
        }
        return result
    }

    /// Drives that workflows use but that aren't plugged in right now.
    var missingDrives: [String] {
        let all = workflows.flatMap { [$0.watchFolder] + $0.destinations }.filter { $0.hasPrefix("/Volumes/") }
        return Array(Set(all.filter { volume(for: $0) == nil }.map(driveName(for:)))).sorted()
    }

    func eject(_ volume: Volume) {
        let users = assignments(onVolumeNamed: volume.name, path: volume.path)
        let copying = Set(users.map(\.workflowID)).filter { isActive($0) && (snapshots[$0]?.status.hasPrefix("Copying") ?? false) }
        if !copying.isEmpty {
            let names = workflows.filter { copying.contains($0.id) }.map(\.name).joined(separator: ", ")
            let alert = NSAlert()
            alert.messageText = "\(volume.name) is being copied to right now"
            alert.informativeText = "\(names) is copying. Pause it first, or eject anyway and the copy will be retried when the drive is back."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Eject Anyway")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        let url = URL(fileURLWithPath: volume.path)
        Task.detached {
            do {
                try NSWorkspace.shared.unmountAndEjectDevice(at: url)
            } catch {
                await MainActor.run {
                    AppModel.shared.alertMessage = "Couldn't eject \(volume.name): \(error.localizedDescription)"
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
        }
    }

    // MARK: Open at login

    var opensAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    func setOpensAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            alertMessage = "Couldn't change Open at Login: \(error.localizedDescription)"
        }
        objectWillChange.send()
    }

    // MARK: Conflicts

    func conflicts(_ id: UUID) -> [Conflict] { snapshots[id]?.conflicts ?? [] }

    private func askAboutConflicts(_ id: UUID) {
        NSApp.requestUserAttention(.informationalRequest)
        guard conflictSheetFor == nil else { return }
        selection = id
        conflictSheetFor = id
    }

    func resolve(_ id: UUID, _ conflictIDs: [String], with action: ConflictAction, always: Bool = false) {
        guard let engine = engines[id] else { return }
        if always, let i = index(of: id), let policy = ConflictPolicy(rawValue: action.rawValue) {
            workflows[i].onConflict = policy
            engine.setPolicy(policy)
            record(id, .info, "From now on, files that already exist will be: \(action.title.lowercased()).")
        }
        engine.resolve(conflictIDs, with: action)
    }

    /// Stops macOS from napping the app while watching, which would delay the checks.
    private func updateActivity() {
        if running.isEmpty, let token = activity {
            ProcessInfo.processInfo.endActivity(token)
            activity = nil
        } else if !running.isEmpty, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep], reason: "Watching folders")
        }
    }

    // MARK: Log

    private func record(_ id: UUID, _ level: LogLevel, _ message: String) {
        let name = workflows.first { $0.id == id }?.name ?? "Workflow"
        log.append(LogEntry(workflowID: id, workflowName: name, level: level, message: message))
        if log.count > 5000 { log.removeFirst(log.count - 5000) }

        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current,
                                                formatOptions: [.withInternetDateTime])
        let line = "\(stamp)  [\(name)]  \(level.rawValue.uppercased())  \(message)\n"
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: logURL)
        }
    }

    func clearLog(_ id: UUID) { log.removeAll { $0.workflowID == id } }

    func revealLogFile() {
        if !FileManager.default.fileExists(atPath: logURL.path) { try? Data().write(to: logURL) }
        NSWorkspace.shared.activateFileViewerSelecting([logURL])
    }

    // MARK: Import / export

    func exportWorkflows(_ only: [Workflow]? = nil) {
        let list = only ?? workflows
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = list.count == 1 ? "\(list[0].name).json" : "Watch Folders Workflows.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(list).write(to: url, options: .atomic)
        } catch {
            alertMessage = "Couldn't export: \(error.localizedDescription)"
        }
    }

    func importWorkflows() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        var added = 0
        for url in panel.urls {
            guard let data = try? Data(contentsOf: url) else { continue }
            let decoded = (try? JSONDecoder().decode([Workflow].self, from: data))
                ?? (try? JSONDecoder().decode(Workflow.self, from: data)).map { [$0] }
            for var wf in decoded ?? [] {
                wf.id = UUID()
                wf.name = uniqueName(wf.name)
                wf.autoStart = false
                workflows.append(wf)
                selection = wf.id
                added += 1
            }
        }
        if added == 0 { alertMessage = "No workflows found in the chosen file." }
    }
}

// MARK: - Helpers

func chooseFolders(multiple: Bool, prompt: String) -> [String] {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = multiple
    panel.prompt = prompt
    return panel.runModal() == .OK ? panel.urls.map(\.path) : []
}

func reveal(_ path: String) {
    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
}

extension LogLevel {
    var symbol: String {
        switch self {
        case .info: return "info.circle"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }
    var color: Color {
        switch self {
        case .info: return .secondary
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }
}

// MARK: - Views

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                ForEach(model.workflows) { wf in
                    WorkflowRow(workflow: wf).tag(wf.id)
                        .contextMenu {
                            Button(model.running.contains(wf.id) ? "Stop" : "Start") { model.toggle(wf.id) }
                            if model.running.contains(wf.id) {
                                Button(model.paused.contains(wf.id) ? "Resume" : "Pause") {
                                    model.paused.contains(wf.id) ? model.resume(wf.id) : model.pause(wf.id)
                                }
                            }
                            Divider()
                            Button("Duplicate") { model.selection = wf.id; model.duplicateSelected() }
                            Button("Export…") { model.exportWorkflows([wf]) }
                            Divider()
                            Button("Delete…") { model.delete(wf.id) }
                        }
                }
                .onMove { model.workflows.move(fromOffsets: $0, toOffset: $1) }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 250)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                UpdateBanner(outer: EdgeInsets(top: 10, leading: 10, bottom: 0, trailing: 10))
                HStack(spacing: 8) {
                    Button { model.addWorkflow() } label: { Image(systemName: "plus") }
                        .help("New workflow")
                    Button { model.duplicateSelected() } label: { Image(systemName: "plus.square.on.square") }
                        .help("Duplicate workflow")
                        .disabled(model.selection == nil)
                    Spacer()
                    Text("\(model.running.count) of \(model.workflows.count) running")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .padding(10)
                }
            }
        } detail: {
            if let i = model.index(of: model.selection) {
                WorkflowDetail(workflow: $model.workflows[i])
                    .id(model.workflows[i].id)
            } else {
                Text("Select or create a workflow").foregroundStyle(.secondary)
            }
        }
        .toolbar {
            ToolbarItemGroup {
                ActivityToggle()
                Button { model.startAll() } label: { Label("Start All", systemImage: "play.fill") }
                    .help("Start every workflow")
                Button { model.stopAll() } label: { Label("Stop All", systemImage: "stop.fill") }
                    .help("Stop every workflow")
                    .disabled(model.running.isEmpty)
            }
        }
        .onAppear { Updater.shared.checkIfStale() }
        .sheet(isPresented: Binding(get: { model.conflictSheetFor != nil },
                                    set: { if !$0 { model.conflictSheetFor = nil } })) {
            if let id = model.conflictSheetFor {
                ConflictSheet(workflowID: id).environmentObject(model)
            }
        }
        .alert("Watch Folders", isPresented: Binding(get: { model.alertMessage != nil },
                                                 set: { if !$0 { model.alertMessage = nil } })) {
            Button("OK") { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
    }
}

struct WorkflowRow: View {
    @EnvironmentObject var model: AppModel
    let workflow: Workflow

    var body: some View {
        let isRunning = model.running.contains(workflow.id)
        HStack(spacing: 10) {
            Circle()
                .fill(model.paused.contains(workflow.id) ? Color.yellow : isRunning ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(workflow.name).fontWeight(.medium).lineLimit(1)
                Text(model.status(workflow.id))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            let count = model.conflicts(workflow.id).count
            if count > 0 {
                Text("\(count)")
                    .font(.caption2.bold()).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange))
                    .help("Files waiting for you to decide")
            }
        }
        .padding(.vertical, 3)
    }
}

struct WorkflowDetail: View {
    @EnvironmentObject var model: AppModel
    @Binding var workflow: Workflow
    @AppStorage("showActivity") private var showActivity = true

    var body: some View {
        let isRunning = model.running.contains(workflow.id)
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                header(isRunning)
                Divider()
                settings
                    .disabled(isRunning)
            }
            .frame(minWidth: 420)
            if showActivity {
                Divider()
                ActivityLog(workflowID: workflow.id)
                    .frame(width: 330)
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showActivity)
        .navigationTitle(workflow.name)
    }

    private func header(_ isRunning: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: isRunning ? "eye.fill" : "eye.slash")
                .font(.title2)
                .foregroundStyle(isRunning ? Color.green : Color.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(workflow.name).font(.title3).fontWeight(.semibold)
                Text(isRunning ? model.status(workflow.id) : "Stopped. Settings can be edited.")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            let conflictCount = model.conflicts(workflow.id).count
            if conflictCount > 0 {
                Button {
                    model.conflictSheetFor = workflow.id
                } label: {
                    Label("\(conflictCount) to Review", systemImage: "exclamationmark.triangle.fill")
                }
                .tint(.orange)
                .buttonStyle(.borderedProminent)
            }
            if isRunning {
                let isPaused = model.paused.contains(workflow.id)
                Button {
                    isPaused ? model.resume(workflow.id) : model.pause(workflow.id)
                } label: {
                    Label(isPaused ? "Resume" : "Pause", systemImage: isPaused ? "play.fill" : "pause.fill")
                }
                Button("Check Now") { model.scanNow(workflow.id) }
                    .help("Check the watch folder now instead of waiting")
                Button("Resync") { model.resync(workflow.id) }
                    .help("Copy anything in the watch folder that is missing from the destinations")
            }
            Button {
                model.toggle(workflow.id)
            } label: {
                Label(isRunning ? "Stop" : "Start", systemImage: isRunning ? "stop.fill" : "play.fill")
                    .frame(minWidth: 70)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(isRunning ? .red : .accentColor)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var settings: some View {
        Form {
            Section {
                TextField("Name", text: $workflow.name)
                Toggle("Start automatically when Watch Folders opens", isOn: $workflow.autoStart)
            }

            Section {
                FolderPathRow(path: workflow.watchFolder, placeholder: "No folder chosen") {
                    if let path = chooseFolders(multiple: false, prompt: "Watch").first { workflow.watchFolder = path }
                }
                LabeledContent("Check every") {
                    HStack(spacing: 6) {
                        TextField("", value: $workflow.intervalValue, format: .number)
                            .frame(width: 56)
                            .multilineTextAlignment(.trailing)
                            .onChange(of: workflow.intervalValue) { v in if v < 1 { workflow.intervalValue = 1 } }
                        Stepper("", value: $workflow.intervalValue, in: 1...9999).labelsHidden()
                        Picker("", selection: $workflow.intervalUnit) {
                            ForEach(Workflow.Unit.allCases) { Text($0.rawValue.capitalized).tag($0) }
                        }
                        .labelsHidden()
                        .frame(width: 110)
                    }
                }
                Toggle("Include subfolders (folder structure is kept at each destination)", isOn: $workflow.includeSubfolders)
                TextField("Only these file types", text: $workflow.fileTypes, prompt: Text("All files (or e.g. mov, mxf, wav)"))
            } header: {
                Text("Watch Folder")
            } footer: {
                SettlingNote(interval: WatchEngine.describe(workflow.interval))
            }

            Section {
                if workflow.destinations.isEmpty {
                    Text("No destinations yet").foregroundStyle(.secondary)
                }
                ForEach(workflow.destinations, id: \.self) { dest in
                    DestinationRow(path: dest, live: model.snapshots[workflow.id]?.destinations[dest]) {
                        workflow.destinations.removeAll { $0 == dest }
                    }
                }
                Button {
                    for path in chooseFolders(multiple: true, prompt: "Add")
                    where !workflow.destinations.contains(path) {
                        workflow.destinations.append(path)
                    }
                } label: {
                    Label("Add Destination…", systemImage: "plus")
                }
            } header: {
                Text("Destinations (\(workflow.destinations.count))")
            }

            Section {
                Toggle("Copy files already in the watch folder when first started", isOn: $workflow.copyExisting)
                Toggle("Verify every copy with an MD5 checksum", isOn: $workflow.verifyChecksum)
                Picker("If a different file with the same name is already at a destination", selection: $workflow.onConflict) {
                    ForEach(ConflictPolicy.allCases) { Text($0.title).tag($0) }
                }
            } header: { Text("Options") } footer: {
                Text("Files that change in the watch folder are updated on every destination. Files Watch Folders copied itself are updated without asking. Nothing is ever deleted from a destination.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct FolderPathRow: View {
    let path: String
    let placeholder: String
    let choose: () -> Void

    var body: some View {
        HStack {
            Image(systemName: "folder.fill").foregroundStyle(Color.accentColor)
            if path.isEmpty {
                Text(placeholder).foregroundStyle(.secondary)
            } else {
                Text(path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                if !Paths.isDirectory(path) {
                    Text("Not found").font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            if !path.isEmpty {
                Button { reveal(path) } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.borderless).help("Show in Finder")
            }
            Button("Choose…", action: choose)
        }
    }
}

struct DestinationRow: View {
    let path: String
    let live: DestinationStatus?
    let remove: () -> Void

    var body: some View {
        HStack {
            Image(systemName: path.hasPrefix("/Volumes/") ? "externaldrive.fill" : "folder.fill")
                .foregroundStyle(Color.accentColor)
            Text(path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            if !(live?.connected ?? Paths.isDirectory(path)) {
                Text("Not connected").font(.caption).foregroundStyle(.orange)
            }
            if let live, live.waiting > 0 {
                Text("\(live.waiting) waiting").font(.caption).foregroundStyle(.secondary)
            } else if let live, live.connected {
                Label("Up to date", systemImage: "checkmark").font(.caption).foregroundStyle(.green)
            }
            Spacer()
            Button { reveal(path) } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.borderless).help("Show in Finder")
            Button(action: remove) { Image(systemName: "minus.circle.fill").foregroundStyle(.red) }
                .buttonStyle(.borderless).help("Remove destination")
        }
    }
}

struct ActivityLog: View {
    @EnvironmentObject var model: AppModel
    let workflowID: UUID
    @AppStorage("showActivity") private var showActivity = true

    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        let entries = model.log.filter { $0.workflowID == workflowID }.reversed()
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Activity").font(.headline)
                Spacer()
                Button("Log File") { model.revealLogFile() }
                    .help("Show the full log file in Finder")
                Button("Clear") { model.clearLog(workflowID) }.disabled(entries.isEmpty)
                Button {
                    showActivity = false
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .help("Hide activity (⌥⌘A)")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 14)
            .frame(height: 44)
            Divider()
            if model.running.contains(workflowID) {
                CopyProgressSection(progress: model.progress[workflowID],
                                    paused: model.paused.contains(workflowID))
                Divider()
            }
            if entries.isEmpty {
                Text("Nothing yet. Start the workflow to begin watching.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(entries)) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: entry.level.symbol).foregroundStyle(entry.level.color)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.message)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Text(Self.time.string(from: entry.date))
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .font(.callout)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}

/// Top of the Activity panel: how far through the current copies the workflow is, and how long is left.
struct CopyProgressSection: View {
    let progress: CopyProgress?
    let paused: Bool

    private static let remaining: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.unitsStyle = .short
        f.allowedUnits = [.hour, .minute, .second]
        f.maximumUnitCount = 2
        return f
    }()

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        return f
    }()

    private func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let p = progress {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(Int((p.fraction * 100).rounded(.down)))%")
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(timeLeft(p)).font(.callout.weight(.medium)).monospacedDigit()
                        if let secs = p.secondsRemaining, !paused {
                            Text("Done around " + Self.clock.string(from: p.measured.addingTimeInterval(secs)))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                ProgressView(value: p.fraction).tint(paused ? .yellow : .accentColor)
                HStack {
                    Text("File \(p.fileIndex) of \(p.fileCount)")
                    Spacer()
                    Text("\(bytes(p.dataDone)) of \(bytes(p.dataTotal))")
                    if let rate = p.bytesPerSecond {
                        Text("· \(bytes(Int64(rate) / max(1, p.workPerByte)))/s")
                    }
                }
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                if !p.currentFile.isEmpty {
                    Text(p.currentFile)
                        .font(.caption).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: paused ? "pause.circle" : "checkmark.circle")
                        .foregroundStyle(paused ? Color.yellow : Color.green)
                    Text(paused ? "Paused" : "Not copying right now")
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.06))
    }

    private func timeLeft(_ p: CopyProgress) -> String {
        if paused { return "Pausing after this file" }
        guard let secs = p.secondsRemaining else { return "Working out time left…" }
        if secs < 1 { return "Finishing…" }
        return (Self.remaining.string(from: max(1, secs.rounded())) ?? "") + " left"
    }
}

// MARK: - Conflicts

struct ConflictSheet: View {
    @EnvironmentObject var model: AppModel
    let workflowID: UUID
    @State private var always = false

    private static let date: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .medium
        return f
    }()

    private func describe(_ s: FileStamp) -> String {
        ByteCountFormatter.string(fromByteCount: s.size, countStyle: .file) + ", "
            + Self.date.string(from: Date(timeIntervalSince1970: s.modified))
    }

    var body: some View {
        let conflicts = model.conflicts(workflowID)
        let name = model.workflows.first { $0.id == workflowID }?.name ?? "Workflow"
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Files already exist at the destination").font(.title3.bold())
                Text("\(name): \(conflicts.count) file\(conflicts.count == 1 ? "" : "s") already on a destination with the same name but different contents. Choose what to do with each one.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            Divider()
            List {
                ForEach(conflicts) { c in
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(c.destRel).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            Text("on \(URL(fileURLWithPath: c.destination).lastPathComponent)")
                                .font(.caption).foregroundStyle(.secondary)
                            Text("New:      " + describe(c.source)).font(.system(.caption, design: .monospaced))
                            Text("Existing: " + describe(c.existing)).font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        ForEach(ConflictAction.allCases) { action in
                            Button(action.title) { model.resolve(workflowID, [c.id], with: action) }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .frame(minHeight: 220)
            Divider()
            HStack {
                Toggle("Always do this for this workflow", isOn: $always)
                    .help("Applies to the button you press on the right, now and for future files")
                Spacer()
                Button("Decide Later") { model.conflictSheetFor = nil }
                    .keyboardShortcut(.cancelAction)
                ForEach(ConflictAction.allCases) { action in
                    Button(action.title + " All") {
                        model.resolve(workflowID, conflicts.map(\.id), with: action, always: always)
                    }
                }
            }
            .padding(16)
        }
        .frame(width: 760, height: 480)
    }
}

// MARK: - Small pieces

/// "Update available" with Install and Relaunch (or Download when the app can't replace itself).
/// Shows nothing when there's no update.
struct UpdateBanner: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var updater = Updater.shared
    /// Space around the banner, only taken up when it shows.
    var outer = EdgeInsets()

    var body: some View {
        if let update = updater.available {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                    Text("Watch Folders \(update.version) is available").fontWeight(.medium)
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    if updater.canInstall {
                        Button(updater.installing ? "Installing…" : "Install and Relaunch") { model.installUpdate() }
                            .buttonStyle(.borderedProminent)
                            .disabled(updater.installing)
                    } else {
                        // Run from the DMG or a folder it can't write to: the browser download instead.
                        Button("Download") { updater.download() }
                            .buttonStyle(.borderedProminent)
                    }
                    if update.page != nil {
                        Button("What's New") { updater.showReleaseNotes() }.buttonStyle(.borderless)
                    }
                    if updater.installing { ProgressView().controlSize(.small) }
                }
                if let problem = updater.installProblem {
                    HStack(alignment: .top) {
                        Text(problem).font(.caption).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button("Download") { updater.download() }.controlSize(.small)
                    }
                }
            }
            .font(.callout)
            .controlSize(.small)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.1)))
            .padding(outer)
        }
    }
}

struct ActivityToggle: View {
    @AppStorage("showActivity") private var showActivity = true
    var body: some View {
        Button {
            showActivity.toggle()
        } label: {
            Label("Activity", systemImage: "sidebar.right")
        }
        .help(showActivity ? "Hide activity (⌥⌘A)" : "Show activity (⌥⌘A)")
    }
}

struct SettlingNote: View {
    let interval: String
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "hourglass")
                .foregroundStyle(Color.accentColor)
            Text("**Settling:** a new or changed file is only copied once its size and date stay the same across two checks in a row, so files still being written (cards offloading, renders, downloads) are never copied half-finished. With a check every \(interval), files are copied about one to two checks after they finish writing.")
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.08)))
    }
}
