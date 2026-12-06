// Watch Folders core: workflow settings, folder scanning, verified copying and the watch engine.
// No UI code here, so the tests can build it on its own.
import Foundation
import CryptoKit

// MARK: - Workflow

/// What to do with a file that is already at a destination but differs from the source.
enum ConflictAction: String, Codable, CaseIterable, Identifiable {
    case overwrite, skip, keepBoth
    var id: String { rawValue }
    var title: String {
        switch self {
        case .overwrite: return "Overwrite"
        case .skip: return "Ignore"
        case .keepBoth: return "Keep Both"
        }
    }
}

enum ConflictPolicy: String, Codable, CaseIterable, Identifiable {
    case ask, overwrite, skip, keepBoth
    var id: String { rawValue }
    var action: ConflictAction? { ConflictAction(rawValue: rawValue) }
    var title: String {
        switch self {
        case .ask: return "Ask me"
        case .overwrite: return "Overwrite it"
        case .skip: return "Ignore (leave it as it is)"
        case .keepBoth: return "Keep both (add a number)"
        }
    }
}

struct Workflow: Codable, Identifiable, Equatable, Hashable {
    enum Unit: String, Codable, CaseIterable, Identifiable {
        case seconds, minutes, hours
        var id: String { rawValue }
        var multiplier: Double {
            switch self {
            case .seconds: return 1
            case .minutes: return 60
            case .hours: return 3600
            }
        }
    }

    var id = UUID()
    var name = "New Workflow"
    var watchFolder = ""
    var destinations: [String] = []
    var intervalValue = 10
    var intervalUnit: Unit = .seconds
    var includeSubfolders = true
    /// Comma or space separated extensions, e.g. "mov, mxf". Empty means every file.
    var fileTypes = ""
    /// On the first start, also copy what is already in the watch folder.
    var copyExisting = false
    var verifyChecksum = true
    var autoStart = false
    var onConflict: ConflictPolicy = .ask

    init() {}

    // Decodes older or hand-edited files: any missing key falls back to its default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Workflow()
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? d.name
        watchFolder = try c.decodeIfPresent(String.self, forKey: .watchFolder) ?? d.watchFolder
        destinations = try c.decodeIfPresent([String].self, forKey: .destinations) ?? d.destinations
        intervalValue = try c.decodeIfPresent(Int.self, forKey: .intervalValue) ?? d.intervalValue
        intervalUnit = try c.decodeIfPresent(Unit.self, forKey: .intervalUnit) ?? d.intervalUnit
        includeSubfolders = try c.decodeIfPresent(Bool.self, forKey: .includeSubfolders) ?? d.includeSubfolders
        fileTypes = try c.decodeIfPresent(String.self, forKey: .fileTypes) ?? d.fileTypes
        copyExisting = try c.decodeIfPresent(Bool.self, forKey: .copyExisting) ?? d.copyExisting
        verifyChecksum = try c.decodeIfPresent(Bool.self, forKey: .verifyChecksum) ?? d.verifyChecksum
        autoStart = try c.decodeIfPresent(Bool.self, forKey: .autoStart) ?? d.autoStart
        onConflict = try c.decodeIfPresent(ConflictPolicy.self, forKey: .onConflict) ?? d.onConflict
    }

    var interval: TimeInterval { max(1, Double(intervalValue) * intervalUnit.multiplier) }

    var allowedExtensions: Set<String> {
        Set(fileTypes.split(whereSeparator: { ",; ".contains($0) })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".*")).lowercased() }
            .filter { !$0.isEmpty })
    }

    /// Reasons the workflow cannot start. Empty means it is good to go.
    /// Drives that aren't connected are fine: the workflow waits for them.
    func problems() -> [String] {
        var result: [String] = []
        if watchFolder.isEmpty { result.append("Choose a watch folder.") }
        if destinations.isEmpty { result.append("Add at least one destination.") }
        for dest in destinations where !watchFolder.isEmpty {
            if Paths.isSameOrInside(dest, watchFolder) {
                result.append("A destination can't be inside the watch folder: \(dest)")
            }
        }
        return result
    }
}

// MARK: - Paths

enum Paths {
    static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func isSameOrInside(_ path: String, _ folder: String) -> Bool {
        let p = normalized(path), f = normalized(folder)
        return p == f || p.hasPrefix(f.hasSuffix("/") ? f : f + "/")
    }

    static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
}

// MARK: - Scanning

struct FileStamp: Codable, Equatable, Hashable {
    var size: Int64
    var modified: Double

    /// Same file for our purposes: same size and modification date.
    /// HFS+ keeps whole seconds and FAT 2 s steps, so a rounded date on one side counts as a match.
    func matches(_ other: FileStamp) -> Bool {
        guard size == other.size else { return false }
        if modified == other.modified { return true }
        let rounded = modified.rounded() == modified || other.modified.rounded() == other.modified
        return rounded && abs(modified - other.modified) < 2.01
    }

    static func of(_ url: URL) -> FileStamp? {
        guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              v.isRegularFile == true else { return nil }
        return FileStamp(size: Int64(v.fileSize ?? 0), modified: v.contentModificationDate?.timeIntervalSince1970 ?? 0)
    }
}

struct ScanResult {
    var files: [String: FileStamp] = [:]
    var folders: Set<String> = []
}

enum Scanner {
    /// Files that are still being written by browsers, apps or Watch Folders itself.
    static let partialExtensions: Set<String> = ["part", "partial", "tmp", "crdownload", "download", "watchfolders-partial"]

    /// Regular files and folders under `root`, keyed by path relative to it ("A001/clip.mov").
    static func scan(_ root: URL, recursive: Bool, extensions: Set<String>) -> ScanResult {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        var options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles]
        if !recursive { options.insert(.skipsSubdirectoryDescendants) }
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: options)
        else { return ScanResult() }

        let rootCount = root.standardizedFileURL.pathComponents.count
        var result = ScanResult()
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            let rel = url.standardizedFileURL.pathComponents.dropFirst(rootCount).joined(separator: "/")
            guard !rel.isEmpty else { continue }
            if values.isDirectory == true {
                if recursive { result.folders.insert(rel) }
                continue
            }
            guard values.isRegularFile == true else { continue }
            let ext = url.pathExtension.lowercased()
            if partialExtensions.contains(ext) || url.lastPathComponent == "Icon\r" { continue }
            if !extensions.isEmpty && !extensions.contains(ext) { continue }
            result.files[rel] = FileStamp(size: Int64(values.fileSize ?? 0),
                                          modified: values.contentModificationDate?.timeIntervalSince1970 ?? 0)
        }
        return result
    }
}

// MARK: - Copying

enum Checksum {
    /// `progress` is told how many more bytes have been read, after each chunk.
    static func md5(_ url: URL, progress: ((Int64) -> Void)? = nil) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.MD5()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
            progress?(Int64(chunk.count))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct CopyError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum FileCopier {
    /// Copies `src` to `dst`. Writes to a hidden temp file next to `dst`, checks it, then moves
    /// it into place, so a half-copied file never appears under its real name.
    /// With `replace`, an existing `dst` is swapped out only after the new copy has checked out.
    static func copy(_ src: URL, to dst: URL, replace: Bool, verify: Bool,
                     sourceHash: () throws -> String, hashProgress: ((Int64) -> Void)? = nil) throws {
        let fm = FileManager.default
        let srcSize = try fileSize(src)
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)

        let tmp = tempURL(for: dst)
        try? fm.removeItem(at: tmp)
        try fm.copyItem(at: src, to: tmp)

        do {
            if try fileSize(tmp) != srcSize { throw CopyError(message: "size mismatch after copy") }
            if verify {
                let expected = try sourceHash()
                let actual = try Checksum.md5(tmp, progress: hashProgress)
                if expected != actual {
                    throw CopyError(message: "checksum mismatch (source \(expected), copy \(actual))")
                }
            }
            if replace && fm.fileExists(atPath: dst.path) {
                _ = try fm.replaceItemAt(dst, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: dst)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
    }

    /// The hidden name a copy is written under until it has been checked.
    static func tempURL(for dst: URL) -> URL {
        dst.deletingLastPathComponent().appendingPathComponent(".\(dst.lastPathComponent).watchfolders-partial")
    }

    static func fileSize(_ url: URL) throws -> Int64 {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func uniqueURL(for url: URL) -> URL {
        let folder = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        var n = 1
        while true {
            let name = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            let candidate = folder.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }
}

// MARK: - Engine

enum LogLevel: String, Codable {
    case info, success, warning, error
}

/// A file already at a destination that differs from the source, waiting for the user to decide.
struct Conflict: Identifiable, Equatable {
    var id: String { destination + "\u{0}" + rel }
    let destination: String
    let rel: String       // in the watch folder
    let destRel: String   // at the destination (differs after a Keep Both)
    let source: FileStamp
    let existing: FileStamp
}

struct DestinationStatus: Equatable {
    var connected: Bool
    var waiting: Int
}

/// How far through the current batch of copies a workflow is.
/// `totalBytes` and `doneBytes` count work: every byte for every destination, twice with Verify on
/// (once to copy, once to check). `dataDone` / `dataTotal` are the actual amounts of data.
struct CopyProgress: Equatable {
    var totalBytes: Int64 = 0
    var doneBytes: Int64 = 0
    var workPerByte: Int64 = 1
    var fileCount = 0
    var fileIndex = 0
    var currentFile = ""
    var started = Date()
    /// The moment `doneBytes` was measured, so the speed doesn't depend on when the UI looks.
    var measured = Date()

    var dataTotal: Int64 { totalBytes / max(1, workPerByte) }
    var dataDone: Int64 { doneBytes / max(1, workPerByte) }

    var fraction: Double {
        totalBytes > 0 ? min(1, max(0, Double(doneBytes) / Double(totalBytes))) : 0
    }

    /// Average speed so far in bytes per second (includes time spent verifying), nil until there's enough to go on.
    var bytesPerSecond: Double? {
        let elapsed = measured.timeIntervalSince(started)
        guard elapsed >= 1.5, doneBytes > 0 else { return nil }
        return Double(doneBytes) / elapsed
    }

    /// Seconds left at the average speed so far, nil while it's still being worked out.
    var secondsRemaining: TimeInterval? {
        guard let rate = bytesPerSecond, rate > 0 else { return nil }
        return Double(max(0, totalBytes - doneBytes)) / rate
    }
}

struct EngineSnapshot: Equatable {
    var status = "Starting…"
    var watchConnected = true
    var destinations: [String: DestinationStatus] = [:]
    var conflicts: [Conflict] = []
}

/// Watches one workflow's folder on its own background queue.
///
/// Each destination is tracked on its own: for every file, the engine remembers which version of
/// the source it last put on each drive. So a drive that was unplugged catches up when it comes back,
/// and a file that changes in the watch folder is updated on every drive.
/// A file is copied once it has looked the same (size and date) on two checks in a row,
/// so files still being written are left alone.
final class WatchEngine {
    struct Record: Codable, Equatable {
        /// Source version last synced to this destination.
        var source: FileStamp
        /// What we left at the destination. nil when we didn't write it (ignored, or already there
        /// when the workflow started), so a later change asks before touching it.
        var dest: FileStamp?
        /// Where it lives at the destination, if it was saved under a different name (Keep Both).
        var destRel: String?
    }

    struct State: Codable {
        var watchFolder: String
        var synced: [String: [String: Record]]  // destination → relative path → record
    }

    let workflow: Workflow
    var onEvent: ((LogLevel, String) -> Void)?
    var onSnapshot: ((EngineSnapshot) -> Void)?
    /// Copy progress, several times a second while copying; nil when a batch ends.
    /// Called with a lock held, from the engine's queue or its progress timer, always in order.
    var onProgress: ((CopyProgress?) -> Void)?

    private let stateURL: URL
    private let queue: DispatchQueue
    private var timer: DispatchSourceTimer?
    private var state: State
    private var policy: ConflictPolicy
    private var pending: [String: FileStamp] = [:]
    private var decisions: [String: ConflictAction] = [:]
    private var conflicts: [String: Conflict] = [:]
    private var connected: [String: Bool] = [:]
    private var foldersMade: [String: Set<String>] = [:]
    private var needsBaseline: Set<String> = []
    private var reported: Set<String> = []  // messages already logged, so they don't repeat every check
    private var snapshot = EngineSnapshot()
    private let lock = NSLock()
    private var _cancelled = false
    private var cancelled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _cancelled }
        set { lock.lock(); _cancelled = newValue; lock.unlock() }
    }
    private var _paused = false
    /// Paused: no checks or copies (a copy in progress finishes first), but everything is remembered.
    var paused: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _paused }
        set { lock.lock(); _paused = newValue; lock.unlock() }
    }
    private var halted: Bool { cancelled || paused }

    // Copy progress. The engine queue is busy while a file copies, so a separate timer
    // reads how much of the hidden temp file has been written so far.
    private let progressLock = NSLock()
    private var progress: CopyProgress?
    /// The file being copied: bytes written to its temp file, and bytes checksummed so far
    /// (the source, unless already done for another drive, then the copy).
    private struct InFlight {
        let tmp: URL
        let size: Int64
        let hashTotal: Int64
        var written: Int64 = 0
        var hashed: Int64 = 0
    }
    private var inFlight: InFlight?
    /// With Verify on, checking a copy takes about as long as making it, so each byte counts twice.
    private var workPerByte: Int64 { workflow.verifyChecksum ? 2 : 1 }
    private var progressTimer: DispatchSourceTimer?

    private var root: URL { URL(fileURLWithPath: workflow.watchFolder) }

    init(workflow: Workflow, stateURL: URL) {
        self.workflow = workflow
        self.stateURL = stateURL
        self.policy = workflow.onConflict
        self.queue = DispatchQueue(label: "watchfolders.\(workflow.id)", qos: .utility)
        self.state = State(watchFolder: workflow.watchFolder, synced: [:])
    }

    func start() {
        queue.async { [self] in
            prepare()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: workflow.interval, leeway: .milliseconds(250))
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t
            t.resume()
        }
    }

    func stop() {
        cancelled = true
        queue.async { [self] in
            timer?.cancel()
            timer = nil
        }
    }

    func scanNow() { queue.async { [self] in tick() } }

    func pause() { paused = true }

    func resume() {
        paused = false
        scanNow()
    }

    /// Forgets what has been synced, so the next check compares every file with every destination.
    func resync() {
        queue.async { [self] in
            for dest in workflow.destinations { state.synced[dest] = [:] }
            pending = [:]
            foldersMade = [:]
            save()
            emit(.info, "Resync: comparing every file in the watch folder with each destination.")
            tick()
        }
    }

    func resolve(_ ids: [String], with action: ConflictAction) {
        queue.async { [self] in
            record(ids, action)
            tick()
        }
    }

    func record(_ ids: [String], _ action: ConflictAction) {
        for id in ids where conflicts[id] != nil {
            decisions[id] = action
            conflicts[id] = nil
        }
    }

    var currentSnapshot: EngineSnapshot { snapshot }

    func setPolicy(_ newPolicy: ConflictPolicy) {
        queue.async { [self] in policy = newPolicy }
    }

    // Internal rather than private so the tests can drive the engine step by step.
    func prepare() {
        if let data = try? Data(contentsOf: stateURL),
           let saved = try? JSONDecoder().decode(State.self, from: data),
           saved.watchFolder == workflow.watchFolder {
            state = saved
        } else {
            state = State(watchFolder: workflow.watchFolder, synced: [:])
        }
        // Destinations seen for the first time: decide what to do with files already in the watch folder.
        needsBaseline = Set(workflow.destinations.filter { state.synced[$0] == nil })
        emit(.info, "Started. Checking \(workflow.watchFolder) every \(Self.describe(workflow.interval)).")
    }

    func tick() {
        guard !halted else { return }
        checkDestinations()

        guard Paths.isDirectory(workflow.watchFolder) else {
            snapshot.watchConnected = false
            warnOnce("watch", "Watch folder not connected: \(workflow.watchFolder). Waiting for it to come back.")
            publish("Waiting for the watch folder to be connected")
            return
        }
        if reported.remove("watch") != nil { emit(.info, "Watch folder connected again.") }
        snapshot.watchConnected = true

        let scan = Scanner.scan(root, recursive: workflow.includeSubfolders, extensions: workflow.allowedExtensions)
        let current = scan.files
        applyBaseline(current)
        forgetMissing(current)
        if workflow.allowedExtensions.isEmpty { mirrorFolders(scan.folders) }

        // Files that some destination still needs, and that haven't changed since the last check.
        var ready: [(String, [String])] = []
        for rel in current.keys.sorted() {
            let stamp = current[rel]!
            let needs = workflow.destinations.filter { state.synced[$0]?[rel]?.source != stamp }
            if needs.isEmpty { pending[rel] = nil; continue }
            if pending[rel] == stamp { ready.append((rel, needs)) } else { pending[rel] = stamp }
        }

        // Bytes still to write: each ready file once for every connected drive that needs it.
        let total = ready.reduce(Int64(0)) { sum, item in
            sum + current[item.0]!.size * workPerByte * Int64(item.1.filter { connected[$0] == true }.count)
        }
        if total > 0 { beginProgress(totalBytes: total, files: ready.count) }
        defer { endProgress() }

        for (i, (rel, needs)) in ready.enumerated() {
            guard !halted else { return }
            publish("Copying \(i + 1) of \(ready.count): \(rel)", current: current)
            updateProgress { $0.fileIndex = i + 1; $0.currentFile = rel }
            var hash: String?
            let source = root.appendingPathComponent(rel)
            let sourceHash: () throws -> String = {
                if let hash { return hash }
                let h = try Checksum.md5(source, progress: { [weak self] in self?.addHashed($0) })
                hash = h
                return h
            }
            for dest in needs where connected[dest] == true {
                guard !halted else { return }
                sync(rel, stamp: current[rel]!, to: dest, sourceHashed: hash != nil, sourceHash: sourceHash)
            }
        }
        publish(nil, current: current)
    }

    // MARK: Syncing one file to one destination

    private func sync(_ rel: String, stamp: FileStamp, to dest: String, sourceHashed: Bool,
                      sourceHash: () throws -> String) {
        let destRoot = URL(fileURLWithPath: dest)
        let destName = destRoot.lastPathComponent
        let record = state.synced[dest]?[rel]
        let destRel = record?.destRel ?? rel
        var target = destRoot.appendingPathComponent(destRel)
        let src = root.appendingPathComponent(rel)
        let key = dest + "\u{0}" + rel

        var replace = false
        var verb = "Copied"
        var copied = false
        // Whatever happens, this file's bytes for this drive are finished with: count them as done
        // if they were written, otherwise take them out of the total.
        defer {
            setInFlight(nil)
            updateProgress {
                let work = stamp.size * workPerByte
                if copied { $0.doneBytes += work } else { $0.totalBytes -= work }
            }
        }
        if let existing = FileStamp.of(target) {
            if existing.matches(stamp) {
                // Already identical, e.g. a drive that was synced elsewhere.
                remember(dest, rel, Record(source: stamp, dest: existing, destRel: record?.destRel))
                return
            }
            if let ours = record?.dest, ours.matches(existing) {
                replace = true  // our own earlier copy, and the source has changed: update it
                verb = "Updated"
            } else {
                guard let action = decisions.removeValue(forKey: key) ?? policy.action else {
                    let conflict = Conflict(destination: dest, rel: rel, destRel: destRel, source: stamp, existing: existing)
                    if conflicts[key] != conflict {
                        conflicts[key] = conflict
                        emit(.warning, "\(destRel) already exists on \(destName) and is different. Waiting for you to choose what to do.")
                    }
                    return
                }
                conflicts[key] = nil
                switch action {
                case .skip:
                    remember(dest, rel, Record(source: stamp, dest: nil, destRel: record?.destRel))
                    emit(.info, "Ignored \(destRel) on \(destName); left the existing file as it is.")
                    return
                case .overwrite:
                    replace = true
                    verb = "Overwrote"
                case .keepBoth:
                    target = FileCopier.uniqueURL(for: target)
                    verb = "Copied"
                }
            }
        }

        do {
            let hashTotal = workflow.verifyChecksum ? stamp.size * (sourceHashed ? 1 : 2) : 0
            setInFlight(InFlight(tmp: FileCopier.tempURL(for: target), size: stamp.size, hashTotal: hashTotal))
            try FileCopier.copy(src, to: target, replace: replace, verify: workflow.verifyChecksum,
                                sourceHash: sourceHash, hashProgress: { [weak self] in self?.addHashed($0) })
            copied = true
            let finalRel = String(target.path.dropFirst(destRoot.path.count + 1))
            remember(dest, rel, Record(source: stamp, dest: FileStamp.of(target),
                                       destRel: finalRel == rel ? nil : finalRel))
            reported.remove("fail:" + key)
            let name = finalRel == rel ? rel : "\(rel) as \(target.lastPathComponent)"
            emit(.success, "\(verb) \(name) → \(destName)" + (workflow.verifyChecksum ? " (verified)" : ""))
        } catch {
            // The drive may have been pulled mid-copy; that's handled as "not connected" next check.
            if !Paths.isDirectory(dest) { return }
            if !reported.contains("fail:" + key) {
                reported.insert("fail:" + key)
                emit(.error, "Couldn't copy \(rel) → \(destName): \(error.localizedDescription). Will retry.")
            }
        }
    }

    // MARK: Progress

    private func beginProgress(totalBytes: Int64, files: Int) {
        progressLock.lock()
        progress = CopyProgress(totalBytes: totalBytes, workPerByte: workPerByte, fileCount: files)
        onProgress?(progress)
        progressLock.unlock()

        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.pollInFlight() }
        progressTimer = t
        t.resume()
    }

    private func endProgress() {
        progressTimer?.cancel()
        progressTimer = nil
        progressLock.lock()
        if progress != nil {
            progress = nil
            inFlight = nil
            onProgress?(nil)
        }
        progressLock.unlock()
    }

    private func updateProgress(_ change: (inout CopyProgress) -> Void) {
        progressLock.lock()
        defer { progressLock.unlock() }
        guard var p = progress else { return }
        change(&p)
        p.measured = Date()
        progress = p
        onProgress?(p)
    }

    private func setInFlight(_ file: InFlight?) {
        progressLock.lock()
        inFlight = file
        progressLock.unlock()
    }

    private func addHashed(_ n: Int64) {
        progressLock.lock()
        inFlight?.hashed += n
        progressLock.unlock()
    }

    /// Adds how much of the file being copied right now has been written to the finished bytes.
    private func pollInFlight() {
        progressLock.lock()
        defer { progressLock.unlock() }
        guard var p = progress else { return }
        if var file = inFlight {
            // Never goes backwards: once the checked copy is moved into place the temp file is gone.
            let now = (try? FileCopier.fileSize(file.tmp)) ?? 0
            file.written = min(file.size, max(file.written, now))
            inFlight = file
            var work = file.written
            if file.hashTotal > 0 {
                work += Int64(Double(file.size) * min(1, Double(file.hashed) / Double(file.hashTotal)))
            }
            p.doneBytes += min(work, file.size * workPerByte)
        }
        p.measured = Date()
        onProgress?(p)
    }

    // MARK: Helpers

    private func checkDestinations() {
        for dest in workflow.destinations {
            let now = Paths.isDirectory(dest)
            let before = connected[dest]
            connected[dest] = now
            if now && before == false {
                emit(.info, "\(URL(fileURLWithPath: dest).lastPathComponent) reconnected. Catching up.")
            } else if !now && before != false {
                emit(.warning, "Destination not connected: \(dest). The workflow stays active and will update it when it's back.")
                foldersMade[dest] = nil
            }
        }
    }

    private func applyBaseline(_ current: [String: FileStamp]) {
        guard !needsBaseline.isEmpty else { return }
        for dest in needsBaseline {
            if workflow.copyExisting {
                state.synced[dest] = [:]
            } else {
                state.synced[dest] = current.mapValues { Record(source: $0, dest: nil, destRel: nil) }
            }
        }
        if !workflow.copyExisting && !current.isEmpty {
            emit(.info, "Ignoring \(current.count) file(s) already in the watch folder; new and changed files will be copied.")
        }
        needsBaseline = []
        save()
    }

    /// Files removed from the watch folder are forgotten (they are never deleted from destinations).
    private func forgetMissing(_ current: [String: FileStamp]) {
        pending = pending.filter { current[$0.key] != nil }
        conflicts = conflicts.filter { current[relFromKey($0.key)] != nil }
        var changed = false
        for (dest, records) in state.synced {
            let kept = records.filter { current[$0.key] != nil }
            if kept.count != records.count { state.synced[dest] = kept; changed = true }
        }
        if changed { save() }
    }

    private func relFromKey(_ key: String) -> String {
        String(key.split(separator: "\u{0}", maxSplits: 1).last ?? "")
    }

    private func mirrorFolders(_ folders: Set<String>) {
        for dest in workflow.destinations where connected[dest] == true {
            let made = foldersMade[dest] ?? []
            let destRoot = URL(fileURLWithPath: dest)
            for rel in folders.subtracting(made).sorted() {
                try? FileManager.default.createDirectory(at: destRoot.appendingPathComponent(rel),
                                                         withIntermediateDirectories: true)
            }
            foldersMade[dest] = folders
        }
    }

    private func remember(_ dest: String, _ rel: String, _ record: Record) {
        state.synced[dest, default: [:]][rel] = record
        save()
    }

    private func publish(_ status: String?, current: [String: FileStamp]? = nil) {
        if let current {
            for dest in workflow.destinations {
                let records = state.synced[dest] ?? [:]
                let waiting = current.filter { records[$0.key]?.source != $0.value }.count
                snapshot.destinations[dest] = DestinationStatus(connected: connected[dest] ?? false, waiting: waiting)
            }
        } else {
            for dest in workflow.destinations {
                snapshot.destinations[dest, default: DestinationStatus(connected: false, waiting: 0)].connected = connected[dest] ?? false
            }
        }
        snapshot.conflicts = conflicts.values.sorted { ($0.destination, $0.rel) < ($1.destination, $1.rel) }
        if let status {
            snapshot.status = status
        } else {
            let offline = workflow.destinations.filter { connected[$0] != true }.count
            var parts: [String] = []
            if !snapshot.conflicts.isEmpty { parts.append("\(snapshot.conflicts.count) need a decision") }
            if offline > 0 { parts.append("\(offline) drive\(offline == 1 ? "" : "s") not connected") }
            if pending.count > 0 && offline == 0 && snapshot.conflicts.isEmpty { parts.append("\(pending.count) settling") }
            snapshot.status = parts.isEmpty ? "Watching, all up to date" : "Watching: " + parts.joined(separator: ", ")
        }
        onSnapshot?(snapshot)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: stateURL, options: .atomic)
    }

    private func warnOnce(_ key: String, _ message: String) {
        guard !reported.contains(key) else { return }
        reported.insert(key)
        emit(.warning, message)
    }

    private func emit(_ level: LogLevel, _ message: String) { onEvent?(level, message) }

    static func describe(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        if s % 3600 == 0 { return s == 3600 ? "hour" : "\(s / 3600) hours" }
        if s % 60 == 0 { return s == 60 ? "minute" : "\(s / 60) minutes" }
        return s == 1 ? "second" : "\(s) seconds"
    }
}
