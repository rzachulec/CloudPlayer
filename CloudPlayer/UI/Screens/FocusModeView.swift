import AppKit
import Nuke
import NukeUI
import SwiftUI

/// Full-window distraction-free Focus Mode showing only artwork, title, and artist over a blurred backdrop.
/// - Launched from the Now Playing cover: scales the cover cleanly in and out (`0.72 ↔ 1.0`).
/// - Launched from the media controls pill: pure opacity fade in and out.
struct FocusModeView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var app: AppController
    var cornerRadius: CGFloat = 16
    /// The main window this overlay covers; its close/minimise/zoom are mirrored on hover.
    weak var hostWindow: NSWindow?

    @State private var controlsVisible = false
    @State private var overTrafficLights = false
    @State private var overInfo = false
    @State private var idleTask: Task<Void, Never>?
    @State private var isCoverHovered = false
    @State private var expanded = false

    private var track: SCTrack? { app.focusTrack ?? app.audio.currentTrack }
    private var zoomCover: Bool { app.focusZoomAnimation }

    var body: some View {
        ZStack {
            // Pre-blurred artwork layers drifting under a difference blend
            FocusBackdrop(url: track?.resolvedArtworkURL(size: .small))
                .opacity(expanded ? 1 : 0)

            if let track {
                GeometryReader { geo in
                    let artSize = min(max(min(geo.size.width * 0.50, geo.size.height * 0.56), 180), 500)
                    let dir = app.audio.lastTransitionDirection

                    ZStack {
                        VStack(spacing: 24) {
                            Button {
                                app.exitFocusMode()
                            } label: {
                                CachedArtwork(
                                    url: track.resolvedArtworkURL(size: .large),
                                    size: artSize,
                                    cornerRadius: max(14, artSize * 0.045)
                                )
                                .shadow(color: .black.opacity(colorScheme == .dark ? 0.5 : 0.25), radius: 34, y: 16)
                                .scaleEffect(isCoverHovered && expanded ? 1.012 : 1.0)
                                .animation(.easeOut(duration: 0.18), value: isCoverHovered)
                            }
                            .buttonStyle(.plain)
                            .onHover { isCoverHovered = $0 }
                            .help("Exit Focus Mode (Esc)")
                            .scaleEffect(zoomCover ? (expanded ? 1.0 : 0.72) : 1.0)
                            .opacity(expanded ? 1 : 0)

                            // Same title / artist / scrubber stack as the centre of the player pill,
                            // as wide as the cover.
                            NowPlayingInfo(
                                audio: app.audio,
                                track: track,
                                onOpenTrack: { t in app.exitFocusMode(); app.router.navigate(to: .track(t)) },
                                onOpenUser: { u in app.exitFocusMode(); app.router.navigate(to: .user(u)) },
                                showsTransport: overInfo && expanded
                            )
                            .frame(width: artSize)
                            // Controls only come up when the pointer is near the title, so the
                            // title isn't hidden on every mouse move. A margin makes the target generous.
                            .padding(.horizontal, 24)
                            .padding(.vertical, 18)
                            .contentShape(Rectangle())
                            .onHover { overInfo = $0 }
                            .padding(.horizontal, -24)
                            .padding(.vertical, -18)
                            .opacity(expanded ? 1 : 0)
                            .offset(y: (zoomCover && !expanded) ? 10 : 0)
                        }
                        .id(track.id)
                        .transition(
                            .asymmetric(
                                insertion: .move(edge: dir == .next ? .trailing : .leading).combined(with: .opacity),
                                removal: .move(edge: dir == .next ? .leading : .trailing).combined(with: .opacity)
                            )
                        )
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .animation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.42), value: track.id)
                }
                .padding(.horizontal, 40)
                .padding(.vertical, 36)
            }

            // The overlay hides the main window's traffic lights, so show stand-ins in the
            // same spot that act on the main window, appearing on pointer movement.
            FocusTrafficLights(window: hostWindow) { overTrafficLights = $0 }
                .opacity(controlsVisible && expanded ? 1 : 0)
                .allowsHitTesting(controlsVisible && expanded)
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active: showControlsBriefly()
            case .ended: hideControls()
            }
        }
        .onDisappear { idleTask?.cancel() }
        .onAppear {
            animate(to: true)
        }
        // The info stack is rebuilt per track (`.id`), which can swallow its hover-exit.
        .onChange(of: track?.id) { _, _ in overInfo = false }
        .onChange(of: app.isFocusVisible) { _, visible in
            animate(to: visible)
        }
    }

    private func showControlsBriefly() {
        if !controlsVisible {
            withAnimation(.easeOut(duration: 0.2)) { controlsVisible = true }
        }
        idleTask?.cancel()
        idleTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            // Keep them up while the pointer rests on them.
            if overTrafficLights || overInfo { return }
            hideControls()
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }

    private func hideControls() {
        idleTask?.cancel()
        guard controlsVisible else { return }
        withAnimation(.easeIn(duration: 0.35)) { controlsVisible = false }
    }

    private func animate(to visible: Bool) {
        if zoomCover {
            withAnimation(visible
                ? .spring(response: 0.34, dampingFraction: 0.86)
                : .easeInOut(duration: 0.22)
            ) {
                expanded = visible
            }
        } else {
            withAnimation(visible ? .easeOut(duration: 0.22) : .easeIn(duration: 0.18)) {
                expanded = visible
            }
        }
    }
}

/// Real AppKit traffic-light buttons placed where the host window's own ones sit, wired to that window.
private struct FocusTrafficLights: NSViewRepresentable {
    weak var window: NSWindow?
    let onHover: (Bool) -> Void

    func makeNSView(context: Context) -> TrafficLightGroup {
        TrafficLightGroup()
    }

    func updateNSView(_ view: TrafficLightGroup, context: Context) {
        view.target = window
        view.onHover = onHover
        view.needsLayout = true
    }
}

final class TrafficLightGroup: NSView {
    weak var target: NSWindow?
    var onHover: ((Bool) -> Void)?
    /// When set, buttons call this instead of acting on `target` (e.g. the borderless mini player).
    var handler: ((NSWindow.ButtonType, NSWindow?) -> Void)?
    /// When set, the buttons sit here (standard 20pt spacing) instead of tracking `target`'s own buttons.
    var fixedOrigin: NSPoint?
    /// Buttons shown greyed out and inactive.
    var disabledTypes: Set<NSWindow.ButtonType> = [] {
        didSet { zip(buttons, types).forEach { $0.isEnabled = !disabledTypes.contains($1) } }
    }

    private let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    private var buttons: [NSButton] = []
    private var trackingArea: NSTrackingArea?
    private var mouseInside = false {
        didSet {
            guard mouseInside != oldValue else { return }
            buttons.forEach { $0.needsDisplay = true }
            onHover?(mouseInside)
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        for (index, type) in types.enumerated() {
            guard let button = NSWindow.standardWindowButton(
                type, for: [.titled, .closable, .miniaturizable, .resizable]
            ) else { continue }
            button.tag = index
            button.target = self
            button.action = #selector(pressed(_:))
            addSubview(button)
            buttons.append(button)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// AppKit asks the buttons' superview this to decide whether to draw the ×/–/+ glyphs.
    @objc func _mouseInGroup(_ button: NSButton) -> Bool { mouseInside }

    /// Only the buttons take clicks; the rest of Focus Mode stays interactive underneath.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    override func layout() {
        super.layout()
        for (button, type) in zip(buttons, types) {
            let size = button.frame.size
            if let fixedOrigin {
                button.setFrameOrigin(NSPoint(x: fixedOrigin.x + CGFloat(button.tag) * 20, y: fixedOrigin.y))
            } else if let target, let real = target.standardWindowButton(type), real.window === target {
                let inWindow = real.convert(real.bounds, to: nil)
                button.setFrameOrigin(NSPoint(x: inWindow.minX, y: target.frame.height - inWindow.maxY))
            } else {
                // Fullscreen (the real buttons move into the menu-bar reveal window) or no host:
                // standard spacing from the top-left corner.
                button.setFrameOrigin(NSPoint(x: 20 + CGFloat(button.tag) * 20, y: 18))
            }
            button.setFrameSize(size)
        }
        updateTrackingAreas()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        let group = buttons.reduce(NSRect.null) { $0.union($1.frame) }
        // Replacing an area while the pointer is inside it loses the matching mouseExited,
        // which left the hover stuck "on" and the controls never hiding. Only rebuild when
        // the buttons actually moved, and then resync from the real pointer position.
        if let trackingArea, trackingArea.rect == group { return }
        if let trackingArea { removeTrackingArea(trackingArea) }
        trackingArea = nil
        guard !group.isNull else { return }
        let pointerInside = window.map { group.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
        let area = NSTrackingArea(
            rect: group,
            options: pointerInside
                ? [.mouseEnteredAndExited, .activeAlways, .assumeInside]
                : [.mouseEnteredAndExited, .activeAlways],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
        setMouseInside(pointerInside)
    }

    override func mouseEntered(with event: NSEvent) { setMouseInside(true) }
    override func mouseExited(with event: NSEvent) { setMouseInside(false) }

    /// Defer the SwiftUI callback so state never changes in the middle of a layout pass.
    private func setMouseInside(_ inside: Bool) {
        DispatchQueue.main.async { [weak self] in self?.mouseInside = inside }
    }

    @objc private func pressed(_ sender: NSButton) {
        if let handler {
            handler(types[sender.tag], window)
            return
        }
        guard let target else { return }
        switch types[sender.tag] {
        case .closeButton: target.performClose(nil)
        case .miniaturizeButton: target.miniaturize(nil)
        default: target.toggleFullScreen(nil)
        }
    }
}

/// Animated backdrop: two copies of the artwork, pre-blurred once by Nuke, drift and counter-rotate
/// on top of each other. Their `.difference` leaves crisp creases wherever the two smooth fields cross;
/// that result is applied as luminosity only, so the colours stay the artwork's own.
/// The blur is baked into the decoded bitmap, so per-frame cost is just two transformed textures.
private struct FocusBackdrop: View, Equatable {
    let url: URL?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.url == rhs.url }

    var body: some View {
        ZStack {
            colorScheme == .dark ? Color.black : Color.white
            if let url {
                LazyImage(request: ImageRequest(url: url, processors: [.gaussianBlur(radius: 7)])) { state in
                    if let image = state.image {
                        BlendField(image: image, paused: reduceMotion, inverted: colorScheme == .light)
                    }
                }
                .id(url)
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.45), value: url)
            }
            // Dark mode dims towards black, light mode washes towards white; both get
            // stronger towards the bottom where the title and controls sit.
            LinearGradient(
                colors: colorScheme == .dark
                    ? [.black.opacity(0.14), .black.opacity(0.58)]
                    : [.white.opacity(0.06), .white.opacity(0.5)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .drawingGroup(opaque: true)
        .ignoresSafeArea()
    }
}

private struct BlendField: View {
    let image: Image
    let paused: Bool
    /// Light mode: flip the creases from black to bright so they glow instead of greying out under the white wash.
    let inverted: Bool

    var body: some View {
        GeometryReader { geo in
            // Square big enough that its rotated corners plus the drift never reveal the edges.
            let side = max(geo.size.width, geo.size.height) * 1.75
            TimelineView(.animation(paused: paused)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                let a = layer(side)
                    .rotationEffect(.degrees((t * 5).truncatingRemainder(dividingBy: 360)))
                    .offset(x: cos(t * 0.13) * side * 0.05, y: sin(t * 0.17) * side * 0.05)
                let b = layer(side)
                    .scaleEffect(x: -1, y: 1)
                    .scaleEffect(1 + 0.08 * sin(t * 0.21))
                    .rotationEffect(.degrees((-t * 3.5 + 140).truncatingRemainder(dividingBy: 360)))
                    .offset(x: sin(t * 0.11) * side * 0.05, y: cos(t * 0.15) * side * 0.05)

                ZStack {
                    // Hue and saturation come only from the artwork itself…
                    a
                    // …while the difference of the two layers supplies just the light/dark
                    // structure with its sharp creases. On its own, `.difference` would also
                    // make complementary colours (blue minus white is orange).
                    ZStack {
                        a
                        b.blendMode(.difference)
                    }
                    .compositingGroup()
                    // Inverted, the creases become the brightest lines. Capped a bit below white
                    // so luminosity blending still leaves room for the artwork's hue there.
                    .colorInvert(inverted)
                    .blendMode(.luminosity)
                    .opacity(inverted ? 0.75 : 0.65)
                }
                // Safe to push now: every hue comes from the artwork, so this can't create false colours.
                .saturation(1.4)
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
    }

    private func layer(_ side: CGFloat) -> some View {
        image
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fill)
            .frame(width: side, height: side)
            .clipped()
    }
}

private extension View {
    /// Inverts and slightly darkens, so pure-black creases land at a bright-but-tinted luminance.
    @ViewBuilder
    func colorInvert(_ active: Bool) -> some View {
        if active {
            colorInvert().brightness(-0.12)
        } else {
            self
        }
    }
}
