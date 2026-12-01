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
            // Pre-blurred artwork folding into moving regions of its own colours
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
/// the screen into regions of the cover's own colours, with boundaries that mostly melt into
/// blurry folds but sharpen into short crisp cuts in small drifting islands.
private struct FocusBackdrop: View, Equatable {
    let url: URL?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.url == rhs.url }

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
                        FoldField(
                            image: image,
                            source: state.imageContainer?.image,
                            url: url,
                            paused: reduceMotion
                        )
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
/// A crisp cut sits exactly where two layers are equally bright, so it traces a contour of this
/// texture. In 8 bits, that contour snaps to 1/255 steps and to the corners between texels, which
/// showed up as a fine staircase along crisp cuts. The blurrier the texture, the gentler its
/// gradients and the longer each step. So this copy is 16-bit float and twice the resolution.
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
        // brightness differences until regions stopped forming and crisp cuts turned to mush.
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

/// Drives the `focusFolds` Metal shader (FocusFolds.metal). The three layers' motion is computed
/// here once per frame and passed in as small matrices, so the shader only does the per-pixel work.
private struct FoldField: View {
    /// Supplies every colour.
    let image: Image
    /// The same bitmap, used to build `shape`.
    let source: NSImage?
    let url: URL
    let paused: Bool

    /// More blurred, 16-bit float copy that only decides where region boundaries fall.
    @State private var shape: Image?
    /// See `FoldShape.Result.decisiveness`. 2.8 until the shape texture is measured.
    @State private var decisiveness: Float = 2.8

    /// Time origin: when this backdrop appeared (the view is recreated for each track). Shader maths
    /// is single-precision, so `t` must stay small: measured from app launch it would keep growing,
    /// and after days of uptime Float(t) could only step in 1/16 s increments, making the crisp
    /// islands stutter. From here it only grows for as long as one track stays on screen.
    @State private var start = Date()

    /// Everything the backdrop does is a function of time, so without this every track would
    /// replay the same sequence. A random offset per track starts every wave and layer path at a
    /// different phase. Under ~3 hours, so `t` stays well within single precision.
    @State private var phase = Double.random(in: 0..<10_000)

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
                    Rectangle()
                        .colorEffect(ShaderLibrary.focusFolds(
                            .image(image),
                            .image(shape),
                            .float2(geo.size),
                            .float(decisiveness),
                            .float(t),
                            .float4(mA.0, mA.1, mA.2, mA.3), .float2(oA.0, oA.1),
                            .float4(mB.0, mB.1, mB.2, mB.3), .float2(oB.0, oB.1),
                            .float4(mC.0, mC.1, mC.2, mC.3), .float2(oC.0, oC.1)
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
