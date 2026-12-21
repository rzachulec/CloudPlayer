import AppKit
import SwiftUI

/// Up Next drawer. The queue is local, so every part of it is editable:
/// - drag to reorder within Queued, the current context, and Autoplay
/// - right-click (or multi-select and right-click) for Play Now / Play Next / Play Later / Remove
/// - ⌫ removes the selection, double-click / Return plays a row now
struct QueueDrawerView: View {
    @Bindable var app: AppController
    @State private var selection: Set<QueueRow> = []

    private static let contextLimit = 100
    private static let autoplayLimit = 30

    var body: some View {
        let audio = app.audio
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Up Next")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if audio.queue.upcomingCount > 0 {
                    Button("Clear") {
                        selection = []
                        audio.clearUpcoming()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 12))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            List(selection: $selection) {
                if let current = audio.currentTrack {
                    Section("Now Playing") {
                        QueueRowView(track: current, isCurrent: true, onRemove: nil)
                            .tag(QueueRow.nowPlaying)
                    }
                }

                section(.userUpNext, title: "Queued", limit: nil)
                section(.context, title: "From \(audio.queue.contextTitle ?? "Queue")", limit: Self.contextLimit)
                if audio.queue.autoplayEnabled {
                    section(.autoplay, title: "Autoplay", limit: Self.autoplayLimit)
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .contextMenu(forSelectionType: QueueRow.self) { rows in
                menu(for: rows)
            } primaryAction: { rows in
                guard rows.count == 1, case .slot(let slot)? = rows.first else { return }
                selection = []
                audio.playQueued(slot)
            }
            .onDeleteCommand {
                remove(slots(in: selection))
            }

            Divider()

            HStack {
                Toggle(isOn: Binding(
                    get: { audio.queue.autoplayEnabled },
                    set: { audio.setAutoplayEnabled($0) }
                )) {
                    Text("Autoplay similar tracks")
                        .font(.system(size: 12))
                }
                .toggleStyle(.switch)
                .controlSize(.mini)

                Spacer()

                IconButton(
                    symbol: audio.queue.repeatMode == .one ? "repeat.1" : "repeat",
                    size: 12,
                    active: audio.queue.repeatMode != .none,
                    help: "Repeat: \(audio.queue.repeatMode.rawValue)"
                ) { audio.cycleRepeat() }
                    .opacity(audio.queue.repeatMode != .none ? 1 : 0.5)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private func section(_ section: PlaybackQueue.Section, title: String, limit: Int?) -> some View {
        let tracks = app.audio.queue.tracks(in: section)
        if !tracks.isEmpty {
            let shown = limit.map { min($0, tracks.count) } ?? tracks.count
            Section(title) {
                // Rows are identified by section and position: the same track can be queued more
                // than once, and a bare index repeats across sections (the list then reused the
                // first Queued row for the first From Likes one).
                ForEach((0..<shown).map { PlaybackQueue.Slot(section: section, index: $0) }, id: \.self) { slot in
                    QueueRowView(track: tracks[slot.index], isCurrent: false) {
                        remove([slot])
                    }
                    .tag(QueueRow.slot(slot))
                }
                .onMove { source, destination in
                    selection = []
                    app.audio.moveQueued(in: section, fromOffsets: source, toOffset: destination)
                }
                // The context is held as IDs and only its next tracks are loaded: count the rest.
                if section == .context, app.audio.queue.contextIDs.count > shown {
                    Text("\(app.audio.queue.contextIDs.count - shown) more")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .selectionDisabled()
                }
            }
        }
    }

    // MARK: - Context menu

    @ViewBuilder
    private func menu(for rows: Set<QueueRow>) -> some View {
        let audio = app.audio
        let slots = slots(in: rows)
        if rows.count == 1, let row = rows.first, let track = track(for: row) {
            if case .slot(let slot) = row {
                Button("Play Now", systemImage: "play.fill") {
                    selection = []
                    audio.playQueued(slot)
                }
                if slot != PlaybackQueue.Slot(section: .userUpNext, index: 0) {
                    Button("Play Next", systemImage: "text.insert") { moveToUpNext(slots, atFront: true) }
                }
                Button("Play Later", systemImage: "text.line.last.and.arrowtriangle.forward") {
                    moveToUpNext(slots, atFront: false)
                }
                Button("Remove from Queue", systemImage: "minus.circle") { remove(slots) }
                Divider()
            }
            Button("Go to Track", systemImage: "waveform") {
                app.router.navigate(to: .track(track))
            }
            if let user = track.user {
                Button("Go to Artist", systemImage: "person.crop.circle") {
                    app.router.navigate(to: .user(user))
                }
            }
            let liked = app.library.isLiked(track.id)
            Button(liked ? "Unlike" : "Like", systemImage: liked ? "heart.slash" : "heart") {
                app.toggleLike(track)
            }
            if let url = track.permalinkURL {
                Divider()
                ContextShareSubmenu(url: url) {
                    app.showToast("Copied link")
                }
                Button("Open on SoundCloud", systemImage: "safari") {
                    NSWorkspace.shared.open(url)
                }
            }
        } else if !slots.isEmpty {
            let n = slots.count
            Button("Play \(n) Next", systemImage: "text.insert") { moveToUpNext(slots, atFront: true) }
            Button("Play \(n) Later", systemImage: "text.line.last.and.arrowtriangle.forward") {
                moveToUpNext(slots, atFront: false)
            }
            Button("Remove \(n) from Queue", systemImage: "minus.circle") { remove(slots) }
        }
    }

    // MARK: - Helpers

    private func slots(in rows: Set<QueueRow>) -> Set<PlaybackQueue.Slot> {
        Set(rows.compactMap { row in
            if case .slot(let slot) = row { return slot }
            return nil
        })
    }

    private func track(for row: QueueRow) -> SCTrack? {
        switch row {
        case .nowPlaying: return app.audio.currentTrack
        case .slot(let slot): return app.audio.queue.track(at: slot)
        }
    }

    private func remove(_ slots: Set<PlaybackQueue.Slot>) {
        guard !slots.isEmpty else { return }
        selection = []
        app.audio.removeQueued(slots)
    }

    private func moveToUpNext(_ slots: Set<PlaybackQueue.Slot>, atFront: Bool) {
        selection = []
        app.audio.moveQueuedToUpNext(slots, atFront: atFront)
    }
}

/// Selection identity for drawer rows. Positions, not track IDs, so duplicates stay distinct.
private enum QueueRow: Hashable {
    case nowPlaying
    case slot(PlaybackQueue.Slot)
}

private struct QueueRowView: View {
    let track: SCTrack
    let isCurrent: Bool
    let onRemove: (() -> Void)?
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 9) {
            CachedArtwork(url: track.resolvedArtworkURL(size: .small), size: 34, cornerRadius: 4)
            VStack(alignment: .leading, spacing: 1) {
                Text(track.title)
                    .font(.system(size: 12, weight: isCurrent ? .semibold : .medium))
                    .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                Text(track.artistName)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(isHovered ? 1 : 0)
                .help("Remove from queue")
            }
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }
}

#if DEBUG
#Preview {
    @Previewable @State var app = AppController.preview()
    QueueDrawerView(app: app)
        .frame(width: 340, height: 640)
}
#endif
