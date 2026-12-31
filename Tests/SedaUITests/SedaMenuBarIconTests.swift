import AppKit
import Testing

@testable import SedaUI

@Suite("Menu bar icon")
struct SedaMenuBarIconTests {
    private func render(_ image: NSImage, appearance: NSAppearance.Name) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 36, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        rep.size = SedaMenuBarIcon.size
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(origin: .zero, size: SedaMenuBarIcon.size))
            NSGraphicsContext.restoreGraphicsState()
        }
        return rep
    }

    @Test("Idle icon is a template so macOS tints it")
    func idleIsTemplate() {
        let image = SedaMenuBarIcon.image(recording: false)
        #expect(image.isTemplate)
        #expect(image.size == SedaMenuBarIcon.size)
        #expect(image.accessibilityDescription == "Seda")
    }

    @Test("Recording icon keeps its pink dot")
    func recordingDotIsPink() throws {
        let image = SedaMenuBarIcon.image(recording: true)
        #expect(!image.isTemplate)
        let rep = render(image, appearance: .darkAqua)
        let dot = try #require(rep.colorAt(x: 20, y: 18)?.usingColorSpace(.sRGB))
        #expect(dot.redComponent > 0.8 && dot.greenComponent < 0.4)
    }

    @Test("Recording arcs follow the menu bar appearance")
    func recordingArcsFollowAppearance() throws {
        let image = SedaMenuBarIcon.image(recording: true)
        // Leftmost point of the outer arc: x = (10 - 7.6) * 2 = 4.8px, vertical centre.
        let dark = try #require(render(image, appearance: .darkAqua).colorAt(x: 5, y: 18)?.usingColorSpace(.sRGB))
        let light = try #require(render(image, appearance: .aqua).colorAt(x: 5, y: 18)?.usingColorSpace(.sRGB))
        #expect(dark.alphaComponent > 0.5 && light.alphaComponent > 0.5)
        #expect(dark.brightnessComponent > 0.7)
        #expect(light.brightnessComponent < 0.3)
    }
}
