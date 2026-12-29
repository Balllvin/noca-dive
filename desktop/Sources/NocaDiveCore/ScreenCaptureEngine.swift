import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

public enum ScreenCaptureError: Error, CustomStringConvertible {
    case noDisplayAvailable
    case permissionDenied
    case encodeFailed(String)
    case invalidInspectRect(String)

    public var description: String {
        switch self {
        case .noDisplayAvailable: "No active display found for ScreenCaptureKit"
        case .permissionDenied: "Screen Recording permission is not granted"
        case .encodeFailed(let fmt): "Failed to encode captured frame as \(fmt)"
        case .invalidInspectRect(let msg): "Invalid inspect crop rect: \(msg)"
        }
    }
}

public struct CapturedFrame: Sendable {
    public let mapping: CaptureMapping
    public let mime: String
    public let data: Data
    public let changeScore: Double
    public let selfMasked: Bool
    public let timestampMs: Int64
}

public struct InspectCropResult: Sendable {
    public let mapping: CaptureMapping
    public let sourceLogicalRect: CGRect
    public let backingRectPx: CGRect
    public let widthPx: Int
    public let heightPx: Int
    public let mime: String
    public let data: Data
}

/// Live ScreenCaptureKit engine with Skydive-style self-masking (`SCContentFilter`
/// excluding NOCA Dive's own floating windows and process), adaptive change-gated
/// frame sampling (3-5 FPS during motion, idle heartbeat when static), and localized
/// unscaled high-detail `inspect(x, y, w, h)` PNG crops.
public final class ScreenCaptureEngine: NSObject, @unchecked Sendable {
    public typealias FrameCallback = @Sendable (CapturedFrame) -> Void

    private let lock = NSLock()
    private let sampleQueue = DispatchQueue(label: "noca-dive.screencapture", qos: .userInteractive)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var diffGate: FrameDiffGate
    private var stream: SCStream?
    private var activeFilter: SCContentFilter?
    private var activeDisplay: SCDisplay?
    private var activeMapping: CaptureMapping?
    private var excludedWindowNumbers: Set<Int> = []
    private var isSelfMasked = false
    private var jpegQuality: CGFloat = 0.72
    private var maxLongEdge: Int?
    private var selectedDisplayId: CGDirectDisplayID?

    public var onFrame: FrameCallback?
    public var onError: (@Sendable (Error) -> Void)?

    public init(
        maxChangedFps: Double = 4.0,
        changeThreshold: Double = 0.012,
        idleHeartbeatSeconds: TimeInterval = 3.0,
        jpegQuality: CGFloat = 0.72,
        maxLongEdge: Int? = nil
    ) {
        self.diffGate = FrameDiffGate(
            changeThreshold: changeThreshold,
            maxChangedFps: maxChangedFps,
            idleHeartbeatSeconds: idleHeartbeatSeconds
        )
        self.jpegQuality = jpegQuality
        self.maxLongEdge = maxLongEdge
        super.init()
    }

    public func setExcludedWindowNumbers(_ numbers: Set<Int>) {
        lock.lock()
        excludedWindowNumbers = numbers
        lock.unlock()
    }

    public func currentMapping() -> CaptureMapping? {
        lock.lock()
        defer { lock.unlock() }
        return activeMapping
    }

    /// Computes live `CaptureMapping` for main or selected display even before starting stream.
    public static func displayMapping(
        displayId: CGDirectDisplayID? = nil,
        maxLongEdge: Int? = nil
    ) -> CaptureMapping {
        let targetId = displayId ?? CGMainDisplayID()
        let bounds = CGDisplayBounds(targetId)
        let backingScale = backingScaleFactor(for: targetId)
        let (capW, capH) = computeCaptureDimensions(
            logicalWidth: Double(bounds.width),
            logicalHeight: Double(bounds.height),
            maxLongEdge: maxLongEdge
        )
        return CaptureMapping(
            displayId: targetId,
            displayLogicalBounds: bounds,
            captureWidthPx: capW,
            captureHeightPx: capH,
            backingScale: backingScale
        )
    }

    public static func allDisplayWireInfos(maxLongEdge: Int? = nil) -> [DisplayWireInfo] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else {
            return [displayMapping(maxLongEdge: maxLongEdge).toWireInfo()]
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.prefix(Int(count)).map { id in
            displayMapping(displayId: id, maxLongEdge: maxLongEdge).toWireInfo()
        }
    }

    public func start(displayId: CGDirectDisplayID? = nil) async throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenCaptureError.permissionDenied
        }
        await stop()

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let targetId = displayId ?? CGMainDisplayID()
        guard let scDisplay = content.displays.first(where: { $0.displayID == targetId }) ?? content.displays.first else {
            throw ScreenCaptureError.noDisplayAvailable
        }

        let (filter, masked) = buildSelfMaskedFilter(display: scDisplay, content: content)
        let bounds = CGDisplayBounds(scDisplay.displayID)
        let backingScale = Self.backingScaleFactor(for: scDisplay.displayID)
        let (capW, capH) = Self.computeCaptureDimensions(
            logicalWidth: Double(bounds.width),
            logicalHeight: Double(bounds.height),
            maxLongEdge: maxLongEdge
        )
        let mapping = CaptureMapping(
            displayId: scDisplay.displayID,
            displayLogicalBounds: bounds,
            captureWidthPx: capW,
            captureHeightPx: capH,
            backingScale: backingScale
        )

        let config = SCStreamConfiguration()
        config.width = capW
        config.height = capH
        // Feed SCStream at ~15 FPS max so transient UI states are seen promptly,
        // while FrameDiffGate caps outgoing model frames to 3-5 FPS when changing.
        config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        config.queueDepth = 3
        config.showsCursor = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.scalesToFit = true

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)

        lock.withLock {
            self.stream = scStream
            self.activeFilter = filter
            self.activeDisplay = scDisplay
            self.activeMapping = mapping
            self.selectedDisplayId = scDisplay.displayID
            self.isSelfMasked = masked
            self.diffGate.reset()
        }

        try await scStream.startCapture()
    }

    public func stop() async {
        let existing: SCStream? = lock.withLock {
            let s = stream
            stream = nil
            return s
        }
        if let existing {
            try? await existing.stopCapture()
        }
    }

    /// Updates the `SCContentFilter` after HUD/Overlay windows are created or shown so
    /// NOCA Dive's own UI remains excluded from ScreenCaptureKit frames.
    public func refreshSelfMask() async throws {
        let (currentStream, displayId) = lock.withLock {
            (stream, selectedDisplayId ?? activeDisplay?.displayID)
        }
        guard let currentStream else { return }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayId }) ?? content.displays.first else {
            return
        }
        let (filter, masked) = buildSelfMaskedFilter(display: scDisplay, content: content)
        lock.withLock {
            activeFilter = filter
            activeDisplay = scDisplay
            isSelfMasked = masked
        }
        try await currentStream.updateContentFilter(filter)
    }

    /// Captures a single immediate full-screen frame (respecting self-masking).
    public func captureOneShot(displayId: CGDirectDisplayID? = nil, forcePNG: Bool = false) async throws -> CapturedFrame {
        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenCaptureError.permissionDenied
        }
        let (filter, mapping, masked) = try await ensureFilterAndMapping(displayId: displayId)
        let config = SCStreamConfiguration()
        config.width = mapping.captureWidthPx
        config.height = mapping.captureHeightPx
        config.showsCursor = true
        config.scalesToFit = true
        config.pixelFormat = kCVPixelFormatType_32BGRA

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let mime = forcePNG ? "image/png" : "image/jpeg"
        let data = try Self.encode(image: image, mime: mime, jpegQuality: jpegQuality)
        return CapturedFrame(
            mapping: mapping,
            mime: mime,
            data: data,
            changeScore: 1.0,
            selfMasked: masked,
            timestampMs: currentTimestampMs()
        )
    }

    /// Localized, non-rescaled high-detail PNG crop at native Retina backing resolution
    /// for reading tiny icons or dense text (`inspect(x, y, w, h)`).
    public func inspect(x: Double, y: Double, width: Double, height: Double, displayId: CGDirectDisplayID? = nil) async throws -> InspectCropResult {
        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenCaptureError.permissionDenied
        }
        let (filter, mapping, _) = try await ensureFilterAndMapping(displayId: displayId)
        let rects: (sourceLogicalRect: CGRect, backingRectPx: CGRect)
        do {
            rects = try mapping.inspectCropRects(captureRect: CGRect(x: x, y: y, width: width, height: height))
        } catch {
            throw ScreenCaptureError.invalidInspectRect(String(describing: error))
        }

        let config = SCStreamConfiguration()
        config.sourceRect = rects.sourceLogicalRect
        config.width = max(1, Int(rects.backingRectPx.width.rounded()))
        config.height = max(1, Int(rects.backingRectPx.height.rounded()))
        config.scalesToFit = false
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let png = try Self.encode(image: image, mime: "image/png", jpegQuality: 1.0)
        return InspectCropResult(
            mapping: mapping,
            sourceLogicalRect: rects.sourceLogicalRect,
            backingRectPx: rects.backingRectPx,
            widthPx: image.width,
            heightPx: image.height,
            mime: "image/png",
            data: png
        )
    }

    private func ensureFilterAndMapping(displayId: CGDirectDisplayID?) async throws -> (SCContentFilter, CaptureMapping, Bool) {
        let cached: (SCContentFilter, CaptureMapping, Bool)? = lock.withLock {
            guard let f = activeFilter, let m = activeMapping,
                  (displayId == nil) || (m.displayId == displayId) else {
                return nil
            }
            return (f, m, isSelfMasked)
        }
        if let cached {
            return cached
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let targetId = displayId ?? CGMainDisplayID()
        guard let scDisplay = content.displays.first(where: { $0.displayID == targetId }) ?? content.displays.first else {
            throw ScreenCaptureError.noDisplayAvailable
        }
        let (filter, masked) = buildSelfMaskedFilter(display: scDisplay, content: content)
        let bounds = CGDisplayBounds(scDisplay.displayID)
        let backingScale = Self.backingScaleFactor(for: scDisplay.displayID)
        let (capW, capH) = Self.computeCaptureDimensions(
            logicalWidth: Double(bounds.width),
            logicalHeight: Double(bounds.height),
            maxLongEdge: maxLongEdge
        )
        let mapping = CaptureMapping(
            displayId: scDisplay.displayID,
            displayLogicalBounds: bounds,
            captureWidthPx: capW,
            captureHeightPx: capH,
            backingScale: backingScale
        )
        lock.withLock {
            activeFilter = filter
            activeDisplay = scDisplay
            activeMapping = mapping
            isSelfMasked = masked
        }
        return (filter, mapping, masked)
    }

    private func buildSelfMaskedFilter(display: SCDisplay, content: SCShareableContent) -> (SCContentFilter, Bool) {
        let myPid = getpid()
        lock.lock()
        let explicitIds = excludedWindowNumbers
        lock.unlock()

        let ownWindows = content.windows.filter { win in
            explicitIds.contains(Int(win.windowID)) || win.owningApplication?.processID == myPid
        }
        if !ownWindows.isEmpty {
            return (SCContentFilter(display: display, excludingWindows: ownWindows), true)
        }
        // Fallback: exclude our own SCRunningApplication if SCWindow list has not registered yet.
        let ownApps = content.applications.filter { $0.processID == myPid }
        if !ownApps.isEmpty {
            return (SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: []), true)
        }
        return (SCContentFilter(display: display, excludingWindows: []), false)
    }

    public static func computeCaptureDimensions(logicalWidth: Double, logicalHeight: Double, maxLongEdge: Int?) -> (Int, Int) {
        let w = max(1.0, logicalWidth)
        let h = max(1.0, logicalHeight)
        guard let cap = maxLongEdge, cap > 0 else {
            return (Int(w.rounded()), Int(h.rounded()))
        }
        let longEdge = max(w, h)
        if longEdge <= Double(cap) {
            return (Int(w.rounded()), Int(h.rounded()))
        }
        let ratio = Double(cap) / longEdge
        return (max(1, Int((w * ratio).rounded())), max(1, Int((h * ratio).rounded())))
    }

    public static func backingScaleFactor(for displayId: CGDirectDisplayID) -> Double {
        guard let mode = CGDisplayCopyDisplayMode(displayId) else { return 1.0 }
        let logicalW = Double(mode.width)
        let pixelW = Double(mode.pixelWidth)
        guard logicalW > 0, pixelW > 0 else { return 1.0 }
        return max(1.0, pixelW / logicalW)
    }

    public static func encode(image: CGImage, mime: String, jpegQuality: CGFloat) throws -> Data {
        let utType: UTType = mime == "image/png" ? .png : .jpeg
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, utType.identifier as CFString, 1, nil) else {
            throw ScreenCaptureError.encodeFailed(mime)
        }
        let options: [CFString: Any] = mime == "image/png"
            ? [:]
            : [kCGImageDestinationLossyCompressionQuality: jpegQuality]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw ScreenCaptureError.encodeFailed(mime)
        }
        return data as Data
    }

    private func makeCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        return ciContext.createCGImage(ciImage, from: ciImage.extent)
    }
}

extension ScreenCaptureEngine: SCStreamOutput {
    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              sampleBuffer.isValid,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let cgImage = makeCGImage(from: pixelBuffer) else {
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        guard let grid = FrameDiffGate.downsampleLuminanceGrid(from: cgImage) else { return }

        let decision: FrameDiffGate.Decision
        let mapping: CaptureMapping?
        let masked: Bool
        let quality: CGFloat
        lock.lock()
        decision = diffGate.evaluate(grid: grid, timestamp: now)
        mapping = activeMapping
        masked = isSelfMasked
        quality = jpegQuality
        lock.unlock()

        guard decision.shouldSend, let mapping else { return }
        do {
            let jpeg = try Self.encode(image: cgImage, mime: "image/jpeg", jpegQuality: quality)
            let frame = CapturedFrame(
                mapping: mapping,
                mime: "image/jpeg",
                data: jpeg,
                changeScore: decision.changeScore,
                selfMasked: masked,
                timestampMs: currentTimestampMs()
            )
            onFrame?(frame)
        } catch {
            onError?(error)
        }
    }
}

extension ScreenCaptureEngine: SCStreamDelegate {
    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        onError?(error)
    }
}
