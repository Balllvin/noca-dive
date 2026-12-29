import CoreGraphics
import Foundation

/// Pure change-gate sampler for ScreenCaptureKit frames.
/// Downsamples captured frames to a small grayscale grid (default 32x18) so diffing
/// runs in microseconds, keeping outgoing sends at 3-5 FPS during UI motion and
/// throttling to a sparse heartbeat when the screen is static.
public struct FrameDiffGate: Sendable {
    public let gridWidth: Int
    public let gridHeight: Int
    public let changeThreshold: Double
    public let minChangedIntervalSeconds: TimeInterval
    public let idleHeartbeatSeconds: TimeInterval

    private var lastGrid: [UInt8]?
    private var lastSentAt: TimeInterval?

    public init(
        gridWidth: Int = 32,
        gridHeight: Int = 18,
        changeThreshold: Double = 0.012,
        maxChangedFps: Double = 4.0,
        idleHeartbeatSeconds: TimeInterval = 3.0
    ) {
        self.gridWidth = max(4, gridWidth)
        self.gridHeight = max(4, gridHeight)
        self.changeThreshold = max(0.0, changeThreshold)
        self.minChangedIntervalSeconds = 1.0 / max(0.5, min(10.0, maxChangedFps))
        self.idleHeartbeatSeconds = max(0.5, idleHeartbeatSeconds)
    }

    public mutating func reset() {
        lastGrid = nil
        lastSentAt = nil
    }

    public struct Decision: Sendable, Equatable {
        public let shouldSend: Bool
        public let changeScore: Double
        public let reason: String
    }

    public mutating func evaluate(grid: [UInt8], timestamp: TimeInterval) -> Decision {
        guard grid.count == gridWidth * gridHeight else {
            return Decision(shouldSend: false, changeScore: 0, reason: "invalid_grid")
        }
        guard let prev = lastGrid, let sentAt = lastSentAt else {
            lastGrid = grid
            lastSentAt = timestamp
            return Decision(shouldSend: true, changeScore: 1.0, reason: "initial")
        }
        let elapsed = timestamp - sentAt
        let score = Self.meanAbsoluteDifference(prev, grid)
        if score >= changeThreshold {
            if elapsed >= minChangedIntervalSeconds {
                lastGrid = grid
                lastSentAt = timestamp
                return Decision(shouldSend: true, changeScore: score, reason: "changed")
            }
            return Decision(shouldSend: false, changeScore: score, reason: "rate_limited")
        }
        if elapsed >= idleHeartbeatSeconds {
            lastGrid = grid
            lastSentAt = timestamp
            return Decision(shouldSend: true, changeScore: score, reason: "heartbeat")
        }
        return Decision(shouldSend: false, changeScore: score, reason: "static")
    }

    public static func meanAbsoluteDifference(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
        let count = min(lhs.count, rhs.count)
        guard count > 0 else { return 0 }
        var sum = 0
        for i in 0..<count {
            sum += abs(Int(lhs[i]) - Int(rhs[i]))
        }
        return Double(sum) / (Double(count) * 255.0)
    }

    public static func downsampleLuminanceGrid(from image: CGImage, width: Int = 32, height: Int = 18) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes
    }
}
