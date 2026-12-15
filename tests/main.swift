import Foundation

var failures = 0

func check<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
    if actual != expected {
        failures += 1
        print("FAIL \(label): got \(actual), expected \(expected)")
    }
}

let fm = FileManager.default
let base = fm.temporaryDirectory.appendingPathComponent("watchfolders-tests-\(UUID().uuidString)")
defer { try? fm.removeItem(at: base) }

func folder(_ name: String) -> URL {
    let url = base.appendingPathComponent(name)
    try! fm.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

var clock = Date().timeIntervalSince1970.rounded() - 100_000
/// Writes a file with a fresh modification date, so every write is a visible change.
func write(_ url: URL, _ text: String, date: Double? = nil) {
    try! fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(text.utf8).write(to: url)
    clock += 10.25
    try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: date ?? clock)], ofItemAtPath: url.path)
}

func read(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }
func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }

final class Collector {
    var events: [(LogLevel, String)] = []
    func count(_ level: LogLevel) -> Int { events.filter { $0.0 == level }.count }
}

var stateCounter = 0
func makeEngine(_ wf: Workflow, state: URL? = nil, _ c: Collector = Collector()) -> WatchEngine {
    stateCounter += 1
    let e = WatchEngine(workflow: wf, stateURL: state ?? base.appendingPathComponent("state/\(stateCounter).json"))
    e.onEvent = { c.events.append(($0, $1)) }
    e.prepare()
    return e
}

func ticks(_ e: WatchEngine, _ n: Int = 2) { for _ in 0..<n { e.tick() } }

// MARK: Settings

var wf = Workflow()
check(wf.interval, 10, "default interval")
wf.intervalValue = 2; wf.intervalUnit = .minutes
check(wf.interval, 120, "minutes")
wf.intervalValue = 0
check(wf.interval, 1, "interval floor")
wf.fileTypes = ".MOV, mxf;*.wav  r3d"
check(wf.allowedExtensions, ["mov", "mxf", "wav", "r3d"], "extensions parsing")
check(WatchEngine.describe(10), "10 seconds", "describe seconds")
check(WatchEngine.describe(7200), "2 hours", "describe hours")

let legacy = #"[{"name":"Old","watchFolder":"/tmp","destinations":["/a"]}]"#
let decoded = try! JSONDecoder().decode([Workflow].self, from: Data(legacy.utf8))
check(decoded[0].name, "Old", "legacy name")
check(decoded[0].onConflict, .ask, "legacy default conflict policy")

check(FileStamp(size: 5, modified: 100.4).matches(FileStamp(size: 5, modified: 100)), true, "HFS rounding matches")
check(FileStamp(size: 5, modified: 100.4).matches(FileStamp(size: 5, modified: 101.2)), false, "sub-second change differs")
check(FileStamp(size: 5, modified: 100).matches(FileStamp(size: 6, modified: 100)), false, "size differs")

check(Paths.isSameOrInside("/a/b/c", "/a/b"), true, "inside")
check(Paths.isSameOrInside("/a/bc", "/a/b"), false, "sibling prefix")

var v = Workflow()
check(v.problems().count, 2, "empty workflow problems")
v.watchFolder = "/Volumes/NotPluggedIn/Cards"
v.destinations = ["/Volumes/AlsoMissing"]
check(v.problems(), [], "disconnected drives don't block starting")
v.destinations = ["/Volumes/NotPluggedIn/Cards/sub"]
check(v.problems().count, 1, "destination inside watch")

// MARK: New files go to every destination, keeping folders

let watch = folder("watch")
let destA = folder("destA")
let destB = folder("destB")
write(watch.appendingPathComponent("old.mov"), "old")
var w = Workflow()
w.watchFolder = watch.path
w.destinations = [destA.path, destB.path]
let stateURL = base.appendingPathComponent("state/main.json")
let c1 = Collector()
let e1 = makeEngine(w, state: stateURL, c1)
e1.tick()
write(watch.appendingPathComponent("A001/clip1.mov"), "clip one")
write(watch.appendingPathComponent(".hidden"), "x")
write(watch.appendingPathComponent("download.crdownload"), "x")
try! fm.createDirectory(at: watch.appendingPathComponent("A002/empty"), withIntermediateDirectories: true)
e1.tick()
check(exists(destA.appendingPathComponent("A001/clip1.mov")), false, "not copied on first sight")
check(Paths.isDirectory(destA.appendingPathComponent("A002/empty").path), true, "new folder mirrored")
e1.tick()
check(read(destA.appendingPathComponent("A001/clip1.mov")), "clip one", "copied to A with subfolder")
check(read(destB.appendingPathComponent("A001/clip1.mov")), "clip one", "copied to B")
check(exists(destA.appendingPathComponent("old.mov")), false, "existing file ignored")
check(exists(destA.appendingPathComponent(".hidden")), false, "hidden skipped")
check(exists(destA.appendingPathComponent("download.crdownload")), false, "partial skipped")
check(c1.count(.success), 2, "two successes")
check(e1.currentSnapshot.destinations[destA.path], DestinationStatus(connected: true, waiting: 0), "A up to date")
let leftovers = (fm.enumerator(atPath: destA.path)?.allObjects as? [String] ?? []).filter { $0.contains("partial") }
check(leftovers, [], "no temp files left")

// A file still growing waits until it stops changing
write(watch.appendingPathComponent("growing.wav"), "a")
e1.tick()
write(watch.appendingPathComponent("growing.wav"), "ab")
e1.tick()
check(exists(destA.appendingPathComponent("growing.wav")), false, "growing file waits")
e1.tick()
check(read(destA.appendingPathComponent("growing.wav")), "ab", "settled file copied")

// MARK: Changed files are updated on every destination, without asking

write(watch.appendingPathComponent("A001/clip1.mov"), "clip one, re-rendered")
ticks(e1)
check(read(destA.appendingPathComponent("A001/clip1.mov")), "clip one, re-rendered", "updated on A")
check(read(destB.appendingPathComponent("A001/clip1.mov")), "clip one, re-rendered", "updated on B")
check(e1.currentSnapshot.conflicts.count, 0, "own copy updated without a conflict")
check(c1.events.filter { $0.1.hasPrefix("Updated") }.count, 2, "logged as updates")

// Same size change is still noticed
write(watch.appendingPathComponent("A001/clip1.mov"), "CLIP ONE, RE-RENDERED")
ticks(e1)
check(read(destA.appendingPathComponent("A001/clip1.mov")), "CLIP ONE, RE-RENDERED", "same-size change updated")

// Restarting doesn't copy again
let c2 = Collector()
let e2 = makeEngine(w, state: stateURL, c2)
ticks(e2)
check(c2.count(.success), 0, "nothing recopied after restart")

// MARK: Disconnected drive: workflow keeps going, drive catches up when it's back

let destC = base.appendingPathComponent("destC")  // not there yet = unplugged drive
var w3 = w
w3.destinations = [destA.path, destC.path]
let c3 = Collector()
let e3 = makeEngine(w3, c3)
e3.tick()
write(watch.appendingPathComponent("clip3.mxf"), "three")
ticks(e3)
check(read(destA.appendingPathComponent("clip3.mxf")), "three", "connected drive copied")
check(exists(destC), false, "missing drive's folder not created")
check(c3.count(.warning), 1, "one not-connected warning")
check(e3.currentSnapshot.destinations[destC.path], DestinationStatus(connected: false, waiting: 1), "C shows 1 waiting")
write(watch.appendingPathComponent("clip3.mxf"), "three v2")
ticks(e3, 3)
check(c3.count(.warning), 1, "warning not repeated")
try! fm.createDirectory(at: destC, withIntermediateDirectories: true)
e3.tick()
check(read(destC.appendingPathComponent("clip3.mxf")), "three v2", "reconnected drive gets latest version")
check(c3.events.contains { $0.1.contains("reconnected") }, true, "reconnect logged")
check(e3.currentSnapshot.destinations[destC.path], DestinationStatus(connected: true, waiting: 0), "C caught up")

// Unplug again: A keeps updating, C is left alone and catches up later
try! fm.removeItem(at: destC)
write(watch.appendingPathComponent("clip3.mxf"), "three v3")
ticks(e3, 3)
check(read(destA.appendingPathComponent("clip3.mxf")), "three v3", "A updated while C unplugged")
try! fm.createDirectory(at: destC, withIntermediateDirectories: true)
e3.tick()
check(read(destC.appendingPathComponent("clip3.mxf")), "three v3", "C updated after second reconnect")

// MARK: Already-existing files: ask, then do what was chosen

let watch4 = folder("watch4")
let destD = folder("destD")
for name in ["over", "skip", "both"] {
    write(destD.appendingPathComponent("\(name).mov"), "someone else's \(name)")
}
let same = watch4.appendingPathComponent("same.mov")
write(same, "identical")
write(destD.appendingPathComponent("same.mov"), "identical", date: FileStamp.of(same)!.modified)
var w4 = Workflow()
w4.watchFolder = watch4.path
w4.destinations = [destD.path]
w4.copyExisting = true
let c4 = Collector()
let e4 = makeEngine(w4, c4)
for name in ["over", "skip", "both"] { write(watch4.appendingPathComponent("\(name).mov"), "new \(name)") }
ticks(e4)
let asked = e4.currentSnapshot.conflicts
check(asked.map(\.rel), ["both.mov", "over.mov", "skip.mov"], "three conflicts, identical file not asked about")
check(read(destD.appendingPathComponent("over.mov")), "someone else's over", "untouched while waiting")
ticks(e4)
check(c4.count(.warning), 3, "each conflict logged once")

func id(_ rel: String) -> String { asked.first { $0.rel == rel }!.id }
e4.record([id("over.mov")], .overwrite)
e4.record([id("skip.mov")], .skip)
e4.record([id("both.mov")], .keepBoth)
e4.tick()
check(e4.currentSnapshot.conflicts.count, 0, "all resolved")
check(read(destD.appendingPathComponent("over.mov")), "new over", "overwritten")
check(read(destD.appendingPathComponent("skip.mov")), "someone else's skip", "ignored")
check(read(destD.appendingPathComponent("both.mov")), "someone else's both", "kept original")
check(read(destD.appendingPathComponent("both (1).mov")), "new both", "kept both")

// Later changes: overwritten file updates by itself; Keep Both updates its own copy; ignored file asks again
for name in ["over", "skip", "both"] { write(watch4.appendingPathComponent("\(name).mov"), "newer \(name)") }
ticks(e4)
check(read(destD.appendingPathComponent("over.mov")), "newer over", "overwritten file now kept updated")
check(read(destD.appendingPathComponent("both (1).mov")), "newer both", "keep-both copy updated")
check(read(destD.appendingPathComponent("both.mov")), "someone else's both", "original still kept")
check(e4.currentSnapshot.conflicts.map(\.rel), ["skip.mov"], "ignored file asks again after a change")

// Automatic policy: no questions
let destE = folder("destE")
write(destE.appendingPathComponent("x.mov"), "theirs")
var w5 = w4
w5.destinations = [destE.path]
w5.onConflict = .overwrite
let e5 = makeEngine(w5)
write(watch4.appendingPathComponent("x.mov"), "ours")
ticks(e5)
check(e5.currentSnapshot.conflicts.count, 0, "overwrite policy doesn't ask")
check(read(destE.appendingPathComponent("x.mov")), "ours", "overwrite policy overwrote")

// MARK: Watch folder on a drive that isn't connected at start

let watch6 = base.appendingPathComponent("watch6")
let dest6 = folder("dest6")
var w6 = Workflow()
w6.watchFolder = watch6.path
w6.destinations = [dest6.path]
let c6 = Collector()
let e6 = makeEngine(w6, c6)
e6.tick()
check(e6.currentSnapshot.watchConnected, false, "watch folder not connected")
write(watch6.appendingPathComponent("already.mov"), "card")
e6.tick()
write(watch6.appendingPathComponent("new.mov"), "new")
ticks(e6)
check(exists(dest6.appendingPathComponent("already.mov")), false, "files there when it connected are ignored")
check(read(dest6.appendingPathComponent("new.mov")), "new", "new file copied")

// MARK: File types and subfolders

let watch7 = folder("watch7")
let dest7 = folder("dest7")
write(watch7.appendingPathComponent("a.mov"), "a")
write(watch7.appendingPathComponent("b.txt"), "b")
write(watch7.appendingPathComponent("sub/c.mov"), "c")
var w7 = Workflow()
w7.watchFolder = watch7.path
w7.destinations = [dest7.path]
w7.copyExisting = true
w7.fileTypes = "mov"
w7.includeSubfolders = false
ticks(makeEngine(w7))
check(read(dest7.appendingPathComponent("a.mov")), "a", "existing copied")
check(exists(dest7.appendingPathComponent("b.txt")), false, "filtered out")
check(exists(dest7.appendingPathComponent("sub")), false, "subfolder excluded")

// MARK: Pause and resume

let watch8 = folder("watch8")
let dest8 = folder("dest8")
var w8 = Workflow()
w8.watchFolder = watch8.path
w8.destinations = [dest8.path]
let e8 = makeEngine(w8)
e8.tick()
e8.pause()
write(watch8.appendingPathComponent("p.mov"), "p")
ticks(e8, 3)
check(exists(dest8.appendingPathComponent("p.mov")), false, "nothing copied while paused")
e8.paused = false
ticks(e8)
check(read(dest8.appendingPathComponent("p.mov")), "p", "copied after resume")

// MARK: Progress

let watch9 = folder("watch9")
let dest9a = folder("dest9a")
let dest9b = folder("dest9b")
var w9 = Workflow()
w9.watchFolder = watch9.path
w9.destinations = [dest9a.path, dest9b.path]
let e9 = makeEngine(w9)
var updates: [CopyProgress?] = []
e9.onProgress = { updates.append($0) }
e9.tick()
write(watch9.appendingPathComponent("one.mov"), "12345")
write(watch9.appendingPathComponent("two.mov"), "1234567890")
write(dest9b.appendingPathComponent("two.mov"), "1234567890", date: clock)  // already identical on B
ticks(e9)
let live = updates.compactMap { $0 }
check(live.first?.totalBytes, 60, "total counts every file for every drive, twice when verifying")
check(live.first?.dataTotal, 30, "data total")
check(live.first?.fraction, 0, "starts at 0%")
check(live.last?.totalBytes, 40, "identical file taken out of the total")
check(live.last?.doneBytes, 40, "every byte counted when done")
check(live.last?.dataDone, 20, "data done")
check(live.last?.fraction, 1, "ends at 100%")
check(live.last?.fileCount, 2, "file count")
check(e9.currentSnapshot.conflicts.count, 0, "identical file is not a conflict")
check(updates.last.map { $0 == nil }, true, "progress cleared when the batch ends")
check(live.allSatisfy { $0.doneBytes <= $0.totalBytes }, true, "never over 100%")
var p = CopyProgress(totalBytes: 100, doneBytes: 25)
p.started = Date(timeIntervalSince1970: 0); p.measured = Date(timeIntervalSince1970: 10)
check(p.secondsRemaining, 30, "time left from average speed")
p.measured = Date(timeIntervalSince1970: 1)
check(p.secondsRemaining, nil, "no estimate in the first moment")

let hashFile = base.appendingPathComponent("hash.txt")
write(hashFile, "hello")
check(try! Checksum.md5(hashFile), "5d41402abc4b2a76b9719d911017c592", "md5")

// MARK: Updates

check(Updater.isNewer("1.10", than: "1.9"), true, "1.10 newer than 1.9")
check(Updater.isNewer("1.1", than: "1.1.0"), false, "1.1 equals 1.1.0")
check(Updater.isNewer("1.1.1", than: "1.1"), true, "patch newer")
check(Updater.isNewer("1.0", than: "1.1"), false, "older isn't newer")
let releaseJSON = #"{"tag_name":"v1.2","html_url":"https://github.com/o/r/releases/tag/v1.2","assets":[{"name":"notes.txt","browser_download_url":"https://x/notes.txt"},{"name":"WatchFolders.dmg","browser_download_url":"https://x/WatchFolders.dmg"}]}"#
let parsed = Updater.parse(Data(releaseJSON.utf8))
check(parsed?.version, "1.2", "tag without v")
check(parsed?.download.absoluteString, "https://x/WatchFolders.dmg", "dmg asset picked")
let noDMG = Updater.parse(Data(#"{"tag_name":"1.3","html_url":"https://github.com/o/r/releases/tag/1.3","assets":[]}"#.utf8))
check(noDMG?.download.absoluteString, "https://github.com/o/r/releases/tag/1.3", "release page when no dmg")
check(Updater.parse(Data(#"{"message":"Not Found"}"#.utf8)) == nil, true, "404 body ignored")

if failures == 0 { print("All tests passed") } else { print("\(failures) failure(s)"); exit(1) }
