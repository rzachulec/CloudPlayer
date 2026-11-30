import Foundation

/// Which GitHub release stream a build follows. Baked into Info.plist by CI (`CPUpdateChannel`);
/// local Xcode builds have none, so they never auto-update.
enum UpdateChannel: String, Sendable {
    case stable
    case nightly
}

/// What this running build is, read from Info.plist keys CI writes before signing.
struct AppBuildInfo: Equatable, Sendable {
    var channel: UpdateChannel?
    /// CFBundleShortVersionString (numeric, e.g. "0.2.0").
    var version: String
    /// CFBundleVersion (CI run number).
    var build: String
    /// Full git SHA the build was made from (`CPGitCommit`).
    var commit: String?
    /// Exact release tag for stable builds, including any pre-release suffix (`CPReleaseTag`).
    var releaseTag: String?

    init(channel: UpdateChannel?, version: String, build: String, commit: String?, releaseTag: String?) {
        self.channel = channel
        self.version = version
        self.build = build
        self.commit = commit?.isEmpty == true ? nil : commit
        self.releaseTag = releaseTag?.isEmpty == true ? nil : releaseTag
    }

    init(bundle: Bundle = .main) {
        let info = bundle.infoDictionary ?? [:]
        self.init(
            channel: (info["CPUpdateChannel"] as? String).flatMap(UpdateChannel.init(rawValue:)),
            version: info["CFBundleShortVersionString"] as? String ?? "0",
            build: info["CFBundleVersion"] as? String ?? "0",
            commit: info["CPGitCommit"] as? String,
            releaseTag: info["CPReleaseTag"] as? String
        )
    }

    var shortCommit: String? { commit.map { String($0.prefix(7)) } }

    /// Human-readable, e.g. "0.2.0 (41)" or "Nightly 6f7383d (57)".
    var displayVersion: String {
        switch channel {
        case .nightly:
            return "Nightly \(shortCommit ?? "?") (\(build))"
        case .stable:
            return "\(releaseTag.map { $0.hasPrefix("v") ? String($0.dropFirst()) : $0 } ?? version) (\(build))"
        case nil:
            return "\(version) (\(build)) · development build"
        }
    }
}

/// Subset of the GitHub Releases API payload we need.
struct GitHubRelease: Decodable, Equatable, Sendable {
    struct Asset: Decodable, Equatable, Sendable {
        let name: String
        let browserDownloadUrl: URL
        /// "sha256:<hex>" (GitHub computes this for every uploaded asset).
        let digest: String?
        let size: Int?
    }

    let tagName: String
    let targetCommitish: String
    let name: String?
    let htmlUrl: URL
    let prerelease: Bool
    let assets: [Asset]
}

/// A release newer than the running build, ready to download.
struct AvailableUpdate: Equatable, Identifiable, Sendable {
    /// Stable: the tag. Nightly: the commit SHA. Used to remember a dismissal.
    let id: String
    let channel: UpdateChannel
    let displayVersion: String
    let downloadURL: URL
    let expectedSHA256: String?
    let releaseNotesURL: URL
}

/// Semantic version (major.minor.patch[-prerelease]) with SemVer 2.0 precedence.
struct SemVer: Comparable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: [String]

    init?(_ raw: String) {
        var s = Substring(raw.trimmingCharacters(in: .whitespaces))
        if s.first == "v" || s.first == "V" { s = s.dropFirst() }
        if let plus = s.firstIndex(of: "+") { s = s[..<plus] }
        let pre: [String]
        if let dash = s.firstIndex(of: "-") {
            pre = s[s.index(after: dash)...].split(separator: ".").map(String.init)
            s = s[..<dash]
        } else {
            pre = []
        }
        let nums = s.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard (1...3).contains(nums.count), nums.allSatisfy({ $0 != nil }) else { return nil }
        let n = nums.map { $0! } + Array(repeating: 0, count: 3 - nums.count)
        major = n[0]; minor = n[1]; patch = n[2]
        prerelease = pre
    }

    var description: String {
        "\(major).\(minor).\(patch)" + (prerelease.isEmpty ? "" : "-" + prerelease.joined(separator: "."))
    }

    static func < (a: SemVer, b: SemVer) -> Bool {
        if (a.major, a.minor, a.patch) != (b.major, b.minor, b.patch) {
            return (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch)
        }
        // A pre-release sorts before the release it precedes.
        switch (a.prerelease.isEmpty, b.prerelease.isEmpty) {
        case (true, true), (true, false): return false
        case (false, true): return true
        case (false, false): break
        }
        for (x, y) in zip(a.prerelease, b.prerelease) where x != y {
            switch (Int(x), Int(y)) {
            case let (xi?, yi?): return xi < yi
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return x < y
            }
        }
        return a.prerelease.count < b.prerelease.count
    }

    static func == (a: SemVer, b: SemVer) -> Bool { !(a < b) && !(b < a) }
}

enum UpdatePolicy {
    /// Release asset name for this Mac, matching install.sh.
    static func assetName(isAppleSilicon: Bool) -> String {
        "CloudPlayer-macos-\(isAppleSilicon ? "apple-silicon" : "intel").zip"
    }

    static var currentMacIsAppleSilicon: Bool {
        #if arch(arm64)
        return true
        #else
        // An Intel build running under Rosetta on Apple Silicon should move to the native build.
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 && translated == 1
        #endif
    }

    /// Returns the update to offer, or nil when `release` isn't newer than `current`.
    static func evaluate(release: GitHubRelease, current: AppBuildInfo, assetName: String) -> AvailableUpdate? {
        guard let channel = current.channel,
              let asset = release.assets.first(where: { $0.name == assetName }) else { return nil }

        let id: String
        let display: String
        switch channel {
        case .nightly:
            let remote = release.targetCommitish.lowercased()
            // The nightly release is always created with --target <full sha>.
            guard remote.count == 40, remote.allSatisfy(\.isHexDigit) else { return nil }
            if let mine = current.commit?.lowercased(), mine == remote { return nil }
            id = remote
            display = "Nightly \(remote.prefix(7))"
        case .stable:
            guard let remote = SemVer(release.tagName),
                  let mine = SemVer(current.releaseTag ?? current.version),
                  mine < remote else { return nil }
            id = release.tagName
            display = remote.description
        }

        let sha = asset.digest.flatMap { d -> String? in
            guard d.lowercased().hasPrefix("sha256:") else { return nil }
            return String(d.dropFirst("sha256:".count)).lowercased()
        }
        return AvailableUpdate(
            id: id,
            channel: channel,
            displayVersion: display,
            downloadURL: asset.browserDownloadUrl,
            expectedSHA256: sha,
            releaseNotesURL: release.htmlUrl
        )
    }

    static func releaseEndpoint(repo: String, channel: UpdateChannel) -> URL {
        switch channel {
        case .stable: return URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!
        case .nightly: return URL(string: "https://api.github.com/repos/\(repo)/releases/tags/nightly")!
        }
    }

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()
}
