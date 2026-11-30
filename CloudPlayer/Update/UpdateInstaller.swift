import AppKit
import CryptoKit
import Foundation

enum UpdateError: LocalizedError, Equatable {
    case http(Int)
    case noBuildForThisMac
    case checksumMismatch
    case badArchive
    case wrongApp
    case signatureInvalid
    case notInstalledAsApp
    case cancelled
    case swapFailed(String)

    var errorDescription: String? {
        switch self {
        case .http(let code): return "GitHub returned HTTP \(code)."
        case .noBuildForThisMac: return "The release has no build for this Mac."
        case .checksumMismatch: return "The download was corrupted (checksum mismatch)."
        case .badArchive: return "The download isn't a valid CloudPlayer archive."
        case .wrongApp: return "The download contains a different app."
        case .signatureInvalid: return "The downloaded app's signature doesn't verify."
        case .notInstalledAsApp:
            return "CloudPlayer is running from a temporary location. Move it to Applications (or reinstall with install.sh) and try again."
        case .cancelled: return "Update cancelled."
        case .swapFailed(let detail):
            return detail.isEmpty ? "Couldn't replace the app." : "Couldn't replace the app: \(detail)"
        }
    }
}

/// Downloads, verifies and swaps in a new CloudPlayer.app, then relaunches.
/// Does the same steps as install.sh, so the result is identical to a manual reinstall.
enum UpdateInstaller {
    /// Downloads and unpacks the update. Returns the verified new .app inside `workDir`.
    static func downloadAndVerify(_ update: AvailableUpdate, workDir: URL, expectedBundleID: String) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

        var request = URLRequest(url: update.downloadURL)
        request.setValue("CloudPlayer-Updater", forHTTPHeaderField: "User-Agent")
        let (tmp, response) = try await URLSession.shared.download(for: request)
        let zip = workDir.appendingPathComponent("CloudPlayer.zip")
        try? fm.removeItem(at: zip)
        try fm.moveItem(at: tmp, to: zip)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw UpdateError.http(http.statusCode)
        }

        if let expected = update.expectedSHA256 {
            let data = try Data(contentsOf: zip, options: .mappedIfSafe)
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else { throw UpdateError.checksumMismatch }
        }

        let unpacked = workDir.appendingPathComponent("unpacked", isDirectory: true)
        try? fm.removeItem(at: unpacked)
        guard try await run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path]).status == 0 else {
            throw UpdateError.badArchive
        }
        let app = unpacked.appendingPathComponent("CloudPlayer.app", isDirectory: true)
        guard fm.fileExists(atPath: app.path) else { throw UpdateError.badArchive }
        guard Bundle(url: app)?.bundleIdentifier == expectedBundleID else { throw UpdateError.wrongApp }
        guard try await run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]).status == 0 else {
            throw UpdateError.signatureInvalid
        }
        // URLSession downloads aren't quarantined in an unsandboxed app, but be sure: a quarantined
        // self-signed app would be blocked by Gatekeeper on relaunch.
        _ = try? await run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", app.path])
        return app
    }

    /// Replaces `target` with `newApp`. Asks for an administrator password only when the install
    /// location isn't writable (e.g. install.sh used sudo); afterwards the app belongs to the user,
    /// so later updates don't prompt again.
    static func swap(newApp: URL, into target: URL, workDir: URL) async throws {
        let script = workDir.appendingPathComponent("swap.sh")
        try swapScript.write(to: script, atomically: true, encoding: .utf8)

        let fm = FileManager.default
        let parent = target.deletingLastPathComponent().path
        let needsAdmin = !fm.isWritableFile(atPath: parent) || !fm.isWritableFile(atPath: target.path)
        let owner = "\(getuid()):\(getgid())"

        let result: (status: Int32, stderr: String)
        if needsAdmin {
            result = try await run("/usr/bin/osascript", [
                "-e", "on run argv",
                "-e", "do shell script \"/bin/sh \" & quoted form of item 1 of argv & \" \" & quoted form of item 2 of argv & \" \" & quoted form of item 3 of argv & \" \" & quoted form of item 4 of argv with prompt \"CloudPlayer needs your password to install the update.\" with administrator privileges",
                "-e", "end run",
                script.path, target.path, newApp.path, owner,
            ])
            if result.status != 0, result.stderr.contains("-128") { throw UpdateError.cancelled }
        } else {
            result = try await run("/bin/sh", [script.path, target.path, newApp.path, owner])
        }
        guard result.status == 0 else {
            throw UpdateError.swapFailed(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        // Belt and braces: the installed bundle must belong to us, never root.
        guard isOwnedByCurrentUser(target) else {
            throw UpdateError.swapFailed("the installed app isn't owned by your user account")
        }
    }

    /// True when every item in the bundle is owned by the current user.
    static func isOwnedByCurrentUser(_ url: URL) -> Bool {
        let uid = getuid()
        let fm = FileManager.default
        func owned(_ path: String) -> Bool {
            (try? fm.attributesOfItem(atPath: path))?[.ownerAccountID] as? NSNumber == NSNumber(value: uid)
        }
        guard owned(url.path) else { return false }
        let walker = fm.enumerator(atPath: url.path)
        while let rel = walker?.nextObject() as? String {
            if !owned(url.appendingPathComponent(rel).path) { return false }
        }
        return true
    }

    /// Starts a detached helper that waits for this process to exit, opens the new app and cleans up,
    /// then quits.
    @MainActor
    static func relaunch(target: URL, workDir: URL) throws {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = [
            "-c",
            #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; /usr/bin/open "$2"; rm -rf "$3""#,
            "cloudplayer-relaunch",
            String(ProcessInfo.processInfo.processIdentifier),
            target.path,
            workDir.path,
        ]
        try helper.run()
        NSApp.terminate(nil)
    }

    /// Bundles running from App Translocation or a disk image can't be replaced in place.
    static func canReplace(_ bundleURL: URL) -> Bool {
        let path = bundleURL.path
        return path.hasSuffix(".app") && !path.contains("/AppTranslocation/") && !path.hasPrefix("/Volumes/")
    }

    // usage: swap.sh <target.app> <new.app> <uid:gid>
    static let swapScript = """
    #!/bin/sh
    set -u
    target="$1"; new="$2"; owner="$3"
    staged="$target.cp-update"
    old="$target.cp-old"
    rm -rf "$staged" "$old"
    if ! /usr/bin/ditto "$new" "$staged"; then
      rm -rf "$staged"; echo "copying the new version failed" >&2; exit 1
    fi
    /usr/bin/xattr -dr com.apple.quarantine "$staged" 2>/dev/null
    # Run with administrator rights: hand the bundle to the user before it goes live, so nothing
    # root-owned is left behind (and the next update needs no password). Refuse to continue otherwise.
    if [ "$(id -u)" = 0 ]; then
      uid="${owner%%:*}"
      if ! /usr/sbin/chown -R "$owner" "$staged" || [ -n "$(/usr/bin/find "$staged" ! -user "$uid" -print -quit)" ]; then
        rm -rf "$staged"; echo "couldn't hand the new version back to your user account" >&2; exit 1
      fi
    fi
    if ! mv "$target" "$old"; then
      rm -rf "$staged"; echo "moving the current version aside failed" >&2; exit 1
    fi
    if ! mv "$staged" "$target"; then
      mv "$old" "$target"; rm -rf "$staged"; echo "moving the new version into place failed" >&2; exit 1
    fi
    rm -rf "$old"
    exit 0
    """

    @discardableResult
    static func run(_ tool: String, _ args: [String]) async throws -> (status: Int32, stderr: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        p.standardError = errPipe
        return try await withCheckedThrowingContinuation { cont in
            p.terminationHandler = { proc in
                let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                cont.resume(returning: (proc.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
            do { try p.run() } catch { cont.resume(throwing: error) }
        }
    }
}
