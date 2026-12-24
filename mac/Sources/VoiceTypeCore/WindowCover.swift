import CoreGraphics

/// Whether a window shows, from the frames of the screens and of the windows above it.
public enum WindowCover {
    public static func shows(_ frame: CGRect, on screens: [CGRect], under covers: [CGRect]) -> Bool {
        var left = screens.map { $0.intersection(frame) }.filter { !$0.isEmpty }
        for cover in covers where !left.isEmpty { left = left.flatMap { rest(of: $0, without: cover) } }
        return !left.isEmpty
    }

    /// Up to four pieces: above, below, left and right of the cover.
    private static func rest(of r: CGRect, without cover: CGRect) -> [CGRect] {
        let c = r.intersection(cover)
        guard !c.isEmpty else { return [r] }
        return [
            CGRect(x: r.minX, y: r.minY, width: r.width, height: c.minY - r.minY),
            CGRect(x: r.minX, y: c.maxY, width: r.width, height: r.maxY - c.maxY),
            CGRect(x: r.minX, y: c.minY, width: c.minX - r.minX, height: c.height),
            CGRect(x: c.maxX, y: c.minY, width: r.maxX - c.maxX, height: c.height),
        ].filter { $0.width >= 1 && $0.height >= 1 }
    }
}
