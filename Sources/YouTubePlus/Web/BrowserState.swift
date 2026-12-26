import SwiftUI
import WebKit

/// Window-level state: what the web view is showing and what the menus can do.
@MainActor
final class BrowserState: ObservableObject {
    @Published var pageTitle = "YouTube"
    @Published var currentVideoID: String?
    @Published var segmentCount = 0
    // Deliberately not @Published: these change four times a second, and
    // republishing them re-evaluates the view — which re-pushed preferences
    // into the page and had it rebuilding the SponsorBlock panel constantly.
    var isPlaying = false
    var isShowingAd = false
    var currentTime: TimeInterval = 0

    @Published var canGoBack = false { didSet { if canGoBack != oldValue { pushChrome() } } }
    @Published var canGoForward = false { didSet { if canGoForward != oldValue { pushChrome() } } }
    @Published var isPlayerFullscreen = false
    /// Whether the video is in the floating Picture-in-Picture window.
    @Published var isPictureInPicture = false

    private weak var webView: WKWebView?
    var onOptionsChanged: (() -> Void)?

    let homeURL = URL(string: "https://www.youtube.com/")!

    private var fullscreenObservers: [NSObjectProtocol] = []
    private var focusObservers: [NSObjectProtocol] = []
    private var keyMonitor: Any?
    private var mouseMonitor: Any?
    private var lastMouseDown: (event: NSEvent, at: NSPoint)?
    private var chromeObservers: [NSObjectProtocol] = []

    init() {
        observeWindowFullscreen()
        observeAppFocus()
        installNavigationShortcuts()
    }

    /// Whether the page currently has a text field focused, reported by the
    /// injected script. Command-arrow must stay caret movement while typing.
    var isEditingText = false

    /// Back and forward are matched on key code rather than character: the
    /// character for a given key depends on the keyboard layout, and on a
    /// Swedish layout the key that types "[" on a US keyboard types "å", so a
    /// ⌘[ shortcut simply never fires. Command-arrow is layout independent and
    /// is the standard macOS back/forward besides. WebKit would otherwise
    /// consume these itself, so they are intercepted ahead of it.
    private func installNavigationShortcuts() {
        let leftArrow: UInt16 = 123
        let rightArrow: UInt16 = 124

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  event.modifierFlags.contains(.command),
                  !event.modifierFlags.contains(.option),
                  event.keyCode == leftArrow || event.keyCode == rightArrow
            else { return event }

            return MainActor.assumeIsolated {
                guard !self.isEditingText else { return event }
                if event.keyCode == leftArrow {
                    guard self.canGoBack else { return event }
                    self.goBack()
                } else {
                    guard self.canGoForward else { return event }
                    self.goForward()
                }
                return nil
            }
        }
    }

    func attach(_ webView: WKWebView) { self.webView = webView }

    func updateNavigationState(_ webView: WKWebView) {
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        if let title = webView.title, !title.isEmpty { pageTitle = title }
    }

    /// Re-sends preferences to the page after a settings change.
    func settingsChanged() { onOptionsChanged?() }

    // MARK: - Navigation

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }
    func reload() { webView?.reload() }
    func goHome() { route(homeURL, browseId: "FEwhat_to_watch") }

    func open(_ url: URL) { webView?.load(URLRequest(url: url)) }

    func openSubscriptions() {
        route(URL(string: "https://www.youtube.com/feed/subscriptions")!, browseId: "FEsubscriptions")
    }
    func openHistory() {
        route(URL(string: "https://www.youtube.com/feed/history")!, browseId: "FEhistory")
    }
    func openWatchLater() {
        route(URL(string: "https://www.youtube.com/playlist?list=WL")!, browseId: "VLWL")
    }

    /// Navigates inside the page, the way YouTube's own sidebar does, rather
    /// than loading a new one — a page load would take a playing video with it
    /// instead of letting it carry on in the miniplayer. Falls back to a load
    /// when YouTube's router is not on the page, such as on a sign-in screen.
    /// The browse ids are fixed strings, so quoting them is safe.
    private func route(_ url: URL, browseId: String) {
        guard let webView, webView.url?.host?.hasSuffix("youtube.com") == true else {
            open(url)
            return
        }
        let path = url.path.isEmpty ? "/" : url.path
        let relative = path + (url.query.map { "?" + $0 } ?? "")
        let js = "window.__ytplus ? __ytplus.navigate('\(relative)', '\(browseId)') : false"
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            if (result as? Bool) != true { self?.open(url) }
        }
    }
    func openTrending() { open(URL(string: "https://www.youtube.com/feed/trending")!) }

    /// Opens whatever YouTube link is on the clipboard.
    @discardableResult
    func openClipboardLink() -> Bool {
        let pasted = NSPasteboard.general.string(forType: .string) ?? ""
        if let id = Self.videoID(from: pasted),
           let url = URL(string: "https://www.youtube.com/watch?v=\(id)") {
            open(url)
            return true
        }
        if let url = URL(string: pasted.trimmingCharacters(in: .whitespacesAndNewlines)),
           url.host?.contains("youtube.com") == true {
            open(url)
            return true
        }
        return false
    }

    func copyCurrentLink(withTime: Bool) {
        guard let id = currentVideoID else { return }
        var link = "https://www.youtube.com/watch?v=\(id)"
        if withTime, currentTime > 1 { link += "&t=\(Int(currentTime))s" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
    }

    /// Where to come back to after a restart: the same page, and the same spot
    /// when that page is a video.
    var resumePage: URL? {
        guard let url = webView?.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        if parts.path == "/watch", currentTime > 1 {
            parts.queryItems = (parts.queryItems ?? []).filter { $0.name != "t" }
                + [URLQueryItem(name: "t", value: "\(Int(currentTime))s")]
        }
        return parts.url
    }

    func openCurrentInBrowser() {
        guard let url = webView?.url else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Player commands

    func togglePlayPause() { evaluate("window.__ytplus && __ytplus.togglePlay()") }

    func togglePictureInPicture() {
        evaluate("window.__ytplus && __ytplus.togglePictureInPicture()")
    }

    func seek(by delta: TimeInterval) {
        evaluate("window.__ytplus && __ytplus.seek(\(max(0, currentTime + delta)))")
    }

    private func evaluate(_ javascript: String) {
        webView?.evaluateJavaScript(javascript, completionHandler: nil)
    }

    // MARK: - Full screen

    func toggleFullscreen() {
        NSApp.keyWindow?.toggleFullScreen(nil)
    }

    private func observeWindowFullscreen() {
        let center = NotificationCenter.default
        fullscreenObservers = [
            center.addObserver(forName: NSWindow.didEnterFullScreenNotification,
                               object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.isPlayerFullscreen = true }
            },
            center.addObserver(forName: NSWindow.didExitFullScreenNotification,
                               object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.isPlayerFullscreen = false }
            },
        ]
    }

    // MARK: - Window without a title bar

    /// YouTube's top row stands in for the title bar. An empty toolbar is what
    /// makes macOS centre the traffic lights in a row of about that height
    /// instead of pinning them to the top edge. A toolbar would stay on screen
    /// as an empty bar in full screen, so it is taken away there.
    func adopt(_ window: NSWindow) {
        guard chromeObservers.isEmpty else { return }
        window.titlebarSeparatorStyle = .none
        showToolbar(in: window)

        let center = NotificationCenter.default
        chromeObservers = [
            center.addObserver(forName: NSWindow.willEnterFullScreenNotification,
                               object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    window?.toolbar = nil
                    self?.pushChrome(fullScreen: true)
                }
            },
            center.addObserver(forName: NSWindow.didExitFullScreenNotification,
                               object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let window else { return }
                    self?.showToolbar(in: window)
                }
            },
        ]
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated { self?.lastMouseDown = (event, NSEvent.mouseLocation) }
            return event
        }
    }

    private func showToolbar(in window: NSWindow) {
        window.toolbar = NSToolbar(identifier: "ytplus")
        window.toolbarStyle = .unified
        // The lights move once the toolbar has been laid out.
        DispatchQueue.main.async { [weak self] in self?.pushChrome() }
    }

    /// Tells the page how much room the traffic lights need, and which of the
    /// back and forward buttons lead anywhere.
    func pushChrome(fullScreen: Bool = false) {
        guard let window = webView?.window else { return }
        var lights = 0
        if !fullScreen, !window.styleMask.contains(.fullScreen),
           let zoom = window.standardWindowButton(.zoomButton) {
            lights = Int(zoom.convert(zoom.bounds, to: nil).maxX.rounded(.up))
        }
        evaluate("window.__ytplus && __ytplus.setChrome({ lights: \(lights), back: \(canGoBack), forward: \(canGoForward) })")
    }

    /// Dragging an empty part of YouTube's top row moves the window. The page
    /// decides what counts as empty; the drag starts from the original press.
    func dragWindow() {
        guard let press = lastMouseDown, let window = webView?.window,
              press.event.window === window, !window.styleMask.contains(.fullScreen),
              NSEvent.pressedMouseButtons & 1 == 1 else { return }
        // The pointer has already moved a little by the time the page says so,
        // so the window catches up first and stays under the pointer.
        let now = NSEvent.mouseLocation
        window.setFrameOrigin(NSPoint(x: window.frame.origin.x + now.x - press.at.x,
                                      y: window.frame.origin.y + now.y - press.at.y))
        window.performDrag(with: press.event)
    }

    // MARK: - Leaving the app

    /// A playing video pops out into the floating window when the app is left —
    /// switched away from, hidden or minimised — and comes back when the app
    /// does. The page only undoes a pop-out it started this way, so one made
    /// with the button or ⌥⌘P stays until it is brought back.
    private func observeAppFocus() {
        let center = NotificationCenter.default
        let away: @Sendable (Notification) -> Void = { [weak self] note in
            Task { @MainActor in
                guard let self else { return }
                if let window = note.object as? NSWindow, window !== self.webView?.window { return }
                self.evaluate("window.__ytplus && __ytplus.popOutForAway()")
            }
        }
        let back: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in self?.returnFromAway() }
        }
        focusObservers = [
            center.addObserver(forName: NSApplication.didResignActiveNotification,
                               object: nil, queue: .main, using: away),
            center.addObserver(forName: NSWindow.didMiniaturizeNotification,
                               object: nil, queue: .main, using: away),
            center.addObserver(forName: NSApplication.didBecomeActiveNotification,
                               object: nil, queue: .main, using: back),
            center.addObserver(forName: NSWindow.didDeminiaturizeNotification,
                               object: nil, queue: .main, using: back),
        ]
    }

    private func returnFromAway() {
        // Coming back to the app while its window is still minimised leaves the
        // video nowhere to return to, so it waits for the window.
        guard NSApp.isActive, let window = webView?.window, !window.isMiniaturized else { return }
        evaluate("window.__ytplus && __ytplus.returnFromAway()")
    }

    /// Accepts a watch URL, a youtu.be link, a /shorts/ link or a bare id.
    static func videoID(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count == 11,
           trimmed.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) {
            return trimmed
        }
        guard let components = URLComponents(string: trimmed) else { return nil }
        if let v = components.queryItems?.first(where: { $0.name == "v" })?.value, v.count == 11 {
            return v
        }
        if components.host?.contains("youtu.be") == true {
            let id = components.path.replacingOccurrences(of: "/", with: "")
            return id.count == 11 ? id : nil
        }
        if components.path.contains("/shorts/") || components.path.contains("/embed/") {
            let id = components.path.split(separator: "/").last.map(String.init) ?? ""
            return id.count == 11 ? id : nil
        }
        return nil
    }
}
