#!/usr/bin/env swift
// Pure-Swift CoreGraphics generator for the Luminol iOS App Icon (Concept 03: Spectral Sweep).
// Usage: swift scripts/generate_app_icon.swift
// Outputs an opaque 1024x1024 RGB PNG directly into Luminol/Assets.xcassets/AppIcon.appiconset/AppIcon.png.

import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers

let size = 1024
let W = CGFloat(size)
let H = CGFloat(size)
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let ciContext = CIContext(options: [.workingColorSpace: colorSpace])

// MARK: - Helpers (Top-Left Origin matching SVG coordinates)

func rgba(_ hex: UInt32, _ a: CGFloat = 1.0) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return CGColor(colorSpace: colorSpace, components: [r, g, b, a])!
}

func makeBitmapContext(opaque: Bool) -> CGContext {
    let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: colorSpace,
        bitmapInfo: alpha.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )!
    // Flip to top-left origin so coordinates match 1024x1024 SVG 1:1
    ctx.translateBy(x: 0, y: H)
    ctx.scaleBy(x: 1, y: -1)
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    return ctx
}

func roundedPolyPath(_ pts: [(CGFloat, CGFloat)], radius r: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let n = pts.count
    for i in 0..<n {
        let p0 = pts[(i - 1 + n) % n]
        let p1 = pts[i]
        let p2 = pts[(i + 1) % n]
        let v1 = (p0.0 - p1.0, p0.1 - p1.1)
        let v2 = (p2.0 - p1.0, p2.1 - p1.1)
        let l1 = hypot(v1.0, v1.1)
        let l2 = hypot(v2.0, v2.1)
        let cr = min(r, l1 * 0.34, l2 * 0.34)
        let s = CGPoint(x: p1.0 + (v1.0 / l1) * cr, y: p1.1 + (v1.1 / l1) * cr)
        let e = CGPoint(x: p1.0 + (v2.0 / l2) * cr, y: p1.1 + (v2.1 / l2) * cr)
        if i == 0 { path.move(to: s) } else { path.addLine(to: s) }
        path.addQuadCurve(to: e, control: CGPoint(x: p1.0, y: p1.1))
    }
    path.closeSubpath()
    return path
}

func polyPath(_ pts: [(CGFloat, CGFloat)]) -> CGPath {
    let path = CGMutablePath()
    for (i, p) in pts.enumerated() {
        let pt = CGPoint(x: p.0, y: p.1)
        if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
    }
    path.closeSubpath()
    return path
}

func makeGradient(_ stops: [(CGFloat, UInt32, CGFloat)]) -> CGGradient {
    let colors = stops.map { rgba($0.1, $0.2) } as CFArray
    let locs = stops.map { $0.0 }
    return CGGradient(colorsSpace: colorSpace, colors: colors, locations: locs)!
}

func fillLinearGradient(
    in ctx: CGContext,
    path: CGPath,
    gradient: CGGradient,
    relStart: (CGFloat, CGFloat),
    relEnd: (CGFloat, CGFloat),
    alpha: CGFloat = 1.0
) {
    let box = path.boundingBoxOfPath
    let s = CGPoint(x: box.minX + box.width * relStart.0, y: box.minY + box.height * relStart.1)
    let e = CGPoint(x: box.minX + box.width * relEnd.0, y: box.minY + box.height * relEnd.1)
    ctx.saveGState()
    ctx.setAlpha(alpha)
    ctx.addPath(path)
    ctx.clip()
    ctx.drawLinearGradient(gradient, start: s, end: e, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}

func drawBlurredLayer(into dst: CGContext, sigma: CGFloat, alpha: CGFloat = 1.0, draw: (CGContext) -> Void) {
    let tmp = makeBitmapContext(opaque: false)
    draw(tmp)
    guard let raw = tmp.makeImage() else { return }
    let ciIn = CIImage(cgImage: raw)
    guard let blur = CIFilter(name: "CIGaussianBlur") else { return }
    blur.setValue(ciIn, forKey: kCIInputImageKey)
    blur.setValue(sigma, forKey: kCIInputRadiusKey)
    guard let ciOut = blur.outputImage,
          let blurred = ciContext.createCGImage(ciOut, from: CGRect(x: 0, y: 0, width: size, height: size)) else { return }
    dst.saveGState()
    dst.setAlpha(alpha)
    // Draw unflipped because CGImage from CIImage is upright
    dst.translateBy(x: 0, y: H)
    dst.scaleBy(x: 1, y: -1)
    dst.draw(blurred, in: CGRect(x: 0, y: 0, width: W, height: H))
    dst.restoreGState()
}

func drawShadowedShape(into dst: CGContext, dy: CGFloat, blur: CGFloat, opacity: CGFloat, draw: (CGContext) -> Void) {
    let tmp = makeBitmapContext(opaque: false)
    draw(tmp)
    guard let img = tmp.makeImage() else { return }
    dst.saveGState()
    // Flip back to native CG coordinates for shadow + upright image draw
    dst.translateBy(x: 0, y: H)
    dst.scaleBy(x: 1, y: -1)
    dst.setShadow(offset: CGSize(width: 0, height: -dy), blur: blur, color: rgba(0x000000, opacity))
    dst.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
    dst.restoreGState()
}

// MARK: - Render Concept 03: Spectral Sweep (流光三棱)

let ctx = makeBitmapContext(opaque: true)

// 1. Deep Night Obsidian Canvas
let bgGrad = makeGradient([
    (0.00, 0x141726, 1.0),
    (0.55, 0x0B0D16, 1.0),
    (1.00, 0x06070C, 1.0),
])
ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: W, y: H), options: [])

// 2. Sweeping Airy Diagonal Pastel Rainbow Light Beams (edge-to-edge so no polygon cutoff shows)
let beamAPath = polyPath([(-80, 870), (1080, 40), (1120, 260), (20, 1010)])
let beamA2Path = polyPath([(-60, 920), (1090, 140), (1110, 280), (40, 990)])
let beamBPath = polyPath([(-20, 980), (1100, 280), (1120, 380), (100, 1040)])

let beamAGrad = makeGradient([
    (0.00, 0xFF8BA7, 0.00),
    (0.25, 0xFF8BA7, 0.72),
    (0.55, 0x6EE7B7, 0.68),
    (0.82, 0x67E8F9, 0.78),
    (1.00, 0xC4B5FD, 0.00),
])
let beamBGrad = makeGradient([
    (0.00, 0xFFD166, 0.00),
    (0.30, 0xFFD166, 0.58),
    (0.65, 0xC4B5FD, 0.62),
    (1.00, 0x67E8F9, 0.00),
])

drawBlurredLayer(into: ctx, sigma: 26, alpha: 0.55) { bctx in
    fillLinearGradient(in: bctx, path: beamAPath, gradient: beamAGrad, relStart: (0, 0.8), relEnd: (1, 0.2))
}
fillLinearGradient(in: ctx, path: beamA2Path, gradient: beamAGrad, relStart: (0, 0.8), relEnd: (1, 0.2), alpha: 0.72)
fillLinearGradient(in: ctx, path: beamBPath, gradient: beamBGrad, relStart: (0, 0.9), relEnd: (1, 0.1), alpha: 0.65)

// 3. Hero Tilted LUMIX Yellow Triangle
let yellowTri = roundedPolyPath([(412, 186), (716, 746), (164, 718)], radius: 60)
let goldGrad = makeGradient([
    (0.00, 0xFFE658, 1.0),
    (0.52, 0xF8BF12, 1.0),
    (1.00, 0xE49600, 1.0),
])
drawShadowedShape(into: ctx, dy: 22, blur: 42, opacity: 0.50) { sctx in
    fillLinearGradient(in: sctx, path: yellowTri, gradient: goldGrad, relStart: (0.15, 0.05), relEnd: (0.85, 0.95))
}

// 4. Overlapping Frosted Translucent Glass Triangle (Right)
let glassTri = roundedPolyPath([(664, 306), (866, 782), (440, 748)], radius: 52)
let frostedGrad = makeGradient([
    (0.00, 0xFFFFFF, 0.22),
    (0.55, 0x94A3B8, 0.10),
    (1.00, 0xC4B5FD, 0.20),
])
drawShadowedShape(into: ctx, dy: 22, blur: 42, opacity: 0.50) { sctx in
    sctx.addPath(glassTri)
    sctx.setFillColor(rgba(0x0F1320, 0.54))
    sctx.fillPath()
}
fillLinearGradient(in: ctx, path: glassTri, gradient: frostedGrad, relStart: (0.1, 0.0), relEnd: (0.9, 1.0))

// 5. Soft Spectral Refraction Where LUMIX Yellow Meets Frosted Glass
let edgeRainbow = makeGradient([
    (0.00, 0xFFE658, 1.0),
    (0.35, 0xFF8BA7, 1.0),
    (0.70, 0x67E8F9, 1.0),
    (1.00, 0xC4B5FD, 1.0),
])
ctx.saveGState()
ctx.addPath(glassTri)
ctx.clip()

drawBlurredLayer(into: ctx, sigma: 26, alpha: 0.42) { bctx in
    fillLinearGradient(in: bctx, path: yellowTri, gradient: edgeRainbow, relStart: (0, 0), relEnd: (1, 1))
}

let strokedYellow = yellowTri.copy(strokingWithWidth: 18, lineCap: .round, lineJoin: .round, miterLimit: 4)
fillLinearGradient(in: ctx, path: strokedYellow, gradient: edgeRainbow, relStart: (0, 0), relEnd: (1, 1), alpha: 0.95)
ctx.restoreGState()

// 6. Delicate Glass Rim Highlight
ctx.saveGState()
ctx.addPath(glassTri)
ctx.setStrokeColor(rgba(0xFFFFFF, 0.46))
ctx.setLineWidth(4.0)
ctx.strokePath()
ctx.restoreGState()

// MARK: - Save Opaque 1024x1024 PNG (Zero Alpha Channel for iOS App Store Compliance)

guard let outCG = ctx.makeImage() else {
    fputs("Failed to create CGImage\n", stderr)
    exit(1)
}

let scriptDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let repoRoot = scriptDir.deletingLastPathComponent()
let outURL = repoRoot
    .appendingPathComponent("Luminol/Assets.xcassets/AppIcon.appiconset/AppIcon.png")

guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    fputs("Failed to create PNG destination at \(outURL.path)\n", stderr)
    exit(1)
}
CGImageDestinationAddImage(dest, outCG, nil)
guard CGImageDestinationFinalize(dest) else {
    fputs("Failed to finalize PNG at \(outURL.path)\n", stderr)
    exit(1)
}
print("Generated \(size)x\(size) opaque AppIcon -> \(outURL.path)")
