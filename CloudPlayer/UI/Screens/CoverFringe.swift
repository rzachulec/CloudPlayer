import CoreImage
import CoreImage.CIFilterBuiltins
import simd
import Vision

/// Softens a cover's "fringe" for Focus Mode's embedded copy: the subject stays sharp, everything
/// else blurs, more towards the cover's border, so the edge flows into the smear around it instead
/// of ending on crisp detail that the smear then has to break away from.
///
/// The subject is a guess, in order of preference:
/// 1. Vision's foreground instance mask (people, animals, objects), if it covers a plausible share
///    of the cover (3…85%): typographic or abstract covers often yield nothing, or everything.
/// 2. Vision's attention saliency heatmap (coarse, 68 × 68), normalised to its peak.
/// 3. A centred disc.
///
/// The mask is blurred and boosted so the subject keeps a soft margin and the blur ramps up
/// gradually around it. Blur amount = (1 − subject) × fringe, where fringe rises from a floor with
/// distance from the nearest part of the subject (a distance transform of its mask, not its
/// centre: a subject that reaches the border, like arms raised to the top edge, stays close
/// everywhere along it), more so towards the cover's border. Three blur levels are cross-faded by
/// that amount, which reads as a continuously increasing blur. Finally it's gated by the region's
/// uniformity: flat areas take the full blur, busy ones keep their detail. A thin band at the
/// border always gets a little blur on top, subject or not.
///
/// The blurs leave the subject out (normalised convolution: blur(cover × background) ÷
/// blur(background)), so a bright subject on a dark ground doesn't bloom into it: the ground
/// blurs only into itself.
enum CoverFringe {
    /// Blur of the three levels, as fractions of the side.
    static let sigmas = (light: 0.012, heavy: 0.045, extreme: 0.1)
    /// Blur of the subject mask (fraction of the side) and the gain after it: the blur feathers
    /// the mask out, the gain pulls the fully sharp area back out to roughly the subject's outline.
    static let maskSigma = 0.09
    static let maskGain: CGFloat = 2.0
    /// How much non-subject areas blur right next to the subject.
    static let floor: Float = 0.1
    /// Distance from the subject (fraction of the side) over which the blur ramps up to full.
    static let ramp: (Float, Float) = (0.03, 0.35)
    /// How much of the full blur away from the border (1 at the border).
    static let innerShare: Float = 0.55
    /// < 1 pushes the amount up, so more of the fringe reaches the heavier levels.
    static let curve: Float = 0.7
    /// Detail gate: busy regions keep detail, flat ones blur freely. Local detail is the mean
    /// luminance difference from the light blur over a neighbourhood of `detailSigma` (fraction of
    /// the side), divided by the cover's 90th percentile of it, but never by less than
    /// `detailFloor`, so a cover that's busy all over still counts as busy. From `detailRange`'s
    /// lower to upper end, the amount falls from full to `detailKeep` of it.
    static let detailSigma = 0.06
    static let detailFloor: Float = 0.04
    static let detailRange: (Float, Float) = (0.3, 1.1)
    static let detailKeep: Float = 0.35
    /// The border always softens a little, whatever's there (subject or detail), so the cover never
    /// ends on a crisp edge for the smear to break away from: a plain blur of `edgeSigma` (fraction
    /// of the side), full at the border, fading out over `edgeBand` of the side.
    static let edgeSigma = 0.012
    static let edgeBand = 0.07
    /// Intrusion (see `intrusion(of:)`): text share over which the blur fades out, and photo-ness
    /// over which it fades in.
    static let textRange = (0.03, 0.12)
    static let photoRange = (0.45, 0.75)

    /// Containment: the reach (fraction of the side) of the background fill that stands in for
    /// an object at the border, and how much background must be within it to trust the fill.
    static let containSigma = 0.01
    static let containTrust: (CGFloat, CGFloat) = (0.02, 0.18)
    /// Over this much of the side in from the border, a contained object fades into that
    /// background fill in the cover itself, so it dissolves at the edge instead of being cut off
    /// by it (and the cover's edge matches the smear leaving it).
    static let containBand = 0.05
    /// How fully containment applies, 0…1: below 1 the smear off an object at the border still
    /// carries some of the object's colour (at ½, half the object's and half the background's;
    /// the cover fades it as far), so it still streams out, just quieter. 1 cut the smear off
    /// entirely, which went dead on dark covers.
    static let containStrength: CGFloat = 0.8

    /// What `prepare` hands the cover atlas, all `n` × `n`, extended sRGB float.
    struct Prepared {
        /// The cover as shown: its fringe softened as far as `intrusion(of:)` allows.
        let cover: CGImage
        /// What the smear takes its colours from: the cover, but where an object (Vision's
        /// foreground mask, not the saliency or disc guesses) meets the border, the background
        /// around it instead, so the object stays inside the cover rather than streaking out.
        /// Nil when there's no object.
        let leak: CGImage?
        /// Gray, 1 where `leak` stands in for an object: where the shader mustn't start the smear
        /// from the cover's own edge pixel. In `linear` (extended linear sRGB), so its values are
        /// the mask's own, not gamma-encoded: read it in that space. Nil with `leak`.
        let contained: CGImage?
    }

    /// Nil if anything fails; the caller then uses the cover as is.
    static func prepare(_ cg: CGImage, size n: Int) -> Prepared? {
        let k = Float(intrusion(of: cg))
        let side = CGFloat(n)
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let toN = CGAffineTransform(scaleX: side / CGFloat(cg.width), y: side / CGFloat(cg.height))
        // Clamped before scaling, so the resampled border stays opaque (a translucent rim greys
        // the background-only blurs, which divide by coverage).
        let sharp = CIImage(cgImage: cg).clampedToExtent().transformed(by: toN).cropped(to: rect)

        let found = subjectMask(cg)
        let subject = gray((found?.mask ?? centreDisc(cg)).clampedToExtent().transformed(by: toN)).cropped(to: rect)
        // The subject itself, a touch grown so its antialiased rim counts too; 1 − core weights
        // the background-only blurs.
        let core = remap(blur(subject, sigma: 0.002 * Double(n), in: rect), scale: 2.5, bias: 0).cropped(to: rect)
        let ground = core.applyingFilter("CIColorInvert")

        // A designed cover stays crisp, edges and all.
        var out = sharp
        if k > 0.02 { out = soften(sharp, core: core, ground: ground, subject: subject, k: k, side: n) }

        let space = CGColorSpace(name: CGColorSpace.extendedSRGB)
        func make(_ image: CIImage) -> CGImage? {
            context.createCGImage(image, from: rect, format: .RGBAf, colorSpace: space)
        }
        guard found?.isObject == true else {
            guard let cover = make(out) else { return nil }
            return Prepared(cover: cover, leak: nil, contained: nil)
        }

        // The background around the object, filled in over it (background-only blur, wide), and
        // trusted only where enough background is near: an object filling a whole side has none.
        let sigma = containSigma * Double(n)
        let fill = groundBlur(out, ground: ground, sigma: sigma, in: rect)
        let nearby = blur(ground, sigma: sigma, in: rect)
        let trust = remap(nearby, scale: 1 / (containTrust.1 - containTrust.0), bias: -containTrust.0 / (containTrust.1 - containTrust.0))
        // Smoothed (and pulled back up to full strength inside), so an object fades as a whole
        // rather than in blotches where the trust varies across it.
        let rawContained = core.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: trust])
            .cropped(to: rect)
        let contained = remap(remap(blur(rawContained, sigma: 0.015 * Double(n), in: rect), scale: 1.4, bias: 0),
                              scale: containStrength, bias: 0).cropped(to: rect)
        let fade = contained.applyingFilter("CIMultiplyCompositing", parameters: [
            kCIInputBackgroundImageKey: borderBand(side: n, width: containBand),
        ])
        let shown = fill.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: fade,
        ]).cropped(to: rect)
        let leak = fill.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: shown, kCIInputMaskImageKey: contained,
        ]).cropped(to: rect)
        guard let cover = make(shown) else { return nil }
        // A mask, not a colour: kept linear, so 0.5 stays 0.5 (see `Prepared.contained`).
        let mask = context.createCGImage(contained, from: rect, format: .RGBAf, colorSpace: linear)
        return Prepared(cover: cover, leak: make(leak), contained: mask)
    }

    /// The fringe blur at strength `k`.
    private static func soften(_ sharp: CIImage, core: CIImage, ground: CIImage, subject: CIImage,
                               k: Float, side n: Int) -> CIImage {
        let rect = sharp.extent
        let soft = remap(blur(subject, sigma: maskSigma * Double(n), in: rect), scale: maskGain, bias: 0).cropped(to: rect)

        // Thirds of the amount fade sharp → light → heavy → extreme.
        let levels = [sigmas.light, sigmas.heavy, sigmas.extreme].map {
            groundBlur(sharp, ground: ground, sigma: $0 * Double(n), in: rect)
        }

        // Local detail: |cover − light blur| as luminance, averaged over a neighbourhood.
        let difference = sharp.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: levels[0]])
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
                "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
        let detail = blur(difference, sigma: detailSigma * Double(n), in: rect)

        let amount = amountImage(soft, core: core, detail: detail, side: n, strength: k)
        var out = sharp
        for (i, level) in levels.enumerated() {
            out = level.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: out,
                kCIInputMaskImageKey: remap(amount, scale: 3, bias: -CGFloat(i)),
            ])
        }
        // Subject pixels take a plain blur (the subject softens where it reaches the border);
        // background pixels blur over background only. With a plain blur everywhere, a subject
        // framed just inside the border bled its colours into the border's background, and the
        // smear (which takes the border's colours) leaked them though the subject never touched it.
        let edgeBlur = blur(out, sigma: edgeSigma * Double(n), in: rect).applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: groundBlur(out, ground: ground, sigma: edgeSigma * Double(n), in: rect),
            kCIInputMaskImageKey: core,
        ])
        return edgeBlur.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: remap(borderBand(side: n, width: edgeBand), scale: CGFloat(k), bias: 0),
        ]).cropped(to: rect)
    }

    private static let context = CIContext(options: [.workingFormat: CIFormat.RGBAf])
    static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    // MARK: Border junk

    /// The cover without junk lines at its border: the outer rows or columns, up to `maxTrim` per
    /// side, that are systematically lighter or darker than the image `maxTrim` + 1 lines in,
    /// along most of their length (`junkAgreement`) and by a clear margin on average
    /// (`junkOffset`). That catches a 1 px white or black frame from a sloppy export, and the
    /// bright or grey halo lines resizing and sharpening leave, which follow the image but sit
    /// above or below it. Real content at the edge goes lighter in places and darker in others,
    /// so it passes. Junk would show as a hairline around the embedded cover, and the smear takes
    /// its colour from the border, so it would feed that too. A side is trimmed to its deepest
    /// junk line, since a clean line can sit outside a junk one.
    static let maxTrim = 3
    static let junkOffset: Float = 0.08
    static let junkAgreement: Float = 0.75

    static func trimmingBorderJunk(_ cg: CGImage) -> CGImage {
        let w = cg.width, h = cg.height
        guard w > 32, h > 32, let px = rgba8(cg, width: w, height: h) else { return cg }
        func color(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let i = (y * w + x) * 4
            return SIMD3(Float(px[i]), Float(px[i + 1]), Float(px[i + 2])) / 255
        }
        // Line k in from a side, as colours along it (memory order: y = 0 is the top).
        func line(_ side: Int, _ k: Int) -> [SIMD3<Float>] {
            switch side {
            case 0: return (0..<h).map { color(k, $0) }             // left
            case 1: return (0..<h).map { color(w - 1 - k, $0) }     // right
            case 2: return (0..<w).map { color($0, k) }             // top
            default: return (0..<w).map { color($0, h - 1 - k) }   // bottom
            }
        }
        func luma(_ c: SIMD3<Float>) -> Float { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }
        func isJunk(_ side: Int, _ k: Int) -> Bool {
            let diffs = zip(line(side, k), line(side, maxTrim + 1)).map { luma($0.0) - luma($0.1) }
            let mean = diffs.reduce(0, +) / Float(diffs.count)
            guard abs(mean) > junkOffset else { return false }
            let agreeing = diffs.filter { ($0 > 0) == (mean > 0) && abs($0) > junkOffset * 0.25 }.count
            return Float(agreeing) / Float(diffs.count) > junkAgreement
        }
        var trim = [0, 0, 0, 0]
        for side in 0..<4 {
            for k in 0..<maxTrim where isJunk(side, k) { trim[side] = k + 1 }
        }
        guard trim.contains(where: { $0 > 0 }) else { return cg }
        return cg.cropping(to: CGRect(x: trim[0], y: trim[2], width: w - trim[0] - trim[1],
                                      height: h - trim[2] - trim[3])) ?? cg
    }

    // MARK: Intrusion

    /// How far the blur may intrude into this cover, 0…1. Covers differ: a designed one (flat
    /// fills, hard outlines, lettering to the edges) is best left crisp, its smear carrying its
    /// exact edge colours, since blurring it only half-erases the design; a photograph with depth
    /// is best with the blur reaching well in. Two signals, multiplied:
    /// - Text: the share of the cover Vision reads as text. Lettering is design, and blurred
    ///   lettering never looks intended. Full blur below `textRange`'s low end, none above its high.
    /// - Photo-ness: of the pixels that aren't flat, the share whose step to the next pixel is
    ///   gradual rather than hard (at 128 × 128). Flat fills with hard outlines score low (an
    ///   illustrated cover ≈ 0.35), photographs high (≈ 0.85): gradients, grain, soft focus.
    ///   None below `photoRange`'s low end, full above its high.
    static func intrusion(of cg: CGImage) -> Double {
        let text = VNRecognizeTextRequest()
        text.recognitionLevel = .fast
        text.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: cg).perform([text])
        let textShare = (text.results ?? []).reduce(0.0) { $0 + Double($1.boundingBox.width * $1.boundingBox.height) }

        let g = 128
        guard let px = rgba8(cg, width: g, height: g) else { return 1 }
        func luma(_ x: Int, _ y: Int) -> Double {
            let i = (y * g + x) * 4
            return 0.2126 * Double(px[i]) + 0.7152 * Double(px[i + 1]) + 0.0722 * Double(px[i + 2])
        }
        var hard = 0, gradual = 0
        for y in 0..<(g - 1) {
            for x in 0..<(g - 1) {
                let l = luma(x, y)
                let step = max(abs(luma(x + 1, y) - l), abs(luma(x, y + 1) - l))
                if step > 30 { hard += 1 } else if step >= 4 { gradual += 1 }
            }
        }
        let photo = hard + gradual > 0 ? Double(gradual) / Double(hard + gradual) : 0
        return (1 - smoothstep(textRange.0, textRange.1, textShare)) * smoothstep(photoRange.0, photoRange.1, photo)
    }

    // MARK: Subject

    /// The subject mask at the source image's size (foreground, else saliency), or nil.
    /// `isObject`: it's Vision's foreground mask, i.e. actual things, not a guess at attention.
    private static func subjectMask(_ cg: CGImage) -> (mask: CIImage, isObject: Bool)? {
        let handler = VNImageRequestHandler(cgImage: cg)
        let full = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)

        let foreground = VNGenerateForegroundInstanceMaskRequest()
        if (try? handler.perform([foreground])) != nil,
           let obs = foreground.results?.first,
           let buffer = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler) {
            let mask = gray(CIImage(cvPixelBuffer: buffer)).cropped(to: full)
            if let share = areaValue(mask, "CIAreaAverage"), (0.03...0.85).contains(share) {
                return (mask, true)
            }
        }

        let saliency = VNGenerateAttentionBasedSaliencyImageRequest()
        if (try? handler.perform([saliency])) != nil,
           let buffer = saliency.results?.first?.pixelBuffer {
            let heat = gray(CIImage(cvPixelBuffer: buffer))
            let e = heat.extent
            guard let peak = areaValue(heat, "CIAreaMaximum"), peak > 0.05 else { return nil }
            return (remap(heat, scale: CGFloat(1 / peak), bias: 0)
                .transformed(by: CGAffineTransform(scaleX: full.width / e.width, y: full.height / e.height))
                .cropped(to: full), false)
        }
        return nil
    }

    /// Fallback subject: a soft disc in the middle, in source-image pixels like the Vision masks.
    private static func centreDisc(_ cg: CGImage) -> CIImage {
        let w = CGFloat(cg.width), h = CGFloat(cg.height), r = min(w, h)
        let g = CIFilter.radialGradient()
        g.center = CGPoint(x: w / 2, y: h / 2)
        g.radius0 = Float(r * 0.22)
        g.radius1 = Float(r * 0.45)
        g.color0 = CIColor(red: 1, green: 1, blue: 1)
        g.color1 = CIColor(red: 0, green: 0, blue: 0)
        return g.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
    }

    // MARK: Blur amount

    /// Grayscale `n` × `n` blur amount from the softened subject mask `soft` and the subject's
    /// `core`. Worked out at 128 × 128 on the CPU and scaled up: everything in it is smooth.
    private static func amountImage(_ soft: CIImage, core: CIImage, detail: CIImage, side n: Int,
                                    strength k: Float) -> CIImage {
        let m = 128
        let down = CGFloat(m) / CGFloat(n)
        func small(_ image: CIImage) -> [Float] {
            var rgba = [Float](repeating: 0, count: m * m * 4)
            context.render(image.transformed(by: CGAffineTransform(scaleX: down, y: down)), toBitmap: &rgba,
                           rowBytes: m * 16, bounds: CGRect(x: 0, y: 0, width: m, height: m),
                           format: .RGBAf, colorSpace: nil)
            return (0..<(m * m)).map { max(rgba[$0 * 4], 0) }
        }
        let subject = small(soft).map { min($0, 1) }
        let distance = distanceToSubject(small(core), m)
        let rawDetail = small(detail)
        let scale = max(rawDetail.sorted()[m * m * 9 / 10], detailFloor)
        // 1 where flat, `detailKeep` where busy.
        let gate = rawDetail.map { 1 - (1 - detailKeep) * smoothstep(detailRange.0, detailRange.1, $0 / scale) }

        var values = [Float](repeating: 0, count: m * m)
        for y in 0..<m {
            for x in 0..<m {
                let i = y * m + x
                let u = (Float(x) + 0.5) / Float(m), v = (Float(y) + 0.5) / Float(m)
                let e = min(min(u, 1 - u), min(v, 1 - v))          // 0 at border, ½ at centre
                let edge = 1 - smoothstep(0, 0.4, e)
                // Away from the subject it blurs, more towards the border; next to it, barely.
                let far = smoothstep(ramp.0, ramp.1, distance[i])
                let fringe = floor + (1 - floor) * far * (innerShare + (1 - innerShare) * edge)
                values[i] = pow((1 - subject[i]) * fringe, curve) * gate[i] * k
            }
        }
        return upscaled(values, from: m, to: n)
    }

    /// 1 at the border, easing to 0 at `width` of the side in from it.
    private static func borderBand(side n: Int, width: Double) -> CIImage {
        let m = 256
        let values = (0..<(m * m)).map { i -> Float in
            let u = (Float(i % m) + 0.5) / Float(m), v = (Float(i / m) + 0.5) / Float(m)
            return 1 - smoothstep(0, Float(width), min(min(u, 1 - u), min(v, 1 - v)))
        }
        return upscaled(values, from: m, to: n)
    }

    /// An `m` × `m` grid of values as a grayscale `n` × `n` image (smooth content only).
    private static func upscaled(_ values: [Float], from m: Int, to n: Int) -> CIImage {
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        let img = CIImage(bitmapData: data, bytesPerRow: m * 4, size: CGSize(width: m, height: m),
                          format: .Rf, colorSpace: nil)
        let s = CGFloat(n) / CGFloat(m)
        return gray(img.clampedToExtent().transformed(by: CGAffineTransform(scaleX: s, y: s)))
            .cropped(to: CGRect(x: 0, y: 0, width: n, height: n))
    }

    /// Distance (fraction of the side) from each texel of an `m` × `m` mask to the nearest one
    /// over ½: a two-pass chamfer transform (steps 1 and √2). From the centre if there are none.
    private static func distanceToSubject(_ mask: [Float], _ m: Int) -> [Float] {
        let big = Float(m * 4)
        var d = mask.map { $0 > 0.5 ? 0 : big }
        guard d.contains(0) else {
            return (0..<(m * m)).map {
                let p = SIMD2((Float($0 % m) + 0.5) / Float(m), (Float($0 / m) + 0.5) / Float(m))
                return simd_length(p - 0.5)
            }
        }
        let r2: Float = 1.41421356
        func at(_ x: Int, _ y: Int) -> Float { x < 0 || y < 0 || x >= m || y >= m ? big : d[y * m + x] }
        for y in 0..<m {
            for x in 0..<m {
                d[y * m + x] = min(d[y * m + x], at(x - 1, y) + 1, at(x, y - 1) + 1,
                                   at(x - 1, y - 1) + r2, at(x + 1, y - 1) + r2)
            }
        }
        for y in stride(from: m - 1, through: 0, by: -1) {
            for x in stride(from: m - 1, through: 0, by: -1) {
                d[y * m + x] = min(d[y * m + x], at(x + 1, y) + 1, at(x, y + 1) + 1,
                                   at(x + 1, y + 1) + r2, at(x - 1, y + 1) + r2)
            }
        }
        return d.map { $0 / Float(m) }
    }

    private static func smoothstep<T: BinaryFloatingPoint>(_ a: T, _ b: T, _ x: T) -> T {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// `cg` drawn at `width` × `height` as 8-bit sRGB RGBA bytes (row 0 the top), or nil.
    private static func rgba8(_ cg: CGImage, width: Int, height: Int) -> [UInt8]? {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
    }

    // MARK: Helpers

    /// Copies the red channel to green and blue (single-channel masks arrive as red only), alpha 1.
    private static func gray(_ image: CIImage) -> CIImage {
        image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        ])
    }

    /// clamp(value × scale + bias, 0, 1) on every colour channel.
    private static func remap(_ image: CIImage, scale: CGFloat, bias: CGFloat) -> CIImage {
        image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: scale, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: scale, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: scale, w: 0),
            "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0),
        ]).applyingFilter("CIColorClamp")
    }

    /// Gaussian blur that holds the edge colours (no darkening towards transparent outside).
    private static func blur(_ image: CIImage, sigma: Double, in rect: CGRect) -> CIImage {
        image.clampedToExtent()
            .applyingGaussianBlur(sigma: sigma)
            .cropped(to: rect)
    }

    /// Blur of `image` over the `ground` (white) only: blur(image × ground) ÷ blur(ground), so
    /// the subject's colours don't spread into it. Inside the subject, where there's no ground
    /// nearby, the result is meaningless, but the blur amount there is zero.
    /// Outside the image counts as no ground (weight 0), not as copies of the edge pixels: with
    /// the edge clamped, the outermost row or column took up to half the weight near the border,
    /// so one off-colour edge line (common in badly exported covers) swamped the fill there.
    /// Everything stays opaque, so the division needs no alpha handling.
    private static func groundBlur(_ image: CIImage, ground: CIImage, sigma: Double, in rect: CGRect) -> CIImage {
        let weight = ground.cropped(to: rect).composited(over: CIImage(color: .black))
        let weighted = image.clampedToExtent()
            .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: weight])
        let num = weighted.applyingGaussianBlur(sigma: sigma).cropped(to: rect)
        let den = remap(weight.applyingGaussianBlur(sigma: sigma).cropped(to: rect), scale: 1, bias: 1e-3)
        return den.applyingFilter("CIDivideBlendMode", parameters: [kCIInputBackgroundImageKey: num])
            .cropped(to: rect)
    }

    /// Red channel of a one-pixel reduction (`CIAreaAverage`, `CIAreaMaximum`) over the image.
    private static func areaValue(_ image: CIImage, _ filter: String) -> Double? {
        guard let out = CIFilter(name: filter, parameters: [
            kCIInputImageKey: image, kCIInputExtentKey: CIVector(cgRect: image.extent),
        ])?.outputImage else { return nil }
        var px = [Float](repeating: 0, count: 4)
        context.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBAf, colorSpace: nil)
        return Double(px[0])
    }
}
