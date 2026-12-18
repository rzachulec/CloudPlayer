import SwiftUI

/// High-DPI interactive SoundCloud waveform drawn natively via SwiftUI `Canvas`.
struct WaveformView: View {
    let url: URL?
    let progress: Double       // 0...1 (0 if not currently playing)
    let isActive: Bool
    var height: CGFloat = 34
    var playedColor: Color = .accentColor
    var unplayedColor: Color? = nil
    var commentFractions: [Double] = []
    var activeCommentFraction: Double? = nil
    var onScrubChange: ((Double?) -> Void)? = nil
    var onSeek: ((Double) -> Void)?

    @State private var loadedWaveform: (url: URL, data: SCWaveform)?
    @State private var hoverFraction: Double?
    @State private var dragFraction: Double?
    @State private var renderCache = WaveformRenderCache()

    var body: some View {
        let waveform = (loadedWaveform?.url == url) ? loadedWaveform?.data : nil
        GeometryReader { geo in
            let barWidth: CGFloat = 2.5
            let spacing: CGFloat = 1.5
            let step = barWidth + spacing
            let barCount = max(Int(geo.size.width / step), 12)
            let displayProgress = dragFraction ?? progress

            Canvas { ctx, size in
                let markerArea: CGFloat = commentFractions.isEmpty ? 0 : 7
                let barAreaHeight = max(size.height - markerArea, 8)
                let allBarsPath = renderCache.barsPath(
                    url: url,
                    waveform: waveform,
                    barCount: barCount,
                    height: barAreaHeight,
                    barWidth: barWidth,
                    step: step
                )
                guard !allBarsPath.isEmpty else { return }
                let playedColor = self.playedColor
                let hoverColor = self.playedColor.opacity(0.42)
                let unplayedColor = self.unplayedColor ?? Color.primary.opacity(waveform == nil ? 0.10 : (isActive ? 0.24 : 0.18))
                // Base unplayed bars
                ctx.fill(allBarsPath, with: .color(unplayedColor))

                // Hover preview fill (sub-pixel clipped)
                if let hf = hoverFraction, hf > 0 {
                    ctx.drawLayer { layer in
                        layer.clip(to: Path(CGRect(x: 0, y: 0, width: size.width * CGFloat(hf), height: barAreaHeight)))
                        layer.fill(allBarsPath, with: .color(hoverColor))
                    }
                }

                // Active played fill (sub-pixel clipped for silky gradual fill)
                if isActive, displayProgress > 0 {
                    ctx.drawLayer { layer in
                        layer.clip(to: Path(CGRect(x: 0, y: 0, width: size.width * CGFloat(displayProgress), height: barAreaHeight)))
                        layer.fill(allBarsPath, with: .color(playedColor))
                    }
                }

                // Timed comment markers along the baseline
                if !commentFractions.isEmpty {
                    let markerY = barAreaHeight + markerArea * 0.55
                    let baseDotSize: CGFloat = 2.6
                    let activeDotSize: CGFloat = 4.6
                    for frac in commentFractions {
                        let clamped = min(max(frac, 0), 1)
                        let cx = CGFloat(clamped) * (size.width - activeDotSize) + activeDotSize * 0.5
                        let isSelected = activeCommentFraction.map { abs($0 - clamped) < 0.002 } ?? false
                        let d = isSelected ? activeDotSize : baseDotSize
                        let dotRect = CGRect(x: cx - d * 0.5, y: markerY - d * 0.5, width: d, height: d)
                        let color = isSelected
                            ? playedColor
                            : (clamped <= displayProgress ? playedColor.opacity(0.65) : unplayedColor.opacity(1.5))
                        ctx.fill(Path(ellipseIn: dotRect), with: .color(color))
                    }
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    hoverFraction = min(max(loc.x / max(geo.size.width, 1), 0), 1)
                case .ended:
                    hoverFraction = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        guard onSeek != nil else { return }
                        let f = min(max(v.location.x / max(geo.size.width, 1), 0), 1)
                        dragFraction = f
                        onScrubChange?(f)
                    }
                    .onEnded { v in
                        guard let onSeek else { return }
                        let f = min(max(v.location.x / max(geo.size.width, 1), 0), 1)
                        dragFraction = nil
                        onScrubChange?(nil)
                        onSeek(f)
                    }
            )
        }
        .frame(height: height)
        .task(id: url) {
            guard let url else {
                loadedWaveform = nil
                return
            }
            if let data = await WaveformCache.shared.waveform(for: url) {
                loadedWaveform = (url, data)
            }
        }
    }

    /// Deterministic gentle wave silhouette while waveform JSON loads.
    fileprivate static func placeholderBars(count: Int) -> [Double] {
        (0..<count).map { i in
            let x = Double(i) / Double(max(count, 1))
            return 0.22 + 0.28 * abs(sin(x * .pi * 3.5 + 0.4))
        }
    }
}

/// Caches the downsampled amplitude bars and pre-built rounded-rect `Path` so playback ticks
/// only fill the existing path instead of recomputing ~1,800 samples and ~200 rects every frame.
/// Deliberately not `@Observable` so cache population inside `Canvas` never triggers redraws.
private final class WaveformRenderCache {
    private var barKey: (url: URL?, hasWaveform: Bool, barCount: Int)?
    private var bars: [Double] = []
    private var pathKey: (url: URL?, hasWaveform: Bool, barCount: Int, height: CGFloat)?
    private var path = Path()

    func barsPath(
        url: URL?,
        waveform: SCWaveform?,
        barCount: Int,
        height: CGFloat,
        barWidth: CGFloat,
        step: CGFloat
    ) -> Path {
        let hasWaveform = waveform != nil
        if let key = pathKey,
           key.url == url,
           key.hasWaveform == hasWaveform,
           key.barCount == barCount,
           key.height == height {
            return path
        }
        if barKey?.url != url || barKey?.hasWaveform != hasWaveform || barKey?.barCount != barCount {
            bars = waveform?.normalizedBars(count: barCount) ?? WaveformView.placeholderBars(count: barCount)
            barKey = (url, hasWaveform, barCount)
        }
        var built = Path()
        for i in 0..<bars.count {
            let amp = bars[i]
            let h = max(3, CGFloat(amp) * height)
            let x = CGFloat(i) * step
            let y = height - h
            built.addRoundedRect(
                in: CGRect(x: x, y: y, width: barWidth, height: h),
                cornerSize: CGSize(width: 1.25, height: 1.25)
            )
        }
        path = built
        pathKey = (url, hasWaveform, barCount, height)
        return built
    }
}

#if DEBUG && os(macOS)
#Preview {
    VStack(spacing: 18) {
        WaveformView(url: PreviewData.track.waveformURL, progress: 0.35, isActive: true, height: 48)
        WaveformView(url: PreviewData.longTrack.waveformURL, progress: 0, isActive: false)
        // While the waveform loads, or when a track has none.
        WaveformView(url: nil, progress: 0.6, isActive: true)
    }
    .padding(20)
    .frame(width: 560)
}
#endif
