// Génère le jeu d'icônes macOS de SonosRelay dans Assets.xcassets/AppIcon.appiconset.
// Usage : swift Scripts/make-icon.swift
// Le dessin est plein cadre : macOS applique lui-même le masque arrondi.
import AppKit

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
let out = root.appendingPathComponent("SonosRelay/Assets.xcassets/AppIcon.appiconset")

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let rect = CGRect(x: 0, y: 0, width: s, height: s)

    // Fond : dégradé nuit → bleu AirPlay.
    let bg = NSGradient(colors: [NSColor(srgbRed: 0.05, green: 0.07, blue: 0.22, alpha: 1),
                                 NSColor(srgbRed: 0.13, green: 0.30, blue: 0.78, alpha: 1),
                                 NSColor(srgbRed: 0.20, green: 0.60, blue: 1.00, alpha: 1)],
                         atLocations: [0, 0.6, 1], colorSpace: .sRGB)!
    bg.draw(in: rect, angle: 90)

    // Halo lumineux derrière le symbole.
    let glow = NSGradient(colors: [NSColor.white.withAlphaComponent(0.28), NSColor.white.withAlphaComponent(0)])!
    glow.draw(fromCenter: CGPoint(x: s / 2, y: s * 0.52), radius: 0, toCenter: CGPoint(x: s / 2, y: s * 0.52), radius: s * 0.45, options: [])

    // Symbole AirPlay audio, blanc, avec une légère ombre.
    let cfg = NSImage.SymbolConfiguration(pointSize: s * 0.46, weight: .semibold)
        .applying(.init(paletteColors: [.white]))
    if let sym = NSImage(systemSymbolName: "airplayaudio", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
        let sz = sym.size
        let r = CGRect(x: (s - sz.width) / 2, y: (s - sz.height) / 2 - s * 0.02, width: sz.width, height: sz.height)
        ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.04, color: NSColor.black.withAlphaComponent(0.35).cgColor)
        sym.draw(in: r)
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

var images: [[String: String]] = []
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
        try! render(size * scale).write(to: out.appendingPathComponent(name))
        images.append(["idiom": "mac", "size": "\(size)x\(size)", "scale": "\(scale)x", "filename": name])
    }
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try! JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    .write(to: out.appendingPathComponent("Contents.json"))
print("Icônes écrites dans \(out.path)")
