// Checks GitHub for a newer release of Watch Folders and installs it in place.
import AppKit

/// Asks GitHub for the latest release at launch, once a day, and when a window or the menu opens
/// (at most hourly). A newer version shows "Update available" in the menu bar panel and the main
/// window, and can be installed in place, with a browser download when that isn't possible.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()
    static let latestRelease = URL(string: "https://api.github.com/repos/jamjoedit/WATCH-FOLDERS/releases/latest")!

    struct Release: Equatable {
        let version: String
        let download: URL
        let page: URL?
    }

    @Published private(set) var available: Release?
    @Published private(set) var installing = false
    @Published private(set) var installProblem: String?
    /// Set just before quitting to install, so quitting doesn't ask about running workflows again.
    private(set) var relaunching = false
    var canInstall: Bool { UpdateInstaller.canReplaceSelf }
    private var lastCheck = Date.distantPast
    private var timer: Timer?

    static var current: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { _ in
            Task { @MainActor in await Updater.shared.check() }
        }
        Task { await check() }
    }

    func checkIfStale() {
        if Date().timeIntervalSince(lastCheck) > 3600 { Task { await check() } }
    }

    /// False when GitHub couldn't be asked (offline, rate-limited, no release yet); the next check tries again.
    @discardableResult
    func check() async -> Bool {
        lastCheck = Date()
        var request = URLRequest(url: Self.latestRelease)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("WatchFolders", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let release = Self.parse(data) else { return false }
        available = Self.isNewer(release.version, than: Self.current) ? release : nil
        return true
    }

    /// The browser downloads the DMG, so macOS checks the notarized app when it is first opened.
    func download() {
        if let url = available?.download { NSWorkspace.shared.open(url) }
    }

    func showReleaseNotes() {
        if let url = available?.page { NSWorkspace.shared.open(url) }
    }

    /// Downloads, checks and swaps in the new version, then quits so the helper can open it.
    /// `beforeQuit` runs once the new version is ready, just before quitting.
    func install(beforeQuit: @escaping () -> Void) {
        guard let release = available, !installing else { return }
        guard canInstall else { return download() }
        installing = true
        installProblem = nil
        Task {
            do {
                try await UpdateInstaller.install(from: release.download, newerThan: Self.current)
                beforeQuit()
                relaunching = true
                NSApp.terminate(nil)
            } catch {
                installing = false
                installProblem = "Couldn't install: \(error.localizedDescription). Use Download instead."
            }
        }
    }

    /// Version, DMG link and page of a GitHub "latest release" answer (the page if it has no DMG).
    nonisolated static func parse(_ data: Data) -> Release? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { return nil }
        let assets = json["assets"] as? [[String: Any]] ?? []
        let dmg = assets.first { ($0["name"] as? String)?.hasSuffix(".dmg") == true }?["browser_download_url"] as? String
        let page = (json["html_url"] as? String).flatMap(URL.init(string:))
        guard let link = dmg.flatMap(URL.init(string:)) ?? page else { return nil }
        return Release(version: tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV")), download: link, page: page)
    }

    /// Compares numerically: 1.10 is newer than 1.9, and 1.1 equals 1.1.0.
    nonisolated static func isNewer(_ version: String, than other: String) -> Bool {
        let a = version.split(separator: ".").map { Int($0) ?? 0 }
        let b = other.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}
