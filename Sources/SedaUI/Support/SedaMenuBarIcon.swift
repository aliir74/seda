import AppKit

/// Seda's "On Air" mark for the menu bar: a dot with sound arcs radiating to both sides
/// (your mic on the left, the call on the right). Same geometry as `Resources/Icon/AppIcon.svg`.
public enum SedaMenuBarIcon {
    public static let size = NSSize(width: 20, height: 18)

    static let center = NSPoint(x: 10, y: 9)
    static let innerRadius: CGFloat = 4.75
    static let outerRadius: CGFloat = 7.6
    static let dotRadius: CGFloat = 2.4
    static let lineWidth: CGFloat = 1.6
    static let recordingDot = NSColor(srgbRed: 0.91, green: 0.263, blue: 0.498, alpha: 1)  // SedaTheme.pink

    /// Idle: a template image, so macOS tints it for the menu bar.
    /// Recording: the dot turns pink. The arcs use `labelColor`, which the drawing handler resolves
    /// against the menu bar's own appearance at draw time (the menu bar is not pinned to Dark Aqua).
    public static func image(recording: Bool) -> NSImage {
        let image = NSImage(size: size, flipped: false) { _ in
            draw(recording: recording)
            return true
        }
        image.isTemplate = !recording
        image.accessibilityDescription = recording ? "Seda, recording" : "Seda"
        return image
    }

    static func draw(recording: Bool) {
        let ink: NSColor = recording ? .labelColor : .black
        ink.setStroke()
        for radius in [innerRadius, outerRadius] {
            for (start, end) in [(CGFloat(135), CGFloat(225)), (CGFloat(-45), CGFloat(45))] {
                let arc = NSBezierPath()
                arc.appendArc(withCenter: center, radius: radius, startAngle: start, endAngle: end)
                arc.lineWidth = lineWidth
                arc.lineCapStyle = .round
                arc.stroke()
            }
        }
        (recording ? recordingDot : ink).setFill()
        NSBezierPath(
            ovalIn: NSRect(
                x: center.x - dotRadius, y: center.y - dotRadius,
                width: dotRadius * 2, height: dotRadius * 2
            )
        ).fill()
    }
}
