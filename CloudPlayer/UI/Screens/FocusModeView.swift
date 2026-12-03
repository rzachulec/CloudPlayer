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
    /// Where the cover sits, in the overlay's coordinates, so the backdrop can embed it there.
    @State private var coverFrame: CGRect = .zero
    /// When the cover last came to rest (after entering or a track change). Until then the
    /// regular cover view is shown, because it carries the zoom and slide animations; afterwards
    /// the backdrop's embedded, melting copy takes over and the view only shows on hover.
    @State private var coverSettledAt: Date?
    /// Drives the smear pulling back towards the cover while it's hovered.
    @State private var coverHover = CoverHoverRamp()
    @State private var settleTask: Task<Void, Never>?
    /// Dark or light, picked from the cover's brightness (see `CoverTone`), so the backdrop's wash
    /// works with the cover instead of against it. Nil for mid-tone covers: the system setting.
    /// Kept while the next track's cover is measured, so a track change doesn't flicker.
    @State private var coverScheme: ColorScheme?
    /// Whether the backdrop's embedded copy of the cover is built (`EmbeddedCoverReadyKey`): the
    /// cover view only hands over to it then.
    @State private var embeddedReady = false

    private var track: SCTrack? { app.focusTrack ?? app.audio.currentTrack }
    private var zoomCover: Bool { app.focusZoomAnimation }

    var body: some View {
        content
            .environment(\.colorScheme, coverScheme ?? colorScheme)
            // Materials (the transport controls' backing) follow the window's appearance, not the
            // SwiftUI environment, so the overlay window takes the cover's scheme too.
            .background(WindowAppearance(scheme: coverScheme))
            .task(id: track?.resolvedArtworkURL(size: .small)) {
                guard let url = track?.resolvedArtworkURL(size: .small),
                      let image = try? await ImagePipeline.shared.image(for: url) else { return }
                let scheme = await Task.detached(priority: .utility) { CoverTone.scheme(for: image) }.value
                withAnimation(.easeInOut(duration: 0.45)) { coverScheme = scheme }
            }
    }

    private var content: some View {
        ZStack {
            // Pre-blurred artwork folding into moving regions of its own colours
            FocusBackdrop(
                url: track?.resolvedArtworkURL(size: .small),
                coverURL: track?.resolvedArtworkURL(size: .large),
                coverFrame: coverFrame,
                coverRadius: max(14, coverFrame.width * 0.045),
                coverSettledAt: coverSettledAt,
                coverHover: coverHover,
                pulseTrack: track,
                audio: app.audio
            )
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
                                .background(GeometryReader { g in
                                    Color.clear.preference(key: FocusCoverFrameKey.self, value: g.frame(in: .named("focus")))
                                })
                                .shadow(color: .black.opacity((coverScheme ?? colorScheme) == .dark ? 0.5 : 0.25), radius: 34, y: 16)
                                // At rest the backdrop shows the cover melted into the folds; hovering
                                // brings the sharp cover back over it and grows it to say "button".
                                // Still hit-testable while transparent.
                                // Not before the embedded copy is built (preparing it can take
                                // longer than the settle), or neither would show the cover.
                                .opacity(isCoverHovered || coverSettledAt == nil || !embeddedReady ? 1 : 0)
                                .animation(.easeOut(duration: 0.4), value: coverSettledAt)
                                .animation(.easeOut(duration: 0.4), value: embeddedReady)
                                .scaleEffect(isCoverHovered && expanded ? 1.03 : 1.0)
                                .animation(.easeOut(duration: 0.18), value: isCoverHovered)
                            }
                            .buttonStyle(.plain)
                            .onHover { hovering in
                                isCoverHovered = hovering
                                coverHover = coverHover.retargeted(to: hovering ? 1 : 0, at: Date())
                            }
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

            // The overlay covers the main window's title bar, so the top strip drags the main
            // window instead (the overlay is its child window and moves with it).
            FocusDragStrip(window: hostWindow)
                .frame(height: 32)
                .frame(maxHeight: .infinity, alignment: .top)

            // The overlay hides the main window's traffic lights, so show stand-ins in the
            // same spot that act on the main window, appearing on pointer movement.
            FocusTrafficLights(window: hostWindow) { overTrafficLights = $0 }
                .opacity(controlsVisible && expanded ? 1 : 0)
                .allowsHitTesting(controlsVisible && expanded)
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .ignoresSafeArea()
        .coordinateSpace(name: "focus")
        .onPreferenceChange(FocusCoverFrameKey.self) { coverFrame = $0 }
        .onPreferenceChange(EmbeddedCoverReadyKey.self) { embeddedReady = $0 }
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
        .onChange(of: track?.id) { _, _ in
            overInfo = false
            settleCover()
        }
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

    /// Shows the regular cover view while it animates, then hands over to the embedded copy.
    private func settleCover() {
        settleTask?.cancel()
        coverSettledAt = nil
        settleTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.6))
            guard !Task.isCancelled else { return }
            coverSettledAt = Date()
        }
    }

    private func animate(to visible: Bool) {
        if visible {
            settleCover()
        } else {
            settleTask?.cancel()
            coverSettledAt = nil
        }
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

/// A 0…1 value easing towards a target over 0.3 s, evaluated per frame by the backdrop's timeline
/// (a shader argument can't be animated with SwiftUI animations). Retargeting mid-way starts from
/// the current value, so quick hover in-and-out doesn't jump.
struct CoverHoverRamp: Equatable {
    var from: Double = 0
    var to: Double = 0
    var at: Date = .distantPast

    static let duration: Double = 0.3

    func value(at date: Date) -> Double {
        let x = min(1, max(0, date.timeIntervalSince(at) / Self.duration))
        let eased = 1 - (1 - x) * (1 - x) * (1 - x)
        return from + (to - from) * eased
    }

    func retargeted(to target: Double, at date: Date) -> Self {
        Self(from: value(at: date), to: target, at: date)
    }
}

/// True once the backdrop has built its embedded copy of the cover (its `CoverAtlas`).
private struct EmbeddedCoverReadyKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

private struct FocusCoverFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

/// Invisible title-bar stand-in: dragging it moves `window`, the main window under the overlay.
private struct FocusDragStrip: NSViewRepresentable {
    weak var window: NSWindow?

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) { view.target = window }

    final class DragView: NSView {
        weak var target: NSWindow?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            guard let target, !target.styleMask.contains(.fullScreen) else { return }
            // Double-click does what the system title bar would: zoom, minimise or nothing,
            // per System Settings (zoom when unset).
            if event.clickCount == 2 {
                switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
                case "Minimize": target.performMiniaturize(nil)
                case "None": break
                default: target.performZoom(nil)
                }
                return
            }
            target.performDrag(with: event)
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

/// Animated backdrop built from the artwork: a Metal shader (`FoldField`, FocusFolds.metal) splits
/// the screen into regions of the cover's own colours, with boundaries that melt into blurry folds,
/// and smears the embedded cover's edge out into them.
private struct FocusBackdrop: View, Equatable {
    let url: URL?
    /// Sharp cover embedded into the folds at `coverFrame`.
    let coverURL: URL?
    let coverFrame: CGRect
    let coverRadius: CGFloat
    let coverSettledAt: Date?
    let coverHover: CoverHoverRamp
    /// The track whose loudness drives the smear's pulse, and the engine playing it.
    let pulseTrack: SCTrack?
    let audio: AudioEngine

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.url == rhs.url && lhs.coverURL == rhs.coverURL && lhs.coverFrame == rhs.coverFrame
            && lhs.coverRadius == rhs.coverRadius && lhs.coverSettledAt == rhs.coverSettledAt
            && lhs.coverHover == rhs.coverHover && lhs.pulseTrack?.id == rhs.pulseTrack?.id
    }

    var body: some View {
        ZStack {
            colorScheme == .dark ? Color.black : Color.white
            if let url {
                // Starts from the 120 px artwork variant. Upscaling before the blur gives smaller
                // texels, so less JPEG and texel structure survives. One-time cost per track.
                // A light blur keeps enough colour variety for the regions to cut between.
                LazyImage(request: ImageRequest(url: url, processors: [
                    .resize(width: 360, unit: .pixels, upscale: true),
                    .gaussianBlur(radius: 12),
                ])) { state in
                    if let image = state.image {
                        // Same request as the Focus Mode cover view, so it comes from Nuke's cache.
                        LazyImage(url: coverURL) { coverState in
                            FoldField(
                                image: image,
                                source: state.imageContainer?.image,
                                url: url,
                                paused: reduceMotion,
                                coverSource: coverState.imageContainer?.image,
                                coverFrame: coverFrame,
                                coverRadius: coverRadius,
                                coverSettledAt: coverSettledAt,
                                coverHover: coverHover,
                                pulseTrack: pulseTrack,
                                audio: audio
                            )
                        }
                    }
                }
                .id(url)
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.45), value: url)
            }
            // Dark mode dims towards black, light mode washes towards white; both get
            // stronger towards the bottom where the title and controls sit. Dark mode is lighter
            // than it was for the old crease backdrop (0.14 → 0.58), which needed its bright
            // creases toned down; at that strength it dulled the folds to grey.
            LinearGradient(
                colors: colorScheme == .dark
                    ? [.black.opacity(0.05), .black.opacity(0.42)]
                    : [.white.opacity(0.06), .white.opacity(0.5)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .drawingGroup(opaque: true)
        .ignoresSafeArea()
    }
}

/// Builds the texture that decides where fold boundaries fall.
///
/// A boundary sits where two layers are equally bright, so it traces a contour of this texture.
/// In 8 bits, that contour snaps to 1/255 steps and to the corners between texels, which shows
/// up as a fine staircase. The blurrier the texture, the gentler its gradients and the longer
/// each step. So this copy is 16-bit float and twice the resolution.
/// It's built once per track, from the already blurred colour bitmap (a little extra blur averages
/// away its 8-bit steps), with Core Image rather than Nuke so nothing converts it back to 8 bits.
private enum FoldShape {
    private static let context = CIContext(options: [.workingFormat: CIFormat.RGBAh])

    /// The shape texture plus how decisively it should pick regions.
    struct Result {
        let image: CGImage
        /// Multiplier on brightness differences in the shader. Blurring flattens a cover's
        /// brightness differences, most of all on low-contrast covers, until no layer clearly wins
        /// and the shader averages them into a flat wash. Normalising by the shape texture's own
        /// brightness spread keeps regions decisive on any cover. It only decides which colour
        /// wins, never the colours, so it can't blow anything out.
        let decisiveness: Float
    }

    static func make(from image: NSImage) -> Result? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let input = CIImage(cgImage: cg)
        let scale = 720 / input.extent.width
        let scaled = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        // The colour bitmap is already blurred by 12 at 360 px. A little more, √(14² − 12²) ≈ 7 at
        // 360 px (doubled for 720 px), smooths away its 8-bit steps. Much more than that flattened
        // brightness differences until regions stopped forming.
        let blurred = scaled.clampedToExtent()
            .applyingGaussianBlur(sigma: 7 * scale * input.extent.width / 360)
            .cropped(to: scaled.extent)
        guard let out = context.createCGImage(
            blurred, from: scaled.extent, format: .RGBAh,
            colorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB)!
        ) else { return nil }
        return Result(image: out, decisiveness: decisiveness(of: blurred, extent: scaled.extent))
    }

    /// 2.8 for a cover whose blurred brightness spread (standard deviation) is 0.165, which is
    /// typical of the covers this was tuned on. Flatter covers get up to 3× that, and very
    /// contrasty ones down to 0.75×.
    private static func decisiveness(of image: CIImage, extent: CGRect) -> Float {
        let n = 32
        let small = image.transformed(by: CGAffineTransform(
            scaleX: CGFloat(n) / extent.width, y: CGFloat(n) / extent.height
        ))
        var px = [Float](repeating: 0, count: n * n * 4)
        context.render(
            small, toBitmap: &px, rowBytes: n * 4 * MemoryLayout<Float>.size,
            bounds: CGRect(x: 0, y: 0, width: n, height: n), format: .RGBAf,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        )
        var sum: Float = 0, sumSq: Float = 0
        for i in 0..<(n * n) {
            let l = 0.2126 * px[i * 4] + 0.7152 * px[i * 4 + 1] + 0.0722 * px[i * 4 + 2]
            sum += l
            sumSq += l * l
        }
        let count = Float(n * n)
        let spread = max(0, sumSq / count - (sum / count) * (sum / count)).squareRoot()
        return 2.8 * min(3, max(0.75, 0.165 / max(spread, 0.01)))
    }
}

/// Loudness envelope that makes the smear pulse with the music. `AVPlayer` can't be metered on
/// HLS streams (audio processing taps don't run on them), and tapping the app's own output would
/// need the system audio-recording permission. SoundCloud's waveform (~1800 peak samples over the
/// whole track, already cached for the track page) is enough: about 10 samples a second on a
/// three-minute track, read at the playback position.
struct FocusPulse {
    /// 0…1 per waveform sample.
    private let levels: [Float]
    /// Seconds the waveform spans.
    private let duration: Double

    /// Each sample's level mixes how loud it is against the track's own peak (quiet intros low,
    /// drops high) with how far it stands above its surroundings over ±1.5 s (beats and hits).
    init?(waveform: SCWaveform, duration: Double) {
        let s = waveform.samples.map(Float.init)
        guard s.count > 8, duration > 0, let peak = s.max(), peak > 0 else { return nil }
        let r = max(2, Int(Double(s.count) / duration * 1.5))
        var sum = [Float](repeating: 0, count: s.count + 1)
        var sumSq = [Float](repeating: 0, count: s.count + 1)
        for (i, v) in s.enumerated() {
            sum[i + 1] = sum[i] + v
            sumSq[i + 1] = sumSq[i] + v * v
        }
        levels = s.indices.map { i in
            let lo = max(0, i - r), hi = min(s.count, i + r + 1)
            let n = Float(hi - lo)
            let mean = (sum[hi] - sum[lo]) / n
            let sd = max(((sumSq[hi] - sumSq[lo]) / n - mean * mean).squareRoot(), peak * 0.03)
            let loud = s[i] / peak
            let hit = min(max(0.5 + 0.35 * (s[i] - mean) / sd, 0), 1)
            return 0.6 * loud + 0.4 * hit
        }
        self.duration = duration
    }

    /// The level at `seconds` into the track, interpolated between samples.
    func level(at seconds: Double) -> Double {
        let x = min(max(seconds / duration, 0), 1) * Double(levels.count - 1)
        let i = Int(x)
        let j = min(i + 1, levels.count - 1)
        return Double(levels[i] + (levels[j] - levels[i]) * Float(x - Double(i)))
    }
}

/// Drives the smear's motion from the music's *changes* in loudness (the D of a PID loop), not
/// the loudness itself: a swell or a drop kicks the streaks into motion, a fade-out slows them,
/// and any steady passage, loud or quiet, settles back to the resting pace.
/// - The slope is the gap between two trackers of the live level, a fast one (`fastGain` per
///   second) and a slow one (`slowGain`): a smoothed derivative, because the waveform's raw
///   sample-to-sample slope is all jitter. It's positive while the music builds, negative while
///   it falls away, and fades to 0 once the level holds.
/// - `time`: a clock running at 1 + `speedGain` × slope (0.5…2×). It has to accumulate:
///   scaling time directly would jump the motion whenever the rate changed.
/// - `swell` (0…1, 0.5 steady): the slope for the shader's bend depth.
/// - `level`: the live level through an envelope that rises at `attackGain` per second and
///   falls at `releaseGain`, for the streaks' reach and glow: each kick pushes them out at once
///   and they ease back over about ¼ s. Raw, every kick snapped them out and back (the
///   waveform's beat term spikes per hit); a slow attack (5/s) missed the kicks altogether.
/// A frame gap over 0.1 s (pause, hidden window) counts as 0.1 s, so nothing ever leaps.
/// Deliberately not observable: advancing it mustn't redraw the view.
final class BeatClock {
    static let fastGain = 4.0
    static let slowGain = 0.6
    static let speedGain = 4.0
    static let attackGain = 14.0
    static let releaseGain = 4.0
    private var time: Double?
    private var fast: Double?
    private var slow: Double?
    private var envelope: Double?
    private var last: Date?

    func advance(to date: Date, level target: Double, from start: Double) -> (time: Double, swell: Double, level: Double) {
        let dt = last.map { min(max(date.timeIntervalSince($0), 0), 0.1) } ?? 0
        last = date
        func follow(_ value: Double?, _ gain: Double) -> Double {
            let v = value ?? target
            return v + (target - v) * (1 - exp(-gain * dt))
        }
        fast = follow(fast, Self.fastGain)
        slow = follow(slow, Self.slowGain)
        envelope = follow(envelope, target > (envelope ?? target) ? Self.attackGain : Self.releaseGain)
        let slope = fast! - slow!
        let now = (time ?? start) + dt * min(max(1 + Self.speedGain * slope, 0.5), 2)
        time = now
        return (now, min(max(0.5 + 3 * slope, 0), 1), envelope!)
    }
}

/// Picks Focus Mode's colour scheme from a cover's brightness: dark covers get dark mode (its wash
/// deepens them), bright covers light mode (its wash lifts them), so the backdrop's tint pushes
/// the way the cover already leans instead of greying it out. Brightness is the mean Rec. 709 luma
/// of the gamma-encoded sRGB pixels, which tracks perceived lightness closely enough; covers in
/// the middle band (`darkBelow`…`lightAbove`) keep the system setting.
/// A circle in a square (`CoverFringe.discInSquare`) goes by its ground instead: the smear around
/// it carries only the ground's colour, so that's what the backdrop has to suit, not the label.
enum CoverTone {
    static let darkBelow = 0.42
    static let lightAbove = 0.6

    static func scheme(for image: NSImage) -> ColorScheme? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        if let ground = CoverFringe.discInSquare(cg)?.background {
            return scheme(luma: 0.2126 * Double(ground.red) + 0.7152 * Double(ground.green) + 0.0722 * Double(ground.blue))
        }
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32 * 4,
                                  space: srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 32, height: 32))
        let px = data.assumingMemoryBound(to: UInt8.self)
        var sum = 0.0
        for i in 0..<(32 * 32) {
            sum += 0.2126 * Double(px[i * 4]) + 0.7152 * Double(px[i * 4 + 1]) + 0.0722 * Double(px[i * 4 + 2])
        }
        return scheme(luma: sum / (32 * 32 * 255))
    }

    private static func scheme(luma: Double) -> ColorScheme? {
        luma < darkBelow ? .dark : luma > lightAbove ? .light : nil
    }
}

/// Sets the hosting window's appearance to `scheme` (nil: inherit the app's, i.e. the system's).
private struct WindowAppearance: NSViewRepresentable {
    let scheme: ColorScheme?

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let appearance = scheme.map { NSAppearance(named: $0 == .dark ? .darkAqua : .aqua) } ?? nil
        DispatchQueue.main.async { view.window?.appearance = appearance }
    }
}

/// The embedded cover and the edge strip its smear reads from, packed into one texture because
/// SwiftUI allows a shader only three (the folds already use two):
///
///     ┌───────────┐  N × N: the cover, at its own resolution (up to 1024), fringe softened
///     │   cover   │  (see `CoverFringe`)
///     ├───────────┤  16 rows × N: the edge strip. Row 0 is the cover's outermost ring of pixels,
///     │   strip   │  sampled by angle around the centre; rows 1…15 blur it around the ring
///     ├───────────┤  (wrapping), σ 0.1%…3% of the turn, geometrically spaced.
///     │ contained │  1 row × N: per ring sample, 1 where an object meets the border (the strip
///     └───────────┘  there carries the background around it instead, see `CoverFringe.Prepared`).
///
/// The smear takes its colour only from the strip, so nothing from inside the cover can leak
/// into it however strong the blur, and the ring has no corners to crease. Rows must match
/// `kStripRows`, `kStripSigmaMin` and `kStripSigmaMax` in FocusFolds.metal. Built with Core
/// Graphics in 32-bit float, all on whole pixels, so regions never bleed into each other, then
/// handed over as 16-bit float.
private enum CoverAtlas {
    static let stripRows = 16
    static let stripSigmaMin = 0.001
    static let stripSigmaMax = 0.03

    private static let space = CGColorSpace(name: CGColorSpace.extendedSRGB)!

    /// A float RGBA bitmap context. Byte order must be explicit: without it, float pixels are
    /// stored big-endian, and reading or writing them as native floats gives garbage.
    private static func floatContext(width: Int, height: Int, in colorSpace: CGColorSpace = space) -> CGContext? {
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 32, bytesPerRow: width * 16,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        )
    }

    /// `image` drawn at `n` × `n`, as floats (row 0 the top), in `colorSpace`, or nil.
    private static func pixels(of image: CGImage?, side n: Int, in colorSpace: CGColorSpace = space) -> [Float]? {
        guard let image, let ctx = floatContext(width: n, height: n, in: colorSpace), let data = ctx.data else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: n * n * 4))
    }

    static func make(from image: NSImage) -> CGImage? {
        guard let raw = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let cg = CoverFringe.trimmingBorderJunk(raw)
        let n = min(1024, max(64, cg.width))
        let rows = stripRows
        let height = n + rows + 1
        guard let ctx = floatContext(width: n, height: height), let data = ctx.data else { return nil }
        // The cover with its fringe softened (see `CoverFringe`). Core Graphics' origin is
        // bottom-left, so the cover drawn at y = rows + 1 fills the top N rows. In memory, row 0
        // is the top.
        let prepared = CoverFringe.prepare(cg, size: n)
        ctx.interpolationQuality = .high
        ctx.draw(prepared?.cover ?? cg, in: CGRect(x: 0, y: rows + 1, width: n, height: n))
        let px = data.assumingMemoryBound(to: Float.self)
        let floatsPerRow = n * 4

        // The strip reads the leak copy where there is one (objects at the border replaced by
        // the background around them), else the cover itself.
        let contained = pixels(of: prepared?.contained, side: n, in: CoverFringe.linear)
        let source = pixels(of: prepared?.leak, side: n)
            ?? Array(UnsafeBufferPointer(start: px, count: n * n * 4))

        func index(_ x: Int, _ y: Int) -> Int {
            min(max(y, 0), n - 1) * floatsPerRow + min(max(x, 0), n - 1) * 4
        }
        func pixel(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let i = index(x, y)
            return SIMD3(source[i], source[i + 1], source[i + 2])
        }

        // Row 0: the outermost ring by angle, matching the shader's `turn` (atan2 from −π, y
        // down). Each sample is where the ray from the centre meets the square, averaged over
        // pixels 1…3 in from the border to skip JPEG ringing on the outermost one.
        let count = n - 2
        var ring = [SIMD3<Float>](repeating: .zero, count: count)
        var held = [SIMD3<Float>](repeating: .zero, count: count)
        let last = Double(n - 1)
        for k in 0..<count {
            let a = 2 * Double.pi * Double(k) / Double(count) - Double.pi
            let (dx, dy) = (cos(a), sin(a))
            let m = max(abs(dx), abs(dy))
            let (ex, ey) = (dx / m, dy / m)                     // on the square's border, −1…1
            var acc = SIMD3<Float>.zero, hold: Float = 0
            for inset in 1...3 {
                let x = Int(((ex + 1) / 2 * last - ex * Double(inset)).rounded())
                let y = Int(((ey + 1) / 2 * last - ey * Double(inset)).rounded())
                acc += pixel(x, y)
                if let contained { hold += contained[index(x, y)] }
            }
            ring[k] = acc / 3
            held[k] = SIMD3(repeating: min(max(hold / 3, 0), 1))
        }

        // Writes a ring to atlas row `row`: texels 1…N−2, with the far ends repeated in texels 0
        // and N−1 so the shader's filtering wraps.
        func write(_ values: [SIMD3<Float>], row: Int) {
            let base = row * floatsPerRow
            for x in 0..<n {
                let c = values[(x - 1 + count) % count]
                let i = base + x * 4
                px[i] = c.x; px[i + 1] = c.y; px[i + 2] = c.z; px[i + 3] = 1
            }
        }
        // Each strip row: the ring blurred around the circle (Gaussian, wrapping).
        for r in 0..<rows {
            let sigma = r == 0 ? 0 : stripSigmaMin * pow(stripSigmaMax / stripSigmaMin, Double(r - 1) / Double(rows - 2))
            write(blurRing(ring, sigma: sigma * Double(count)), row: n + r)
        }
        // Last row: containment in red, eased around the ring a little so it doesn't switch on
        // and off abruptly; texture in green (see `texture(of:)`).
        let contain = blurRing(held, sigma: 0.004 * Double(count))
        let rough = texture(of: ring)
        write(zip(contain, rough).map { SIMD3($0.x, $1, 0) }, row: n + rows)

        // Hand SwiftUI 16-bit float, via Core Image, the format the shader inputs have always used.
        guard let built = ctx.makeImage() else { return nil }
        return halfFloat.createCGImage(
            CIImage(cgImage: built), from: CGRect(x: 0, y: 0, width: n, height: height),
            format: .RGBAh, colorSpace: space
        )
    }

    private static let halfFloat = CIContext(options: [.workingFormat: CIFormat.RGBAh])

    /// Per sample of the ring, 0…1: how far the edge there is a uniform colour with fine texture
    /// on top (droplets, grain, a crumpled sheet's highlights), rather than real changes of colour.
    /// Such texture should blur into the smear, not be dragged out as streaks, one per speck.
    /// Roughness: how far the ring strays from its broad average (σ 4% of the turn, a side's
    /// sixth). Drift: how far its local average (σ 1%) strays from that same broad average, i.e.
    /// how much of the variation is real colour change rather than specks. Both averaged over
    /// σ 2%. Texture where roughness is `textureRatio` × the drift or more: specks on a uniform
    /// ground score ≈ 3.5, real edges (subjects, gradients, photos) 1.1…1.5.
    static let textureRatio: (Float, Float) = (1.7, 2.4)

    private static func texture(of ring: [SIMD3<Float>]) -> [Float] {
        let count = Double(ring.count)
        let local = blurRing(ring, sigma: 0.01 * count)
        let broad = blurRing(ring, sigma: 0.04 * count)
        func averaged(_ values: [Float]) -> [Float] {
            blurRing(values.map { SIMD3(repeating: $0) }, sigma: 0.02 * count).map(\.x)
        }
        func distance(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float { ((a - b) * (a - b)).sum().squareRoot() }
        let rough = averaged(ring.indices.map { distance(ring[$0], broad[$0]) })
        let drift = averaged(ring.indices.map { distance(local[$0], broad[$0]) })
        return ring.indices.map { i in
            // + 0.003: a perfectly flat edge has neither, and its ratio means nothing (nor does
            // blurring it change anything).
            let t = min(max((rough[i] / (drift[i] + 0.003) - textureRatio.0) / (textureRatio.1 - textureRatio.0), 0), 1)
            return t * t * (3 - 2 * t)
        }
    }

    /// Circular Gaussian blur of `ring` with σ in samples.
    private static func blurRing(_ ring: [SIMD3<Float>], sigma: Double) -> [SIMD3<Float>] {
        guard sigma >= 0.3 else { return ring }
        let count = ring.count
        let radius = min(Int((sigma * 3).rounded(.up)), count / 2)
        let weights = (-radius...radius).map { Float(exp(-0.5 * Double($0 * $0) / (sigma * sigma))) }
        let total = weights.reduce(0, +)
        return (0..<count).map { i in
            var acc = SIMD3<Float>.zero
            for (j, w) in weights.enumerated() {
                acc += ring[(i + j - radius + count * 2) % count] * w
            }
            return acc / total
        }
    }
}

/// Drives the `focusFolds` Metal shader (FocusFolds.metal). The three layers' motion is computed
/// here once per frame and passed in as small matrices, so the shader only does the per-pixel work.
private struct FoldField: View {
    /// Supplies every colour.
    let image: Image
    /// The same bitmap, used to build `shape`.
    let source: NSImage?
    let url: URL
    let paused: Bool
    /// Cover bitmap to embed (nil until loaded), where it sits, and when it came to rest. The
    /// embedded copy fades in over 0.4 s from then, matching the cover view's fade-out above it.
    let coverSource: NSImage?
    let coverFrame: CGRect
    let coverRadius: CGFloat
    let coverSettledAt: Date?
    /// Hovering the cover pulls the smear back towards it (see `CoverHoverRamp`).
    let coverHover: CoverHoverRamp
    /// The smear's reach pulses with this track's loudness while it's the one playing.
    let pulseTrack: SCTrack?
    let audio: AudioEngine
    /// Loudness envelope from the track's SoundCloud waveform. Nil until loaded (or if missing).
    @State private var pulse: FocusPulse?

    /// More blurred, 16-bit float copy that only decides where region boundaries fall.
    @State private var shape: Image?
    /// The sharp cover plus the blurred copies its smear reads from (see `CoverAtlas`). Nil until
    /// built; the embedded cover stays hidden until then.
    @State private var coverAtlas: Image?
    /// The atlas's width in pixels, for the shader's lookups (see `atlasN` in FocusFolds.metal).
    @State private var coverAtlasWidth: Float = 1
    /// When the atlas arrived: the hand-over (embedded cover fading in, smear pouring out) runs
    /// from this or `coverSettledAt`, whichever is later.
    @State private var coverAtlasAt: Date?
    /// See `FoldShape.Result.decisiveness`. 2.8 until the shape texture is measured.
    @State private var decisiveness: Float = 2.8

    /// Time origin: when this backdrop appeared (the view is recreated for each track). Shader maths
    /// is single-precision, so `t` must stay small: measured from app launch it would keep growing,
    /// and after days of uptime Float(t) could only step in 1/16 s increments, making the motion
    /// stutter. From here it only grows for as long as one track stays on screen.
    @State private var start = Date()

    /// Everything the backdrop does is a function of time, so without this every track would
    /// replay the same sequence. A random offset per track starts every wave and layer path at a
    /// different phase. Under ~3 hours, so `t` stays well within single precision.
    @State private var phase = Double.random(in: 0..<10_000)
    /// Time for the smear's motion, running faster when the music is loud (see `BeatClock`).
    @State private var beatClock = BeatClock()

    var body: some View {
        GeometryReader { geo in
            // Nothing is drawn until the shape texture and its decisiveness are ready (milliseconds,
            // well within the fade-in). Drawing early with stand-ins made the pattern jump once
            // they arrived.
            if let shape {
                // 30 fps: the motion is slow, so this looks the same as 120 Hz at a quarter of the cost.
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: paused)) { context in
                    let t = context.date.timeIntervalSince(start) + phase
                    let (mA, oA) = Self.layerA(t)
                    let (mB, oB) = Self.layerB(t)
                    let (mC, oC) = Self.layerC(t)
                    // With Reduce Motion the timeline is paused and wouldn't advance the fade, so
                    // the embedded cover appears at once.
                    let handover: Date? = coverAtlasAt.flatMap { ready in coverSettledAt.map { max($0, ready) } }
                    let coverAmount: Double = handover.map {
                        paused ? 1 : min(1, max(0, context.date.timeIntervalSince($0) / 0.4))
                    } ?? 0
                    // The smear pours out of the cover over 1.2 s once it settles (ease-out), so a
                    // new cover visibly bleeds into the backdrop.
                    let smearGrowth: Double = handover.map {
                        let x = paused ? 1 : min(1, max(0, context.date.timeIntervalSince($0) / 1.2))
                        return 1 - (1 - x) * (1 - x) * (1 - x)
                    } ?? 0
                    let hover = paused ? coverHover.to : coverHover.value(at: context.date)
                    // 0.5 is neutral: Reduce Motion, no waveform, or a different track playing.
                    // Read at the playback position (updated 30×/s), so pausing holds it steady.
                    let level: Double = {
                        guard !paused, let pulse, let pulseTrack,
                              audio.currentTrack?.id == pulseTrack.id else { return 0.5 }
                        return pulse.level(at: audio.position)
                    }()
                    let beat = beatClock.advance(to: context.date, level: level, from: phase)
                    Rectangle()
                        .colorEffect(ShaderLibrary.focusFolds(
                            .image(image),
                            .image(shape),
                            .image(coverAtlas ?? image),
                            .float2(geo.size),
                            .float(decisiveness),
                            .float(t),
                            .float4(mA.0, mA.1, mA.2, mA.3), .float2(oA.0, oA.1),
                            .float4(mB.0, mB.1, mB.2, mB.3), .float2(oB.0, oB.1),
                            .float4(mC.0, mC.1, mC.2, mC.3), .float2(oC.0, oC.1),
                            .float4(
                                Float(coverFrame.minX), Float(coverFrame.minY),
                                Float(coverFrame.width), Float(coverFrame.height)
                            ),
                            .float(Float(coverRadius)),
                            .float(Float(coverAmount)),
                            .float(Float(smearGrowth)),
                            .float(Float(hover)),
                            .float(coverAtlasWidth),
                            .float(Float(beat.level)),
                            .float(Float(beat.time)),
                            .float(Float(beat.swell))
                        ))
                }
            }
        }
        .task(id: url) {
            // If the bitmap can't be read, fall back to the colour image so the backdrop still shows.
            guard let source,
                  let made = await Task.detached(priority: .userInitiated, operation: { FoldShape.make(from: source) }).value
            else {
                shape = image
                return
            }
            decisiveness = made.decisiveness
            shape = Image(decorative: made.image, scale: 1)
        }
        .task(id: pulseTrack?.id) {
            pulse = nil
            guard let pulseTrack, let url = pulseTrack.waveformURL,
                  let waveform = await WaveformCache.shared.waveform(for: url) else { return }
            pulse = FocusPulse(waveform: waveform, duration: Double(pulseTrack.fullDuration ?? pulseTrack.duration) / 1000)
        }
        .task(id: coverSource.map(ObjectIdentifier.init)) {
            coverAtlas = nil
            coverAtlasAt = nil
            guard let coverSource,
                  let made = await Task.detached(priority: .userInitiated, operation: { CoverAtlas.make(from: coverSource) }).value
            else { return }
            coverAtlasWidth = Float(made.width)
            coverAtlas = Image(decorative: made, scale: 1)
            coverAtlasAt = Date()
        }
        .preference(key: EmbeddedCoverReadyKey.self, value: coverAtlas != nil)
    }

    // Each layer maps screen coords (units of the longer side, origin at centre) to texture UV:
    // uv = M · (p − o) + 0.5. Coverage: |p| ≤ 0.59 at 16:10 (less for squarer windows); with
    // each layer's offset and scale, the furthest UV stays within 0.45 of the centre, so the
    // texture's edges never show.

    private typealias Layer = (m: (Float, Float, Float, Float), o: (Float, Float))

    /// Rotates, stretches (screen axes), drifts.
    private static func layerA(_ t: Double) -> Layer {
        let st = 0.12 * sin(t * 0.09)
        let k = 1 / (1.75 * 1.12)
        let r = -(t * 5).truncatingRemainder(dividingBy: 360) * .pi / 180
        let (c, s) = (cos(r), sin(r))
        let (sx, sy) = (1 / (1 + st), 1 / (1 - st))
        return (
            (Float(k * c * sx), Float(-k * s * sy), Float(k * s * sx), Float(k * c * sy)),
            (Float(cos(t * 0.13) * 0.0875), Float(sin(t * 0.17) * 0.0875))
        )
    }

    /// Counter-rotating, breathing scale, anchored off-centre. Not mirrored: every layer repeats
    /// the cover's main shapes, and a mirrored repeat reads as symmetry.
    private static func layerB(_ t: Double) -> Layer {
        let k = 1 / (1.75 * (1.3 + 0.08 * sin(t * 0.21)))
        let r = -(-t * 3.5 + 140).truncatingRemainder(dividingBy: 360) * .pi / 180
        let (c, s) = (cos(r), sin(r))
        return (
            (Float(k * c), Float(-k * s), Float(k * s), Float(k * c)),
            (Float(sin(t * 0.11) * 0.0875 + 0.14), Float(cos(t * 0.15) * 0.0875 - 0.0875))
        )
    }

    /// Slow third layer, larger scale, its own orbit.
    private static func layerC(_ t: Double) -> Layer {
        let k = 1 / (1.75 * 1.45)
        let r = -(t * 2.2 + 260).truncatingRemainder(dividingBy: 360) * .pi / 180
        let (c, s) = (cos(r), sin(r))
        return (
            (Float(k * c), Float(-k * s), Float(k * s), Float(k * c)),
            (Float(-0.10 + cos(t * 0.07) * 0.08), Float(0.12 + sin(t * 0.09) * 0.08))
        )
    }
}
