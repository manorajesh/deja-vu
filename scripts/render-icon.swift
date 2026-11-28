import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins

let S: CGFloat = 1024
let cs = CGColorSpace(name: CGColorSpace.displayP3)!
let ci = CIContext(options: [.workingColorSpace: cs])

func ctx(_ w: Int, _ h: Int) -> CGContext {
  CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}
func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
  CGColor(colorSpace: cs, components: [CGFloat((hex >> 16) & 255)/255, CGFloat((hex >> 8) & 255)/255, CGFloat(hex & 255)/255, a])!
}
func save(_ img: CGImage, _ path: String) {
  let rep = NSBitmapImageRep(cgImage: img); try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}
func blur(_ img: CGImage, _ r: Double) -> CGImage {
  let input = CIImage(cgImage: img)
  let f = CIFilter.gaussianBlur(); f.inputImage = input.clampedToExtent(); f.radius = Float(r)
  return ci.createCGImage(f.outputImage!.cropped(to: input.extent), from: input.extent)!
}
func blurTransparent(_ img: CGImage, _ r: Double) -> CGImage {
  let input = CIImage(cgImage: img)
  let f = CIFilter.gaussianBlur(); f.inputImage = input; f.radius = Float(r)
  return ci.createCGImage(f.outputImage!.cropped(to: input.extent), from: input.extent)!
}

/// The card: a rounded trapezoid, tall on the left and receding to the right, like a page
/// turning away into memory.
func cardPath(x: CGFloat, y: CGFloat, w: CGFloat, hl: CGFloat, hr: CGFloat, r: CGFloat) -> CGPath {
  let p = CGMutablePath()
  let tl = CGPoint(x: x, y: y + hl/2), bl = CGPoint(x: x, y: y - hl/2)
  let tr = CGPoint(x: x + w, y: y + hr/2), br = CGPoint(x: x + w, y: y - hr/2)
  p.move(to: CGPoint(x: x, y: y))
  p.addArc(tangent1End: tl, tangent2End: tr, radius: r)
  p.addArc(tangent1End: tr, tangent2End: br, radius: r * 0.7)
  p.addArc(tangent1End: br, tangent2End: bl, radius: r * 0.7)
  p.addArc(tangent1End: bl, tangent2End: tl, radius: r)
  p.closeSubpath()
  return p
}

// MARK: background
func background() -> CGImage {
  let c = ctx(Int(S), Int(S))
  let stops: [(CGFloat, UInt32)] = [(0, 0x120A45), (0.28, 0x2A1680), (0.55, 0x6A35C2), (0.78, 0xC25ED3), (0.93, 0xEFA6E8), (1, 0xFBE3FA)]
  let g = CGGradient(colorsSpace: cs, colors: stops.map { rgb($0.1) } as CFArray, locations: stops.map { $0.0 })!
  c.drawLinearGradient(g, start: CGPoint(x: 0, y: S), end: CGPoint(x: 0, y: 0), options: [])
  // Splats: large, soft, faintly coloured — the texture of something half remembered.
  let splats = ctx(Int(S), Int(S))
  let blobs: [(CGFloat, CGFloat, CGFloat, CGFloat, UInt32, CGFloat)] = [
    (0.22, 0.78, 260, 170, 0x4C6BFF, 0.30), (0.80, 0.70, 220, 160, 0x8E4DFF, 0.28),
    (0.30, 0.22, 300, 150, 0xFF7BD5, 0.30), (0.75, 0.25, 260, 180, 0xFFC3F0, 0.32),
    (0.55, 0.55, 360, 220, 0x9A6BFF, 0.18), (0.10, 0.45, 160, 220, 0x5E7BFF, 0.18),
  ]
  for (x, y, w, h, col, a) in blobs {
    splats.setFillColor(rgb(col, a))
    splats.fillEllipse(in: CGRect(x: x*S - w/2, y: y*S - h/2, width: w, height: h))
  }
  c.draw(blurTransparent(splats.makeImage()!, 90), in: CGRect(x: 0, y: 0, width: S, height: S))
  // A glow rising from the bottom edge, as in the reference.
  let glow = CGGradient(colorsSpace: cs, colors: [rgb(0xFFFFFF, 0.55), rgb(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
  c.drawRadialGradient(glow, startCenter: CGPoint(x: S/2, y: -S*0.05), startRadius: 0, endCenter: CGPoint(x: S/2, y: -S*0.05), endRadius: S*0.55, options: [])
  return c.makeImage()!
}

/// CGContext masks want luminance; turn an alpha ramp into a grey one.
func grayMask(_ image: CGImage) -> CGImage {
  let g = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
  g.setFillColor(gray: 0, alpha: 1); g.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
  g.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
  return g.makeImage()!
}

// MARK: foreground
func foreground() -> CGImage {
  let cx: CGFloat = 200, cy: CGFloat = 516, w: CGFloat = 270, hl: CGFloat = 450, hr: CGFloat = 400, r: CGFloat = 66
  // The trail fans out as it recedes, the way light spreads from a projector: echoes of the
  // card drifting right, each further one larger, blurrier, fainter, and split along a
  // spectrum — cool at the top, warm at the bottom.
  let trail = ctx(Int(S), Int(S))
  let steps = 40
  for i in stride(from: steps, through: 0, by: -1) {
    let t = CGFloat(i) / CGFloat(steps)
    let dx = t * 470
    let grow = 1 + 0.32 * t
    trail.saveGState()
    trail.addPath(cardPath(x: cx + dx, y: cy, w: w * (1 - 0.3 * t), hl: hl * grow, hr: hr * grow, r: r))
    trail.clip()
    let spectrum: [(CGFloat, UInt32)] = [(0, 0xFF7A3D), (0.22, 0xFFB15C), (0.45, 0xF4F1E8), (0.6, 0x55E0B0), (0.8, 0x4D9BFF), (1, 0x5B6CFF)]
    // Colour only shows once the echo is clear of the card; near the card it is white.
    let colourMix = min(1, t * 2.4)
    let alpha = 0.17 * pow(1 - t, 0.45) + 0.02
    let colours = spectrum.map { stop -> CGColor in
      let c = rgb(stop.1).components!
      return CGColor(colorSpace: cs, components: [1 - (1 - c[0]) * colourMix, 1 - (1 - c[1]) * colourMix, 1 - (1 - c[2]) * colourMix, alpha])!
    }
    let g = CGGradient(colorsSpace: cs, colors: colours as CFArray, locations: spectrum.map { $0.0 })!
    let top = cy + hl * grow / 2, bottom = cy - hl * grow / 2
    trail.drawLinearGradient(g, start: CGPoint(x: 0, y: bottom), end: CGPoint(x: 0, y: top), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    trail.restoreGState()
  }
  // Feather the far end so the echo dissolves instead of ending in an edge.
  let feathered = ctx(Int(S), Int(S))
  let mask = ctx(Int(S), Int(S))
  let mg = CGGradient(colorsSpace: cs, colors: [rgb(0xFFFFFF, 1), rgb(0xFFFFFF, 1), rgb(0xFFFFFF, 0)] as CFArray, locations: [0, 0.55, 1])!
  mask.drawLinearGradient(mg, start: CGPoint(x: cx, y: 0), end: CGPoint(x: cx + w + 520, y: 0), options: [.drawsBeforeStartLocation])
  feathered.clip(to: CGRect(x: 0, y: 0, width: S, height: S), mask: grayMask(mask.makeImage()!))
  feathered.draw(trail.makeImage()!, in: CGRect(x: 0, y: 0, width: S, height: S))
  let trailImage = blurTransparent(feathered.makeImage()!, 40)

  let card = ctx(Int(S), Int(S))
  card.setFillColor(rgb(0xFFFFFF))
  card.addPath(cardPath(x: cx, y: cy, w: w, hl: hl, hr: hr, r: r)); card.fillPath()
  let cardImage = card.makeImage()!

  // The card is crisp on its left and dissolves to the right: a horizontal fade over the
  // sharp shape, with a soft copy carrying it into the trail so there is no seam.
  let fade = ctx(Int(S), Int(S))
  let fg = CGGradient(colorsSpace: cs, colors: [rgb(0xFFFFFF, 1), rgb(0xFFFFFF, 1), rgb(0xFFFFFF, 0)] as CFArray, locations: [0, 0.5, 1])!
  fade.clip(to: CGRect(x: 0, y: 0, width: S, height: S), mask: cardImage)
  fade.drawLinearGradient(fg, start: CGPoint(x: cx, y: 0), end: CGPoint(x: cx + w, y: 0), options: [.drawsAfterEndLocation])
  let crisp = blurTransparent(fade.makeImage()!, 1.5)

  let bridge = ctx(Int(S), Int(S))
  bridge.setFillColor(rgb(0xFFFFFF, 0.55))
  bridge.addPath(cardPath(x: cx + 30, y: cy, w: w + 10, hl: hl, hr: hr, r: r)); bridge.fillPath()
  let bridgeImage = blurTransparent(bridge.makeImage()!, 26)

  let out = ctx(Int(S), Int(S))
  out.draw(trailImage, in: CGRect(x: 0, y: 0, width: S, height: S))
  out.draw(bridgeImage, in: CGRect(x: 0, y: 0, width: S, height: S))
  out.draw(crisp, in: CGRect(x: 0, y: 0, width: S, height: S))
  return out.makeImage()!
}

func flatten(_ bg: CGImage, _ fg: CGImage, size: Int) -> CGImage {
  // Big Sur grid: an 824pt squircle centred on a 1024 canvas, with a soft drop shadow.
  let c = ctx(1024, 1024)
  let body = CGRect(x: 100, y: 100, width: 824, height: 824)
  let path = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
  c.saveGState()
  c.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(0x000000, 0.35))
  c.addPath(path); c.setFillColor(rgb(0x000000)); c.fillPath()
  c.restoreGState()
  c.saveGState(); c.addPath(path); c.clip()
  c.draw(bg, in: body); c.draw(fg, in: body)
  // A faint inner rim, like glass catching light.
  c.restoreGState()
  c.addPath(path); c.setStrokeColor(rgb(0xFFFFFF, 0.18)); c.setLineWidth(3); c.strokePath()
  let full = c.makeImage()!
  if size == 1024 { return full }
  let small = ctx(size, size); small.interpolationQuality = .high
  small.draw(full, in: CGRect(x: 0, y: 0, width: size, height: size))
  return small.makeImage()!
}

// MARK: menu bar
/// A template image: the card in solid black on the left, its echo a gaussian fade to the
/// right. Template rendering keeps the alpha, so the fade survives in both menu bar themes.
func menuBar(scale: CGFloat) -> CGImage {
  let wPt: CGFloat = 22, hPt: CGFloat = 16
  let W = Int(wPt * scale), H = Int(hPt * scale)
  let trail = ctx(W, H)
  trail.scaleBy(x: scale, y: scale)
  let steps = 14
  for i in stride(from: steps, through: 1, by: -1) {
    let t = CGFloat(i) / CGFloat(steps)
    trail.setFillColor(rgb(0x000000, 0.13 * (1 - t * 0.7)))
    trail.addPath(cardPath(x: 3 + t * 8.5, y: hPt/2, w: 8, hl: 13 * (1 - 0.3*t), hr: 10.5 * (1 - 0.3*t), r: 2.4)); trail.fillPath()
  }
  let soft = blurTransparent(trail.makeImage()!, 1.1 * Double(scale))
  let c = ctx(W, H)
  c.draw(soft, in: CGRect(x: 0, y: 0, width: W, height: H))
  c.scaleBy(x: scale, y: scale)
  c.setFillColor(rgb(0x000000))
  c.addPath(cardPath(x: 2.5, y: hPt/2, w: 8, hl: 13.5, hr: 11, r: 2.6)); c.fillPath()
  return c.makeImage()!
}

let out = CommandLine.arguments[1]
let bg = background(), fg = foreground()
save(bg, out + "/background.png"); save(fg, out + "/foreground.png")
for size in [16, 32, 64, 128, 256, 512, 1024] { save(flatten(bg, fg, size: size), out + "/flat-\(size).png") }
save(menuBar(scale: 1), out + "/menubar-1x.png"); save(menuBar(scale: 2), out + "/menubar-2x.png")
// A preview of the template on both menu bar colours.
let pv = ctx(200, 80)
pv.setFillColor(rgb(0xECECEC)); pv.fill(CGRect(x: 0, y: 0, width: 100, height: 80))
pv.setFillColor(rgb(0x1E1E1E)); pv.fill(CGRect(x: 100, y: 0, width: 100, height: 80))
let mb = menuBar(scale: 4)
pv.draw(mb, in: CGRect(x: 6, y: 8, width: 88, height: 64))
pv.saveGState(); pv.clip(to: CGRect(x: 106, y: 8, width: 88, height: 64), mask: mb); pv.setFillColor(rgb(0xFFFFFF)); pv.fill(CGRect(x: 106, y: 8, width: 88, height: 64)); pv.restoreGState()
save(pv.makeImage()!, out + "/menubar-preview.png")
print("ok")
