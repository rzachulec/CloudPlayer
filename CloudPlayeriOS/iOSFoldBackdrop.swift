import CoreImage
import Metal
import Nuke
import os
import SwiftUI
import UIKit

/// Renders a single static frame of the iOS Now Playing backdrop:
/// - Mac Focus Mode's 3-layer brightness-softmax "folds" (`FocusFolds.metal`)
/// - **Color-Pinned Folds + Radial Bloom**: anchors the folds near the artwork to its real
///   spatial colors and radiates a subtle bloom from highlights near the border
/// - **Polar Edge Curtain + Light Leaks**: starts with an exact 1:1 border-pixel colour match
///   at `d = 0` (zero saturation/glow shift at the edge) and stretches outward with
///   distance-increasing blur and screen-blend light leaks
///
/// Compiles a tiny Metal compute kernel at runtime (no Xcode Metal Toolchain needed), renders at
/// lean resolution (`240 × H`, ~11 texture samples/pixel) off the main thread in ~1–3 ms, and
/// caches the resulting `UIImage` for 0% steady-state CPU/GPU usage.
final class iOSFoldBackdropRenderer: @unchecked Sendable {
    static let shared = iOSFoldBackdropRenderer()

    struct Rendered: Sendable {
        let image: UIImage
        /// Mean sRGB luma (0…1) of the blurred cover, used to adapt the lower readability scrim.
        let meanLuma: Double
    }

    private final class CacheEntry: NSObject {
        let rendered: Rendered
        init(_ rendered: Rendered) { self.rendered = rendered }
    }

    private struct FoldUniforms {
        var size: SIMD2<Float>
        var decisiveness: Float
        var phase: Float
        var mA: SIMD4<Float>
        var mB: SIMD4<Float>
        var mC: SIMD4<Float>
        var coverRect: SIMD4<Float>
        var oA: SIMD2<Float>
        var oB: SIMD2<Float>
        var oC: SIMD2<Float>
        var coverRadius: Float
        var pad0: Float = 0
    }

    private struct MetalResources {
        var device: MTLDevice?
        var commandQueue: MTLCommandQueue?
        var pipeline: MTLComputePipelineState?
        var ciContext: CIContext?
        var warmedCoreImage: Bool = false
    }

    private let resourcesLock = OSAllocatedUnfairLock<MetalResources>(initialState: MetalResources())
    private let pendingPrewarmLock = OSAllocatedUnfairLock<URL?>(initialState: nil)
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private let extendedSRGB = CGColorSpace(name: CGColorSpace.extendedSRGB)!
    private let cache: NSCache<NSString, CacheEntry> = {
        let c = NSCache<NSString, CacheEntry>()
        c.countLimit = 12
        return c
    }()
    private let fallbackCache: NSCache<NSString, CacheEntry> = {
        let c = NSCache<NSString, CacheEntry>()
        c.countLimit = 12
        return c
    }()

    /// Standard overscanned portrait geometry used when pre-rendering a track's backdrop before
    /// the Now Playing sheet has ever been laid out (overscan = 1.26, full-width square cover).
    static let defaultPrewarmAspect: CGFloat = 2.02
    static let defaultPrewarmCoverRect = CGRect(x: 0.103, y: 0.145, width: 0.794, height: 0.393)
    static let defaultPrewarmCoverRadius: CGFloat = 0.024

    private init() {
        Task { @MainActor [weak self] in
            ShaderLifecycleTracker.shared.addForegroundHandler { [weak self] in
                self?.flushDeferredWorkOnForeground()
            }
        }
    }

    private func ensureResources() -> (MTLDevice, MTLCommandQueue, MTLComputePipelineState, CIContext)? {
        resourcesLock.withLock { res in
            if let d = res.device, let q = res.commandQueue, let p = res.pipeline, let ci = res.ciContext {
                return (d, q, p, ci)
            }
            let dev = res.device ?? MTLCreateSystemDefaultDevice()
            res.device = dev
            guard let dev else { return nil }

            let queue = res.commandQueue ?? dev.makeCommandQueue()
            res.commandQueue = queue
            guard let queue else { return nil }

            if res.ciContext == nil {
                res.ciContext = CIContext(
                    mtlCommandQueue: queue,
                    options: [
                        .workingFormat: CIFormat.RGBAh,
                        .cacheIntermediates: false,
                    ]
                )
            }

            if res.pipeline == nil,
               let library = try? dev.makeLibrary(source: Self.metalSource, options: nil),
               let fn = library.makeFunction(name: "renderFoldBackdrop") {
                res.pipeline = try? dev.makeComputePipelineState(function: fn)
            }

            guard let pipeline = res.pipeline, let ci = res.ciContext else { return nil }
            return (dev, queue, pipeline, ci)
        }
    }

    private func resetPipelineForRecovery() {
        resourcesLock.withLock { res in
            res.pipeline = nil
            res.commandQueue = nil
            res.ciContext = nil
            res.warmedCoreImage = false
        }
    }

    private func flushDeferredWorkOnForeground() {
        let pendingURL = pendingPrewarmLock.withLock { url -> URL? in
            let current = url
            url = nil
            return current
        }
        Task.detached(priority: .utility) {
            guard ShaderLifecycleTracker.isGPUAllowed else { return }
            let renderer = iOSFoldBackdropRenderer.shared
            renderer.warmUpCoreImageBlurIfNeeded()
            if let pendingURL {
                Self.prewarm(artworkURL: pendingURL)
            }
        }
    }

    /// Compiles both the custom Metal pipeline and Core Image's internal GaussianBlur pipeline
    /// off the main thread during idle launch time so the first open of Now Playing never stalls.
    static func warmUp() {
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(250))
            guard ShaderLifecycleTracker.isGPUAllowed else {
                await MainActor.run { ShaderLifecycleTracker.shared.markDeferredInBackground(reason: "warmup-bg") }
                return
            }
            await MainActor.run { ShaderLifecycleTracker.shared.markWarming() }
            let renderer = iOSFoldBackdropRenderer.shared
            renderer.warmUpCoreImageBlurIfNeeded()
        }
    }

    /// Pre-renders and caches a track's backdrop in the background while the user is browsing,
    /// so tapping the mini-player displays the folds frame on frame 0 with zero lag.
    static func prewarm(artworkURL: URL?) {
        guard let artworkURL else { return }
        let urlKey = artworkURL.absoluteString
        if shared.cachedFallback(for: urlKey) != nil { return }
        guard ShaderLifecycleTracker.isGPUAllowed else {
            shared.pendingPrewarmLock.withLock { $0 = artworkURL }
            Task { @MainActor in
                ShaderLifecycleTracker.shared.markDeferredInBackground(reason: "prewarm-bg")
            }
            return
        }
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            guard ShaderLifecycleTracker.isGPUAllowed else {
                iOSFoldBackdropRenderer.shared.pendingPrewarmLock.withLock { $0 = artworkURL }
                await MainActor.run {
                    ShaderLifecycleTracker.shared.markDeferredInBackground(reason: "prewarm-bg-late")
                }
                return
            }
            let renderer = iOSFoldBackdropRenderer.shared
            if renderer.cachedFallback(for: urlKey) != nil { return }
            let sourceImage: UIImage?
            if let cached = ImagePipeline.shared.cache.cachedImage(for: ImageRequest(url: artworkURL))?.image {
                sourceImage = cached
            } else {
                sourceImage = try? await ImagePipeline.shared.image(for: artworkURL)
            }
            guard !Task.isCancelled, let sourceImage else { return }
            _ = renderer.render(
                from: sourceImage,
                cacheKey: "\(urlKey)#prewarm",
                urlKey: urlKey,
                aspectRatio: defaultPrewarmAspect,
                normalizedCoverRect: defaultPrewarmCoverRect,
                normalizedCoverRadius: defaultPrewarmCoverRadius
            )
        }
    }

    private func warmUpCoreImageBlurIfNeeded() {
        guard ShaderLifecycleTracker.isGPUAllowed else { return }
        guard let (_, _, _, ciContext) = ensureResources() else {
            Task { @MainActor in
                ShaderLifecycleTracker.shared.markFailed(reason: "ios-pipeline-init-failed")
            }
            return
        }
        let alreadyWarmed = resourcesLock.withLock { res -> Bool in
            if res.warmedCoreImage { return true }
            res.warmedCoreImage = true
            return false
        }
        guard !alreadyWarmed else { return }

        // Trigger Core Image's lazy CIGaussianBlur Metal shader compile on a tiny 16×16 image once.
        let rect = CGRect(x: 0, y: 0, width: 16, height: 16)
        let solid = CIImage(color: .gray).cropped(to: rect)
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 3.0)
            .cropped(to: rect)
        var px = [UInt8](repeating: 0, count: 16 * 16 * 4)
        ciContext.render(
            solid,
            toBitmap: &px,
            rowBytes: 16 * 4,
            bounds: rect,
            format: .RGBA8,
            colorSpace: srgb
        )
        Task { @MainActor in
            ShaderLifecycleTracker.shared.markReady()
        }
    }

    func cached(for key: String) -> Rendered? {
        cache.object(forKey: key as NSString)?.rendered
    }

    func cachedFallback(for urlKey: String) -> Rendered? {
        fallbackCache.object(forKey: urlKey as NSString)?.rendered
    }

    /// Renders a single folds + exact-edge polar-curtain frame aligned with `normalizedCoverRect`
    /// (in `[0, 1]` coordinates relative to the backdrop's top-left origin).
    func render(
        from source: UIImage,
        cacheKey: String,
        urlKey: String? = nil,
        aspectRatio: CGFloat,
        normalizedCoverRect: CGRect,
        normalizedCoverRadius: CGFloat
    ) -> Rendered? {
        if let hit = cached(for: cacheKey) {
            Task { @MainActor in ShaderLifecycleTracker.shared.markReady() }
            return hit
        }
        guard ShaderLifecycleTracker.isGPUAllowed else {
            Task { @MainActor in
                ShaderLifecycleTracker.shared.markDeferredInBackground(reason: "render-skipped-bg")
            }
            return nil
        }
        guard let cg = source.cgImage,
              let (device, commandQueue, pipeline, ciContext) = ensureResources() else {
            Task { @MainActor in
                ShaderLifecycleTracker.shared.markFailed(reason: "ios-metal-resources-unavailable")
            }
            return nil
        }

        let clampedAspect = min(max(aspectRatio, 0.35), 2.6)
        let outWidth: Int
        let outHeight: Int
        if clampedAspect >= 1.0 {
            outWidth = 260
            outHeight = min(680, Int((CGFloat(outWidth) * clampedAspect).rounded()))
        } else {
            outHeight = 260
            outWidth = min(680, Int((CGFloat(outHeight) / clampedAspect).rounded()))
        }

        let edgeSide = 128
        let texSide = 240
        let shapeSide = 256
        let edgeRect = CGRect(x: 0, y: 0, width: edgeSide, height: edgeSide)
        let texRect = CGRect(x: 0, y: 0, width: texSide, height: texSide)
        let shapeRect = CGRect(x: 0, y: 0, width: shapeSide, height: shapeSide)

        let input = CIImage(cgImage: cg)
        guard input.extent.width > 0, input.extent.height > 0 else { return nil }

        // 1. Softly blurred border texture (`edgeSoft`, 128×128, σ = 3.2 ≈ 2.5% of side):
        //    even/uniform cover edges preserve their exact RGB and vanish into the backdrop,
        //    while uneven/busy edges soften into smooth tone so the cover reads with crisp structure.
        let toEdge = CGAffineTransform(
            scaleX: CGFloat(edgeSide) / input.extent.width,
            y: CGFloat(edgeSide) / input.extent.height
        )
        let edgeCI = input
            .clampedToExtent()
            .transformed(by: toEdge)
            .applyingGaussianBlur(sigma: 3.2)
            .cropped(to: edgeRect)

        // 2. Blurred colour copy (`tex`, 240×240, σ = 10.5) for velvety folds and mid-field curtain.
        let toTex = CGAffineTransform(
            scaleX: CGFloat(texSide) / input.extent.width,
            y: CGFloat(texSide) / input.extent.height
        )
        let texCI = input
            .clampedToExtent()
            .transformed(by: toTex)
            .applyingGaussianBlur(sigma: 10.5)
            .cropped(to: texRect)

        // 3. 16-bit float shape copy (`shape`, 256×256) for smooth fold boundaries and far-curtain melt.
        let toShape = CGAffineTransform(
            scaleX: CGFloat(shapeSide) / CGFloat(texSide),
            y: CGFloat(shapeSide) / CGFloat(texSide)
        )
        let shapeCI = texCI
            .clampedToExtent()
            .transformed(by: toShape)
            .applyingGaussianBlur(sigma: 6.5)
            .cropped(to: shapeRect)

        let stats = measureBrightness(of: shapeCI, extent: shapeRect, using: ciContext)

        // 4. Allocate compact GPU textures.
        let edgeDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: edgeSide, height: edgeSide, mipmapped: false
        )
        edgeDesc.usage = [.shaderRead, .shaderWrite]
        edgeDesc.storageMode = .private

        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: texSide, height: texSide, mipmapped: false
        )
        texDesc.usage = [.shaderRead, .shaderWrite]
        texDesc.storageMode = .private

        let shapeDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: shapeSide, height: shapeSide, mipmapped: false
        )
        shapeDesc.usage = [.shaderRead, .shaderWrite]
        shapeDesc.storageMode = .private

        let outDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: outWidth, height: outHeight, mipmapped: false
        )
        outDesc.usage = [.shaderWrite]
        outDesc.storageMode = .shared

        guard let edgeMTL = device.makeTexture(descriptor: edgeDesc),
              let texMTL = device.makeTexture(descriptor: texDesc),
              let shapeMTL = device.makeTexture(descriptor: shapeDesc),
              let outMTL = device.makeTexture(descriptor: outDesc),
              let cmd = commandQueue.makeCommandBuffer() else {
            return nil
        }

        // Render with `isFlipped = true` so UV (0, 0) is the artwork's top-left corner,
        // matching SwiftUI's top-left coordinate space for exact 4-side colour matching.
        func encodeCI(_ image: CIImage, to texture: MTLTexture, colorSpace: CGColorSpace) -> Bool {
            let dest = CIRenderDestination(mtlTexture: texture, commandBuffer: cmd)
            dest.isFlipped = true
            dest.colorSpace = colorSpace
            return (try? ciContext.startTask(toRender: image, to: dest)) != nil
        }

        guard encodeCI(edgeCI, to: edgeMTL, colorSpace: srgb),
              encodeCI(texCI, to: texMTL, colorSpace: srgb),
              encodeCI(shapeCI, to: shapeMTL, colorSpace: extendedSRGB) else {
            return nil
        }

        let phase = Self.stablePhase(for: cacheKey)
        let (mA, oA) = Self.layerA(phase)
        let (mB, oB) = Self.layerB(phase)
        let (mC, oC) = Self.layerC(phase)

        let coverPx = SIMD4<Float>(
            Float(normalizedCoverRect.minX * CGFloat(outWidth)),
            Float(normalizedCoverRect.minY * CGFloat(outHeight)),
            Float(normalizedCoverRect.width * CGFloat(outWidth)),
            Float(normalizedCoverRect.height * CGFloat(outHeight))
        )
        let coverRadiusPx = Float(normalizedCoverRadius * CGFloat(outWidth))

        var uniforms = FoldUniforms(
            size: SIMD2(Float(outWidth), Float(outHeight)),
            decisiveness: stats.decisiveness,
            phase: Float(phase),
            mA: mA,
            mB: mB,
            mC: mC,
            coverRect: coverPx,
            oA: oA,
            oB: oB,
            oC: oC,
            coverRadius: coverRadiusPx
        )

        guard let enc = cmd.makeComputeCommandEncoder() else { return nil }
        enc.setComputePipelineState(pipeline)
        enc.setTexture(texMTL, index: 0)
        enc.setTexture(shapeMTL, index: 1)
        enc.setTexture(edgeMTL, index: 2)
        enc.setTexture(outMTL, index: 3)
        enc.setBytes(&uniforms, length: MemoryLayout<FoldUniforms>.stride, index: 0)

        let tw = max(1, pipeline.threadExecutionWidth)
        let th = max(1, pipeline.maxTotalThreadsPerThreadgroup / tw)
        let tgSize = MTLSize(width: tw, height: th, depth: 1)
        let tgCount = MTLSize(
            width: (outWidth + tw - 1) / tw,
            height: (outHeight + th - 1) / th,
            depth: 1
        )
        enc.dispatchThreadgroups(tgCount, threadsPerThreadgroup: tgSize)
        enc.endEncoding()

        cmd.commit()
        cmd.waitUntilCompleted()

        guard cmd.status == .completed else {
            let errText = cmd.error?.localizedDescription ?? "status=\(cmd.status.rawValue)"
            if ShaderLifecycleTracker.isGPUAllowed {
                resetPipelineForRecovery()
                Task { @MainActor in
                    ShaderLifecycleTracker.shared.markFailed(reason: "ios-cmd-\(errText)")
                }
            } else {
                Task { @MainActor in
                    ShaderLifecycleTracker.shared.markDeferredInBackground(reason: "ios-cmd-bg-\(errText)")
                }
            }
            return nil
        }

        let bytesPerRow = outWidth * 4
        var data = Data(count: bytesPerRow * outHeight)
        data.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            outMTL.getBytes(
                base,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, outWidth, outHeight),
                mipmapLevel: 0
            )
        }

        guard let provider = CGDataProvider(data: data as CFData),
              let outCG = CGImage(
                width: outWidth,
                height: outHeight,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: srgb,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            return nil
        }

        let result = Rendered(image: UIImage(cgImage: outCG), meanLuma: stats.meanLuma)
        let entry = CacheEntry(result)
        cache.setObject(entry, forKey: cacheKey as NSString)
        if let urlKey {
            fallbackCache.setObject(entry, forKey: urlKey as NSString)
        }
        Task { @MainActor in
            ShaderLifecycleTracker.shared.markReady()
        }
        return result
    }

    private func measureBrightness(of image: CIImage, extent: CGRect, using ciContext: CIContext) -> (decisiveness: Float, meanLuma: Double) {
        let n = 24
        let small = image.transformed(by: CGAffineTransform(
            scaleX: CGFloat(n) / extent.width,
            y: CGFloat(n) / extent.height
        ))
        var px = [Float](repeating: 0, count: n * n * 4)
        ciContext.render(
            small,
            toBitmap: &px,
            rowBytes: n * 4 * MemoryLayout<Float>.size,
            bounds: CGRect(x: 0, y: 0, width: n, height: n),
            format: .RGBAf,
            colorSpace: srgb
        )
        var sum: Float = 0
        var sumSq: Float = 0
        for i in 0..<(n * n) {
            let l = 0.2126 * px[i * 4] + 0.7152 * px[i * 4 + 1] + 0.0722 * px[i * 4 + 2]
            sum += l
            sumSq += l * l
        }
        let count = Float(n * n)
        let mean = sum / count
        let spread = max(0, sumSq / count - mean * mean).squareRoot()
        let decisiveness = 2.8 * min(3, max(0.75, 0.165 / max(spread, 0.01)))
        return (decisiveness, Double(min(max(mean, 0), 1)))
    }

    /// Deterministic phase per artwork URL (0…10,000) so reopening Now Playing keeps the same frame.
    private static func stablePhase(for key: String) -> Double {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return Double(hash % 10_000)
    }

    private typealias Layer = (m: SIMD4<Float>, o: SIMD2<Float>)

    /// Matches `FoldField.layerA` in FocusModeView.swift.
    private static func layerA(_ t: Double) -> Layer {
        let st = 0.12 * sin(t * 0.09)
        let k = 1 / (1.75 * 1.12)
        let r = -(t * 5).truncatingRemainder(dividingBy: 360) * .pi / 180
        let (c, s) = (cos(r), sin(r))
        let (sx, sy) = (1 / (1 + st), 1 / (1 - st))
        return (
            SIMD4(Float(k * c * sx), Float(-k * s * sy), Float(k * s * sx), Float(k * c * sy)),
            SIMD2(Float(cos(t * 0.13) * 0.0875), Float(sin(t * 0.17) * 0.0875))
        )
    }

    /// Matches `FoldField.layerB` in FocusModeView.swift.
    private static func layerB(_ t: Double) -> Layer {
        let k = 1 / (1.75 * (1.3 + 0.08 * sin(t * 0.21)))
        let r = -(-t * 3.5 + 140).truncatingRemainder(dividingBy: 360) * .pi / 180
        let (c, s) = (cos(r), sin(r))
        return (
            SIMD4(Float(k * c), Float(-k * s), Float(k * s), Float(k * c)),
            SIMD2(Float(sin(t * 0.11) * 0.0875 + 0.14), Float(cos(t * 0.15) * 0.0875 - 0.0875))
        )
    }

    /// Matches `FoldField.layerC` in FocusModeView.swift.
    private static func layerC(_ t: Double) -> Layer {
        let k = 1 / (1.75 * 1.45)
        let r = -(t * 2.2 + 260).truncatingRemainder(dividingBy: 360) * .pi / 180
        let (c, s) = (cos(r), sin(r))
        return (
            SIMD4(Float(k * c), Float(-k * s), Float(k * s), Float(k * c)),
            SIMD2(Float(-0.10 + cos(t * 0.07) * 0.08), Float(0.12 + sin(t * 0.09) * 0.08))
        )
    }

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct FoldUniforms {
        float2 size;
        float decisiveness;
        float phase;
        float4 mA;
        float4 mB;
        float4 mC;
        float4 coverRect;
        float2 oA;
        float2 oB;
        float2 oC;
        float coverRadius;
        float pad0;
    };

    static inline float luma(float3 c) {
        return dot(c, float3(0.2126, 0.7152, 0.0722));
    }

    static inline float3 boostSaturation(float3 c, float sat) {
        float l = luma(c);
        return clamp(l + (c - l) * sat, 0.0, 1.0);
    }

    static inline float2 layerUV(float2 p, float4 m, float2 o) {
        float2 q = p - o;
        return float2(m.x * q.x + m.y * q.y, m.z * q.x + m.w * q.y) + 0.5;
    }

    /// Maps an angle around the cover onto its perimeter at `radiusFromCenter` (0…0.5).
    static inline float2 perimeterUV(float angle, float radiusFromCenter) {
        float2 dir = float2(cos(angle), sin(angle));
        float m = max(abs(dir.x), abs(dir.y));
        return float2(0.5) + (dir / max(m, 1e-4)) * radiusFromCenter;
    }

    /// Distance from the centre along first-quadrant unit ray `u` to the rounded-rect boundary.
    static inline float rayToRoundedRect(float2 u, float2 h, float r) {
        u = max(u, float2(1e-5));
        float t = min(h.x / u.x, h.y / u.y);
        float2 c = h - r;
        float2 hit = u * t;
        if (hit.x > c.x && hit.y > c.y) {
            float b = dot(u, c);
            t = b + sqrt(max(b * b - dot(c, c) + r * r, 0.0));
        }
        return t;
    }

    /// Maps an angle around the cover onto its rounded-rect border (slightly inset to avoid 1px artefacts).
    static inline float2 roundedBorderUV(float angle, float2 half_, float r, float2 center, float4 coverRect) {
        float2 dir = normalize(float2(cos(angle), sin(angle)) * half_);
        float2 hit = dir * rayToRoundedRect(abs(dir), half_, r);
        return clamp((center + hit - dir * 1.0 - coverRect.xy) / coverRect.zw, 0.008, 0.992);
    }

    kernel void renderFoldBackdrop(
        texture2d<half, access::sample> tex [[texture(0)]],
        texture2d<half, access::sample> shape [[texture(1)]],
        texture2d<half, access::sample> edgeSoft [[texture(2)]],
        texture2d<half, access::write> outTex [[texture(3)]],
        constant FoldUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
            return;
        }

        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float2 position = float2(gid) + 0.5;
        float2 p = (position - u.size * 0.5) / max(u.size.x, u.size.y);

        // --- Base 3-layer softmax folds (6 texture samples) ---
        float2 uvA = layerUV(p, u.mA, u.oA);
        float2 uvB = layerUV(p, u.mB, u.oB);
        float2 uvC = layerUV(p, u.mC, u.oC);

        float3 a = float3(tex.sample(s, uvA).rgb);
        float3 b = float3(tex.sample(s, uvB).rgb);
        float3 c = float3(tex.sample(s, uvC).rgb);

        float3 L = float3(
            luma(float3(shape.sample(s, uvA).rgb)),
            luma(float3(shape.sample(s, uvB).rgb)),
            luma(float3(shape.sample(s, uvC).rgb))
        );
        float3 S = (L - (L.x + L.y + L.z) / 3.0) * u.decisiveness;

        const float temp = 0.35;
        float3 e = exp((S - max(S.x, max(S.y, S.z))) / temp);
        e /= (e.x + e.y + e.z);
        float3 rgb = boostSaturation(a * e.x + b * e.y + c * e.z, 1.38);

        // --- #1 Color-Pinned Folds + #5 Exact-Edge Polar Curtain & Light Leaks ---
        if (u.coverRect.z > 1.0 && u.coverRect.w > 1.0) {
            float2 half_ = u.coverRect.zw * 0.5;
            float2 center = u.coverRect.xy + half_;
            float2 rel = position - center;
            float2 q = abs(rel) - (half_ - u.coverRadius);
            float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - u.coverRadius;
            float W = min(u.coverRect.z, u.coverRect.w);
            float dPos = max(d, 0.0);

            // #1: Anchor nearby folds to the artwork's real spatial colour map (1 texture sample).
            float2 pinUV = clamp((position - u.coverRect.xy) / u.coverRect.zw, 0.015, 0.985);
            float3 pinned = float3(tex.sample(s, pinUV).rgb);
            float pinX = dPos / (1.05 * W);
            float pinW = 0.55 * exp(-pinX * pinX);
            rgb = mix(rgb, boostSaturation(pinned, 1.25), pinW);

            // #5: Polar edge curtain — stretches evenly and far out from all 4 sides with
            // velvety distance-increasing blur and gentle light leaks.
            if (dPos < 2.6 * W) {
                float2 un = rel / max(half_, float2(1.0));
                float turnRay = (atan2(un.y, un.x) + M_PI_F) / (2.0 * M_PI_F);

                // Right-angle exit near each side, fanning smoothly out around corners without hooks.
                float rb = max(u.coverRadius, 0.28 * W);
                float2 qb = abs(rel) - (half_ - rb);
                float2 nearB = (qb.x > 0.0 && qb.y > 0.0)
                    ? (half_ - rb) + normalize(qb) * rb
                    : (qb.x > qb.y ? float2(half_.x, abs(rel.y)) : float2(abs(rel.x), half_.y));
                nearB *= float2(rel.x >= 0.0 ? 1.0 : -1.0, rel.y >= 0.0 ? 1.0 : -1.0);
                float2 nb = nearB / max(half_, float2(1.0));
                float turnNormal = (atan2(nb.y, nb.x) + M_PI_F) / (2.0 * M_PI_F);

                float normalWeight = smoothstep(0.0, 0.035 * W, dPos)
                                   * (1.0 - smoothstep(0.22 * W, 0.95 * W, dPos));
                float dTurn = turnNormal - turnRay;
                dTurn -= round(dTurn);
                float turn = fract(turnRay + normalWeight * dTurn);
                float ang = turn * 2.0 * M_PI_F - M_PI_F;

                // Subtle organic sway that keeps the stretch smooth and even across all 4 sides.
                float bendAmp = 0.075 * smoothstep(0.06 * W, 0.85 * W, dPos);
                float ph = u.phase * 0.07;
                ang += bendAmp * (0.6 * sin(2.0 * ang + ph) + 0.4 * sin(ang - 0.7 * ph + 1.3));

                // Continuous velvety blur widening smoothly over the longer stretch.
                float rag = 0.5 + 0.5 * (0.6 * sin(5.0 * ang + ph * 1.3)
                                       + 0.4 * sin(9.0 * ang - ph * 0.9 + 2.0));
                float nd = dPos / (W * mix(0.92, 1.10, rag));
                float blurT = (nd * nd) / (nd * nd + 0.014);

                // 3-tap tangential average on `tex` (mid-field curtain, wide silky spread).
                float spread = mix(0.07, 0.42, blurT);
                float3 midCol = float3(tex.sample(s, perimeterUV(ang - spread, 0.476)).rgb) * 0.25
                              + float3(tex.sample(s, perimeterUV(ang,          0.476)).rgb) * 0.50
                              + float3(tex.sample(s, perimeterUV(ang + spread, 0.476)).rgb) * 0.25;

                // Softened rounded-rect border colour (only sampled near the cover where visible).
                float3 curtain = midCol;
                if (blurT < 0.72) {
                    float edgeSpread = 0.06;
                    float3 nearCol = float3(edgeSoft.sample(s, roundedBorderUV(ang - edgeSpread, half_, u.coverRadius, center, u.coverRect)).rgb) * 0.25
                                   + float3(edgeSoft.sample(s, roundedBorderUV(ang,              half_, u.coverRadius, center, u.coverRect)).rgb) * 0.50
                                   + float3(edgeSoft.sample(s, roundedBorderUV(ang + edgeSpread, half_, u.coverRadius, center, u.coverRect)).rgb) * 0.25;
                    curtain = mix(nearCol, midCol, smoothstep(0.0, 0.55, blurT));
                }

                // Far-field soft melt + gentle inward bloom (only sampled away from the exact edge).
                if (blurT > 0.20) {
                    float3 farCol = float3(shape.sample(s, perimeterUV(ang, 0.45)).rgb);
                    float3 inward = float3(shape.sample(s, perimeterUV(ang, 0.32)).rgb);
                    float3 farMix = mix(farCol, inward, 0.25);
                    curtain = mix(curtain, farMix, smoothstep(0.20, 1.0, blurT));
                }

                // Zero saturation shift right at d = 0 (exact colour match), easing in outward.
                float outT = smoothstep(0.0, 0.28 * W, dPos);
                float3 leakCol = boostSaturation(curtain, mix(1.0, 1.20, outT));

                // Behind the cover's progressively-feathered edges (d < 0), align pixel-for-pixel
                // with `edgeSoft` at the exact cover UV so the sharp Retina cover melts continuously
                // into its own blurred twin with zero visible edge line.
                if (d < 0.0) {
                    float2 coverUV = clamp((position - u.coverRect.xy) / u.coverRect.zw, 0.004, 0.996);
                    float3 softInside = float3(edgeSoft.sample(s, coverUV).rgb);
                    float insideT = smoothstep(0.0, -0.08 * W, d);
                    leakCol = mix(leakCol, softInside, insideT);
                }

                // Longer, much more even reach (±8%) with a gentle long-tailed falloff so the
                // stretched edge colours glide smoothly across the full drawer with no tight halo.
                float reachVar = mix(
                    0.92, 1.08,
                    0.5 + 0.5 * (0.60 * sin(3.0 * ang + ph * 0.8)
                               + 0.40 * sin(5.0 * ang - ph * 1.1 + 1.7))
                );
                float reach = 1.05 * W * reachVar;
                float x = dPos / max(reach, 1.0);
                float w = exp(-pow(x, 1.45));

                // Screen-blend light leak kicks in only after leaving the border (0 at d = 0).
                float lift = saturate((luma(leakCol) - luma(rgb)) * 2.0) * (1.0 - luma(rgb));
                float glow = 0.65 * lift * smoothstep(0.02 * W, 0.22 * W, dPos);
                float3 lit = mix(leakCol, 1.0 - (1.0 - rgb) * (1.0 - leakCol), glow);

                // 100% exact border match at d = 0 (w = 1.0), melting seamlessly into the folds.
                rgb = mix(rgb, lit, w);
            }
        }

        // Interleaved gradient noise dither (±0.5 LSB) to eliminate 8-bit banding.
        float noise = fract(52.9829189 * fract(dot(position, float2(0.06711056, 0.00583715))));
        rgb = clamp(rgb + (noise - 0.5) / 255.0, 0.0, 1.0);

        outTex.write(half4(half3(rgb), 1.0h), gid);
    }
    """
}
