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
/// A cover that's a circle in a square (see `discInSquare`) never leaks the circle.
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
    /// Where the cover's edge is texture (see `texture(of:)`), the smear leaves it already blurred
    /// by `texturedSigma` of the side (FocusFolds.metal's 0.035), so the cover blurs to match at its
    /// border, easing back to sharp over `texturedBand` of the side, and the blur carries on into
    /// the cover rather than starting at its edge.
    static let texturedSigma = 0.035
    static let texturedBand: Float = 0.12
    /// The subject takes that blur only this close to the border (fraction of the side).
    static let texturedSubjectBand: Float = 0.025
    /// Intrusion (see `intrusion(of:text:)`): text share over which the blur fades out, and photo-ness
    /// over which it fades in.
    static let textRange = (0.03, 0.12)
    static let photoRange = (0.45, 0.75)

    /// Containment: where a Vision object touches the border, does it end there or run on past
    /// the frame? Judged by the wedge of background between the object's outline and the edge,
    /// `wedgeDepth` (fraction of the side) in, at both ends of the touch. An outline curving away
    /// leaves a thin wedge (the top of a head grazing the frame, a ball resting on it): the object
    /// closes within the cover, so it doesn't leak, and the smear there takes the background on
    /// either side instead. One meeting the edge square on, or wider (an arm, a torso), runs on
    /// outside, so it leaks as usual. Contained below `wedgeAngles`' low end (degrees), leaking
    /// above its high end, by the sharper of the two ends' wedges. A touch that reaches a corner
    /// always leaks: whatever fills a corner runs on past the frame.
    static let wedgeDepth = 0.03
    static let wedgeAngles = (35.0, 60.0)

    /// What `prepare` hands the cover atlas, all `n` × `n`, extended sRGB float.
    struct Prepared {
        /// The cover as shown: its fringe softened as far as `intrusion(of:text:)` allows.
        let cover: CGImage
        /// What the smear takes its colours from: the cover, but where an object closes at the
        /// border (a circle in a square, or a Vision foreground object meeting it in a thin
        /// wedge: see `wedgeDepth`), the background around it instead, so the object stays inside
        /// the cover rather than streaking out. Nil when there's none.
        let leak: CGImage?
        /// Gray, 1 where `leak` stands in for an object: where the shader mustn't start the smear
        /// from the cover's own edge pixel. In `linear` (extended linear sRGB), so its values are
        /// the mask's own, not gamma-encoded: read it in that space. Nil with `leak`.
        let contained: CGImage?
    }

    /// Nil if anything fails; the caller then uses the cover as is.
    static func prepare(_ cg: CGImage, size n: Int) -> Prepared? {
        // One handler for every Vision pass, so the image is decoded and scaled once.
        let handler = VNImageRequestHandler(cgImage: cg)
        let words = textBoxes(cg, handler: handler)
        let k = Float(intrusion(of: cg, text: words))
        let side = CGFloat(n)
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let toN = CGAffineTransform(scaleX: side / CGFloat(cg.width), y: side / CGFloat(cg.height))
        // Clamped before scaling, so the resampled border stays opaque (a translucent rim greys
        // the background-only blurs, which divide by coverage).
        let sharp = CIImage(cgImage: cg).clampedToExtent().transformed(by: toN).cropped(to: rect)

        let found = subjectMask(cg, handler: handler)
        let subject = gray((found?.mask ?? centreDisc(cg)).clampedToExtent().transformed(by: toN)).cropped(to: rect)
        // The subject itself, a touch grown so its antialiased rim counts too; 1 − core weights
        // the background-only blurs.
        let core = remap(blur(subject, sigma: 0.002 * Double(n), in: rect), scale: 2.5, bias: 0).cropped(to: rect)

        // A designed cover stays crisp, edges and all (bar a textured border, below).
        // Text Vision reads, and line art it doesn't (outlined or cropped lettering, thin graphics).
        var text = textMask(words, side: n)
        if let lines = lineArt(cg, side: n) {
            text = text.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: lines]).cropped(to: rect)
        }
        var out = sharp
        if k > 0.02 {
            out = soften(sharp, core: core, subject: subject, text: text, k: k, side: n)
        }
        out = blurTexturedBorder(out, core: core, text: text, side: n)

        let space = CGColorSpace(name: CGColorSpace.extendedSRGB)
        func make(_ image: CIImage) -> CGImage? {
            context.createCGImage(image, from: rect, format: .RGBAf, colorSpace: space)
        }
        // A disc in a square: the disc never leaks; where it meets the border the smear takes the
        // corner colour instead.
        if let disc = discInSquare(cg) {
            let mask = gray(CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: side / 2, y: side / 2),
                // A little past the disc's rim, so where it touches the border it's fully covered.
                "inputRadius0": (disc.radius + 0.02) * side, "inputRadius1": (disc.radius + 0.03) * side,
                "inputColor0": CIColor(red: 1, green: 1, blue: 1), "inputColor1": CIColor(red: 0, green: 0, blue: 0),
            ])!.outputImage!).cropped(to: rect)
            let leak = CIImage(color: disc.background).cropped(to: rect).applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: mask,
            ])
            guard let cover = make(out) else { return nil }
            return Prepared(cover: cover, leak: make(leak),
                            contained: context.createCGImage(mask, from: rect, format: .RGBAf, colorSpace: linear))
        }

        guard let cover = make(out) else { return nil }
        guard found?.isObject == true, let closed = closures(in: out, object: core, side: n) else {
            return Prepared(cover: cover, leak: nil, contained: nil)
        }
        // A mask, not a colour: kept linear, so 0.5 stays 0.5 (see `Prepared.contained`).
        return Prepared(cover: cover, leak: make(closed.leak),
                        contained: context.createCGImage(closed.contained, from: rect, format: .RGBAf, colorSpace: linear))
    }

    /// Where `object` touches the border in a thin wedge (see `wedgeDepth`): `leak` is `cover`
    /// with the touch's border pixels taken over by the background on either side of it (a
    /// blend from one end's colour to the other's), `contained` 1 there. Nil if no touch closes.
    private static func closures(in cover: CIImage, object: CIImage, side n: Int) -> (leak: CIImage, contained: CIImage)? {
        let rect = CGRect(x: 0, y: 0, width: n, height: n)
        let space = CGColorSpace(name: CGColorSpace.extendedSRGB)!
        func pixels(_ image: CIImage, in colorSpace: CGColorSpace?) -> [Float] {
            var px = [Float](repeating: 0, count: n * n * 4)
            context.render(image, toBitmap: &px, rowBytes: n * 16, bounds: rect, format: .RGBAf, colorSpace: colorSpace)
            return px
        }
        var colour = pixels(cover, in: space)
        let mask = pixels(object, in: nil)
        var held = [Float](repeating: 0, count: n * n * 4)
        // Each side as a map from (position along it, depth in from it) to pixel coordinates.
        let sides: [(Int, Int) -> Int] = [
            { s, d in s * n + d }, { s, d in s * n + n - 1 - d }, { s, d in d * n + s }, { s, d in (n - 1 - d) * n + s },
        ]
        let depth = max(2, Int(wedgeDepth * Double(n)))
        let reach = n / 3
        let band = 6                                            // the atlas reads 1…3 px in
        var any = false
        for pixel in sides {
            func isObject(_ s: Int, _ d: Int) -> Bool { mask[pixel(min(max(s, 0), n - 1), d) * 4] > 0.5 }
            // How far the outline `depth` in has moved from the end of a touch at `end`, in the
            // direction `away` from the touch: positive, outward, makes the wedge outside acute.
            func drift(_ end: Int, _ away: Int) -> Int {
                var k = 0
                if isObject(end, depth) {
                    while k < reach, isObject(end + away * (k + 1), depth) { k += 1 }
                    return k
                }
                while k < reach, !isObject(end - away * (k + 1), depth) { k += 1 }
                return -(k + 1)
            }
            var s = 0
            while s < n {
                guard isObject(s, 2) else { s += 1; continue }
                let a = s
                while s < n, isObject(s, 2) { s += 1 }
                let b = s - 1
                guard a > 0, b < n - 1 else { continue }        // reaches a corner: runs on
                let closes = [drift(a, -1), drift(b, 1)].map {
                    1 - smoothstep(wedgeAngles.0, wedgeAngles.1, atan2(Double(depth), Double($0)) * 180 / .pi)
                }.min()!
                guard closes > 0 else { continue }
                any = true
                // The background just past each end, blended across the touch.
                let (pa, pb) = (pixel(max(a - 3, 0), 2) * 4, pixel(min(b + 3, n - 1), 2) * 4)
                for t in a...b {
                    let f = Float(t - a + 1) / Float(b - a + 2)
                    for d in 0..<band {
                        let i = pixel(t, d) * 4
                        for c in 0..<3 {
                            let ground = colour[pa + c] + (colour[pb + c] - colour[pa + c]) * f
                            colour[i + c] += (ground - colour[i + c]) * Float(closes)
                            held[i + c] = max(held[i + c], Float(closes))
                        }
                        held[i + 3] = 1
                    }
                }
            }
        }
        guard any else { return nil }
        func image(_ px: [Float], _ colorSpace: CGColorSpace?) -> CIImage {
            CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: n * 16,
                    size: rect.size, format: .RGBAf, colorSpace: colorSpace)
        }
        // Outside the bands, `held` is 0 with alpha 0: composited over black, so it's opaque.
        return (image(colour, space), image(held, nil).composited(over: CIImage(color: .black)).cropped(to: rect))
    }

    /// The fringe blur at strength `k`. Lettering (`text`, 1 over it) counts as subject: it stays
    /// sharp, the background blurs around it without taking its colours, and the border band
    /// leaves it alone too.
    private static func soften(_ sharp: CIImage, core: CIImage, subject: CIImage,
                               text: CIImage, k: Float, side n: Int) -> CIImage {
        let rect = sharp.extent
        func withText(_ mask: CIImage) -> CIImage {
            mask.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: text]).cropped(to: rect)
        }
        let core = withText(core)
        let ground = core.applyingFilter("CIColorInvert")
        let soft = withText(remap(blur(subject, sigma: maskSigma * Double(n), in: rect), scale: maskGain, bias: 0))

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
            kCIInputBackgroundImageKey: out,
            kCIInputMaskImageKey: remap(borderBand(side: n, width: edgeBand), scale: CGFloat(k), bias: 0)
                .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: text.applyingFilter("CIColorInvert")]),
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

    // MARK: Disc in a square

    /// A cover that's one centred circle on a plain ground (a record label, a badge, a ringed
    /// logo), or nil. The four corners share one uniform colour (the ground), and some centred
    /// circle of radius `discRadii` (fraction of the side) has:
    /// - only ground outside it (`discClean` of the pixels past its rim), and
    /// - a closed rim: something unlike the ground just inside it around `discRim` of the turn.
    /// What's inside doesn't matter, so a filled disc and a ring around ground-coloured lettering
    /// both count, while an emblem with something breaking out of its circle doesn't. The smear
    /// should come from the ground only: where the circle touches the border it otherwise shot
    /// out as spikes at the touch points. Worked out at 128 × 128; the smallest such circle wins.
    static let discRadii = stride(from: 0.3, through: 0.5, by: 0.005)
    static let discClean = 0.97
    static let discRim = 0.92

    static func discInSquare(_ cg: CGImage) -> (radius: CGFloat, background: CIColor)? {
        let g = 128
        guard let px = rgba8(cg, width: g, height: g) else { return nil }
        func color(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let i = (y * g + x) * 4
            return SIMD3(Float(px[i]), Float(px[i + 1]), Float(px[i + 2])) / 255
        }
        // The corners: each 8 × 8 patch uniform, all four alike.
        let p = 8
        let patches = [(0, 0), (g - p, 0), (0, g - p), (g - p, g - p)].map { ox, oy in
            (0..<(p * p)).map { color(ox + $0 % p, oy + $0 / p) }
        }
        let means = patches.map { $0.reduce(.zero, +) / Float($0.count) }
        let ground = means.reduce(.zero, +) / 4
        guard zip(patches, means).allSatisfy({ patch, mean in patch.allSatisfy { simd_length($0 - mean) < 0.08 } }),
              means.allSatisfy({ simd_length($0 - ground) < 0.06 }) else { return nil }

        let unlike = (0..<(g * g)).map { simd_length(color($0 % g, $0 / g) - ground) > 0.15 }
        let radius = (0..<(g * g)).map {
            simd_length(SIMD2((Float($0 % g) + 0.5) / Float(g), (Float($0 / g) + 0.5) / Float(g)) - 0.5)
        }
        func isUnlike(_ r: Double, _ angle: Double) -> Bool {
            let x = Int((0.5 + r * cos(angle)) * Double(g)), y = Int((0.5 + r * sin(angle)) * Double(g))
            return unlike[min(max(y, 0), g - 1) * g + min(max(x, 0), g - 1)]
        }
        // Pixels by distance from the centre, with a running count of unlike ones from the far
        // end: the share of ground past any radius is then one lookup.
        let order = (0..<(g * g)).sorted { radius[$0] < radius[$1] }
        var unlikeFrom = [Int](repeating: 0, count: g * g + 1)
        for i in stride(from: g * g - 1, through: 0, by: -1) {
            unlikeFrom[i] = unlikeFrom[i + 1] + (unlike[order[i]] ? 1 : 0)
        }
        var past = 0
        for r in discRadii {
            // Past the rim (a pixel's grace for antialiasing): ground only.
            while past < g * g, Double(radius[order[past]]) <= r + 0.015 { past += 1 }
            let outside = g * g - past
            let clean = 1 - Double(unlikeFrom[past]) / Double(max(outside, 1))
            guard clean >= discClean else { continue }
            // Just inside the rim (within 3% of the side): something unlike the ground.
            let steps = 360
            let closed = (0..<steps).filter { i in
                let angle = Double(i) / Double(steps) * 2 * .pi
                return stride(from: r, through: r - 0.03, by: -0.005).contains { isUnlike($0, angle) }
            }.count
            guard Double(closed) / Double(steps) >= discRim else { continue }
            return (CGFloat(r), CIColor(red: CGFloat(ground.x), green: CGFloat(ground.y), blue: CGFloat(ground.z),
                                        colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!)
        }
        return nil
    }

    // MARK: Intrusion

    /// How far the blur may intrude into this cover, 0…1. Covers differ: a designed one (flat
    /// fills, hard outlines, lettering to the edges) is best left crisp, its smear carrying its
    /// exact edge colours, since blurring it only half-erases the design; a photograph with depth
    /// is best with the blur reaching well in. Two signals, multiplied:
    /// - Text: the share of the cover Vision reads as text (`text`, from `textBoxes`). Lettering
    ///   is design, and blurred lettering never looks intended. Full blur below `textRange`'s low
    ///   end, none above its high. (Less text than that is still kept sharp where it is.)
    /// - Photo-ness: of the pixels that aren't flat, the share whose step to the next pixel is
    ///   gradual rather than hard (at 128 × 128). Flat fills with hard outlines score low (an
    ///   illustrated cover ≈ 0.35), photographs high (≈ 0.85): gradients, grain, soft focus.
    ///   None below `photoRange`'s low end, full above its high.
    static func intrusion(of cg: CGImage, text: [CGRect]) -> Double {
        let textShare = text.reduce(0.0) { $0 + Double($1.width * $1.height) }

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

    // MARK: Text

    /// Where Vision reads text, as normalised boxes (origin bottom left, like Core Image).
    /// Accurate recognition: the fast one missed stylised lettering such as logos.
    static func textBoxes(_ cg: CGImage, handler: VNImageRequestHandler? = nil) -> [CGRect] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? (handler ?? VNImageRequestHandler(cgImage: cg)).perform([request])
        return (request.results ?? []).map(\.boundingBox)
    }

    /// 1 over the text, `n` × `n`: each box grown by half its height all round (ascenders,
    /// descenders, a pill or frame around a label), with a soft edge.
    private static func textMask(_ boxes: [CGRect], side n: Int) -> CIImage {
        let side = CGFloat(n)
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let boxes = boxes.map { box in
            let b = CGRect(x: box.minX * side, y: box.minY * side, width: box.width * side, height: box.height * side)
            return CIImage(color: .white).cropped(to: b.insetBy(dx: -b.height / 2, dy: -b.height / 2))
        }
        let shapes = boxes.reduce(CIImage(color: .black).cropped(to: rect)) { $1.composited(over: $0) }
        return blur(shapes, sigma: 0.004 * Double(n), in: rect)
    }

    // MARK: Edge texture

    /// The outermost ring of the cover by angle, `n` − 2 samples, as the shader's `turn` runs
    /// (atan2 from −π, y down): each sample is where the ray from the centre meets the square,
    /// as the pixels 1…3 in from the border (skipping JPEG ringing on the outermost one), to be
    /// averaged.
    static func ringPoints(side n: Int) -> [[(Int, Int)]] {
        let count = n - 2
        let last = Double(n - 1)
        return (0..<count).map { k in
            let a = 2 * Double.pi * Double(k) / Double(count) - Double.pi
            let (dx, dy) = (cos(a), sin(a))
            let m = max(abs(dx), abs(dy))
            let (ex, ey) = (dx / m, dy / m)                     // on the square's border, −1…1
            return (1...3).map { inset in
                (Int(((ex + 1) / 2 * last - ex * Double(inset)).rounded()),
                 Int(((ey + 1) / 2 * last - ey * Double(inset)).rounded()))
            }
        }
    }

    /// Per sample of the ring, 0…1: how far the edge there is a uniform colour with fine texture
    /// on top (droplets, grain, a crumpled sheet's highlights), rather than real changes of colour.
    /// Such texture should blur into the smear, not be dragged out as streaks, one per speck.
    /// Roughness: how far the ring strays from its broad average (σ 4% of the turn, a side's
    /// sixth). Drift: how far its local average (σ 1%) strays from that same broad average, i.e.
    /// how much of the variation is real colour change rather than specks. Both averaged over
    /// σ 2%. Texture where roughness is `textureRatio` × the drift or more: specks on a uniform
    /// ground score ≈ 3.5, real edges (subjects, gradients, photos) 1.1…1.5.
    /// Also texture, whatever the ratio, where the edge is low-contrast: roughness under
    /// `textureContrast` (curtain folds, grain on a painted ground, ≈ 0.02…0.05). Such variation
    /// is real colour change at a fold's scale, so the ratio misses it, yet dragged out it only
    /// draws pinstripes; blurred it keeps its colour. Subjects crossing the border run 0.09…0.25.
    static let textureRatio: (Float, Float) = (1.7, 2.4)
    static let textureContrast: (Float, Float) = (0.045, 0.075)

    static func texture(of ring: [SIMD3<Float>]) -> [Float] {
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
            let specks = smoothstep(textureRatio.0, textureRatio.1, rough[i] / (drift[i] + 0.003))
            let faint = 1 - smoothstep(textureContrast.0, textureContrast.1, rough[i])
            return max(specks, faint)
        }
    }

    /// Circular Gaussian blur of `ring` with σ in samples.
    static func blurRing(_ ring: [SIMD3<Float>], sigma: Double) -> [SIMD3<Float>] {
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

    /// `cover` blurred towards the border where its edge is texture (see `texturedSigma`), by
    /// angle around the centre as the smear runs. The subject takes a plain blur, the background
    /// blurs over background only (as in `soften`).
    private static func blurTexturedBorder(_ cover: CIImage, core: CIImage, text: CIImage, side n: Int) -> CIImage {
        let rect = cover.extent
        var px = [Float](repeating: 0, count: n * n * 4)
        // In extended sRGB, as the atlas samples its ring, so the scores match.
        context.render(cover, toBitmap: &px, rowBytes: n * 16, bounds: rect, format: .RGBAf,
                       colorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB))
        let ring = ringPoints(side: n).map { points in
            points.reduce(SIMD3<Float>.zero) { acc, p in
                let i = (p.1 * n + p.0) * 4
                return acc + SIMD3(px[i], px[i + 1], px[i + 2])
            } / Float(points.count)
        }
        let textured = texture(of: ring)
        guard textured.contains(where: { $0 > 0.02 }) else { return cover }

        // The amount: the texture score at this pixel's angle (the same angle convention as the
        // ring, y down in both bitmaps), full at the border, easing out over `texturedBand`.
        let m = 256, count = ring.count
        var values = [Float](repeating: 0, count: m * m)
        for y in 0..<m {
            for x in 0..<m {
                let u = (Float(x) + 0.5) / Float(m), v = (Float(y) + 0.5) / Float(m)
                let e = min(min(u, 1 - u), min(v, 1 - v))
                guard e < texturedBand else { continue }
                let a = Double(atan2(v - 0.5, u - 0.5))
                let k = Int(((a + .pi) / (2 * .pi) * Double(count)).rounded()) % count
                values[y * m + x] = textured[k] * (1 - smoothstep(0, texturedBand, e))
            }
        }
        // The subject stays sharp (a hand near a curtain edge), except right at the border where
        // it runs into the smear; text stays sharp everywhere.
        let shielded = core.applyingFilter("CIMultiplyCompositing", parameters: [
            kCIInputBackgroundImageKey: borderBand(side: n, width: Double(texturedSubjectBand)).applyingFilter("CIColorInvert"),
        ]).applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: text])
        let amount = upscaled(values, from: m, to: n)
            .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: shielded.applyingFilter("CIColorInvert")])

        let sigma = texturedSigma * Double(n)
        let blurred = blur(cover, sigma: sigma, in: rect).applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: groundBlur(cover, ground: core.applyingFilter("CIColorInvert"), sigma: sigma, in: rect),
            kCIInputMaskImageKey: core,
        ])
        return blurred.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: cover, kCIInputMaskImageKey: amount,
        ]).cropped(to: rect)
    }

    /// Line art: thin crisp lines on a clean ground, such as outlined or stylised lettering that
    /// Vision doesn't read (it finds no text in a stack of outlined words cut off by the frame),
    /// rules, line graphics. Kept sharp like text: blurred, it smudges into grey.
    /// At `lineArtSide`² in sRGB luminance:
    /// - Line pixels: the fine residual (luminance − its σ 1 px blur) above `lineArtStep`, where
    ///   the gradient of a σ 2.5 px blur stays below it: a ridge (the same ground on both sides),
    ///   not a step between two fills, so a cartoon's outlines and a photo's edges mostly don't count.
    /// - Their density over σ 2% of the side, from `lineArtDensity`'s lower end to its upper.
    /// - Clean ground: line pixels must make up `lineArtClean` of the pixels with any fine detail
    ///   (residual over `lineArtFaint`), so grain, foliage and scratches, thin lines among many
    ///   fainter ones, don't count.
    /// Then grown (σ 1.5%, doubled) to cover the letters' insides and a margin.
    static let lineArtSide = 512
    static let lineArtStep: Float = 0.06
    static let lineArtFaint: Float = 0.02
    static let lineArtDensity: (Float, Float) = (0.01, 0.04)
    static let lineArtClean: (Float, Float) = (0.2, 0.4)

    private static func lineArt(_ cg: CGImage, side n: Int) -> CIImage? {
        let m = lineArtSide
        guard let rgba = rgba8(cg, width: m, height: m) else { return nil }
        let luma = (0..<(m * m)).map { i -> Float in
            (0.2126 * Float(rgba[i * 4]) + 0.7152 * Float(rgba[i * 4 + 1]) + 0.0722 * Float(rgba[i * 4 + 2])) / 255
        }
        let fine = gaussian(luma, m, sigma: 1)
        let broad = gaussian(luma, m, sigma: 2.5)
        func at(_ x: Int, _ y: Int) -> Float { broad[min(max(y, 0), m - 1) * m + min(max(x, 0), m - 1)] }
        var line = [Float](repeating: 0, count: m * m), detail = line
        for y in 0..<m {
            for x in 0..<m {
                let i = y * m + x
                let residual = abs(luma[i] - fine[i])
                // Central differences ×2.5: the step height a σ 2.5 px blur spreads over that width.
                let gx = (at(x + 1, y) - at(x - 1, y)) * 0.5, gy = (at(x, y + 1) - at(x, y - 1)) * 0.5
                let step = (gx * gx + gy * gy).squareRoot() * 2.5
                if residual > lineArtStep && step < residual { line[i] = 1 }
                if residual > lineArtFaint { detail[i] = 1 }
            }
        }
        let spread = 0.02 * Double(m)
        let density = gaussian(line, m, sigma: spread)
        let busy = gaussian(detail, m, sigma: spread)
        let raw = (0..<(m * m)).map { i in
            smoothstep(lineArtDensity.0, lineArtDensity.1, density[i])
                * smoothstep(lineArtClean.0, lineArtClean.1, density[i] / (busy[i] + 1e-3))
        }
        guard raw.contains(where: { $0 > 0.05 }) else { return nil }
        let grown = gaussian(raw, m, sigma: 0.015 * Double(m)).map { min($0 * 2, 1) }
        return upscaled(grown, from: m, to: n)
    }

    /// Separable Gaussian blur of an `m` × `m` grid, σ in texels, edges clamped.
    private static func gaussian(_ values: [Float], _ m: Int, sigma: Double) -> [Float] {
        let radius = Int((sigma * 3).rounded(.up))
        let weights = (-radius...radius).map { Float(exp(-0.5 * Double($0 * $0) / (sigma * sigma))) }
        let total = weights.reduce(0, +)
        var across = [Float](repeating: 0, count: m * m), out = across
        for y in 0..<m {
            for x in 0..<m {
                var acc: Float = 0
                for (j, w) in weights.enumerated() { acc += values[y * m + min(max(x + j - radius, 0), m - 1)] * w }
                across[y * m + x] = acc / total
            }
        }
        for y in 0..<m {
            for x in 0..<m {
                var acc: Float = 0
                for (j, w) in weights.enumerated() { acc += across[min(max(y + j - radius, 0), m - 1) * m + x] * w }
                out[y * m + x] = acc / total
            }
        }
        return out
    }

    // MARK: Subject

    /// The subject mask at the source image's size (foreground, else saliency), or nil.
    /// `isObject`: it's Vision's foreground mask, i.e. actual things, not a guess at attention.
    private static func subjectMask(_ cg: CGImage, handler: VNImageRequestHandler) -> (mask: CIImage, isObject: Bool)? {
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
