import CryptoKit
import Foundation

/// Fetches an update, checks that it is genuine, and swaps it in for the
/// running app.
///
/// The app is not signed with a paid Developer ID, so macOS cannot vouch for an
/// update. This does: every archive is signed with a private key that never
/// leaves the developer's Mac, and nothing is unpacked unless the signature
/// matches the public half below. Control of the GitHub account alone is not
/// enough to push something to people's Macs.
///
/// A file the app downloads itself is not marked as quarantined the way a
/// browser's is, which is why an update needs no visit to Privacy & Security.
enum UpdateInstaller {
    static let publicKey = "TYmOGi8scBe9U+ZWKw7nAF6201RV+Eu0Dyfmt+pJqOs="

    enum Failure: LocalizedError {
        case download(String), untrusted, damaged(String), swap(String)

        var errorDescription: String? {
            switch self {
            case .download(let detail): return "The update could not be downloaded: \(detail)"
            case .untrusted: return "The update's signature is not valid, so it was not installed."
            case .damaged(let detail): return "The update is damaged: \(detail)"
            case .swap(let detail): return "The update could not be put in place: \(detail)"
            }
        }
    }

    private static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "se.local.skipper")
            .appendingPathComponent("Updates")
    }

    /// Whether the app sits somewhere it can replace itself. It cannot when run
    /// straight from the disk image, or from the read-only copy macOS makes of
    /// a quarantined app.
    static var canReplaceApp: Bool {
        let app = Bundle.main.bundleURL
        return app.pathExtension == "app"
            && !app.path.contains("/AppTranslocation/")
            && FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path)
            && FileManager.default.isWritableFile(atPath: app.path)
    }

    static func discardDownloads() {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - Fetching

    /// Returns the unpacked, verified app, ready to be swapped in.
    static func fetch(archive: URL, signature: URL, version: String) async throws -> URL {
        let data = try await download(archive)
        let encoded = String(decoding: try await download(signature), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let rawKey = Data(base64Encoded: publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: rawKey),
              let signed = Data(base64Encoded: encoded),
              key.isValidSignature(signed, for: data)
        else { throw Failure.untrusted }

        discardDownloads()
        let zip = folder.appendingPathComponent("update.zip")
        let unpacked = folder.appendingPathComponent("unpacked")
        try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: true)
        try data.write(to: zip)
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
        try? FileManager.default.removeItem(at: zip)

        guard let app = try FileManager.default
            .contentsOfDirectory(at: unpacked, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "app" })
        else { throw Failure.damaged("there is no app in it") }

        // An old archive is validly signed too, so what is inside has to be the
        // very version that was announced.
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard info?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
              info?["CFBundleShortVersionString"] as? String == version
        else { throw Failure.damaged("it is not version \(version)") }
        if let needed = info?["LSMinimumSystemVersion"] as? String {
            let parts = needed.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]
            guard ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(
                majorVersion: parts[0], minorVersion: parts[1], patchVersion: parts[2]))
            else { throw Failure.damaged("it needs macOS \(needed)") }
        }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        return app
    }

    private static func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: request) } catch {
            throw Failure.download(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { throw Failure.download("the server did not have it") }
        return data
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure.damaged("\(URL(fileURLWithPath: tool).lastPathComponent) refused it")
        }
    }

    // MARK: - Swapping

    /// Puts the new app where the running one is. The old one is only moved
    /// aside, and goes back if the new one cannot take its place. Replacing a
    /// running app is safe: the process keeps the files it already has open.
    static func swapIn(_ update: URL) throws {
        let files = FileManager.default
        let app = Bundle.main.bundleURL
        do {
            // On the same volume as the app, so both moves are plain renames.
            let scratch = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                        appropriateFor: app, create: true)
            // Holds the old app for a moment, so it is only ever cleaned up
            // while there is an app where there should be one.
            defer { if files.fileExists(atPath: app.path) { try? files.removeItem(at: scratch) } }

            let new = scratch.appendingPathComponent("new.app")
            let old = scratch.appendingPathComponent("old.app")
            try files.copyItem(at: update, to: new)
            try files.moveItem(at: app, to: old)
            do {
                try files.moveItem(at: new, to: app)
            } catch {
                try files.moveItem(at: old, to: app)
                throw error
            }
        } catch {
            throw Failure.swap(error.localizedDescription)
        }
        discardDownloads()
    }

    /// Opens the app again as soon as this process is gone.
    static func relaunchAfterExit() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.1; done; open \"$2\"",
                             "relaunch", String(ProcessInfo.processInfo.processIdentifier),
                             Bundle.main.bundleURL.path]
        try? process.run()
    }
}
