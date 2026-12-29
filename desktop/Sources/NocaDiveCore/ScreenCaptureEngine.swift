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
    public var onShmFrameReady: (@Sendable (NdFrameMeta) -> Void)?
    public var onError: (@Sendable (Error) -> Void)?

    private var shmFrameRegion: ShmFrameRegion?
    private let dirtyTracker = DirtyRectTracker(pixelByteTolerance: 0)
    private var lastShmSentAt: TimeInterval = 0
    private let shmMinIntervalSeconds: TimeInterval
    private let shmHeartbeatSeconds: TimeInterval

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
        self.shmMinIntervalSeconds = 1.0 / max(0.5, min(10.0, maxChangedFps))
        self.shmHeartbeatSeconds = max(0.5, idleHeartbeatSeconds)
        self.jpegQuality = jpegQuality
        self.maxLongEdge = maxLongEdge
        super.init()
    }

    public func setShmFrameRegion(_ region: ShmFrameRegion?) {
        lock.withLock {
            shmFrameRegion = region
            dirtyTracker.reset()
            lastShmSentAt = 0
        }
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

    /// Captures a localized unscaled Retina BGRA8 crop straight into SHM (zero PNG, zero base64).
    public func inspectRawToShm(
        inspectId: UInt64,
        sourceFrameSeq: UInt64,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        displayId: CGDirectDisplayID? = nil,
        shm: ShmFrameRegion
    ) async throws -> NdInspectMeta {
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
        guard let cfData = image.dataProvider?.data,
              let ptr = CFDataGetBytePtr(cfData) else {
            throw ScreenCaptureError.encodeFailed("raw_bgra8")
        }
        let byteLen = CFDataGetLength(cfData)
        let meta = NdInspectMeta(
            inspectId: inspectId,
            sourceFrameSeq: sourceFrameSeq,
            displayId: mapping.displayId,
            pixelFormat: .bgra8,
            cropOriginXPx: UInt32(max(0, x.rounded())),
            cropOriginYPx: UInt32(max(0, y.rounded())),
            cropSourceWPx: UInt32(max(1, width.rounded())),
            cropSourceHPx: UInt32(max(1, height.rounded())),
            cropImageWPx: UInt32(image.width),
            cropImageHPx: UInt32(image.height),
            captureWPx: UInt32(mapping.captureWidthPx),
            captureHPx: UInt32(mapping.captureHeightPx),
            strideBytes: UInt32(image.bytesPerRow),
            dataLen: UInt32(byteLen),
            ok: 1
        )
        return try shm.publishInspect(pixels: ptr, byteCount: byteLen, meta: meta)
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
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let (shm, mapping, masked, quality) = lock.withLock {
            (shmFrameRegion, activeMapping, isSelfMasked, jpegQuality)
        }

        // Fast zero-copy path: CVPixelBuffer -> exact dirty-rect -> POSIX SHM (zero JPEG/PNG/base64).
        if let shm, let mapping, onShmFrameReady != nil {
            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let byteCount = stride * height

            let shouldPublish: (Bool, DirtyRect, Bool) = lock.withLock {
                let dirty = dirtyTracker.diffAndUpdate(
                    src: base.assumingMemoryBound(to: UInt8.self),
                    width: width,
                    height: height,
                    bytesPerRow: stride
                )
                let elapsed = now - lastShmSentAt
                let isInitial = lastShmSentAt == 0
                if isInitial {
                    lastShmSentAt = now
                    return (true, dirty, true)
                }
                if !dirty.isEmpty && elapsed >= shmMinIntervalSeconds {
                    lastShmSentAt = now
                    return (true, dirty, dirty.width == width && dirty.height == height)
                }
                if elapsed >= shmHeartbeatSeconds {
                    lastShmSentAt = now
                    return (true, DirtyRect(x: 0, y: 0, width: 0, height: 0, changeScore: 0), false)
                }
                return (false, dirty, false)
            }
            guard shouldPublish.0 else { return }
            do {
                let meta = try shm.publishFrame(
                    pixels: base,
                    byteCount: byteCount,
                    displayId: mapping.displayId,
                    widthPx: width,
                    heightPx: height,
                    strideBytes: stride,
                    pixelFormat: .bgra8,
                    dirty: shouldPublish.1,
                    mapping: mapping,
                    isFullFrame: shouldPublish.2
                )
                onShmFrameReady?(meta)
            } catch {
                onError?(error)
            }
            return
        }

        // Compatibility JPEG/NDJSON path when SHM fast IPC is not attached.
        guard let cgImage = makeCGImage(from: pixelBuffer),
              let grid = FrameDiffGate.downsampleLuminanceGrid(from: cgImage) else {
            return
        }

        let decision = lock.withLock {
            diffGate.evaluate(grid: grid, timestamp: now)
        }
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
