import AppKit
import CoreGraphics
import Foundation

/// Click-through transparent always-on-top desktop overlay rendering Skydive-style
/// `ink` primitives (`ellipse`, `rect`, `arrow`, `label`, `path`, `pill`, `pulse`)
/// and a subtle status-colored screen border glow. Excluded from ScreenCaptureKit
/// captures via `sharingType = .none` and explicit window-ID self-masking.
@MainActor
public final class OverlayWindow {
    public let window: NSWindow
    private let canvas: OverlayCanvasView
    private var ttlTimer: Timer?
    private var pulseTimer: Timer?
    private var activeMapping: CaptureMapping

    public init(mapping: CaptureMapping) {
        self.activeMapping = mapping
        let nsFrame = Self.appKitFrame(for: mapping.displayLogicalBounds)

        let win = NSWindow(
            contentRect: nsFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.backgroundColor = .clear
        win.isOpaque = false
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.sharingType = .none
        win.level = .screenSaver
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        win.isReleasedWhenClosed = false
        win.hidesOnDeactivate = false

        let view = OverlayCanvasView(frame: NSRect(origin: .zero, size: nsFrame.size), mapping: mapping)
        view.autoresizingMask = [.width, .height]
        win.contentView = view

        self.window = win
        self.canvas = view
    }

    public var windowNumber: Int { window.windowNumber }
    public var activePrimitiveCount: Int { canvas.items.count }

    public func show() { window.orderFrontRegardless() }

    public func hide() {
        stopTimers()
        window.orderOut(nil)
    }

    public func updateMapping(_ mapping: CaptureMapping) {
        activeMapping = mapping
        let nsFrame = Self.appKitFrame(for: mapping.displayLogicalBounds)
        window.setFrame(nsFrame, display: true)
        canvas.mapping = mapping
        canvas.needsDisplay = true
    }

    public func setState(status: DiveStatus, mode: DiveMode, taskBanner: String? = nil) {
        canvas.status = status
        canvas.mode = mode
        canvas.taskBanner = taskBanner
        canvas.needsDisplay = true
    }

    public func applyInk(_ payload: InkPayload) {
        let now = ProcessInfo.processInfo.systemUptime
        let mapping = payload.resolvedMapping(fallback: activeMapping)
        canvas.mapping = mapping
        if payload.replace == true {
            canvas.items.removeAll()
        }
        let batchTtl = payload.ttlMs
        for prim in payload.primitives where prim.isValid {
            let effectiveTtl = prim.ttlMs ?? batchTtl
            let expiry = effectiveTtl.map { now + Double(max(100, $0)) / 1000.0 }
            let item = TimedInkItem(primitive: prim, mapping: mapping, createdAt: now, expiresAt: expiry)
            if let id = prim.id, let idx = canvas.items.firstIndex(where: { $0.primitive.id == id }) {
                canvas.items[idx] = item
            } else {
                canvas.items.append(item)
            }
        }
        canvas.needsDisplay = true
        syncTimers()
    }

    public func showAgentToast(_ payload: AgentTextPayload) {
        let pill = InkPrimitive(
            id: "agent_toast",
            kind: .pill,
            x: Double(activeMapping.captureWidthPx) * 0.5 - 160,
            y: 44,
            text: payload.text,
            fgColor: payload.fgColor ?? "#FFFFFF",
            bgColor: payload.bgColor ?? "#111827E6",
            stroke: payload.role == "warning" ? "#F59E0B" : (payload.role == "error" ? "#EF4444" : "#38BDF8"),
            ttlMs: payload.ttlMs ?? 8000
        )
        applyInk(InkPayload(replace: false, primitives: [pill]))
    }

    public func clearAnnotations() {
        canvas.items.removeAll()
        canvas.needsDisplay = true
        syncTimers()
    }

    public func renderSnapshot(to url: URL) throws {
        canvas.layoutSubtreeIfNeeded()
        let size = canvas.bounds.size
        guard size.width > 0, size.height > 0,
              let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int(size.width.rounded()),
                pixelsHigh: Int(size.height.rounded()),
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
              ),
              let rawCtx = NSGraphicsContext(bitmapImageRep: rep) else {
            return
        }
        let flippedCtx = NSGraphicsContext(cgContext: rawCtx.cgContext, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = flippedCtx
        let cg = flippedCtx.cgContext
        cg.saveGState()
        // Flip Quartz bitmap coordinates to match AppKit isFlipped=true top-left overlay space.
        cg.translateBy(x: 0, y: size.height)
        cg.scaleBy(x: 1, y: -1)
        cg.setFillColor(NSColor(calibratedRed: 0.06, green: 0.07, blue: 0.09, alpha: 1.0).cgColor)
        cg.fill(CGRect(origin: .zero, size: size))
        cg.setStrokeColor(NSColor(calibratedWhite: 0.16, alpha: 0.45).cgColor)
        cg.setLineWidth(1.0)
        var gx: CGFloat = 0
        while gx < size.width {
            cg.move(to: CGPoint(x: gx, y: 0))
            cg.addLine(to: CGPoint(x: gx, y: size.height))
            gx += 120
        }
        var gy: CGFloat = 0
        while gy < size.height {
            cg.move(to: CGPoint(x: 0, y: gy))
            cg.addLine(to: CGPoint(x: size.width, y: gy))
            gy += 120
        }
        cg.strokePath()
        canvas.drawContents(in: cg, clearBackground: false)
        cg.restoreGState()
        flippedCtx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        if let png = rep.representation(using: .png, properties: [:]) {
            try png.write(to: url, options: .atomic)
        }
    }

    private func syncTimers() {
        let needsExpiry = canvas.items.contains { $0.expiresAt != nil }
        if needsExpiry && ttlTimer == nil {
            ttlTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.pruneExpired() }
            }
        } else if !needsExpiry {
            ttlTimer?.invalidate()
            ttlTimer = nil
        }

        let needsPulse = canvas.items.contains { $0.primitive.kind == .pulse }
        if needsPulse && pulseTimer == nil {
            pulseTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.canvas.needsDisplay = true }
            }
        } else if !needsPulse {
            pulseTimer?.invalidate()
            pulseTimer = nil
        }
    }

    private func pruneExpired() {
        let now = ProcessInfo.processInfo.systemUptime
        let before = canvas.items.count
        canvas.items.removeAll { item in
            if let exp = item.expiresAt { return now >= exp }
            return false
        }
        if canvas.items.count != before {
            canvas.needsDisplay = true
            syncTimers()
        }
    }

    private func stopTimers() {
        ttlTimer?.invalidate()
        ttlTimer = nil
        pulseTimer?.invalidate()
        pulseTimer = nil
    }

    private static func appKitFrame(for quartzBounds: CGRect) -> NSRect {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let appKitY = mainHeight - (quartzBounds.minY + quartzBounds.height)
        return NSRect(x: quartzBounds.minX, y: appKitY, width: quartzBounds.width, height: quartzBounds.height)
    }
}

private struct TimedInkItem {
    let primitive: InkPrimitive
    let mapping: CaptureMapping
    let createdAt: TimeInterval
    let expiresAt: TimeInterval?
}

@MainActor
private final class OverlayCanvasView: NSView {
    var mapping: CaptureMapping
    var status: DiveStatus = .idle
    var mode: DiveMode = .guide
    var taskBanner: String?
    fileprivate var items: [TimedInkItem] = []

    override var isFlipped: Bool { true }

    init(frame: NSRect, mapping: CaptureMapping) {
        self.mapping = mapping
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        drawContents(in: ctx, clearBackground: true)
    }

    func drawContents(in ctx: CGContext, clearBackground: Bool) {
        if clearBackground {
            ctx.clear(bounds)
        }
        drawBorderGlow(in: ctx)
        drawTaskBannerIfNeeded()
        let now = ProcessInfo.processInfo.systemUptime
        for item in items {
            draw(item: item, now: now, in: ctx)
        }
    }

    private func drawBorderGlow(in ctx: CGContext) {
        guard status != .idle else { return }
        let color = borderColor(for: status, mode: mode)
        let rect = bounds.insetBy(dx: 1.5, dy: 1.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12)
        ctx.saveGState()
        ctx.setStrokeColor(color.withAlphaComponent(0.22).cgColor)
        ctx.setLineWidth(7.0)
        path.stroke()
        ctx.setStrokeColor(color.withAlphaComponent(0.76).cgColor)
        ctx.setLineWidth(2.0)
        path.stroke()
        ctx.restoreGState()
    }

    private func borderColor(for status: DiveStatus, mode: DiveMode) -> NSColor {
        switch status {
        case .idle: .clear
        case .listening: NSColor(calibratedRed: 0.38, green: 0.65, blue: 0.98, alpha: 1.0)
        case .thinking: NSColor(calibratedRed: 0.48, green: 0.54, blue: 0.96, alpha: 1.0)
        case .acting: mode == .guide ? NSColor(calibratedRed: 0.13, green: 0.72, blue: 0.81, alpha: 1.0) : NSColor(calibratedRed: 0.23, green: 0.51, blue: 0.96, alpha: 1.0)
        case .speaking: NSColor(calibratedRed: 0.13, green: 0.79, blue: 0.59, alpha: 1.0)
        case .confirming: NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 1.0)
        case .paused: NSColor(calibratedRed: 0.92, green: 0.70, blue: 0.03, alpha: 1.0)
        case .blocked, .error: NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.27, alpha: 1.0)
        }
    }

    private func drawTaskBannerIfNeeded() {
        guard let text = taskBanner, !text.isEmpty else { return }
        let border = borderColor(for: status, mode: mode)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: NSColor(calibratedWhite: 0.96, alpha: 1.0)
        ]
        let attr = NSAttributedString(string: text, attributes: attrs)
        let textSize = attr.size()
        let padX: CGFloat = 14
        let padY: CGFloat = 6
        let w = min(bounds.width - 32, textSize.width + padX * 2)
        let h = textSize.height + padY * 2
        let x = (bounds.width - w) * 0.5
        let rect = CGRect(x: x, y: 18, width: w, height: h)
        let pill = NSBezierPath(roundedRect: rect, xRadius: h * 0.5, yRadius: h * 0.5)
        NSColor(calibratedRed: 0.07, green: 0.08, blue: 0.09, alpha: 0.90).setFill()
        pill.fill()
        border.withAlphaComponent(0.55).setStroke()
        pill.lineWidth = 1.0
        pill.stroke()
        attr.draw(at: NSPoint(x: rect.minX + padX, y: rect.minY + padY))
    }

    private func draw(item: TimedInkItem, now: TimeInterval, in ctx: CGContext) {
        let p = item.primitive
        let map = item.mapping
        let defaultAccent = mode == .guide ? NSColor.systemCyan : NSColor.systemGreen
        let strokeColor = parseHexColor(p.stroke) ?? defaultAccent
        let fillHex = (p.fill?.isEmpty == false) ? p.fill : p.bgColor
        let lineWidth = CGFloat(max(1.0, p.lineWidth ?? 2.5))

        ctx.saveGState()
        defer { ctx.restoreGState() }

        switch p.kind {
        case .ellipse:
            guard let x = p.x, let y = p.y else { return }
            let rect: CGRect
            if let rx = p.rx, let ry = p.ry, rx > 0, ry > 0,
               let r = try? map.toOverlayLocalRect(x: x - rx, y: y - ry, width: rx * 2, height: ry * 2) {
                rect = r
            } else if let w = p.width, let h = p.height,
                      let r = try? map.toOverlayLocalRect(x: x, y: y, width: w, height: h) {
                rect = r
            } else {
                return
            }
            if let fill = parseHexColor(fillHex) {
                ctx.setFillColor(fill.cgColor)
                ctx.fillEllipse(in: rect)
            }
            ctx.setStrokeColor(strokeColor.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.strokeEllipse(in: rect)
            if let label = p.text, !label.isEmpty {
                drawPill(text: label, at: CGPoint(x: rect.minX, y: max(8, rect.minY - 30)), fgHex: p.fgColor, bgHex: p.bgColor ?? "#111827E6", border: strokeColor)
            }

        case .rect:
            guard let x = p.x, let y = p.y, let w = p.width, let h = p.height,
                  let rect = try? map.toOverlayLocalRect(x: x, y: y, width: w, height: h) else { return }
            let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
            if let fill = parseHexColor(fillHex) {
                fill.setFill()
                path.fill()
            }
            strokeColor.setStroke()
            path.lineWidth = lineWidth
            path.stroke()
            if let label = p.text, !label.isEmpty {
                drawPill(text: label, at: CGPoint(x: rect.minX, y: max(8, rect.minY - 30)), fgHex: p.fgColor, bgHex: p.bgColor ?? "#111827E6", border: strokeColor)
            }

        case .arrow:
            guard let x = p.x, let y = p.y, let tx = p.toX, let ty = p.toY,
                  let start = try? map.toOverlayLocalPoint(captureX: x, captureY: y),
                  let end = try? map.toOverlayLocalPoint(captureX: tx, captureY: ty) else { return }
            ctx.setStrokeColor(strokeColor.cgColor)
            ctx.setFillColor(strokeColor.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.setLineCap(.round)
            ctx.move(to: start)
            ctx.addLine(to: end)
            ctx.strokePath()

            let angle = atan2(end.y - start.y, end.x - start.x)
            let headLen: CGFloat = max(12.0, lineWidth * 4.4)
            let left = CGPoint(x: end.x - headLen * cos(angle - .pi / 6), y: end.y - headLen * sin(angle - .pi / 6))
            let right = CGPoint(x: end.x - headLen * cos(angle + .pi / 6), y: end.y - headLen * sin(angle + .pi / 6))
            ctx.move(to: end)
            ctx.addLine(to: left)
            ctx.addLine(to: right)
            ctx.closePath()
            ctx.fillPath()
            if let label = p.text, !label.isEmpty {
                let offsetX: CGFloat = end.x >= start.x ? -44 : 10
                let offsetY: CGFloat = end.y <= start.y ? 8 : -32
                drawPill(text: label, at: CGPoint(x: start.x + offsetX, y: max(8, start.y + offsetY)), fgHex: p.fgColor, bgHex: p.bgColor ?? "#111827E6", border: strokeColor)
            }

        case .path:
            guard let pts = p.points, pts.count >= 2 else { return }
            ctx.setStrokeColor(strokeColor.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            var started = false
            for pair in pts where pair.count >= 2 {
                guard let local = try? map.toOverlayLocalPoint(captureX: pair[0], captureY: pair[1]) else { continue }
                if !started {
                    ctx.move(to: local)
                    started = true
                } else {
                    ctx.addLine(to: local)
                }
            }
            if started { ctx.strokePath() }

        case .label, .pill:
            guard let x = p.x, let y = p.y, let text = p.text, !text.isEmpty,
                  let pt = try? map.toOverlayLocalPoint(captureX: x, captureY: y) else { return }
            drawPill(text: text, at: pt, fgHex: p.fgColor, bgHex: p.bgColor ?? "#111827E8", border: strokeColor)

        case .pulse:
            guard let x = p.x, let y = p.y,
                  let pt = try? map.toOverlayLocalPoint(captureX: x, captureY: y) else { return }
            let baseRadius = CGFloat(max(8.0, p.radius ?? 24.0))
            let phase = CGFloat((now - item.createdAt).truncatingRemainder(dividingBy: 1.0))
            let displayPhase = phase < 0.05 ? 0.35 : phase
            let outerR = baseRadius * (0.7 + 0.85 * displayPhase)
            let outerRect = CGRect(x: pt.x - outerR, y: pt.y - outerR, width: outerR * 2, height: outerR * 2)
            ctx.setStrokeColor(strokeColor.withAlphaComponent(1.0 - displayPhase * 0.7).cgColor)
            ctx.setLineWidth(2.5)
            ctx.strokeEllipse(in: outerRect)
            ctx.setFillColor(strokeColor.withAlphaComponent(0.9).cgColor)
            ctx.fillEllipse(in: CGRect(x: pt.x - 5, y: pt.y - 5, width: 10, height: 10))
        }
    }

    private func drawPill(text: String, at origin: CGPoint, fgHex: String?, bgHex: String, border: NSColor) {
        let fg = parseHexColor(fgHex) ?? .white
        let bg = parseHexColor(bgHex) ?? NSColor(calibratedWhite: 0.08, alpha: 0.92)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: fg
        ]
        let attr = NSAttributedString(string: text, attributes: attrs)
        let textSize = attr.size()
        let padX: CGFloat = 10
        let padY: CGFloat = 5
        let boxWidth = min(bounds.width - 16, textSize.width + padX * 2)
        let boxHeight = textSize.height + padY * 2
        let clampedX = min(max(8, origin.x), max(8, bounds.width - boxWidth - 8))
        let clampedY = min(max(8, origin.y), max(8, bounds.height - boxHeight - 8))
        let rect = CGRect(x: clampedX, y: clampedY, width: boxWidth, height: boxHeight)
        let pill = NSBezierPath(roundedRect: rect, xRadius: boxHeight / 2, yRadius: boxHeight / 2)

        bg.setFill()
        pill.fill()
        border.withAlphaComponent(0.7).setStroke()
        pill.lineWidth = 1.0
        pill.stroke()
        attr.draw(at: NSPoint(x: rect.minX + padX, y: rect.minY + padY))
    }
}

public func parseHexColor(_ raw: String?) -> NSColor? {
    guard var hex = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !hex.isEmpty else {
        return nil
    }
    if hex.hasPrefix("#") { hex.removeFirst() }
    var value: UInt64 = 0
    guard Scanner(string: hex).scanHexInt64(&value) else { return nil }
    switch hex.count {
    case 6:
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        return NSColor(calibratedRed: r, green: g, blue: b, alpha: 1.0)
    case 8:
        let r = CGFloat((value >> 24) & 0xFF) / 255.0
        let g = CGFloat((value >> 16) & 0xFF) / 255.0
        let b = CGFloat((value >> 8) & 0xFF) / 255.0
        let a = CGFloat(value & 0xFF) / 255.0
        return NSColor(calibratedRed: r, green: g, blue: b, alpha: a)
    default:
        return nil
    }
}
