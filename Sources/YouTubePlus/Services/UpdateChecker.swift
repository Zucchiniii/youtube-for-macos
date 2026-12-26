import AppKit
import Foundation

/// Checks GitHub Releases for a newer build, fetches it in the background, and
/// has it installed on request or when the app quits.
///
/// A launch-time check alone is not much use here: this is the kind of app that
/// gets opened once and left running for weeks, so a version could ship and
/// never be noticed. Checks therefore also run on a slow repeating timer, when
/// the Mac wakes from sleep, and when the app is brought to the front — all
/// funnelled through one throttle so the actual network traffic stays modest.
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    struct Release: Equatable {
        var version: String
        var name: String
        var notes: String
        var page: URL
        var download: URL?
        /// The archive the app installs from, and the signature that proves it.
        var archive: URL?
        var signature: URL?
    }

    @Published private(set) var available: Release?
    @Published private(set) var isChecking = false
    /// An update that is downloaded, verified and waiting to be swapped in.
    @Published private(set) var ready: Release?
    @Published private(set) var isDownloading = false
    /// Whether the notice about `ready` is showing in the window.
    @Published var showsNotice = false
    /// Result of the most recent check, for the Settings window.
    @Published private(set) var status: String?

    private let endpoint = URL(string:
        "https://api.github.com/repos/zucchiniii/youtube-for-macos/releases/latest")!

    /// No more than one network check an hour, however many triggers fire.
    private let minimumInterval: TimeInterval = 3600
    /// How often to look while the app just sits there running.
    private let pollInterval: TimeInterval = 6 * 3600

    private var lastCheck: Date {
        get { UserDefaults.standard.object(forKey: "ytplus.update.lastCheck") as? Date ?? .distantPast }
        set { UserDefaults.standard.set(newValue, forKey: "ytplus.update.lastCheck") }
    }

    /// The version last told about when it has to be installed by hand, and the
    /// one that could not be swapped in, so neither comes up at every launch.
    private var announcedVersion: String? {
        get { UserDefaults.standard.string(forKey: "ytplus.update.announced") }
        set { UserDefaults.standard.set(newValue, forKey: "ytplus.update.announced") }
    }
    private var failedVersion: String? {
        get { UserDefaults.standard.string(forKey: "ytplus.update.failed") }
        set { UserDefaults.standard.set(newValue, forKey: "ytplus.update.failed") }
    }

    private var readyApp: URL?
    /// Where the user is, so a restart can come back to it.
    var currentPage: (() -> URL?)?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    // MARK: - Scheduling

    func start() {
        guard timer == nil else { return }
        // Anything left from last time was never swapped in, and is fetched
        // again rather than trusted after lying around.
        UpdateInstaller.discardDownloads()
        Task { await check(userInitiated: false) }

        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check(userInitiated: false) }
        }
        timer?.tolerance = 600

        let workspace = NSWorkspace.shared.notificationCenter
        observers = [
            // A sleeping Mac's timers do not fire, so waking is its own trigger.
            workspace.addObserver(forName: NSWorkspace.didWakeNotification,
                                  object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.check(userInitiated: false) }
            },
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.check(userInitiated: false) }
            },
        ]
    }

    // MARK: - Checking

    func check(userInitiated: Bool) async {
        if !userInitiated {
            guard Date().timeIntervalSince(lastCheck) > minimumInterval else { return }
        }
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }

        lastCheck = Date()

        var request = URLRequest(url: endpoint)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw AppError.network("No response") }

            // 404 simply means nothing has been released yet.
            if http.statusCode == 404 {
                available = nil
                status = "No releases published yet."
                return
            }
            guard (200..<300).contains(http.statusCode) else {
                throw AppError.network("GitHub returned HTTP \(http.statusCode)")
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String,
                  let pageString = json["html_url"] as? String,
                  let page = URL(string: pageString)
            else { throw AppError.parsing("Unexpected response from GitHub") }

            let assets = json["assets"] as? [[String: Any]] ?? []
            func asset(_ suffix: String) -> URL? {
                assets.first { ($0["name"] as? String)?.hasSuffix(suffix) == true }
                    .flatMap { $0["browser_download_url"] as? String }
                    .flatMap(URL.init(string:))
            }

            let release = Release(
                version: Self.number(from: tag),
                name: json["name"] as? String ?? tag,
                notes: (json["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                page: page,
                download: asset(".dmg"),
                archive: asset(".zip"),
                signature: asset(".zip.sig"))

            if Self.isNewer(release.version, than: currentVersion) {
                available = release
                await prepare(release, userInitiated: userInitiated)
            } else {
                available = nil
                status = "Up to date (\(currentVersion))."
            }
        } catch {
            status = "Could not check: \(error.localizedDescription)"
        }
    }

    // MARK: - Installing

    /// Fetches the update so it is ready before anyone is told about it. Falls
    /// back to a download link when the app cannot install it itself.
    private func prepare(_ release: Release, userInitiated: Bool) async {
        if ready == release { return }
        guard let archive = release.archive, let signature = release.signature,
              UpdateInstaller.canReplaceApp,
              userInitiated || failedVersion != release.version
        else {
            status = "Version \(release.version) is available."
            if !userInitiated { announceIfUnseen(release) }
            return
        }

        status = "Downloading version \(release.version)…"
        isDownloading = true
        defer { isDownloading = false }
        do {
            // Fetching clears out the previous download.
            ready = nil
            readyApp = nil
            readyApp = try await UpdateInstaller.fetch(
                archive: archive, signature: signature, version: release.version)
            ready = release
            status = "Version \(release.version) is ready and installs when you quit."
            if !userInitiated { showsNotice = true }
        } catch {
            // Quiet unless asked for: the next check tries again by itself.
            status = error.localizedDescription
        }
    }

    /// Installs the update now and comes back to the same page.
    func restartToUpdate() {
        guard let release = ready, let app = readyApp else { return }
        showsNotice = false
        do {
            try UpdateInstaller.swapIn(app)
        } catch {
            giveUp(on: release)
            present(release, problem: error.localizedDescription)
            return
        }
        ready = nil
        readyApp = nil
        if let page = currentPage?() {
            UserDefaults.standard.set(["url": page.absoluteString, "date": Date()],
                                      forKey: "ytplus.update.resume")
        }
        UpdateInstaller.relaunchAfterExit()
        NSApp.terminate(nil)
    }

    /// Called as the app quits.
    func installOnQuit() {
        guard let release = ready, let app = readyApp else { return }
        do { try UpdateInstaller.swapIn(app) } catch { giveUp(on: release) }
    }

    /// From here on this version is offered as a download instead.
    private func giveUp(on release: Release) {
        failedVersion = release.version
        ready = nil
        readyApp = nil
        status = "Version \(release.version) has to be installed by hand."
    }

    /// The page to come back to after a restart for an update, once.
    static func takeResumePage() -> URL? {
        let key = "ytplus.update.resume"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        guard let saved = UserDefaults.standard.dictionary(forKey: key),
              let date = saved["date"] as? Date, Date().timeIntervalSince(date) < 120,
              let url = (saved["url"] as? String).flatMap(URL.init(string:)),
              url.scheme == "https", url.host == "www.youtube.com"
        else { return nil }
        return url
    }

    // MARK: - Announcing

    /// Told once per version, not on every check — an update notice that
    /// reappears every six hours is just an interruption.
    private func announceIfUnseen(_ release: Release) {
        guard release.version != announcedVersion else { return }
        announcedVersion = release.version
        present(release)
    }

    /// Offers an update: a restart when it is ready, otherwise the download.
    func present(_ release: Release, problem: String? = nil) {
        let isReady = ready == release
        let alert = NSAlert()
        alert.messageText = "YouTube Plus \(release.version) is \(isReady ? "ready" : "available")"
        let notes = release.notes.replacingOccurrences(of: "**", with: "").prefix(600)
        alert.informativeText = [problem, "You have \(currentVersion).", notes.isEmpty ? nil : String(notes)]
            .compactMap { $0 }.joined(separator: "\n\n")
        alert.addButton(withTitle: isReady ? "Restart Now" : "Download")
        alert.addButton(withTitle: "Later")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if isReady { restartToUpdate() } else { NSWorkspace.shared.open(release.download ?? release.page) }
    }

    /// Shows the outcome of a check the user asked for, including "nothing new".
    func checkAndReport() {
        Task {
            await check(userInitiated: true)
            if let release = available {
                present(release, problem: ready == release ? nil : status)
            } else {
                let alert = NSAlert()
                let failed = status?.hasPrefix("Could not") == true
                alert.messageText = failed ? "Could not check for updates" : "You're up to date"
                alert.informativeText = status ?? "YouTube Plus \(currentVersion) is the latest version."
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
    }

    // MARK: - Versions

    /// Tags get written all sorts of ways — "v2.1", "v.2.1", "release-2.1" —
    /// so everything before the first digit is dropped rather than assuming a
    /// single leading "v".
    static func number(from tag: String) -> String {
        guard let start = tag.firstIndex(where: \.isNumber) else { return tag }
        return String(tag[start...])
    }

    /// Compares dotted version numbers component by component, so 2.10 beats 2.9.
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0.filter(\.isNumber)) ?? 0 }
        let b = current.split(separator: ".").map { Int($0.filter(\.isNumber)) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let left = i < a.count ? a[i] : 0
            let right = i < b.count ? b[i] : 0
            if left != right { return left > right }
        }
        return false
    }
}
