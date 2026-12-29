import CoreGraphics
import Foundation

public enum CoordinateError: Error, Equatable, CustomStringConvertible {
    case nonFiniteCoordinate
    case unsupportedCoordinateSpace(String)
    case outOfBounds(x: Double, y: Double, captureWidth: Int, captureHeight: Int)
    case emptyInspectRect

    public var description: String {
        switch self {
        case .nonFiniteCoordinate:
            "Coordinate values must be finite numbers"
        case .unsupportedCoordinateSpace(let space):
            "Unsupported coordinate space '\(space)'; expected 'capture_px' or 'pixels'"
        case .outOfBounds(let x, let y, let w, let h):
            "Coordinate (\(x), \(y)) is outside capture bounds \(w)x\(h)"
        case .emptyInspectRect:
            "Inspect crop rect has zero or negative area after clamping to display bounds"
        }
    }
}

/// Maps model coordinates in exact `capture_px` space to Quartz global logical points
/// (top-left origin for `CGEvent`), flipped overlay coordinates, and unscaled Retina
/// backing-pixel crops for `inspect(x, y, w, h)`. Never falls back to a 1000-grid.
public struct CaptureMapping: Sendable, Equatable {
    public let displayId: UInt32
    /// Quartz global display frame in logical points (origin top-left of main display).
    public let displayLogicalBounds: CGRect
    /// Pixel dimensions of the frame actually encoded and sent to the model.
    public let captureWidthPx: Int
    public let captureHeightPx: Int
    /// Display backing scale factor (e.g., 2.0 on Retina displays, 1.0 on standard).
    public let backingScale: Double

    public init(
        displayId: UInt32,
        displayLogicalBounds: CGRect,
        captureWidthPx: Int,
        captureHeightPx: Int,
        backingScale: Double
    ) {
        self.displayId = displayId
        self.displayLogicalBounds = displayLogicalBounds
        self.captureWidthPx = max(1, captureWidthPx)
        self.captureHeightPx = max(1, captureHeightPx)
        self.backingScale = max(1.0, backingScale)
    }

    public var logicalWidth: Double { Double(displayLogicalBounds.width) }
    public var logicalHeight: Double { Double(displayLogicalBounds.height) }

    public var backingWidthPx: Int { Int((logicalWidth * backingScale).rounded()) }
    public var backingHeightPx: Int { Int((logicalHeight * backingScale).rounded()) }

    public var logicalPerCaptureX: Double { logicalWidth / Double(captureWidthPx) }
    public var logicalPerCaptureY: Double { logicalHeight / Double(captureHeightPx) }

    public func validateCoordinateSpace(_ space: String?) throws {
        guard let space, !space.isEmpty else { return }
        if space != "capture_px" && space != "pixels" {
            throw CoordinateError.unsupportedCoordinateSpace(space)
        }
    }

    /// Converts `(captureX, captureY)` to Quartz global logical coordinates for `CGEvent`.
    public func toGlobalLogicalPoint(
        captureX: Double,
        captureY: Double,
        clamp: Bool = true,
        coordinateSpace: String? = "capture_px"
    ) throws -> CGPoint {
        try validateCoordinateSpace(coordinateSpace)
        guard captureX.isFinite, captureY.isFinite else {
            throw CoordinateError.nonFiniteCoordinate
        }
        if !clamp {
            if captureX < 0 || captureY < 0 || captureX > Double(captureWidthPx) || captureY > Double(captureHeightPx) {
                throw CoordinateError.outOfBounds(
                    x: captureX, y: captureY,
                    captureWidth: captureWidthPx, captureHeight: captureHeightPx
                )
            }
        }
        let clampedX = min(max(captureX, 0), Double(captureWidthPx))
        let clampedY = min(max(captureY, 0), Double(captureHeightPx))
        let localX = clampedX * logicalPerCaptureX
        let localY = clampedY * logicalPerCaptureY
        let maxX = displayLogicalBounds.maxX - (1.0 / backingScale)
        let maxY = displayLogicalBounds.maxY - (1.0 / backingScale)
        return CGPoint(
            x: min(max(displayLogicalBounds.minX + localX, displayLogicalBounds.minX), maxX),
            y: min(max(displayLogicalBounds.minY + localY, displayLogicalBounds.minY), maxY)
        )
    }

    /// Converts `(captureX, captureY)` to top-left display-local points matching a flipped `NSView`.
    public func toOverlayLocalPoint(captureX: Double, captureY: Double) throws -> CGPoint {
        guard captureX.isFinite, captureY.isFinite else {
            throw CoordinateError.nonFiniteCoordinate
        }
        return CGPoint(
            x: captureX * logicalPerCaptureX,
            y: captureY * logicalPerCaptureY
        )
    }

    public func toOverlayLocalRect(x: Double, y: Double, width: Double, height: Double) throws -> CGRect {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite else {
            throw CoordinateError.nonFiniteCoordinate
        }
        return CGRect(
            x: x * logicalPerCaptureX,
            y: y * logicalPerCaptureY,
            width: width * logicalPerCaptureX,
            height: height * logicalPerCaptureY
        )
    }

    /// Converts a Quartz global logical point back to `capture_px` coordinates.
    public func toCapturePoint(globalLogicalPoint: CGPoint) -> CGPoint {
        let localX = globalLogicalPoint.x - displayLogicalBounds.minX
        let localY = globalLogicalPoint.y - displayLogicalBounds.minY
        return CGPoint(
            x: min(max(localX / logicalPerCaptureX, 0), Double(captureWidthPx)),
            y: min(max(localY / logicalPerCaptureY, 0), Double(captureHeightPx))
        )
    }

    /// Computes both the display-local logical `sourceRect` (for `SCScreenshotManager`) and
    /// the exact non-rescaled backing pixel rect for a high-detail `inspect(x, y, w, h)` crop.
    public func inspectCropRects(captureRect: CGRect) throws -> (sourceLogicalRect: CGRect, backingRectPx: CGRect) {
        guard captureRect.origin.x.isFinite,
              captureRect.origin.y.isFinite,
              captureRect.size.width.isFinite,
              captureRect.size.height.isFinite,
              captureRect.size.width > 0,
              captureRect.size.height > 0 else {
            throw CoordinateError.emptyInspectRect
        }

        let displayLocalLogical = CGRect(
            x: captureRect.origin.x * logicalPerCaptureX,
            y: captureRect.origin.y * logicalPerCaptureY,
            width: captureRect.size.width * logicalPerCaptureX,
            height: captureRect.size.height * logicalPerCaptureY
        )
        let fullLogical = CGRect(x: 0, y: 0, width: logicalWidth, height: logicalHeight)
        let clampedLogical = displayLocalLogical.intersection(fullLogical)
        guard !clampedLogical.isNull, clampedLogical.width > 0, clampedLogical.height > 0 else {
            throw CoordinateError.emptyInspectRect
        }

        let bx = (clampedLogical.minX * backingScale).rounded(.down)
        let by = (clampedLogical.minY * backingScale).rounded(.down)
        let bMaxX = min(Double(backingWidthPx), (clampedLogical.maxX * backingScale).rounded(.up))
        let bMaxY = min(Double(backingHeightPx), (clampedLogical.maxY * backingScale).rounded(.up))
        let bw = bMaxX - bx
        let bh = bMaxY - by
        guard bw > 0, bh > 0 else {
            throw CoordinateError.emptyInspectRect
        }

        let alignedLogical = CGRect(
            x: bx / backingScale,
            y: by / backingScale,
            width: bw / backingScale,
            height: bh / backingScale
        )
        return (
            sourceLogicalRect: alignedLogical,
            backingRectPx: CGRect(x: bx, y: by, width: bw, height: bh)
        )
    }

    public func toWireInfo() -> DisplayWireInfo {
        DisplayWireInfo(from: self)
    }
}
