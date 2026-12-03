import AppKit
import SwiftUI

/// "Add to Playlist ▸" submenu: New Playlist… plus every playlist the user owns.
struct AddToPlaylistMenu: View {
    let tracks: [SCTrack]
    @Bindable var app: AppController
    var title = "Add to Playlist"

    var body: some View {
        Menu(title, systemImage: "text.badge.plus") {
            items
        }
        .disabled(tracks.isEmpty)
    }

    @ViewBuilder
    private var items: some View {
        Button("New Playlist…", systemImage: "plus") {
            app.playlistEditor = .create(tracks: tracks)
        }
        let playlists = app.playlists.menuPlaylists
        if !playlists.isEmpty {
            Divider()
            ForEach(playlists, id: \.stableID) { playlist in
                Button {
                    app.playlists.add(tracks, to: playlist)
                } label: {
                    if playlist.isPrivate {
                        Label(playlist.title, systemImage: "lock")
                    } else {
                        Text(playlist.title)
                    }
                }
            }
        } else if !app.playlists.isLoaded {
            Divider()
            Text("Loading playlists…")
        }
    }
}

/// Context-menu items for a playlist / album / station: Edit for your own playlists,
/// Like / Unlike for everything else.
struct PlaylistLikeMenuItems: View {
    let playlist: SCPlaylist
    @Bindable var app: AppController

    var body: some View {
        let me = app.currentUser?.id
        if playlist.isEditable(by: me) {
            Button("Edit Playlist…", systemImage: "pencil") {
                app.playlistEditor = .edit(playlist)
            }
        } else if me != nil, playlist.user?.id != me {
            let liked = app.library.isLiked(playlist)
            Button(liked ? "Unlike" : "Like", systemImage: liked ? "heart.slash" : "heart") {
                app.toggleLike(playlist)
            }
        }
    }
}

/// Icon button for button rows: an ordinary `Button` (so it takes the same glass style as its
/// neighbours, which a SwiftUI `Menu` doesn't) that pops up the Add to Playlist menu below itself.
struct AddToPlaylistButton: View {
    let tracks: [SCTrack]
    @Bindable var app: AppController
    var title = "Add to Playlist"
    /// Short visible label ("Add"); nil shows only the icon. `title` is always the tooltip.
    var label: String? = nil

    @State private var anchor = ShareAnchorBox()

    var body: some View {
        Button(action: showMenu) {
            if let label {
                Label(label, systemImage: "text.badge.plus")
            } else {
                Image(systemName: "text.badge.plus")
            }
        }
        .help(title)
        .disabled(tracks.isEmpty)
        .background(ShareAnchorView(box: anchor))
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let tracks = tracks
        menu.addItem(ClosureMenuItem(title: "New Playlist…", symbol: "plus") {
            app.playlistEditor = .create(tracks: tracks)
        })
        let playlists = app.playlists.menuPlaylists
        if !playlists.isEmpty {
            menu.addItem(.separator())
            for playlist in playlists {
                menu.addItem(ClosureMenuItem(title: playlist.title, symbol: playlist.isPrivate ? "lock" : nil) {
                    app.playlists.add(tracks, to: playlist)
                })
            }
        } else if !app.playlists.isLoaded {
            menu.addItem(.separator())
            let loading = NSMenuItem(title: "Loading playlists…", action: nil, keyEquivalent: "")
            loading.isEnabled = false
            menu.addItem(loading)
        }
        if let view = anchor.view {
            let below = NSPoint(x: 0, y: view.isFlipped ? view.bounds.height + 4 : -4)
            menu.popUp(positioning: nil, at: below, in: view)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }
}

/// NSMenuItem that runs a closure.
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, symbol: String? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func fire() { handler() }
}

/// Sheet for creating a playlist or editing one's title, description and privacy (and deleting it).
struct PlaylistEditorSheet: View {
    let request: PlaylistEditorRequest
    @Bindable var app: AppController
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var description = ""
    @State private var isPrivate = false
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var confirmDelete = false
    @FocusState private var titleFocused: Bool

    private var editing: SCPlaylist? {
        if case .edit(let playlist) = request { return app.playlists.current(playlist) }
        return nil
    }

    private var seedTracks: [SCTrack] {
        if case .create(let tracks) = request { return tracks }
        return []
    }

    private var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(editing == nil ? "New Playlist" : "Edit Playlist")
                .font(.system(size: 17, weight: .bold))

            if !seedTracks.isEmpty {
                HStack(spacing: 10) {
                    CachedArtwork(url: seedTracks[0].resolvedArtworkURL(size: .small), size: 34, cornerRadius: 5)
                    Text(seedTracks.count == 1 ? "Starts with “\(seedTracks[0].title)”" : "Starts with \(seedTracks.count) tracks")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Title").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                TextField("My playlist", text: $title)
                    .textFieldStyle(.roundedBorder)
                    .focused($titleFocused)
                    .onSubmit(save)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Description").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                TextField("Optional", text: $description, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(3...6)
            }

            Toggle(isOn: $isPrivate) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Private")
                    Text("Only you can see a private playlist.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                if editing != nil {
                    Button("Delete Playlist…", role: .destructive) { confirmDelete = true }
                        .disabled(isSaving)
                }
                Spacer()
                if isSaving { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(editing == nil ? "Create" : "Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmedTitle.isEmpty || isSaving)
            }
        }
        .padding(22)
        .frame(width: 400)
        .onAppear {
            if let editing {
                title = editing.title
                description = editing.description ?? ""
                isPrivate = editing.isPrivate
            }
            titleFocused = true
        }
        .confirmationDialog(
            "Delete “\(editing?.title ?? "")”?",
            isPresented: $confirmDelete
        ) {
            Button("Delete Playlist", role: .destructive, action: deletePlaylist)
        } message: {
            Text("This deletes the playlist on SoundCloud for everyone. The tracks themselves aren't affected.")
        }
    }

    private func save() {
        guard !trimmedTitle.isEmpty, !isSaving else { return }
        isSaving = true
        errorMessage = nil
        let desc = description.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { isSaving = false }
            do {
                if let editing {
                    try await app.playlists.updateDetails(of: editing, title: trimmedTitle, description: desc, isPrivate: isPrivate)
                } else {
                    let made = try await app.playlists.create(title: trimmedTitle, description: desc, isPrivate: isPrivate, tracks: seedTracks)
                    // An empty new playlist: open it, ready to be filled.
                    if seedTracks.isEmpty { app.router.navigate(to: .playlist(made)) }
                }
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func deletePlaylist() {
        guard let editing else { return }
        isSaving = true
        errorMessage = nil
        Task {
            defer { isSaving = false }
            do {
                try await app.playlists.delete(editing)
                if case .playlist(let shown) = app.router.current, shown.id == editing.id {
                    app.router.goBack()
                }
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

#if DEBUG
#Preview("Add to playlist") {
    @Previewable @State var app = AppController.preview()
    HStack(spacing: 12) {
        AddToPlaylistButton(tracks: [PreviewData.track], app: app)
        AddToPlaylistButton(tracks: [PreviewData.track], app: app, label: "Add")
    }
    .padding(24)
}

#Preview("New playlist") {
    @Previewable @State var app = AppController.preview()
    PlaylistEditorSheet(request: .create(tracks: Array(PreviewData.tracks.prefix(2))), app: app)
}

#Preview("Edit playlist") {
    @Previewable @State var app = AppController.preview()
    PlaylistEditorSheet(request: .edit(PreviewData.playlist), app: app)
}
#endif
