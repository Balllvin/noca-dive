import ApplicationServices
import CoreGraphics
import Foundation

public struct DryRunActionRecord: Sendable, Equatable {
    public let kind: CommandKind
    public let detail: String
    public let globalPoint: CGPoint?
}

/// Thread-safe execution epoch token used to abort in-flight pointer interpolation
/// and discard queued commands instantaneously when a human takes over.
public final class ExecutionCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var abortReason: String?

    public init() {}

    public func currentEpoch() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return epoch
    }

    public func cancelAll(reason: String) {
        lock.lock()
        epoch &+= 1
        abortReason = reason
        lock.unlock()
    }

    public func resetReason() {
        lock.lock()
        abortReason = nil
        lock.unlock()
    }

    public func isCancelled(since startEpoch: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return epoch != startEpoch
    }

    public func lastAbortReason() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return abortReason
    }
}

/// Executes validated `ComputerCommand` batches via tagged macOS `CGEvent` synthesis.
/// Strictly enforces Guide Mode read-only rejection (`guide_mode_readonly`) and supports
/// deterministic `dryRun` mode (logs planned actions without posting any `CGEvent`).
public final class ActionExecutor: @unchecked Sendable {
    public typealias InspectHandler = @Sendable (ComputerCommand, CaptureMapping) async -> Result<Void, Error>

    private let lock = NSLock()
    private let cancellation = ExecutionCancellationToken()
    private let eventSource: CGEventSource?
    private var dryRunLogStorage: [DryRunActionRecord] = []
    private var virtualCursor: CGPoint = CGPoint(x: 400, y: 400)

    public var onSyntheticCursorMove: (@Sendable (CGPoint) -> Void)?
    public var onExecutionStateChanged: (@Sendable (Bool, CGPoint) -> Void)?
    public var inspectHandler: InspectHandler?

    public init() {
        let src = CGEventSource(stateID: .hidSystemState)
        src?.userData = kSyntheticEventUserData
        self.eventSource = src
    }

    public var dryRunLog: [DryRunActionRecord] {
        lock.lock()
        defer { lock.unlock() }
        return dryRunLogStorage
    }

    public func clearDryRunLog() {
        lock.lock()
        dryRunLogStorage.removeAll()
        lock.unlock()
    }

    public func abortInFlight(reason: String) -> UInt64 {
        cancellation.cancelAll(reason: reason)
        return cancellation.currentEpoch()
    }

    public func executeBatch(
        _ batch: CommandBatchPayload,
        mode: DiveMode,
        speed: ActionSpeed,
        dryRun: Bool,
        mapping: CaptureMapping
    ) async -> CommandResultsPayload {
        cancellation.resetReason()
        let startEpoch = cancellation.currentEpoch()
        let effectiveMapping = batch.resolvedMapping(fallback: mapping)
        let coordSpace = batch.coordinateScale ?? "pixels"
        let startCursor = currentMouseLocation(dryRun: dryRun)
        var results: [CommandResultItem] = []
        results.reserveCapacity(batch.commands.count)

        let hasActuating = batch.commands.contains { cmd in
            if case .allow = ActionPolicyGate.validate(command: cmd, mode: mode) {
                return cmd.kind != .inspect
            }
            return false
        }
        if hasActuating {
            onExecutionStateChanged?(true, startCursor)
        }
        defer {
            if hasActuating {
                onExecutionStateChanged?(false, currentMouseLocation(dryRun: dryRun))
            }
        }

        var aborted = false
        var abortReason = ""

        for (index, cmd) in batch.commands.enumerated() {
            let cmdId = cmd.cmdId ?? "cmd_\(index + 1)"
            if cancellation.isCancelled(since: startEpoch) {
                aborted = true
                abortReason = cancellation.lastAbortReason() ?? "user_takeover"
                results.append(CommandResultItem(
                    cmdId: cmdId,
                    ok: false,
                    dryRun: dryRun,
                    error: "aborted:\(abortReason)",
                    durationMs: 0
                ))
                continue
            }

            let t0 = DispatchTime.now().uptimeNanoseconds
            if case .reject(let reason) = ActionPolicyGate.validate(command: cmd, mode: mode) {
                results.append(CommandResultItem(
                    cmdId: cmdId,
                    ok: false,
                    dryRun: dryRun,
                    error: reason,
                    durationMs: elapsedMs(since: t0)
                ))
                continue
            }

            do {
                let mappedPoint = try await executeSingle(
                    cmd,
                    coordSpace: coordSpace,
                    speed: speed,
                    dryRun: dryRun,
                    mapping: effectiveMapping,
                    startEpoch: startEpoch
                )
                if cancellation.isCancelled(since: startEpoch) {
                    aborted = true
                    abortReason = cancellation.lastAbortReason() ?? "user_takeover"
                    results.append(CommandResultItem(
                        cmdId: cmdId,
                        ok: false,
                        dryRun: dryRun,
                        error: "aborted:\(abortReason)",
                        durationMs: elapsedMs(since: t0),
                        mappedXPt: mappedPoint.map { Double($0.x) },
                        mappedYPt: mappedPoint.map { Double($0.y) }
                    ))
                } else {
                    results.append(CommandResultItem(
                        cmdId: cmdId,
                        ok: true,
                        dryRun: dryRun,
                        error: "",
                        durationMs: elapsedMs(since: t0),
                        mappedXPt: mappedPoint.map { Double($0.x) },
                        mappedYPt: mappedPoint.map { Double($0.y) }
                    ))
                }
            } catch {
                results.append(CommandResultItem(
                    cmdId: cmdId,
                    ok: false,
                    dryRun: dryRun,
                    error: String(describing: error),
                    durationMs: elapsedMs(since: t0)
                ))
            }
        }

        return CommandResultsPayload(
            batchId: batch.batchId,
            aborted: aborted,
            abortReason: abortReason,
            results: results
        )
    }

    private func executeSingle(
        _ cmd: ComputerCommand,
        coordSpace: String,
        speed: ActionSpeed,
        dryRun: Bool,
        mapping: CaptureMapping,
        startEpoch: UInt64
    ) async throws -> CGPoint? {
        switch cmd.kind {
        case .move:
            let pt = try requirePoint(cmd, coordSpace: coordSpace, mapping: mapping)
            try await movePointer(to: pt, speed: speed, dryRun: dryRun, startEpoch: startEpoch, dragging: false)
            return pt

        case .click:
            let pt = try requirePoint(cmd, coordSpace: coordSpace, mapping: mapping)
            let button = parseMouseButton(cmd.button)
            let clicks = Int64(min(max(cmd.clicks ?? 1, 1), 3))
            try await movePointer(to: pt, speed: speed, dryRun: dryRun, startEpoch: startEpoch, dragging: false)
            if cancellation.isCancelled(since: startEpoch) { return pt }
            recordOrPostClick(at: pt, button: button, clickCount: clicks, dryRun: dryRun)
            return pt

        case .mouseDown:
            let pt = try requirePoint(cmd, coordSpace: coordSpace, mapping: mapping)
            let button = parseMouseButton(cmd.button)
            if dryRun {
                appendDryRun(kind: .mouseDown, detail: "down@(\(Int(pt.x)),\(Int(pt.y)))", point: pt)
            } else {
                let type: CGEventType = button == .right ? .rightMouseDown : (button == .center ? .otherMouseDown : .leftMouseDown)
                postMouseEvent(type: type, at: pt, button: button)
            }
            return pt

        case .mouseUp:
            let pt = try requirePoint(cmd, coordSpace: coordSpace, mapping: mapping)
            let button = parseMouseButton(cmd.button)
            if dryRun {
                appendDryRun(kind: .mouseUp, detail: "up@(\(Int(pt.x)),\(Int(pt.y)))", point: pt)
            } else {
                let type: CGEventType = button == .right ? .rightMouseUp : (button == .center ? .otherMouseUp : .leftMouseUp)
                postMouseEvent(type: type, at: pt, button: button)
            }
            return pt

        case .drag:
            let from = try requirePoint(cmd, coordSpace: coordSpace, mapping: mapping)
            guard let toX = cmd.toX, let toY = cmd.toY else {
                throw ExecutorError.missingField("to_x/to_y")
            }
            let button = parseMouseButton(cmd.button)
            let to = try mapping.toGlobalLogicalPoint(captureX: toX, captureY: toY, coordinateSpace: coordSpace)
            try await movePointer(to: from, speed: speed, dryRun: dryRun, startEpoch: startEpoch, dragging: false)
            if cancellation.isCancelled(since: startEpoch) { return from }
            let downType: CGEventType = button == .right ? .rightMouseDown : .leftMouseDown
            let upType: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp
            if dryRun {
                appendDryRun(kind: .drag, detail: "down(\(Int(from.x)),\(Int(from.y)))", point: from)
            } else {
                postMouseEvent(type: downType, at: from, button: button)
            }
            if let customPath = cmd.path, !customPath.isEmpty {
                for rawPt in customPath where rawPt.count >= 2 {
                    if cancellation.isCancelled(since: startEpoch) { break }
                    let wp = try mapping.toGlobalLogicalPoint(captureX: rawPt[0], captureY: rawPt[1], coordinateSpace: coordSpace)
                    try await movePointer(to: wp, speed: .fast, dryRun: dryRun, startEpoch: startEpoch, dragging: true)
                }
            }
            try await movePointer(to: to, speed: speed, dryRun: dryRun, startEpoch: startEpoch, dragging: true)
            if dryRun {
                appendDryRun(kind: .drag, detail: "up(\(Int(to.x)),\(Int(to.y)))", point: to)
            } else {
                postMouseEvent(type: upType, at: to, button: button)
            }
            return to

        case .scroll:
            let (dx, dy) = resolveScrollDelta(cmd)
            var anchor: CGPoint?
            if let ptX = cmd.x, let ptY = cmd.y {
                anchor = try mapping.toGlobalLogicalPoint(captureX: ptX, captureY: ptY, coordinateSpace: coordSpace)
            }
            if dryRun {
                appendDryRun(kind: .scroll, detail: "dx=\(dx) dy=\(dy)", point: anchor)
            } else {
                if let pt = anchor {
                    try await movePointer(to: pt, speed: speed, dryRun: false, startEpoch: startEpoch, dragging: false)
                }
                guard let ev = CGEvent(
                    scrollWheelEvent2Source: eventSource,
                    units: .pixel,
                    wheelCount: 2,
                    wheel1: dy,
                    wheel2: dx,
                    wheel3: 0
                ) else {
                    throw ExecutorError.eventCreationFailed("scroll")
                }
                ev.setIntegerValueField(.eventSourceUserData, value: kSyntheticEventUserData)
                ev.post(tap: .cghidEventTap)
            }
            return anchor

        case .type:
            guard let text = cmd.text else { throw ExecutorError.missingField("text") }
            if dryRun {
                appendDryRun(kind: .type, detail: "chars=\(text.count)", point: nil)
            } else {
                try await typeUnicode(text, speed: speed, startEpoch: startEpoch)
            }
            return nil

        case .key:
            guard let keyName = cmd.key else { throw ExecutorError.missingField("key") }
            let keyCode = try KeyCodeMap.code(for: keyName)
            if dryRun {
                appendDryRun(kind: .key, detail: keyName, point: nil)
            } else {
                postKey(keyCode: keyCode, flags: [], keyDown: true)
                usleep(speed.keyDelayMicroseconds)
                postKey(keyCode: keyCode, flags: [], keyDown: false)
            }
            return nil

        case .hotkey:
            let keys = cmd.keys ?? []
            guard !keys.isEmpty else { throw ExecutorError.missingField("keys") }
            let (flags, primaryKey) = try KeyCodeMap.parseHotkey(keys)
            if dryRun {
                appendDryRun(kind: .hotkey, detail: keys.joined(separator: "+"), point: nil)
            } else {
                postKey(keyCode: primaryKey, flags: flags, keyDown: true)
                usleep(speed.keyDelayMicroseconds)
                postKey(keyCode: primaryKey, flags: flags, keyDown: false)
            }
            return nil

        case .wait:
            let ms = min(max(cmd.ms ?? 150, 0), 10_000)
            if dryRun {
                appendDryRun(kind: .wait, detail: "\(ms)ms", point: nil)
            } else {
                let sliceMs = 25
                var remaining = ms
                while remaining > 0 && !cancellation.isCancelled(since: startEpoch) {
                    let step = min(sliceMs, remaining)
                    try await Task.sleep(nanoseconds: UInt64(step) * 1_000_000)
                    remaining -= step
                }
            }
            return nil

        case .inspect:
            if let handler = inspectHandler {
                let result = await handler(cmd, mapping)
                if case .failure(let error) = result {
                    throw error
                }
            } else if dryRun {
                appendDryRun(kind: .inspect, detail: "inspect(\(cmd.x ?? 0),\(cmd.y ?? 0),\(cmd.width ?? 0),\(cmd.height ?? 0))", point: nil)
            }
            return nil
        }
    }

    private func resolveScrollDelta(_ cmd: ComputerCommand) -> (Int32, Int32) {
        if cmd.deltaX != nil || cmd.deltaY != nil {
            return (Int32((cmd.deltaX ?? 0).rounded()), Int32((cmd.deltaY ?? 0).rounded()))
        }
        let mag = cmd.amount ?? FastCommandRouter.defaultScrollDelta
        switch cmd.direction?.lowercased() {
        case "up": return (0, Int32(mag.rounded()))
        case "down": return (0, Int32((-mag).rounded()))
        case "left": return (Int32(mag.rounded()), 0)
        case "right": return (Int32((-mag).rounded()), 0)
        default: return (0, Int32((-mag).rounded()))
        }
    }

    private func requirePoint(_ cmd: ComputerCommand, coordSpace: String, mapping: CaptureMapping) throws -> CGPoint {
        guard let x = cmd.x, let y = cmd.y else {
            throw ExecutorError.missingField("x/y")
        }
        return try mapping.toGlobalLogicalPoint(captureX: x, captureY: y, coordinateSpace: coordSpace)
    }

    private func movePointer(
        to target: CGPoint,
        speed: ActionSpeed,
        dryRun: Bool,
        startEpoch: UInt64,
        dragging: Bool
    ) async throws {
        let start = currentMouseLocation(dryRun: dryRun)
        let path = PointerPathInterpolator.points(from: start, to: target, steps: speed.interpolationSteps)
        if dryRun {
            lock.withLock {
                virtualCursor = target
            }
            onSyntheticCursorMove?(target)
            appendDryRun(kind: dragging ? .drag : .move, detail: "move(\(Int(target.x)),\(Int(target.y)))", point: target)
            return
        }

        let perStepNs = UInt64((speed.moveDurationSeconds / Double(path.count)) * 1_000_000_000.0)
        let eventType: CGEventType = dragging ? .leftMouseDragged : .mouseMoved
        for point in path {
            if cancellation.isCancelled(since: startEpoch) { return }
            onSyntheticCursorMove?(point)
            postMouseEvent(type: eventType, at: point, button: .left)
            if perStepNs > 0 {
                try await Task.sleep(nanoseconds: perStepNs)
            }
        }
    }

    private func recordOrPostClick(at point: CGPoint, button: CGMouseButton, clickCount: Int64, dryRun: Bool) {
        if dryRun {
            appendDryRun(kind: .click, detail: "\(button == .right ? "right" : (button == .center ? "middle" : "left"))x\(clickCount)@(\(Int(point.x)),\(Int(point.y)))", point: point)
            return
        }
        let downType: CGEventType = button == .right ? .rightMouseDown : (button == .center ? .otherMouseDown : .leftMouseDown)
        let upType: CGEventType = button == .right ? .rightMouseUp : (button == .center ? .otherMouseUp : .leftMouseUp)
        for click in 1...clickCount {
            postMouseEvent(type: downType, at: point, button: button, clickState: click)
            usleep(18_000)
            postMouseEvent(type: upType, at: point, button: button, clickState: click)
            if click < clickCount { usleep(45_000) }
        }
    }

    private func postMouseEvent(type: CGEventType, at point: CGPoint, button: CGMouseButton, clickState: Int64 = 1) {
        guard let ev = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
            return
        }
        ev.setIntegerValueField(.mouseEventClickState, value: clickState)
        ev.setIntegerValueField(.eventSourceUserData, value: kSyntheticEventUserData)
        ev.post(tap: .cghidEventTap)
    }

    private func typeUnicode(_ text: String, speed: ActionSpeed, startEpoch: UInt64) async throws {
        for scalar in text.unicodeScalars {
            if cancellation.isCancelled(since: startEpoch) { return }
            if scalar == "\n" || scalar == "\r" {
                postKey(keyCode: 36, flags: [], keyDown: true)
                postKey(keyCode: 36, flags: [], keyDown: false)
            } else if scalar == "\t" {
                postKey(keyCode: 48, flags: [], keyDown: true)
                postKey(keyCode: 48, flags: [], keyDown: false)
            } else {
                var units = Array(String(scalar).utf16)
                guard let down = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: false) else {
                    continue
                }
                down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                down.setIntegerValueField(.eventSourceUserData, value: kSyntheticEventUserData)
                up.setIntegerValueField(.eventSourceUserData, value: kSyntheticEventUserData)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            if speed.keyDelayMicroseconds > 0 {
                try await Task.sleep(nanoseconds: UInt64(speed.keyDelayMicroseconds) * 1_000)
            }
        }
    }

    private func postKey(keyCode: CGKeyCode, flags: CGEventFlags, keyDown: Bool) {
        guard let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: keyDown) else {
            return
        }
        ev.flags = flags
        ev.setIntegerValueField(.eventSourceUserData, value: kSyntheticEventUserData)
        ev.post(tap: .cghidEventTap)
    }

    private func currentMouseLocation(dryRun: Bool) -> CGPoint {
        if dryRun {
            lock.lock()
            defer { lock.unlock() }
            return virtualCursor
        }
        return CGEvent(source: nil)?.location ?? .zero
    }

    private func appendDryRun(kind: CommandKind, detail: String, point: CGPoint?) {
        lock.lock()
        dryRunLogStorage.append(DryRunActionRecord(kind: kind, detail: detail, globalPoint: point))
        lock.unlock()
    }

    private func parseMouseButton(_ raw: String?) -> CGMouseButton {
        switch raw?.lowercased() {
        case "right", "secondary": .right
        case "middle", "center": .center
        default: .left
        }
    }

    private func elapsedMs(since startNs: UInt64) -> Double {
        let now = DispatchTime.now().uptimeNanoseconds
        return Double(now &- startNs) / 1_000_000.0
    }
}

public enum ExecutorError: Error, Equatable, CustomStringConvertible {
    case missingField(String)
    case unknownKey(String)
    case eventCreationFailed(String)

    public var description: String {
        switch self {
        case .missingField(let name): "Missing required command field '\(name)'"
        case .unknownKey(let name): "Unknown key name '\(name)'"
        case .eventCreationFailed(let name): "Failed to construct CGEvent for '\(name)'"
        }
    }
}

public enum KeyCodeMap {
    public static func code(for raw: String) throws -> CGKeyCode {
        switch raw.lowercased().trimmingCharacters(in: .whitespaces) {
        case "a": 0
        case "s": 1
        case "d": 2
        case "f": 3
        case "h": 4
        case "g": 5
        case "z": 6
        case "x": 7
        case "c": 8
        case "v": 9
        case "b": 11
        case "q": 12
        case "w": 13
        case "e": 14
        case "r": 15
        case "y": 16
        case "t": 17
        case "1": 18
        case "2": 19
        case "3": 20
        case "4": 21
        case "6": 22
        case "5": 23
        case "=": 24
        case "9": 25
        case "7": 26
        case "-": 27
        case "8": 28
        case "0": 29
        case "]": 30
        case "o": 31
        case "u": 32
        case "[": 33
        case "i": 34
        case "p": 35
        case "return", "enter": 36
        case "l": 37
        case "j": 38
        case "'": 39
        case "k": 40
        case ";": 41
        case "\\": 42
        case ",": 43
        case "/": 44
        case "n": 45
        case "m": 46
        case ".": 47
        case "tab": 48
        case "space", " ": 49
        case "`": 50
        case "delete", "backspace": 51
        case "esc", "escape": 53
        case "forward_delete", "fwd_delete": 117
        case "left": 123
        case "right": 124
        case "down": 125
        case "up": 126
        case "home": 115
        case "end": 119
        case "page_up", "pageup": 116
        case "page_down", "pagedown": 121
        case "f1": 122
        case "f2": 120
        case "f3": 99
        case "f4": 118
        case "f5": 96
        case "f6": 97
        case "f7": 98
        case "f8": 100
        case "f9": 101
        case "f10": 109
        case "f11": 103
        case "f12": 111
        default:
            throw ExecutorError.unknownKey(raw)
        }
    }

    public static func parseHotkey(_ keys: [String]) throws -> (CGEventFlags, CGKeyCode) {
        var flags: CGEventFlags = []
        var primary: CGKeyCode?
        for raw in keys {
            switch raw.lowercased().trimmingCharacters(in: .whitespaces) {
            case "cmd", "command", "super", "meta":
                flags.insert(.maskCommand)
            case "ctrl", "control":
                flags.insert(.maskControl)
            case "alt", "opt", "option":
                flags.insert(.maskAlternate)
            case "shift":
                flags.insert(.maskShift)
            case "fn":
                flags.insert(.maskSecondaryFn)
            default:
                primary = try code(for: raw)
            }
        }
        guard let key = primary else {
            throw ExecutorError.missingField("hotkey primary key")
        }
        return (flags, key)
    }
}
