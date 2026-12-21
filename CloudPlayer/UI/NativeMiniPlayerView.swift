import AppKit
import NukeUI
import SwiftUI

/// Floating mini player backed by `AudioEngine`, in two layouts:
/// - **Compact**: small cover on the left, the pill's title / artist / scrubber stack in the middle
///   (transport + shuffle / like replace the title on hover), main-window and focus-mode buttons on the right.
/// - **Cover**: a square of the artwork itself, with the same stack along the bottom and the
///   main-window / focus-mode buttons appearing on hover. Clicking the cover switches between the two.
/// Both show traffic lights on hover: close quits (like the main window), zoom switches layouts,
/// minimise is disabled.
struct NativeMiniPlayerView: View {
    @Bindable var app: AppController
    var onExpand: () -> Void
    var onFocus: () -> Void
    /// Asks the panel to take this content size (top edge stays put).
    var onResize: (CGSize) -> Void

    static let width: CGFloat = 340
    static let compactHeight: CGFloat = 80
    static let cornerRadius: CGFloat = 16

    static func size(cover: Bool) -> CGSize {
        CGSize(width: width, height: cover ? width : compactHeight)
    }

    static let coverModeKey = "miniPlayerCoverMode"

    /// Plain state (persisted by hand) so the switch runs inside our own animation transaction.
    @State private var coverMode = UserDefaults.standard.bool(forKey: Self.coverModeKey)
    @State private var pointerInside = false
    /// AppKit's traffic-light buttons swallow SwiftUI hover, so they report it separately.
    @State private var overTrafficLights = false
    @Namespace private var art

    private var hovering: Bool { pointerInside || overTrafficLights }

    private static let modeAnimation = Animation.spring(response: 0.34, dampingFraction: 0.86)

    var body: some View {
        let track = app.audio.currentTrack
        ZStack {
            if coverMode {
                coverLayout(track: track)
            } else {
                compactLayout(track: track)
            }
        }
        .frame(width: Self.width, height: Self.size(cover: coverMode).height)
        .background(NativeDraggableMaterial())
        .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        )
        .overlay {
            MiniTrafficLights(
                origin: coverMode ? NSPoint(x: 12, y: 12) : NSPoint(x: 9, y: 8),
                onHover: { inside in withAnimation(.easeOut(duration: 0.18)) { overTrafficLights = inside } },
                handler: handleTrafficLight
            )
            .opacity(hovering ? 1 : 0)
            .allowsHitTesting(hovering)
        }
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.18)) { pointerInside = inside }
        }
        // The panel is sized for the larger of the two layouts while switching; pin the card to its top.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.isLivePlaybackVisible, app.isMiniPanelVisible)
        .onAppear { onResize(Self.size(cover: coverMode)) }
    }

    // MARK: Layouts

    private func compactLayout(track: SCTrack?) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Button { setCoverMode(true) } label: {
                artwork(track: track, cornerRadius: 5)
                    .frame(width: 52, height: 52)
            }
            .buttonStyle(.plain)
            .help("Show Cover")

            info(track: track)

            VStack(spacing: 6) {
                windowButtons()
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
    }

    private func coverLayout(track: SCTrack?) -> some View {
        ZStack {
            artwork(track: track, cornerRadius: 0)
                .allowsHitTesting(false)

            // Legibility for the white text / buttons over any artwork.
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.45), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 70)
                    .opacity(hovering ? 1 : 0)
                Spacer(minLength: 0)
                LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 140)
            }
            .allowsHitTesting(false)

            // Click toggles back to compact, drag moves the panel.
            MiniDragClickArea { window in setCoverMode(false, window: window) }
                .help("Show Compact Player")

            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    Spacer()
                    windowButtons()
                }
                .padding(.top, 10)
                .padding(.trailing, 10)
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)

                Spacer(minLength: 0)

                info(track: track)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 14)
            }
            .environment(\.colorScheme, .dark)
        }
    }

    // MARK: Pieces

    private func artwork(track: SCTrack?, cornerRadius: CGFloat) -> some View {
        LazyImage(url: track?.resolvedArtworkURL(size: .large)) { state in
            if let image = state.image {
                image.resizable().aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(.quaternary)
                    .overlay(
                        Image(systemName: "music.note")
                            .font(.system(size: coverMode ? 64 : 18))
                            .foregroundStyle(.secondary)
                    )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .matchedGeometryEffect(id: "artwork", in: art)
    }

    /// The pill's title / artist / scrubber stack; transport (with shuffle / like) takes the
    /// title rows while the pointer is over the player.
    private func info(track: SCTrack?) -> some View {
        NowPlayingInfo(
            audio: app.audio,
            track: track,
            onOpenTrack: { t in onExpand(); app.router.navigate(to: .track(t)) },
            onOpenUser: { u in onExpand(); app.router.navigate(to: .user(u)) },
            showsTransport: hovering && app.audio.hasTrack,
            isLiked: track.map { app.library.isLiked($0.id) } ?? false,
            onToggleLike: track.map { t in { app.toggleLike(t) } }
        )
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func windowButtons() -> some View {
        IconButton(symbol: "pip.exit", size: 11, help: "Open Main Window (⇧⌘M)", action: onExpand)
            .foregroundStyle(.secondary)
        IconButton(
            symbol: "arrow.up.left.and.arrow.down.right",
            size: 11,
            help: "Focus Mode (⇧⌘F)",
            action: onFocus
        )
        .foregroundStyle(.secondary)
        .disabled(!app.audio.hasTrack)
    }

    private func handleTrafficLight(_ type: NSWindow.ButtonType, window: NSWindow?) {
        switch type {
        case .closeButton: NSApp.terminate(nil)
        case .miniaturizeButton: break
        default: setCoverMode(!coverMode, window: window)
        }
    }

    /// Grows the panel before expanding and shrinks it after collapsing, so the card
    /// animates inside a (transparent) window that's always big enough.
    private func setCoverMode(_ cover: Bool, window: NSWindow? = nil) {
        guard cover != coverMode else { return }
        UserDefaults.standard.set(cover, forKey: Self.coverModeKey)
        if cover {
            onResize(Self.size(cover: true))
            // Let the resize settle first; changing the mode in the same pass skipped the animation.
            DispatchQueue.main.async {
                withAnimation(Self.modeAnimation) { coverMode = true } completion: {
                    onResize(Self.size(cover: coverMode))
                }
            }
        } else {
            // The card shrinks out from under a pointer that doesn't move, so no hover-exit
            // arrives until the animation ends. Decide now whether the pointer is still over it.
            if let window {
                let f = window.frame
                let compact = NSRect(x: f.minX, y: f.maxY - Self.compactHeight, width: Self.width, height: Self.compactHeight)
                pointerInside = compact.contains(NSEvent.mouseLocation)
            }
            withAnimation(Self.modeAnimation) { coverMode = false } completion: {
                onResize(Self.size(cover: coverMode))
            }
        }
    }
}

/// Transparent area that moves the panel when dragged and reports a plain click.
private struct MiniDragClickArea: NSViewRepresentable {
    let onClick: (NSWindow?) -> Void

    func makeNSView(context: Context) -> DragClickView { DragClickView() }
    func updateNSView(_ view: DragClickView, context: Context) { view.onClick = onClick }

    final class DragClickView: NSView {
        var onClick: ((NSWindow?) -> Void)?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            let startMouse = NSEvent.mouseLocation
            let startOrigin = window.frame.origin
            var dragged = false
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                if next.type == .leftMouseUp { break }
                let p = NSEvent.mouseLocation
                let dx = p.x - startMouse.x
                let dy = p.y - startMouse.y
                if !dragged, hypot(dx, dy) < 3 { continue }
                dragged = true
                window.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
            }
            if !dragged { onClick?(window) }
        }
    }
}

/// Close / minimise / zoom for the borderless panel, at a fixed spot in the card.
private struct MiniTrafficLights: NSViewRepresentable {
    let origin: NSPoint
    let onHover: (Bool) -> Void
    let handler: (NSWindow.ButtonType, NSWindow?) -> Void

    func makeNSView(context: Context) -> TrafficLightGroup { TrafficLightGroup() }

    func updateNSView(_ view: TrafficLightGroup, context: Context) {
        view.onHover = onHover
        view.handler = handler
        view.disabledTypes = [.miniaturizeButton]
        if view.fixedOrigin != origin {
            view.fixedOrigin = origin
            view.needsLayout = true
        }
    }
}

private final class NativeDraggableEffectView: NSVisualEffectView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

private struct NativeDraggableMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NativeDraggableEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

#if DEBUG
#Preview {
    @Previewable @State var app = AppController.preview()
    NativeMiniPlayerView(app: app, onExpand: {}, onFocus: {}, onResize: { _ in })
}
#endif
