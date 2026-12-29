import CoreGraphics
import Foundation

public struct DirtyRect: Sendable, Equatable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int
    public let changeScore: Double

    public var isEmpty: Bool { width <= 0 || height <= 0 }
    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    public init(x: Int, y: Int, width: Int, height: Int, changeScore: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.changeScore = changeScore
    }

    public static let empty = DirtyRect(x: 0, y: 0, width: 0, height: 0, changeScore: 0)
}

/// Exact dirty-rect bounding box detector for BGRA8 ScreenCaptureKit frames.
/// Compares 8-byte (`UInt64`, 2-pixel) words directly against a retained previous-frame
/// snapshot to avoid luminance downsampling and produce an exact pixel bounding box
/// with zero heap allocation per frame after warmup.
public final class DirtyRectTracker: @unchecked Sendable {
    private var prevBuffer: [UInt8] = []
    private var prevWidth: Int = 0
    private var prevHeight: Int = 0
    private var prevStride: Int = 0
    private let pixelByteTolerance: Int

    public init(pixelByteTolerance: Int = 0) {
        self.pixelByteTolerance = max(0, pixelByteTolerance)
    }

    public func reset() {
        prevWidth = 0
        prevHeight = 0
        prevStride = 0
    }

    /// Compares `src` (BGRA8, `height` rows of `bytesPerRow`) against the previous frame,
    /// updates the retained snapshot in-place, and returns the exact changed bounding box.
    public func diffAndUpdate(
        src: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> DirtyRect {
        let rowBytes = width * 4
        let tightSize = rowBytes * height
        guard width > 0, height > 0, bytesPerRow >= rowBytes else {
            return .empty
        }

        if prevWidth != width || prevHeight != height || prevStride != rowBytes || prevBuffer.count != tightSize {
            if prevBuffer.count != tightSize {
                prevBuffer = [UInt8](repeating: 0, count: tightSize)
            }
            prevBuffer.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                if bytesPerRow == rowBytes {
                    memcpy(dstBase, src, tightSize)
                } else {
                    for y in 0..<height {
                        memcpy(dstBase.advanced(by: y * rowBytes), src.advanced(by: y * bytesPerRow), rowBytes)
                    }
                }
            }
            prevWidth = width
            prevHeight = height
            prevStride = rowBytes
            return DirtyRect(x: 0, y: 0, width: width, height: height, changeScore: 1.0)
        }

        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1
        var changedRows = 0
        let tol = pixelByteTolerance

        prevBuffer.withUnsafeMutableBufferPointer { dst in
            guard let dstBase = dst.baseAddress else { return }
            let wordCount = rowBytes / 8
            let tailBytes = rowBytes % 8

            for y in 0..<height {
                let sRow = src.advanced(by: y * bytesPerRow)
                let dRow = dstBase.advanced(by: y * rowBytes)

                // Fast exact-row reject via C memcmp (vectorized NEON in libsystem_platform).
                if memcmp(sRow, dRow, rowBytes) == 0 {
                    continue
                }

                var rowFirstX = -1
                var rowLastX = -1

                sRow.withMemoryRebound(to: UInt64.self, capacity: wordCount) { sWords in
                    dRow.withMemoryRebound(to: UInt64.self, capacity: wordCount) { dWords in
                        for wi in 0..<wordCount {
                            if sWords[wi] != dWords[wi] {
                                if tol == 0 {
                                    let px0 = wi * 2
                                    if rowFirstX == -1 { rowFirstX = px0 }
                                    rowLastX = px0 + 1
                                } else {
                                    for sub in 0..<2 {
                                        let px = wi * 2 + sub
                                        let bo = px * 4
                                        if abs(Int(sRow[bo]) - Int(dRow[bo])) > tol
                                            || abs(Int(sRow[bo + 1]) - Int(dRow[bo + 1])) > tol
                                            || abs(Int(sRow[bo + 2]) - Int(dRow[bo + 2])) > tol {
                                            if rowFirstX == -1 { rowFirstX = px }
                                            rowLastX = px
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                if tailBytes >= 4 {
                    let px = width - 1
                    let bo = px * 4
                    if sRow[bo] != dRow[bo] || sRow[bo + 1] != dRow[bo + 1] || sRow[bo + 2] != dRow[bo + 2] {
                        if rowFirstX == -1 { rowFirstX = px }
                        rowLastX = px
                    }
                }

                memcpy(dRow, sRow, rowBytes)

                if rowFirstX != -1 {
                    changedRows += 1
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                    if rowFirstX < minX { minX = rowFirstX }
                    if rowLastX > maxX { maxX = rowLastX }
                }
            }
        }

        guard maxX >= minX, maxY >= minY else {
            return .empty
        }
        let clampedMaxX = min(maxX, width - 1)
        let clampedMinX = max(minX, 0)
        let score = Double(changedRows) / Double(height)
        return DirtyRect(
            x: clampedMinX,
            y: minY,
            width: clampedMaxX - clampedMinX + 1,
            height: maxY - minY + 1,
            changeScore: score
        )
    }
}
