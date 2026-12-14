import AppKit
import SwiftUI

/// Subtle inline indicator for `NativeTrackRow` showing offline / downloading state.
struct TrackDownloadIndicator: View {
    let track: SCTrack
    @Bindable var app: AppController

    var body: some View {
        switch app.downloads.state(forTrackID: track.id) {
        case .notDownloaded:
            EmptyView()
        case .queued:
            ProgressView()
                .controlSize(.mini)
                .help("Queued for offline download")
        case .downloading(let progress):
            ZStack {
                Circle()
                    .stroke(.secondary.opacity(0.25), lineWidth: 1.8)
                Circle()
                    .trim(from: 0, to: max(progress, 0.05))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 13, height: 13)
            .help("Downloading (\(Int(progress * 100))%)")
        case .downloaded:
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.tint)
                .help("Available offline")
        case .failed(let message):
            Button {
                app.downloads.retry(track: track)
            } label: {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .help("Download failed: \(message) — click to retry")
        }
    }
}

/// Context-menu items for downloading a track offline or saving its audio file to disk.
struct TrackDownloadMenuItems: View {
    let track: SCTrack
    @Bindable var app: AppController

    var body: some View {
        switch app.downloads.state(forTrackID: track.id) {
        case .notDownloaded:
            Button("Download for Offline", systemImage: "arrow.down.circle") {
                app.downloads.download(track: track)
            }
        case .queued, .downloading:
            Button("Cancel Download", systemImage: "xmark.circle") {
                app.downloads.cancelDownload(trackID: track.id)
            }
        case .downloaded:
            Button("Remove Offline Download", systemImage: "trash", role: .destructive) {
                app.downloads.removeDownloadedTrack(id: track.id)
            }
        case .failed:
            Button("Retry Offline Download", systemImage: "arrow.clockwise") {
                app.downloads.retry(track: track)
            }
            Button("Dismiss Failed Download", systemImage: "xmark.circle") {
                app.downloads.cancelDownload(trackID: track.id)
            }
        }

        Button("Save Audio File…", systemImage: "square.and.arrow.down") {
            app.exportRequest = .track(track)
        }
    }
}

/// Context-menu items for downloading a playlist/album/station offline or exporting it to disk.
struct PlaylistDownloadMenuItems: View {
    let playlist: SCPlaylist
    var resolvedTracks: [SCTrack]? = nil
    @Bindable var app: AppController

    var body: some View {
        switch app.downloads.state(for: playlist) {
        case .notDownloaded:
            Button("Download for Offline", systemImage: "arrow.down.circle") {
                app.downloads.download(playlist: playlist, resolvedTracks: resolvedTracks)
            }
        case .resolving, .downloading:
            Button("Cancel Download", systemImage: "xmark.circle") {
                app.downloads.cancelDownload(playlist: playlist)
            }
        case .partial:
            Button("Resume Offline Download", systemImage: "arrow.down.circle") {
                app.downloads.download(playlist: playlist, resolvedTracks: resolvedTracks)
            }
            Button("Remove Offline Download", systemImage: "trash", role: .destructive) {
                app.downloads.removeDownloadedPlaylist(stableID: playlist.stableID)
            }
        case .downloaded:
            Button("Remove Offline Download", systemImage: "trash", role: .destructive) {
                app.downloads.removeDownloadedPlaylist(stableID: playlist.stableID)
            }
        }

        Button("Save Playlist to Disk…", systemImage: "square.and.arrow.down") {
            app.exportRequest = .playlist(playlist, tracks: resolvedTracks)
        }
    }
}

/// Hero-bar button for `TrackDetailView` that unravels into an inline `App | Disk` Liquid Glass capsule.
struct TrackDownloadActionButton: View {
    let track: SCTrack
    @Bindable var app: AppController
    var compact: Bool = false
    var controlSize: ControlSize = .large

    @State private var isExpanded = false
    @State private var collapseTask: Task<Void, Never>?

    var body: some View {
        let state = app.downloads.state(forTrackID: track.id)
        UnravellingDownloadPill(
            isExpanded: $isExpanded,
            compact: compact,
            controlSize: controlSize,
            collapsedLabel: collapsedLabel(for: state),
            collapsedSymbol: collapsedSymbol(for: state),
            collapsedHelp: helpText(for: state),
            appLabel: appOptionLabel(for: state),
            appSymbol: appOptionSymbol(for: state),
            appHelp: appOptionHelp(for: state),
            appDestructive: state.isDownloaded,
            diskHelp: "Save Audio File to Disk…",
            onApp: { handleAppAction(state) },
            onDisk: { app.exportRequest = .track(track) },
            collapseTask: $collapseTask
        )
    }

    private func collapsedLabel(for state: TrackDownloadState) -> String {
        switch state {
        case .notDownloaded: "Download"
        case .queued: "Queued"
        case .downloading(let progress): "\(Int(progress * 100))%"
        case .downloaded: "Downloaded"
        case .failed: "Retry"
        }
    }

    private func collapsedSymbol(for state: TrackDownloadState) -> String {
        switch state {
        case .notDownloaded: "arrow.down.circle"
        case .queued: "clock"
        case .downloading: "arrow.down.circle"
        case .downloaded: "arrow.down.circle.fill"
        case .failed: "exclamationmark.arrow.trianglehead.counterclockwise.rotate.90"
        }
    }

    private func helpText(for state: TrackDownloadState) -> String {
        switch state {
        case .notDownloaded: "Download to App or Save to Disk"
        case .queued: "Queued for Offline Download — click for options"
        case .downloading(let p): "Downloading (\(Int(p * 100))%) — click for options"
        case .downloaded: "Available Offline — click for options"
        case .failed(let msg): "Download failed: \(msg) — click for options"
        }
    }

    private func appOptionLabel(for state: TrackDownloadState) -> String {
        switch state {
        case .notDownloaded: "App"
        case .queued, .downloading: "Cancel"
        case .downloaded: "Remove"
        case .failed: "Retry"
        }
    }

    private func appOptionSymbol(for state: TrackDownloadState) -> String {
        switch state {
        case .notDownloaded: "arrow.down.circle"
        case .queued, .downloading: "xmark.circle"
        case .downloaded: "trash"
        case .failed: "arrow.clockwise"
        }
    }

    private func appOptionHelp(for state: TrackDownloadState) -> String {
        switch state {
        case .notDownloaded: "Download for Offline Playback in CloudPlayer"
        case .queued, .downloading: "Cancel Offline Download"
        case .downloaded: "Remove Offline Download from CloudPlayer"
        case .failed: "Retry Offline Download"
        }
    }

    private func handleAppAction(_ state: TrackDownloadState) {
        switch state {
        case .notDownloaded:
            app.downloads.download(track: track)
        case .queued, .downloading:
            app.downloads.cancelDownload(trackID: track.id)
        case .downloaded:
            app.downloads.removeDownloadedTrack(id: track.id)
        case .failed:
            app.downloads.retry(track: track)
        }
    }
}

/// Hero-bar button for `CollectionDetailView` that unravels into an inline `App | Disk` Liquid Glass capsule.
struct PlaylistDownloadActionButton: View {
    let playlist: SCPlaylist
    let tracks: [SCTrack]
    @Bindable var app: AppController
    var compact: Bool = false
    var controlSize: ControlSize = .large

    @State private var isExpanded = false
    @State private var collapseTask: Task<Void, Never>?

    var body: some View {
        let state = app.downloads.state(for: playlist)
        let resolved: [SCTrack]? = tracks.isEmpty ? nil : tracks
        UnravellingDownloadPill(
            isExpanded: $isExpanded,
            compact: compact,
            controlSize: controlSize,
            collapsedLabel: collapsedLabel(for: state),
            collapsedSymbol: collapsedSymbol(for: state),
            collapsedHelp: helpText(for: state),
            appLabel: appOptionLabel(for: state),
            appSymbol: appOptionSymbol(for: state),
            appHelp: appOptionHelp(for: state),
            appDestructive: state.isDownloaded,
            diskHelp: "Save Playlist to Disk…",
            onApp: { handleAppAction(state, resolved: resolved) },
            onDisk: { app.exportRequest = .playlist(playlist, tracks: resolved) },
            collapseTask: $collapseTask
        )
    }

    private func collapsedLabel(for state: PlaylistDownloadState) -> String {
        switch state {
        case .notDownloaded: "Download"
        case .resolving: "Preparing…"
        case .downloading(let completed, let total, _): "\(completed)/\(total)"
        case .partial(let downloaded, let total): "\(downloaded)/\(total)"
        case .downloaded: "Downloaded"
        }
    }

    private func collapsedSymbol(for state: PlaylistDownloadState) -> String {
        switch state {
        case .downloaded: "arrow.down.circle.fill"
        default: "arrow.down.circle"
        }
    }

    private func helpText(for state: PlaylistDownloadState) -> String {
        switch state {
        case .notDownloaded: "Download to App or Save to Disk"
        case .resolving: "Preparing playlist download…"
        case .downloading(let done, let total, _): "Downloading \(done) of \(total) tracks — click for options"
        case .partial(let done, let total): "\(done) of \(total) tracks downloaded — click for options"
        case .downloaded: "Available Offline — click for options"
        }
    }

    private func appOptionLabel(for state: PlaylistDownloadState) -> String {
        switch state {
        case .notDownloaded: "App"
        case .resolving, .downloading: "Cancel"
        case .partial: "Resume"
        case .downloaded: "Remove"
        }
    }

    private func appOptionSymbol(for state: PlaylistDownloadState) -> String {
        switch state {
        case .notDownloaded, .partial: "arrow.down.circle"
        case .resolving, .downloading: "xmark.circle"
        case .downloaded: "trash"
        }
    }

    private func appOptionHelp(for state: PlaylistDownloadState) -> String {
        switch state {
        case .notDownloaded: "Download Playlist for Offline Playback in CloudPlayer"
        case .resolving, .downloading: "Cancel Offline Playlist Download"
        case .partial: "Resume Offline Playlist Download"
        case .downloaded: "Remove Offline Playlist Download"
        }
    }

    private func handleAppAction(_ state: PlaylistDownloadState, resolved: [SCTrack]?) {
        switch state {
        case .notDownloaded, .partial:
            app.downloads.download(playlist: playlist, resolvedTracks: resolved)
        case .resolving, .downloading:
            app.downloads.cancelDownload(playlist: playlist)
        case .downloaded:
            app.downloads.removeDownloadedPlaylist(stableID: playlist.stableID)
        }
    }
}

/// Shared unravelling Liquid Glass capsule: single continuous capsule that smoothly morphs in width
/// between its static-width Download state and inline `[ App | Disk ]` options.
private struct UnravellingDownloadPill: View {
    @Binding var isExpanded: Bool
    let compact: Bool
    let controlSize: ControlSize
    let collapsedLabel: String
    let collapsedSymbol: String
    let collapsedHelp: String
    let appLabel: String
    let appSymbol: String
    let appHelp: String
    let appDestructive: Bool
    let diskHelp: String
    let onApp: () -> Void
    let onDisk: () -> Void
    @Binding var collapseTask: Task<Void, Never>?

    @State private var hoveredOption: Option?
    @State private var isCollapsedHovered = false

    private enum Option { case app, disk }

    private var pillHeight: CGFloat { controlSize == .large ? 32 : 26 }
    private var fontSize: CGFloat { controlSize == .large ? 13 : 12 }

    var body: some View {
        HStack(spacing: 0) {
            if isExpanded {
                ViewThatFits(in: .horizontal) {
                    expandedContent(showIcons: !compact)
                    expandedContent(showIcons: false)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .leading)))
            } else {
                collapsedButton
                    .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .leading)))
            }
        }
        .frame(height: pillHeight)
        .liquidGlassCapsule(interactive: true)
        .clipShape(Capsule())
        .animation(.spring(response: 0.30, dampingFraction: 0.80), value: isExpanded)
        .onHover { hovering in
            if hovering {
                collapseTask?.cancel()
                collapseTask = nil
            } else if isExpanded {
                scheduleCollapse()
            }
        }
        .onDisappear {
            collapseTask?.cancel()
            collapseTask = nil
        }
    }

    private var collapsedButton: some View {
        Button {
            collapseTask?.cancel()
            withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                isExpanded = true
            }
        } label: {
            ZStack {
                if !compact {
                    Label("Downloaded", systemImage: "arrow.down.circle.fill")
                        .hidden()
                }
                Label(collapsedLabel, systemImage: collapsedSymbol)
                    .iconOnly(compact)
                    .monospacedDigit()
            }
            .font(.system(size: fontSize, weight: .medium))
            .foregroundStyle(.bannerInk)
            .padding(.horizontal, compact ? 10 : 12)
            .frame(height: pillHeight)
            .background(isCollapsedHovered ? Color.bannerInk.opacity(0.08) : Color.clear)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { isCollapsedHovered = $0 }
        .help(collapsedHelp)
    }

    private func expandedContent(showIcons: Bool) -> some View {
        HStack(spacing: 2) {
            optionButton(
                title: appLabel,
                symbol: showIcons ? appSymbol : nil,
                option: .app,
                destructive: appDestructive,
                help: appHelp
            ) {
                collapseNow()
                onApp()
            }

            Rectangle()
                .fill(.bannerInk.opacity(0.22))
                .frame(width: 1, height: 14)

            optionButton(
                title: "Disk",
                symbol: showIcons ? "square.and.arrow.down" : nil,
                option: .disk,
                destructive: false,
                help: diskHelp
            ) {
                collapseNow()
                onDisk()
            }
        }
        .padding(.horizontal, 4)
        .fixedSize()
    }

    private func optionButton(
        title: String,
        symbol: String?,
        option: Option,
        destructive: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = hoveredOption == option
        return Button(action: action) {
            Group {
                if let symbol {
                    Label(title, systemImage: symbol)
                } else {
                    Text(title)
                }
            }
            .font(.system(size: controlSize == .large ? 12.5 : 11.5, weight: .medium))
            .foregroundStyle(destructive && isHovered ? AnyShapeStyle(.red) : AnyShapeStyle(.bannerInk))
            .padding(.horizontal, symbol == nil ? 9 : 10)
            .frame(height: controlSize == .large ? 24 : 20)
            .background {
                if isHovered {
                    Capsule()
                        .fill(.bannerInk.opacity(0.14))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { over in
            hoveredOption = over ? option : (hoveredOption == option ? nil : hoveredOption)
        }
        .help(help)
    }

    private func collapseNow() {
        collapseTask?.cancel()
        collapseTask = nil
        hoveredOption = nil
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            isExpanded = false
        }
    }

    private func scheduleCollapse() {
        collapseTask?.cancel()
        collapseTask = Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                collapseNow()
            }
        }
    }
}
