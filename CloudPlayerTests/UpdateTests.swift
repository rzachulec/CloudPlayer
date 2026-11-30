import Foundation
import XCTest
@testable import CloudPlayer

final class UpdateTests: XCTestCase {
    private let sha = "6f7383d443ac46aa9933252ab7aad4b9b0d5b50e"
    private let newerSHA = "af17017aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    private let asset = "CloudPlayer-macos-apple-silicon.zip"

    private func release(tag: String, commit: String, digest: String? = "sha256:ABCDEF") -> GitHubRelease {
        GitHubRelease(
            tagName: tag,
            targetCommitish: commit,
            name: nil,
            htmlUrl: URL(string: "https://github.com/rzachulec/CloudPlayer/releases/tag/\(tag)")!,
            prerelease: false,
            assets: [
                .init(name: "CloudPlayer-macos-intel.zip",
                      browserDownloadUrl: URL(string: "https://example.com/intel.zip")!, digest: nil, size: 1),
                .init(name: asset,
                      browserDownloadUrl: URL(string: "https://example.com/arm.zip")!, digest: digest, size: 1),
            ]
        )
    }

    func testSemVerOrdering() {
        XCTAssertLessThan(SemVer("0.2.0")!, SemVer("v0.3.0")!)
        XCTAssertLessThan(SemVer("0.9.9")!, SemVer("0.10.0")!)
        XCTAssertLessThan(SemVer("1.0.0-rc.1")!, SemVer("1.0.0")!)
        XCTAssertLessThan(SemVer("1.0.0-rc.2")!, SemVer("1.0.0-rc.10")!)
        XCTAssertLessThan(SemVer("1.0.0-alpha")!, SemVer("1.0.0-alpha.1")!)
        XCTAssertEqual(SemVer("0.1")!, SemVer("0.1.0")!)
        XCTAssertNil(SemVer("nightly"))
        XCTAssertNil(SemVer("1.x.0"))
    }

    func testStableOffersOnlyNewerVersion() {
        let current = AppBuildInfo(channel: .stable, version: "0.2.0", build: "10", commit: sha, releaseTag: "v0.2.0")

        let update = UpdatePolicy.evaluate(release: release(tag: "v0.3.0", commit: "main"), current: current, assetName: asset)
        XCTAssertEqual(update?.id, "v0.3.0")
        XCTAssertEqual(update?.displayVersion, "0.3.0")
        XCTAssertEqual(update?.downloadURL.absoluteString, "https://example.com/arm.zip")
        XCTAssertEqual(update?.expectedSHA256, "abcdef")

        XCTAssertNil(UpdatePolicy.evaluate(release: release(tag: "v0.2.0", commit: "main"), current: current, assetName: asset))
        XCTAssertNil(UpdatePolicy.evaluate(release: release(tag: "v0.1.0", commit: "main"), current: current, assetName: asset))
    }

    func testStablePrereleaseUpgradesToFinal() {
        let rc = AppBuildInfo(channel: .stable, version: "0.3.0", build: "10", commit: nil, releaseTag: "v0.3.0-rc.1")
        XCTAssertNotNil(UpdatePolicy.evaluate(release: release(tag: "v0.3.0", commit: "x"), current: rc, assetName: asset))
    }

    func testNightlyComparesCommits() {
        let current = AppBuildInfo(channel: .nightly, version: "0.1", build: "57", commit: sha, releaseTag: nil)
        XCTAssertNil(UpdatePolicy.evaluate(release: release(tag: "nightly", commit: sha), current: current, assetName: asset))
        XCTAssertNil(UpdatePolicy.evaluate(release: release(tag: "nightly", commit: sha.uppercased()), current: current, assetName: asset))

        let update = UpdatePolicy.evaluate(release: release(tag: "nightly", commit: newerSHA), current: current, assetName: asset)
        XCTAssertEqual(update?.id, newerSHA)
        XCTAssertEqual(update?.displayVersion, "Nightly af17017")

        // A branch name instead of a SHA can't be compared safely.
        XCTAssertNil(UpdatePolicy.evaluate(release: release(tag: "nightly", commit: "main"), current: current, assetName: asset))
    }

    func testNoUpdateWithoutChannelOrAsset() {
        let dev = AppBuildInfo(channel: nil, version: "0.1", build: "1", commit: nil, releaseTag: nil)
        XCTAssertNil(UpdatePolicy.evaluate(release: release(tag: "v9.0.0", commit: sha), current: dev, assetName: asset))

        let stable = AppBuildInfo(channel: .stable, version: "0.2.0", build: "1", commit: nil, releaseTag: nil)
        XCTAssertNil(UpdatePolicy.evaluate(release: release(tag: "v9.0.0", commit: sha), current: stable, assetName: "missing.zip"))
    }

    func testDecodesGitHubPayload() throws {
        let json = """
        {"tag_name":"nightly","target_commitish":"\(sha)","name":"Nightly (6f7383d)",
         "html_url":"https://github.com/rzachulec/CloudPlayer/releases/tag/nightly","prerelease":true,
         "assets":[{"name":"\(asset)","browser_download_url":"https://github.com/x.zip",
                    "digest":"sha256:f83f","size":2289343,"id":1}]}
        """
        let r = try UpdatePolicy.decoder.decode(GitHubRelease.self, from: Data(json.utf8))
        XCTAssertEqual(r.targetCommitish, sha)
        XCTAssertEqual(r.assets.first?.digest, "sha256:f83f")
    }

    func testBuildInfoDisplay() {
        XCTAssertEqual(AppBuildInfo(channel: .nightly, version: "0.1", build: "57", commit: sha, releaseTag: nil).displayVersion,
                       "Nightly 6f7383d (57)")
        XCTAssertEqual(AppBuildInfo(channel: .stable, version: "0.2.0", build: "9", commit: sha, releaseTag: "v0.2.0").displayVersion,
                       "0.2.0 (9)")
    }

    func testSwapScriptReplacesBundle() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cp-swap-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let target = root.appendingPathComponent("Apps/CloudPlayer.app")
        let newApp = root.appendingPathComponent("new/CloudPlayer.app")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try fm.createDirectory(at: newApp, withIntermediateDirectories: true)
        try "old".write(to: target.appendingPathComponent("marker"), atomically: true, encoding: .utf8)
        try "new".write(to: newApp.appendingPathComponent("marker"), atomically: true, encoding: .utf8)

        try await UpdateInstaller.swap(newApp: newApp, into: target, workDir: root)

        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("marker"), encoding: .utf8), "new")
        let leftovers = try fm.contentsOfDirectory(atPath: target.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["CloudPlayer.app"])
    }
}
