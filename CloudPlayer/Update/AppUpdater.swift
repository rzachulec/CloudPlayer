import AppKit
import Foundation
import Observation
import OSLog

/// Checks GitHub Releases for a newer build on this app's channel and installs it in one click.
///
/// The first install (install.sh) is what clears Gatekeeper for the self-signed app. Updates
/// downloaded here are never quarantined, so they launch without another Gatekeeper prompt.
@MainActor
@Observable
final class AppUpdater {
    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case downloading
        case installing
        case failed(String)
    }

    static let repo = "rzachulec/CloudPlayer"
    static let checkInterval: TimeInterval = 6 * 3600
    private static let autoCheckKey = "cp.update.autoCheck"
    private static let dismissedKey = "cp.update.dismissedID"

    let build: AppBuildInfo
    private(set) var phase: Phase = .idle
    private(set) var available: AvailableUpdate?
    private(set) var lastChecked: Date?
    /// The update the sidebar toast is showing; stays until dismissed or installed.
    private(set) var toastUpdate: AvailableUpdate?

    var autoCheckEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoCheckEnabled, forKey: Self.autoCheckKey)
            scheduleChecks()
        }
    }

    var isSupported: Bool { build.channel != nil }
    var isBusy: Bool { phase == .checking || phase == .downloading || phase == .installing }

    private var checkLoop: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private let logger = Logger(subsystem: "local.cloudplayer", category: "Updater")

    init(build: AppBuildInfo = AppBuildInfo()) {
        self.build = build
        self.autoCheckEnabled = UserDefaults.standard.object(forKey: Self.autoCheckKey) as? Bool ?? true
    }

    func start() {
        guard isSupported else {
            logger.info("Development build: automatic updates disabled")
            return
        }
        scheduleChecks()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.checkIfStale() }
        }
    }

    private func scheduleChecks() {
        checkLoop?.cancel()
        guard isSupported, autoCheckEnabled else { return }
        checkLoop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5)) // let launch settle first
            while !Task.isCancelled {
                await self?.check(userInitiated: false)
                try? await Task.sleep(for: .seconds(Self.checkInterval))
            }
        }
    }

    private func checkIfStale() {
        guard autoCheckEnabled, !isBusy else { return }
        if let last = lastChecked, Date().timeIntervalSince(last) < Self.checkInterval { return }
        Task { await check(userInitiated: false) }
    }

    /// Background checks stay quiet on failure and respect a dismissed version; a manual check
    /// always surfaces the result.
    func check(userInitiated: Bool) async {
        guard let channel = build.channel, !isBusy else { return }
        if !userInitiated {
            await AudioPriorityGate.shared.waitUntilAudioReady()
            guard !Task.isCancelled else { return }
        }
        phase = .checking
        do {
            var request = URLRequest(url: UpdatePolicy.releaseEndpoint(repo: Self.repo, channel: channel))
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("CloudPlayer-Updater", forHTTPHeaderField: "User-Agent")
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 20
            if !userInitiated {
                request.networkServiceType = .background
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                // 404 happens briefly while CI swaps the nightly release.
                throw UpdateError.http(http.statusCode)
            }
            let release = try UpdatePolicy.decoder.decode(GitHubRelease.self, from: data)
            let assetName = UpdatePolicy.assetName(isAppleSilicon: UpdatePolicy.currentMacIsAppleSilicon)
            lastChecked = Date()
            available = UpdatePolicy.evaluate(release: release, current: build, assetName: assetName)
            phase = available == nil ? .upToDate : .idle

            if let update = available {
                logger.info("Update available: \(update.displayVersion, privacy: .public)")
                let dismissed = UserDefaults.standard.string(forKey: Self.dismissedKey)
                if userInitiated || dismissed != update.id {
                    toastUpdate = update
                }
            } else {
                toastUpdate = nil
            }
        } catch {
            logger.notice("Update check failed: \(error.localizedDescription, privacy: .public)")
            phase = userInitiated ? .failed(error.localizedDescription) : .idle
        }
    }

    func dismissToast() {
        guard !isBusy else { return }
        if let id = toastUpdate?.id {
            UserDefaults.standard.set(id, forKey: Self.dismissedKey)
        }
        toastUpdate = nil
        if case .failed = phase { phase = .idle }
    }

    func install() {
        guard let update = available, !isBusy else { return }
        toastUpdate = update
        let target = Bundle.main.bundleURL
        guard UpdateInstaller.canReplace(target) else {
            phase = .failed(UpdateError.notInstalledAsApp.localizedDescription)
            return
        }
        let bundleID = Bundle.main.bundleIdentifier ?? "local.cloudplayer"
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudPlayerUpdate-\(UUID().uuidString)", isDirectory: true)

        phase = .downloading
        Task {
            do {
                let newApp = try await UpdateInstaller.downloadAndVerify(update, workDir: workDir, expectedBundleID: bundleID)
                phase = .installing
                try await UpdateInstaller.swap(newApp: newApp, into: target, workDir: workDir)
                logger.info("Installed \(update.displayVersion, privacy: .public); relaunching")
                UserDefaults.standard.removeObject(forKey: Self.dismissedKey)
                try UpdateInstaller.relaunch(target: target, workDir: workDir)
            } catch {
                logger.error("Update failed: \(error.localizedDescription, privacy: .public)")
                try? FileManager.default.removeItem(at: workDir)
                phase = (error as? UpdateError) == .cancelled ? .idle : .failed(error.localizedDescription)
            }
        }
    }

    func openReleaseNotes() {
        if let url = (toastUpdate ?? available)?.releaseNotesURL {
            NSWorkspace.shared.open(url)
        }
    }
}
