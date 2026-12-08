import CoreGraphics
import Foundation

/// Where a new window opens so it does not sit exactly on the one that opened it: down and to the right of that window, the way
/// macOS cascades windows, kept on the visible screen. Each window is its own process, so the opening process hands its frame to
/// the new one through the environment.
public enum WindowCascade {
    /// The environment variable carrying the opener's frame as "x,y,width,height" in screen points (origin bottom-left, as AppKit).
    public static let environmentKey = "ALLOY_CASCADE_FROM"
    /// How far each cascaded window moves right and down (the title-bar height AppKit's `cascadeTopLeft` uses).
    public static let step: CGFloat = 26

    /// The frame for a new window of `size`: its top-left `step` right of and below `source`'s top-left. A window that would
    /// run past the visible area's right or bottom edge wraps to the visible area's top-left (as AppKit does), and the result
    /// never leaves `visible`.
    public static func frame(size: CGSize, cascadingFrom source: CGRect, visible: CGRect) -> CGRect {
        let width = min(size.width, visible.width)
        let height = min(size.height, visible.height)
        var left = source.minX + step
        var top = source.maxY - step
        if left + width > visible.maxX || top - height < visible.minY {
            left = visible.minX
            top = visible.maxY
        }
        left = min(max(left, visible.minX), visible.maxX - width)
        top = min(max(top, visible.minY + height), visible.maxY)
        return CGRect(x: left, y: top - height, width: width, height: height)
    }

    /// The environment entry for a source frame.
    public static func environment(from frame: CGRect) -> [String: String] {
        [environmentKey: [frame.minX, frame.minY, frame.width, frame.height].map { String(Double($0)) }.joined(separator: ",")]
    }

    /// The source frame in `environment`, or nil when absent or malformed.
    public static func source(in environment: [String: String]) -> CGRect? {
        guard let text = environment[environmentKey] else { return nil }
        let parts = text.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 4, parts.allSatisfy({ $0.isFinite }), parts[2] > 0, parts[3] > 0 else { return nil }
        return CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }
}
