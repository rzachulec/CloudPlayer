import AVKit
import NukeUI
import Observation
import SwiftUI
import UIKit

enum iOSTab: Hashable {
    case home, likes, library, search, downloads
}

enum iOSRoute: Hashable {
    case profile(SCUser)
    case trackDetail(SCTrack)
}

@MainActor
@Observable
final class iOSNavCoordinator {
    var selectedTab: iOSTab = .home
    var homePath = NavigationPath()
    var likesPath = NavigationPath()
    var libraryPath = NavigationPath()
    var searchPath = NavigationPath()
    var downloadsPath = NavigationPath()

    var addToPlaylistTrack: SCTrack?
    var showNowPlaying = false
    var showSettings = false

    func openProfile(_ user: SCUser) {
        if showNowPlaying {
            showNowPlaying = false
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(220))
                self.push(.profile(user))
            }
        } else {
            push(.profile(user))
        }
    }

    func openTrackDetail(_ track: SCTrack) {
        if showNowPlaying {
            showNowPlaying = false
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(220))
                self.push(.trackDetail(track))
            }
        } else {
            push(.trackDetail(track))
        }
    }

    private func push(_ route: iOSRoute) {
        switch selectedTab {
        case .home: homePath.append(route)
        case .likes: likesPath.append(route)
        case .library: libraryPath.append(route)
        case .search: searchPath.append(route)
        case .downloads: downloadsPath.append(route)
        }
    }
}

extension View {
    func iOSRouteDestinations(controller: AppController, nav: iOSNavCoordinator) -> some View {
        self.navigationDestination(for: iOSRoute.self) { route in
            switch route {
            case .profile(let user):
                iOSProfileView(controller: controller, user: user, nav: nav)
            case .trackDetail(let track):
                iOSTrackDetailView(controller: controller, track: track, nav: nav)
            }
        }
    }

    @ViewBuilder
    func iOSMiniPlayerInset(hasTrack: Bool) -> some View {
        if #available(iOS 26.0, *) {
            self
        } else {
            self.contentMargins(.bottom, hasTrack ? 70 : 0, for: .scrollContent)
        }
    }

    func iOSGlassPillButton(prominent: Bool = false) -> some View {
        modifier(iOSLiquidGlassPillButtonModifier(prominent: prominent))
    }

    func iOSGlassCircleButton(prominent: Bool = false) -> some View {
        modifier(iOSLiquidGlassCircleButtonModifier(prominent: prominent))
    }

    func iOSGlassCapsule(interactive: Bool = true) -> some View {
        modifier(iOSLiquidGlassCapsuleModifier(interactive: interactive))
    }
}

struct iOSLiquidGlassPillButtonModifier: ViewModifier {
    let prominent: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if prominent {
                content
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
            } else {
                content
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
            }
        } else {
            if prominent {
                content
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
            } else {
                content
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
            }
        }
    }
}

struct iOSLiquidGlassCircleButtonModifier: ViewModifier {
    let prominent: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if prominent {
                content
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
            } else {
                content
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
            }
        } else {
            if prominent {
                content
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
            } else {
                content
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.circle)
            }
        }
    }
}

struct iOSLiquidGlassCapsuleModifier: ViewModifier {
    var interactive: Bool = true

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(interactive ? .regular.interactive() : .regular, in: .capsule)
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.16), radius: 8, y: 2)
        }
    }
}

struct iOSPlayShuffleBar: View {
    let onPlay: () -> Void
    let onShuffle: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPlay) {
                Label("Play", systemImage: "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
            }
            .iOSGlassPillButton(prominent: true)

            Button(action: onShuffle) {
                Label("Shuffle", systemImage: "shuffle")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .iOSGlassPillButton(prominent: false)
        }
    }
}

struct iOSSectionHeader: View {
    let title: String
    var actionTitle: String? = nil
    var onAction: (() -> Void)? = nil

    var body: some View {
        HStack {
            Text(title)
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)
                .textCase(nil)
            Spacer()
            if let actionTitle, let onAction {
                Button(actionTitle, action: onAction)
                    .font(.subheadline)
                    .textCase(nil)
            }
        }
    }
}

enum iOSHaptics {
    @MainActor static func light() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    @MainActor static func medium() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    @MainActor static func soft() {
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
    }

    @MainActor static func selection() {
        UISelectionFeedbackGenerator().selectionChanged()
    }
}

func formatDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded(.down))
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    if h > 0 {
        return String(format: "%d:%02d:%02d", h, m, s)
    }
    return String(format: "%d:%02d", m, s)
}

func formatCompactCount(_ value: Int) -> String {
    if value >= 1_000_000 {
        return String(format: "%.1fM", Double(value) / 1_000_000)
    } else if value >= 1_000 {
        return String(format: "%.1fK", Double(value) / 1_000)
    }
    return "\(value)"
}

func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

/// Defers the very first `AVRoutePickerView` instantiation until after the sheet slide-up
/// finishes so AVKit's first-time MediaRemote XPC init never stalls the Now Playing transition.
struct iOSAirPlayButton: View {
    var tintColor: UIColor = .secondaryLabel
    var activeTintColor: UIColor = .tintColor

    @State private var isPickerMounted = Self.hasWarmedPicker
    @MainActor private static var hasWarmedPicker = false

    var body: some View {
        Group {
            if isPickerMounted {
                iOSRoutePickerRepresentable(tintColor: tintColor, activeTintColor: activeTintColor)
            } else {
                Image(systemName: "airplayaudio")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(Color(uiColor: tintColor))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            guard !isPickerMounted else { return }
            try? await Task.sleep(for: .milliseconds(360))
            guard !Task.isCancelled else { return }
            Self.hasWarmedPicker = true
            isPickerMounted = true
        }
    }
}

private struct iOSRoutePickerRepresentable: UIViewRepresentable {
    var tintColor: UIColor
    var activeTintColor: UIColor

    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = tintColor
        view.activeTintColor = activeTintColor
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = tintColor
        uiView.activeTintColor = activeTintColor
    }
}

struct iOSArtworkThumb: View {
    let url: URL?
    var size: CGFloat = 48
    var cornerRadius: CGFloat = 6

    var body: some View {
        LazyImage(url: url) { state in
            if let image = state.image {
                image.resizable().scaledToFill()
            } else {
                ZStack {
                    Color.secondary.opacity(0.15)
                    Image(systemName: "music.note")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct iOSAvatarThumb: View {
    let url: URL?
    var size: CGFloat = 44

    var body: some View {
        LazyImage(url: url) { state in
            if let image = state.image {
                image.resizable().scaledToFill()
            } else {
                ZStack {
                    Color.secondary.opacity(0.15)
                    Image(systemName: "person.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

struct iOSTrackRow: View {
    let controller: AppController
    let track: SCTrack
    var nav: iOSNavCoordinator? = nil
    var onRemoveFromPlaylist: (() -> Void)? = nil
    let onPlay: () -> Void

    var body: some View {
        let isCurrent = controller.audio.currentTrack?.id == track.id
        let isLiked = controller.library.isLiked(track.id)
        let dlState = controller.downloads.state(forTrackID: track.id)

        Button {
            iOSHaptics.light()
            onPlay()
        } label: {
            HStack(spacing: 12) {
                iOSArtworkThumb(url: track.resolvedArtworkURL(size: .small), size: 46)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        if isCurrent {
                            Image(systemName: controller.audio.isPlaying ? "waveform" : "pause.fill")
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                        }
                        Text(track.title)
                            .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                            .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 6) {
                        Text(track.artistName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if dlState.isDownloaded {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.green)
                        } else if case .downloading(let pct) = dlState {
                            Text("\(Int(pct * 100))%")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                }

                Spacer(minLength: 8)

                Text(formatDuration(track.durationSeconds))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                iOSHaptics.soft()
                controller.audio.enqueueNext(track)
                controller.showToast("Playing “\(track.title)” next", artworkURL: track.resolvedArtworkURL(size: .small))
            } label: {
                Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }

            Button {
                iOSHaptics.soft()
                controller.audio.enqueueLater(track)
                controller.showToast("Added “\(track.title)” to queue", artworkURL: track.resolvedArtworkURL(size: .small))
            } label: {
                Label("Add to Queue", systemImage: "text.append")
            }

            if let nav {
                Button {
                    nav.addToPlaylistTrack = track
                } label: {
                    Label("Add to Playlist…", systemImage: "text.badge.plus")
                }

                Button {
                    nav.openTrackDetail(track)
                } label: {
                    Label("Track Details & Comments", systemImage: "bubble.left.and.text.bubble.right")
                }

                if let artist = track.user {
                    Button {
                        nav.openProfile(artist)
                    } label: {
                        Label("Go to Artist", systemImage: "person.circle")
                    }
                }
            }

            Button {
                iOSHaptics.light()
                controller.toggleLike(track)
            } label: {
                Label(isLiked ? "Unlike" : "Like", systemImage: isLiked ? "heart.slash" : "heart")
            }

            if dlState.isDownloaded {
                Button(role: .destructive) {
                    controller.downloads.removeDownloadedTrack(id: track.id)
                } label: {
                    Label("Remove Download", systemImage: "trash")
                }
            } else if dlState.isActive {
                Button {
                    controller.downloads.cancelDownload(trackID: track.id)
                } label: {
                    Label("Cancel Download", systemImage: "xmark.circle")
                }
            } else {
                Button {
                    controller.downloads.download(track: track)
                } label: {
                    Label("Download for Offline", systemImage: "arrow.down.circle")
                }
            }

            if let onRemoveFromPlaylist {
                Divider()
                Button(role: .destructive, action: onRemoveFromPlaylist) {
                    Label("Remove from Playlist", systemImage: "minus.circle")
                }
            }

            if let url = track.permalinkURL {
                ShareLink(item: url) {
                    Label("Share Link", systemImage: "square.and.arrow.up")
                }
            }
        }
    }
}

struct iOSPlaylistRow: View {
    let playlist: SCPlaylist

    var body: some View {
        HStack(spacing: 12) {
            iOSArtworkThumb(url: playlist.resolvedArtworkURL(size: .small), size: 50, cornerRadius: 8)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(playlist.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    if playlist.isPrivate {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(playlist.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

struct iOSUserRow: View {
    let user: SCUser

    var body: some View {
        HStack(spacing: 12) {
            iOSAvatarThumb(url: user.avatarURL(size: .small), size: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(user.displayName)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    if user.verified == true {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                HStack(spacing: 8) {
                    Text("@\(user.username)")
                    if let followers = user.followersCount, followers > 0 {
                        Text("· \(formatCompactCount(followers)) followers")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
    }
}

// MARK: - Add to Playlist & Playlist Editor

struct iOSAddToPlaylistSheet: View {
    let controller: AppController
    let track: SCTrack
    @Environment(\.dismiss) private var dismiss

    @State private var showCreateNew = false

    var body: some View {
        NavigationStack {
            List {
                Button {
                    showCreateNew = true
                } label: {
                    Label("New Playlist…", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                }
                .iOSGlassPillButton(prominent: true)
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 12, trailing: 16))
                .listRowSeparator(.hidden)

                if !controller.playlists.owned.isEmpty {
                    Section {
                        ForEach(controller.playlists.owned, id: \.stableID) { playlist in
                            Button {
                                iOSHaptics.light()
                                controller.playlists.add([track], to: playlist)
                                dismiss()
                            } label: {
                                iOSPlaylistRow(playlist: playlist)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 62 }
                        }
                    } header: {
                        iOSSectionHeader(title: "Your Playlists")
                    }
                } else {
                    Text("You don't have any playlists yet.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .navigationTitle("Add to Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .sheet(isPresented: $showCreateNew) {
                iOSPlaylistEditorSheet(controller: controller, request: .create(tracks: [track])) {
                    dismiss()
                }
            }
        }
    }
}

struct iOSPlaylistEditorSheet: View {
    let controller: AppController
    let request: PlaylistEditorRequest
    var onSaved: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var descriptionText = ""
    @State private var isPrivate = false
    @State private var isSaving = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Details") {
                    TextField("Playlist Title", text: $title)
                    TextField("Description (optional)", text: $descriptionText, axis: .vertical)
                        .lineLimit(3...6)
                    Toggle("Private Playlist", isOn: $isPrivate)
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(isEditing ? "Edit Playlist" : "New Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "Saving…" : "Save") {
                        Task { await save() }
                    }
                    .disabled(isSaving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if case .edit(let pl) = request {
                    title = pl.title
                    descriptionText = pl.description ?? ""
                    isPrivate = pl.isPrivate
                }
            }
        }
    }

    private var isEditing: Bool {
        if case .edit = request { return true }
        return false
    }

    private func save() async {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        do {
            switch request {
            case .create(let tracks):
                _ = try await controller.playlists.create(
                    title: trimmedTitle,
                    description: descriptionText,
                    isPrivate: isPrivate,
                    tracks: tracks
                )
            case .edit(let playlist):
                try await controller.playlists.updateDetails(
                    of: playlist,
                    title: trimmedTitle,
                    description: descriptionText,
                    isPrivate: isPrivate
                )
            }
            iOSHaptics.medium()
            onSaved?()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
