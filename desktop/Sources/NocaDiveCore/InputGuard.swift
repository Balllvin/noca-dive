import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

public enum PermissionKind: String, Sendable {
    case screenRecording
    case accessibility
    case microphone

    public var systemSettingsURL: URL? {
        switch self {
        case .screenRecording:
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        case .accessibility:
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        case .microphone:
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        }
    }
}

public enum PermissionDiagnostics {
    public static func snapshot() -> PermissionSnapshot {
        let screen = CGPreflightScreenCaptureAccess()
        let access = AXIsProcessTrusted()
        let mic: String
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: mic = "authorized"
        case .denied: mic = "denied"
        case .restricted: mic = "restricted"
        case .notDetermined: mic = "not_determined"
        @unknown default: mic = "unknown"
        }
        return PermissionSnapshot(screenRecording: screen, accessibility: access, microphoneStatus: mic)
    }

    public static func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
    }

    public static func requestAccessibilityPrompt() {
        // Use string key directly to avoid Swift 6 global var concurrency warning on kAXTrustedCheckOptionPrompt.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    public static func requestMicrophone() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    @MainActor
    public static func openSystemSettings(for kind: PermissionKind) {
        guard let url = kind.systemSettingsURL else { return }
        NSWorkspace.shared.open(url)
    }
}

/// Physical input takeover monitor and global shortcut controller.
/// - Monitors >6 px physical mouse move or any physical keypress while executing,
///   ignoring synthetic events tagged with `kSyntheticEventUserData`.
/// - Global shortcuts: `Ctrl+Space` (toggle session), `Cmd+D` (voice/text switch),
///   and **double-Esc within 1 s** hard abort even when the HUD draft field is focused.
public final class InputGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var takeoverGuard = TakeoverGuard(thresholdPx: 6.0)
    private var doubleEsc = DoubleEscapeDetector(windowSeconds: 1.0)
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var localMonitor: Any?
    private var globalMonitor: Any?

    public var onTakeoverAbort: (@Sendable (TakeoverReason) -> Void)?
    public var onToggleSession: (@Sendable () -> Void)?
    public var onToggleVoiceText: (@Sendable () -> Void)?
    public var onEventTapStatusChanged: (@Sendable (Bool) -> Void)?

    public init(thresholdPx: Double = 6.0, doubleEscapeWindow: TimeInterval = 1.0) {
        self.takeoverGuard = TakeoverGuard(thresholdPx: thresholdPx)
        self.doubleEsc = DoubleEscapeDetector(windowSeconds: doubleEscapeWindow)
    }

    deinit {
        stop()
    }

    public func beginExecution(anchor: CGPoint) {
        lock.lock()
        takeoverGuard.beginExecution(anchor: anchor)
        lock.unlock()
    }

    public func updateSyntheticCursor(_ point: CGPoint) {
        lock.lock()
        takeoverGuard.updateSyntheticCursorPosition(point)
        lock.unlock()
    }

    public func endExecution() {
        lock.lock()
        takeoverGuard.endExecution()
        lock.unlock()
    }

    @MainActor
    public func start() {
        stop()
        let tapStarted = startEventTap()
        onEventTapStatusChanged?(tapStarted)

        // Always install local NSEvent monitor so double-Esc and Cmd+D work INSIDE
        // NOCA Dive's own HUD even while NSTextField holds first responder.
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self else { return event }
            if self.handleLocalKeyDown(event) {
                return nil
            }
            return event
        }

        // If the listen-only CGEventTap cannot start (e.g., before Accessibility grant),
        // fall back to NSEvent global monitor for Escape and shortcuts where macOS allows.
        if !tapStarted {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .keyDown]) { [weak self] event in
                self?.handleGlobalFallbackEvent(event)
            }
        }
    }

    public func stop() {
        lock.lock()
        let tap = eventTap
        let src = runLoopSource
        eventTap = nil
        runLoopSource = nil
        let local = localMonitor
        let global = globalMonitor
        localMonitor = nil
        globalMonitor = nil
        lock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        if let local {
            NSEvent.removeMonitor(local)
        }
        if let global {
            NSEvent.removeMonitor(global)
        }
    }

    private func startEventTap() -> Bool {
        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.rightMouseDragged.rawValue) |
            (1 << CGEventType.keyDown.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let guardObj = Unmanaged<InputGuard>.fromOpaque(userInfo).takeUnretainedValue()
                guardObj.handleTapEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        lock.lock()
        self.eventTap = tap
        self.runLoopSource = source
        lock.unlock()
        return true
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let tap = eventTap
            lock.unlock()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }

        let userData = event.getIntegerValueField(.eventSourceUserData)
        if userData == kSyntheticEventUserData {
            if type == .mouseMoved || type == .leftMouseDragged || type == .rightMouseDragged {
                lock.lock()
                takeoverGuard.updateSyntheticCursorPosition(event.location)
                lock.unlock()
            }
            return
        }

        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
            let decision: TakeoverDecision
            lock.lock()
            decision = takeoverGuard.evaluateMouseMove(location: event.location, userData: userData)
            lock.unlock()
            if case .abort(let reason) = decision {
                onTakeoverAbort?(reason)
            }

        case .keyDown:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let flags = event.flags

            if keyCode == 49 && flags.contains(.maskControl) && !isRepeat {
                onToggleSession?()
                return
            }
            if keyCode == 2 && flags.contains(.maskCommand) && !isRepeat {
                onToggleVoiceText?()
                return
            }
            if keyCode == 53 {
                let now = ProcessInfo.processInfo.systemUptime
                let fired: Bool
                lock.lock()
                fired = doubleEsc.registerEscape(at: now, isRepeat: isRepeat)
                if fired { takeoverGuard.endExecution() }
                lock.unlock()
                if fired {
                    onTakeoverAbort?(.doubleEscape)
                    return
                }
            }

            let decision: TakeoverDecision
            lock.lock()
            decision = takeoverGuard.evaluateKeyEvent(userData: userData, keyCode: keyCode, isDown: !isRepeat)
            lock.unlock()
            if case .abort(let reason) = decision {
                onTakeoverAbort?(reason)
            }

        default:
            break
        }
    }

    private func handleLocalKeyDown(_ event: NSEvent) -> Bool {
        let keyCode = event.keyCode
        let isRepeat = event.isARepeat
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if keyCode == 49 && flags == [.control] && !isRepeat {
            onToggleSession?()
            return true
        }
        if keyCode == 2 && flags == [.command] && !isRepeat {
            onToggleVoiceText?()
            return true
        }
        // Intercept double-Esc BEFORE NSTextField clears its draft or swallows Escape.
        if keyCode == 53 {
            let now = ProcessInfo.processInfo.systemUptime
            let fired: Bool
            lock.lock()
            fired = doubleEsc.registerEscape(at: now, isRepeat: isRepeat)
            if fired { takeoverGuard.endExecution() }
            lock.unlock()
            if fired {
                onTakeoverAbort?(.doubleEscape)
                return true
            }
            return false
        }
        return false
    }

    private func handleGlobalFallbackEvent(_ event: NSEvent) {
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
            let location = CGEvent(source: nil)?.location ?? .zero
            let decision: TakeoverDecision
            lock.lock()
            decision = takeoverGuard.evaluateMouseMove(location: location, userData: 0)
            lock.unlock()
            if case .abort(let reason) = decision {
                onTakeoverAbort?(reason)
            }
        case .keyDown:
            if event.keyCode == 53 {
                let now = ProcessInfo.processInfo.systemUptime
                let fired: Bool
                lock.lock()
                fired = doubleEsc.registerEscape(at: now, isRepeat: event.isARepeat)
                if fired { takeoverGuard.endExecution() }
                lock.unlock()
                if fired {
                    onTakeoverAbort?(.doubleEscape)
                    return
                }
            }
            let decision: TakeoverDecision
            lock.lock()
            decision = takeoverGuard.evaluateKeyEvent(userData: 0, keyCode: event.keyCode, isDown: !event.isARepeat)
            lock.unlock()
            if case .abort(let reason) = decision {
                onTakeoverAbort?(reason)
            }
        default:
            break
        }
    }
}
