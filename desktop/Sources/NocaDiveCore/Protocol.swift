import CoreGraphics
import Foundation

public let kProtocolVersion = 1
public let kMaxNDJSONLineBytes = 16 * 1024 * 1024

public enum DiveMode: String, Codable, Sendable, CaseIterable {
    case guide
    case act

    public var displayName: String {
        switch self {
        case .guide: "Guide"
        case .act: "Act"
        }
    }
}

public enum SandboxPolicyPreset: String, Codable, Sendable, CaseIterable {
    case guideOnly = "guide_only"
    case stayOnSite = "stay_on_site"
    case appScoped = "app_scoped"
    case readOnlyBrowser = "read_only_browser"
    case allowAll = "allow_all"

    public var displayName: String {
        switch self {
        case .guideOnly: "Guide only"
        case .stayOnSite: "Stay on site"
        case .appScoped: "App scoped"
        case .readOnlyBrowser: "Read only"
        case .allowAll: "Allow all"
        }
    }

    public var shortLabel: String {
        switch self {
        case .guideOnly: "Guide"
        case .stayOnSite: "Stay on site"
        case .appScoped: "App scoped"
        case .readOnlyBrowser: "Read only"
        case .allowAll: "Allow all"
        }
    }

    public var plainSummary: String {
        switch self {
        case .guideOnly:
            "Shows hints and highlights on screen. Never clicks or types."
        case .stayOnSite:
            "Stays inside allowed domains. Blocks external links and app switching."
        case .appScoped:
            "Works only inside allowed apps. Blocks Terminal and other apps."
        case .readOnlyBrowser:
            "Reads and scrolls pages safely. Blocks submits, deletes, and uploads."
        case .allowAll:
            "Can use any app. Asks you before risky actions like deletes or sending."
        }
    }

    public var mappedDiveMode: DiveMode {
        self == .guideOnly ? .guide : .act
    }
}

public enum TaskSpawnMode: String, Codable, Sendable, CaseIterable {
    case oneTurn = "turn"
    case longRunning = "task"

    public var displayName: String {
        switch self {
        case .oneTurn: "One turn"
        case .longRunning: "Long running"
        }
    }
}

public struct PolicyConfigPayload: Codable, Sendable, Equatable {
    public var preset: SandboxPolicyPreset
    public var allowedDomains: [String]
    public var blockedDomains: [String]?
    public var allowedApps: [String]
    public var maxSteps: Int

    enum CodingKeys: String, CodingKey {
        case preset
        case allowedDomains = "allowed_domains"
        case blockedDomains = "blocked_domains"
        case allowedApps = "allowed_apps"
        case maxSteps = "max_steps"
    }

    public init(
        preset: SandboxPolicyPreset = .stayOnSite,
        allowedDomains: [String] = [],
        blockedDomains: [String]? = nil,
        allowedApps: [String] = [],
        maxSteps: Int = 6
    ) {
        self.preset = preset
        self.allowedDomains = allowedDomains
        self.blockedDomains = blockedDomains
        self.allowedApps = allowedApps
        self.maxSteps = max(1, min(100, maxSteps))
    }
}

public struct PolicyStatusWrapper: Codable, Sendable, Equatable {
    public var policy: PolicyConfigPayload
}

public struct TaskSpawnPayload: Codable, Sendable, Equatable {
    public var goal: String
    public var kind: TaskSpawnMode
    public var policy: PolicyConfigPayload?
    public var maxSteps: Int?

    enum CodingKeys: String, CodingKey {
        case goal, kind, policy
        case maxSteps = "max_steps"
    }

    public init(goal: String, kind: TaskSpawnMode, policy: PolicyConfigPayload?, maxSteps: Int? = nil) {
        self.goal = goal
        self.kind = kind
        self.policy = policy
        self.maxSteps = maxSteps
    }
}

public struct TaskControlPayload: Codable, Sendable, Equatable {
    public var taskId: String
    public var note: String?

    enum CodingKeys: String, CodingKey {
        case taskId = "task_id"
        case note
    }

    public init(taskId: String, note: String? = nil) {
        self.taskId = taskId
        self.note = note
    }
}

public struct TaskSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var goal: String
    public var status: String
    public var policy: SandboxPolicyPreset
    public var step: Int
    public var maxSteps: Int
    public var lastNote: String?

    enum CodingKeys: String, CodingKey {
        case id = "task_id"
        case goal, status
        case policy = "policy_preset"
        case step = "step_count"
        case maxSteps = "max_steps"
        case lastNote = "last_summary"
    }

    public init(
        id: String,
        goal: String,
        status: String,
        policy: SandboxPolicyPreset,
        step: Int = 0,
        maxSteps: Int = 6,
        lastNote: String? = nil
    ) {
        self.id = id
        self.goal = goal
        self.status = status
        self.policy = policy
        self.step = step
        self.maxSteps = maxSteps
        self.lastNote = lastNote
    }

    public var isActive: Bool {
        status == "queued" || status == "running" || status == "paused" || status == "confirming"
    }
}

public struct TaskListPayload: Codable, Sendable, Equatable {
    public var tasks: [TaskSummary]

    public init(tasks: [TaskSummary]) {
        self.tasks = tasks
    }
}

public enum VoiceMode: String, Codable, Sendable, CaseIterable {
    case ptt
    case vad

    public var displayName: String {
        switch self {
        case .ptt: "PTT"
        case .vad: "VAD"
        }
    }
}

public enum ActionSpeed: String, Codable, Sendable, CaseIterable {
    case deliberate
    case balanced
    case fast

    public var displayName: String {
        switch self {
        case .deliberate: "Deliberate"
        case .balanced: "Balanced"
        case .fast: "Fast"
        }
    }

    public var moveDurationSeconds: TimeInterval {
        switch self {
        case .deliberate: 0.42
        case .balanced: 0.18
        case .fast: 0.06
        }
    }

    public var interpolationSteps: Int {
        switch self {
        case .deliberate: 28
        case .balanced: 14
        case .fast: 5
        }
    }

    public var keyDelayMicroseconds: UInt32 {
        switch self {
        case .deliberate: 35_000
        case .balanced: 12_000
        case .fast: 2_500
        }
    }
}

public enum DiveStatus: String, Codable, Sendable, CaseIterable {
    case idle
    case listening
    case thinking
    case acting
    case speaking
    case confirming
    case paused
    case blocked
    case error

    public var displayName: String {
        switch self {
        case .idle: "Idle"
        case .listening: "Listening"
        case .thinking: "Thinking"
        case .acting: "Acting"
        case .speaking: "Speaking"
        case .confirming: "Confirming"
        case .paused: "Paused"
        case .blocked: "Blocked"
        case .error: "Error"
        }
    }
}

public enum CommandKind: String, Codable, Sendable {
    case move
    case click
    case mouseDown = "mouse_down"
    case mouseUp = "mouse_up"
    case drag
    case scroll
    case type
    case key
    case hotkey
    case wait
    case inspect
}

public struct ComputerCommand: Codable, Sendable, Equatable {
    public var cmdId: String?
    public var kind: CommandKind
    public var button: String?
    public var x: Double?
    public var y: Double?
    public var toX: Double?
    public var toY: Double?
    public var clicks: Int?
    public var path: [[Double]]?
    public var deltaX: Double?
    public var deltaY: Double?
    public var direction: String?
    public var amount: Double?
    public var width: Double?
    public var height: Double?
    public var text: String?
    public var key: String?
    public var keys: [String]?
    public var ms: Int?

    enum CodingKeys: String, CodingKey {
        case cmdId = "cmd_id"
        case kind, button, x, y
        case toX = "to_x"
        case toY = "to_y"
        case clicks, path
        case deltaX = "delta_x"
        case deltaY = "delta_y"
        case direction, amount, width, height, text, key, keys, ms
    }

    public init(
        cmdId: String? = nil,
        kind: CommandKind,
        button: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        toX: Double? = nil,
        toY: Double? = nil,
        clicks: Int? = nil,
        path: [[Double]]? = nil,
        deltaX: Double? = nil,
        deltaY: Double? = nil,
        direction: String? = nil,
        amount: Double? = nil,
        width: Double? = nil,
        height: Double? = nil,
        text: String? = nil,
        key: String? = nil,
        keys: [String]? = nil,
        ms: Int? = nil
    ) {
        self.cmdId = cmdId
        self.kind = kind
        self.button = button
        self.x = x
        self.y = y
        self.toX = toX
        self.toY = toY
        self.clicks = clicks
        self.path = path
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.direction = direction
        self.amount = amount
        self.width = width
        self.height = height
        self.text = text
        self.key = key
        self.keys = keys
        self.ms = ms
    }
}

public struct CommandBatchPayload: Codable, Sendable, Equatable {
    public var batchId: String
    public var route: String?
    public var mode: DiveMode?
    public var actionSpeed: ActionSpeed?
    public var coordinateScale: String?
    public var sourceFrameId: String?
    public var displayId: UInt32?
    public var captureWidthPx: Int?
    public var captureHeightPx: Int?
    public var displayOriginXPt: Double?
    public var displayOriginYPt: Double?
    public var displayWidthPt: Double?
    public var displayHeightPt: Double?
    public var backingScale: Double?
    public var commands: [ComputerCommand]

    enum CodingKeys: String, CodingKey {
        case batchId = "batch_id"
        case route, mode
        case actionSpeed = "action_speed"
        case coordinateScale = "coordinate_scale"
        case sourceFrameId = "source_frame_id"
        case displayId = "display_id"
        case captureWidthPx = "capture_width_px"
        case captureHeightPx = "capture_height_px"
        case displayOriginXPt = "display_origin_x_pt"
        case displayOriginYPt = "display_origin_y_pt"
        case displayWidthPt = "display_width_pt"
        case displayHeightPt = "display_height_pt"
        case backingScale = "backing_scale"
        case commands
    }

    public init(
        batchId: String,
        route: String? = "model",
        mode: DiveMode? = nil,
        actionSpeed: ActionSpeed? = nil,
        coordinateScale: String? = "pixels",
        sourceFrameId: String? = nil,
        displayId: UInt32? = nil,
        captureWidthPx: Int? = nil,
        captureHeightPx: Int? = nil,
        displayOriginXPt: Double? = nil,
        displayOriginYPt: Double? = nil,
        displayWidthPt: Double? = nil,
        displayHeightPt: Double? = nil,
        backingScale: Double? = nil,
        commands: [ComputerCommand]
    ) {
        self.batchId = batchId
        self.route = route
        self.mode = mode
        self.actionSpeed = actionSpeed
        self.coordinateScale = coordinateScale
        self.sourceFrameId = sourceFrameId
        self.displayId = displayId
        self.captureWidthPx = captureWidthPx
        self.captureHeightPx = captureHeightPx
        self.displayOriginXPt = displayOriginXPt
        self.displayOriginYPt = displayOriginYPt
        self.displayWidthPt = displayWidthPt
        self.displayHeightPt = displayHeightPt
        self.backingScale = backingScale
        self.commands = commands
    }

    public func resolvedMapping(fallback: CaptureMapping) -> CaptureMapping {
        guard let cw = captureWidthPx, let ch = captureHeightPx, cw > 0, ch > 0,
              let dw = displayWidthPt, let dh = displayHeightPt, dw > 0, dh > 0 else {
            return fallback
        }
        return CaptureMapping(
            displayId: displayId ?? fallback.displayId,
            displayLogicalBounds: CGRect(
                x: displayOriginXPt ?? Double(fallback.displayLogicalBounds.minX),
                y: displayOriginYPt ?? Double(fallback.displayLogicalBounds.minY),
                width: dw,
                height: dh
            ),
            captureWidthPx: cw,
            captureHeightPx: ch,
            backingScale: backingScale ?? fallback.backingScale
        )
    }
}

public struct CommandResultItem: Codable, Sendable, Equatable {
    public var cmdId: String
    public var ok: Bool
    public var dryRun: Bool
    public var error: String
    public var durationMs: Double
    public var mappedXPt: Double?
    public var mappedYPt: Double?

    enum CodingKeys: String, CodingKey {
        case cmdId = "cmd_id"
        case ok
        case dryRun = "dry_run"
        case error
        case durationMs = "duration_ms"
        case mappedXPt = "mapped_x_pt"
        case mappedYPt = "mapped_y_pt"
    }

    public init(
        cmdId: String,
        ok: Bool,
        dryRun: Bool = false,
        error: String = "",
        durationMs: Double = 0,
        mappedXPt: Double? = nil,
        mappedYPt: Double? = nil
    ) {
        self.cmdId = cmdId
        self.ok = ok
        self.dryRun = dryRun
        self.error = error
        self.durationMs = durationMs
        self.mappedXPt = mappedXPt
        self.mappedYPt = mappedYPt
    }
}

public struct CommandResultsPayload: Codable, Sendable, Equatable {
    public var batchId: String
    public var aborted: Bool
    public var abortReason: String
    public var results: [CommandResultItem]

    enum CodingKeys: String, CodingKey {
        case batchId = "batch_id"
        case aborted
        case abortReason = "abort_reason"
        case results
    }

    public init(batchId: String, aborted: Bool, abortReason: String = "", results: [CommandResultItem]) {
        self.batchId = batchId
        self.aborted = aborted
        self.abortReason = abortReason
        self.results = results
    }
}

public enum InkKind: String, Codable, Sendable {
    case ellipse
    case rect
    case arrow
    case label
    case path
    case pill
    case pulse
}

public struct InkPrimitive: Codable, Sendable, Equatable {
    public var id: String?
    public var kind: InkKind
    public var x: Double?
    public var y: Double?
    public var rx: Double?
    public var ry: Double?
    public var width: Double?
    public var height: Double?
    public var toX: Double?
    public var toY: Double?
    public var points: [[Double]]?
    public var text: String?
    public var fgColor: String?
    public var bgColor: String?
    public var stroke: String?
    public var fill: String?
    public var lineWidth: Double?
    public var radius: Double?
    public var ttlMs: Int?

    enum CodingKeys: String, CodingKey {
        case id, kind, x, y, rx, ry, width, height
        case toX = "to_x"
        case toY = "to_y"
        case points, text
        case fgColor = "fg_color"
        case bgColor = "bg_color"
        case stroke, fill
        case lineWidth = "line_width"
        case radius
        case ttlMs = "ttl_ms"
    }

    public init(
        id: String? = nil,
        kind: InkKind,
        x: Double? = nil,
        y: Double? = nil,
        rx: Double? = nil,
        ry: Double? = nil,
        width: Double? = nil,
        height: Double? = nil,
        toX: Double? = nil,
        toY: Double? = nil,
        points: [[Double]]? = nil,
        text: String? = nil,
        fgColor: String? = nil,
        bgColor: String? = nil,
        stroke: String? = nil,
        fill: String? = nil,
        lineWidth: Double? = nil,
        radius: Double? = nil,
        ttlMs: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.x = x
        self.y = y
        self.rx = rx
        self.ry = ry
        self.width = width
        self.height = height
        self.toX = toX
        self.toY = toY
        self.points = points
        self.text = text
        self.fgColor = fgColor
        self.bgColor = bgColor
        self.stroke = stroke
        self.fill = fill
        self.lineWidth = lineWidth
        self.radius = radius
        self.ttlMs = ttlMs
    }

    public var isValid: Bool {
        func finite(_ v: Double?) -> Bool {
            guard let v else { return false }
            return v.isFinite
        }
        switch kind {
        case .ellipse:
            let hasRadii = finite(x) && finite(y) && (rx ?? 0) > 0 && (ry ?? 0) > 0
                && (rx?.isFinite ?? false) && (ry?.isFinite ?? false)
            let hasBox = finite(x) && finite(y) && (width ?? 0) > 0 && (height ?? 0) > 0
                && (width?.isFinite ?? false) && (height?.isFinite ?? false)
            return hasRadii || hasBox
        case .rect:
            return finite(x) && finite(y) && (width ?? 0) > 0 && (height ?? 0) > 0
                && (width?.isFinite ?? false) && (height?.isFinite ?? false)
        case .arrow:
            return finite(x) && finite(y) && finite(toX) && finite(toY)
        case .label, .pill:
            return finite(x) && finite(y) && !(text ?? "").isEmpty
        case .path:
            guard let pts = points, pts.count >= 2 else { return false }
            return pts.allSatisfy { $0.count >= 2 && $0[0].isFinite && $0[1].isFinite }
        case .pulse:
            return finite(x) && finite(y) && ((radius ?? 24) > 0)
        }
    }
}

public struct InkPayload: Codable, Sendable, Equatable {
    public var inkId: String?
    public var replace: Bool?
    public var ttlMs: Int?
    public var coordinateScale: String?
    public var sourceFrameId: String?
    public var displayId: UInt32?
    public var captureWidthPx: Int?
    public var captureHeightPx: Int?
    public var displayOriginXPt: Double?
    public var displayOriginYPt: Double?
    public var displayWidthPt: Double?
    public var displayHeightPt: Double?
    public var backingScale: Double?
    public var primitives: [InkPrimitive]

    enum CodingKeys: String, CodingKey {
        case inkId = "ink_id"
        case replace
        case ttlMs = "ttl_ms"
        case coordinateScale = "coordinate_scale"
        case sourceFrameId = "source_frame_id"
        case displayId = "display_id"
        case captureWidthPx = "capture_width_px"
        case captureHeightPx = "capture_height_px"
        case displayOriginXPt = "display_origin_x_pt"
        case displayOriginYPt = "display_origin_y_pt"
        case displayWidthPt = "display_width_pt"
        case displayHeightPt = "display_height_pt"
        case backingScale = "backing_scale"
        case primitives
    }

    public init(
        inkId: String? = nil,
        replace: Bool? = false,
        ttlMs: Int? = nil,
        coordinateScale: String? = "pixels",
        sourceFrameId: String? = nil,
        displayId: UInt32? = nil,
        captureWidthPx: Int? = nil,
        captureHeightPx: Int? = nil,
        displayOriginXPt: Double? = nil,
        displayOriginYPt: Double? = nil,
        displayWidthPt: Double? = nil,
        displayHeightPt: Double? = nil,
        backingScale: Double? = nil,
        primitives: [InkPrimitive]
    ) {
        self.inkId = inkId
        self.replace = replace
        self.ttlMs = ttlMs
        self.coordinateScale = coordinateScale
        self.sourceFrameId = sourceFrameId
        self.displayId = displayId
        self.captureWidthPx = captureWidthPx
        self.captureHeightPx = captureHeightPx
        self.displayOriginXPt = displayOriginXPt
        self.displayOriginYPt = displayOriginYPt
        self.displayWidthPt = displayWidthPt
        self.displayHeightPt = displayHeightPt
        self.backingScale = backingScale
        self.primitives = primitives
    }

    public func resolvedMapping(fallback: CaptureMapping) -> CaptureMapping {
        guard let cw = captureWidthPx, let ch = captureHeightPx, cw > 0, ch > 0,
              let dw = displayWidthPt, let dh = displayHeightPt, dw > 0, dh > 0 else {
            return fallback
        }
        return CaptureMapping(
            displayId: displayId ?? fallback.displayId,
            displayLogicalBounds: CGRect(
                x: displayOriginXPt ?? Double(fallback.displayLogicalBounds.minX),
                y: displayOriginYPt ?? Double(fallback.displayLogicalBounds.minY),
                width: dw,
                height: dh
            ),
            captureWidthPx: cw,
            captureHeightPx: ch,
            backingScale: backingScale ?? fallback.backingScale
        )
    }
}

public struct AnnotationsClearPayload: Codable, Sendable, Equatable {
    public var reason: String?

    public init(reason: String? = "user") {
        self.reason = reason
    }
}

public struct AgentTextPayload: Codable, Sendable, Equatable {
    public var text: String
    public var role: String?
    public var fgColor: String?
    public var bgColor: String?
    public var ttlMs: Int?

    enum CodingKeys: String, CodingKey {
        case text, role
        case fgColor = "fg_color"
        case bgColor = "bg_color"
        case ttlMs = "ttl_ms"
    }

    public init(text: String, role: String? = "coach", fgColor: String? = "#FFFFFF", bgColor: String? = "#111827E6", ttlMs: Int? = 8000) {
        self.text = text
        self.role = role
        self.fgColor = fgColor
        self.bgColor = bgColor
        self.ttlMs = ttlMs
    }
}

public struct SafetyConfirmRequest: Codable, Sendable, Equatable {
    public var confirmId: String
    public var batchId: String?
    public var riskTier: String
    public var categories: [String]?
    public var summary: String
    public var reason: String?
    public var untrustedScreenFlag: Bool?
    public var proposedCommands: [ComputerCommand]?
    public var timeoutMs: Int
    public var defaultDecision: String
    public var expiresAtMs: Int64?

    enum CodingKeys: String, CodingKey {
        case confirmId = "confirm_id"
        case batchId = "batch_id"
        case riskTier = "risk_tier"
        case categories, summary, reason
        case untrustedScreenFlag = "untrusted_screen_flag"
        case proposedCommands = "proposed_commands"
        case timeoutMs = "timeout_ms"
        case defaultDecision = "default_decision"
        case expiresAtMs = "expires_at_ms"
    }

    public init(
        confirmId: String,
        batchId: String? = nil,
        riskTier: String,
        categories: [String]? = nil,
        summary: String,
        reason: String? = nil,
        untrustedScreenFlag: Bool? = false,
        proposedCommands: [ComputerCommand]? = nil,
        timeoutMs: Int = 30_000,
        defaultDecision: String = "reject",
        expiresAtMs: Int64? = nil
    ) {
        self.confirmId = confirmId
        self.batchId = batchId
        self.riskTier = riskTier
        self.categories = categories
        self.summary = summary
        self.reason = reason
        self.untrustedScreenFlag = untrustedScreenFlag
        self.proposedCommands = proposedCommands
        self.timeoutMs = timeoutMs
        self.defaultDecision = defaultDecision
        self.expiresAtMs = expiresAtMs
    }
}

public struct SafetyConfirmResponse: Codable, Sendable, Equatable {
    public var confirmId: String
    public var decision: String
    public var decidedBy: String

    enum CodingKeys: String, CodingKey {
        case confirmId = "confirm_id"
        case decision
        case decidedBy = "decided_by"
    }

    public init(confirmId: String, decision: String, decidedBy: String) {
        self.confirmId = confirmId
        self.decision = decision
        self.decidedBy = decidedBy
    }
}

public struct FrameCapturePayload: Codable, Sendable, Equatable {
    public var frameId: String
    public var displayId: UInt32
    public var mimeType: String
    public var dataBase64: String
    public var coordinateScale: String
    public var captureWidthPx: Int
    public var captureHeightPx: Int
    public var displayOriginXPt: Double
    public var displayOriginYPt: Double
    public var displayWidthPt: Double
    public var displayHeightPt: Double
    public var backingScale: Double
    public var changeScore: Double
    public var monotonicMs: Int64

    enum CodingKeys: String, CodingKey {
        case frameId = "frame_id"
        case displayId = "display_id"
        case mimeType = "mime_type"
        case dataBase64 = "data_base64"
        case coordinateScale = "coordinate_scale"
        case captureWidthPx = "capture_width_px"
        case captureHeightPx = "capture_height_px"
        case displayOriginXPt = "display_origin_x_pt"
        case displayOriginYPt = "display_origin_y_pt"
        case displayWidthPt = "display_width_pt"
        case displayHeightPt = "display_height_pt"
        case backingScale = "backing_scale"
        case changeScore = "change_score"
        case monotonicMs = "monotonic_ms"
    }

    public init(
        frameId: String,
        displayId: UInt32,
        mimeType: String,
        dataBase64: String,
        captureWidthPx: Int,
        captureHeightPx: Int,
        displayOriginXPt: Double,
        displayOriginYPt: Double,
        displayWidthPt: Double,
        displayHeightPt: Double,
        backingScale: Double,
        changeScore: Double,
        monotonicMs: Int64
    ) {
        self.frameId = frameId
        self.displayId = displayId
        self.mimeType = mimeType
        self.dataBase64 = dataBase64
        self.coordinateScale = "pixels"
        self.captureWidthPx = captureWidthPx
        self.captureHeightPx = captureHeightPx
        self.displayOriginXPt = displayOriginXPt
        self.displayOriginYPt = displayOriginYPt
        self.displayWidthPt = displayWidthPt
        self.displayHeightPt = displayHeightPt
        self.backingScale = backingScale
        self.changeScore = changeScore
        self.monotonicMs = monotonicMs
    }
}

public struct InspectRequestPayload: Codable, Sendable, Equatable {
    public var inspectId: String
    public var sourceFrameId: String?
    public var displayId: UInt32?
    public var coordinateScale: String?
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var reason: String?

    enum CodingKeys: String, CodingKey {
        case inspectId = "inspect_id"
        case sourceFrameId = "source_frame_id"
        case displayId = "display_id"
        case coordinateScale = "coordinate_scale"
        case x, y, width, height, reason
    }
}

public struct InspectResultPayload: Codable, Sendable, Equatable {
    public var inspectId: String
    public var sourceFrameId: String
    public var displayId: UInt32
    public var ok: Bool
    public var error: String
    public var mimeType: String
    public var dataBase64: String
    public var coordinateScale: String
    public var cropOriginXPx: Double
    public var cropOriginYPx: Double
    public var cropSourceWidthPx: Double
    public var cropSourceHeightPx: Double
    public var cropImageWidthPx: Int
    public var cropImageHeightPx: Int
    public var captureWidthPx: Int
    public var captureHeightPx: Int
    public var displayOriginXPt: Double
    public var displayOriginYPt: Double
    public var displayWidthPt: Double
    public var displayHeightPt: Double
    public var backingScale: Double

    enum CodingKeys: String, CodingKey {
        case inspectId = "inspect_id"
        case sourceFrameId = "source_frame_id"
        case displayId = "display_id"
        case ok, error
        case mimeType = "mime_type"
        case dataBase64 = "data_base64"
        case coordinateScale = "coordinate_scale"
        case cropOriginXPx = "crop_origin_x_px"
        case cropOriginYPx = "crop_origin_y_px"
        case cropSourceWidthPx = "crop_source_width_px"
        case cropSourceHeightPx = "crop_source_height_px"
        case cropImageWidthPx = "crop_image_width_px"
        case cropImageHeightPx = "crop_image_height_px"
        case captureWidthPx = "capture_width_px"
        case captureHeightPx = "capture_height_px"
        case displayOriginXPt = "display_origin_x_pt"
        case displayOriginYPt = "display_origin_y_pt"
        case displayWidthPt = "display_width_pt"
        case displayHeightPt = "display_height_pt"
        case backingScale = "backing_scale"
    }
}

public struct ASRReadyPayload: Codable, Sendable, Equatable {
    public var engine: String?
    public var model: String?
    public var mode: String?
    public var muted: Bool?
    public var sampleRate: Int?
    public var loadMs: Double?
    public var rssMb: Double?

    enum CodingKeys: String, CodingKey {
        case engine, model, mode, muted
        case sampleRate = "sample_rate"
        case loadMs = "load_ms"
        case rssMb = "rss_mb"
    }
}

public struct ASRVadPayload: Codable, Sendable, Equatable {
    public var event: String
    public var prob: Double?
    public var timestampMs: Int64?

    enum CodingKeys: String, CodingKey {
        case event, prob
        case timestampMs = "timestamp_ms"
    }
}

public struct ASRWordTimestamp: Codable, Sendable, Equatable {
    public var word: String
    public var startMs: Double
    public var endMs: Double

    enum CodingKeys: String, CodingKey {
        case word
        case startMs = "start_ms"
        case endMs = "end_ms"
    }
}

public struct ASRTranscriptPayload: Codable, Sendable, Equatable {
    public var utteranceId: String?
    public var text: String
    public var language: String?
    public var words: [ASRWordTimestamp]?
    public var rtf: Double?
    public var latencyMs: Double?

    enum CodingKeys: String, CodingKey {
        case utteranceId = "utterance_id"
        case text, language, words, rtf
        case latencyMs = "latency_ms"
    }

    public init(utteranceId: String? = nil, text: String, language: String? = nil, words: [ASRWordTimestamp]? = nil, rtf: Double? = nil, latencyMs: Double? = nil) {
        self.utteranceId = utteranceId
        self.text = text
        self.language = language
        self.words = words
        self.rtf = rtf
        self.latencyMs = latencyMs
    }
}

public struct ASRStatePayload: Codable, Sendable, Equatable {
    public var mode: VoiceMode?
    public var muted: Bool?
    public var pttActive: Bool?
    public var language: String?
    public var vadThreshold: Double?
    public var vadOffThreshold: Double?
    public var silenceHangoverMs: Int?
    public var inSpeech: Bool?
    public var stopping: Bool?
    public var rssMb: Double?

    enum CodingKeys: String, CodingKey {
        case mode, muted, language, stopping
        case pttActive = "ptt_active"
        case vadThreshold = "vad_threshold"
        case vadOffThreshold = "vad_off_threshold"
        case silenceHangoverMs = "silence_hangover_ms"
        case inSpeech = "in_speech"
        case rssMb = "rss_mb"
    }
}

public struct ASRPongPayload: Codable, Sendable, Equatable {
    public var ok: Bool?
    public var mode: VoiceMode?
    public var muted: Bool?
    public var pttActive: Bool?
    public var micReady: Bool?
    public var language: String?
    public var rssMb: Double?
    public var uptimeMs: Int64?

    enum CodingKeys: String, CodingKey {
        case ok, mode, muted, language
        case pttActive = "ptt_active"
        case micReady = "mic_ready"
        case rssMb = "rss_mb"
        case uptimeMs = "uptime_ms"
    }
}

public struct ASRErrorPayload: Codable, Sendable, Equatable {
    public var code: String
    public var message: String
    public var peak: Double?
    public var durationMs: Int?

    enum CodingKeys: String, CodingKey {
        case code, message, peak
        case durationMs = "duration_ms"
    }
}

public struct TTSVoiceOption: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var label: String
    public var language: String?
    public var license: String?
    public var installed: Bool?

    public init(id: String, label: String, language: String? = nil, license: String? = nil, installed: Bool? = true) {
        self.id = id
        self.label = label
        self.language = language
        self.license = license
        self.installed = installed
    }
}

public let kDefaultTTSVoices: [TTSVoiceOption] = [
    TTSVoiceOption(id: "amelia", label: "Amelia (EN)", language: "en", license: "CC0-1.0", installed: true),
    TTSVoiceOption(id: "oscar", label: "Oscar (EN)", language: "en", license: "CC0-1.0", installed: true)
]

public struct TTSReadyPayload: Codable, Sendable, Equatable {
    public var engine: String?
    public var version: String?
    public var modelDir: String?
    public var voice: String?
    public var voices: [TTSVoiceOption]?
    public var rate: Double?
    public var muted: Bool?
    public var sampleRate: Int?
    public var channels: Int?
    public var format: String?
    public var workerLoaded: Bool?
    public var vendorOk: Bool?
    public var modelOk: Bool?
    public var zhG2pInstalled: Bool?
    public var idleUnloadMs: Int?
    public var rssMb: Double?

    enum CodingKeys: String, CodingKey {
        case engine, version, voice, voices, rate, muted, channels, format
        case modelDir = "model_dir"
        case sampleRate = "sample_rate"
        case workerLoaded = "worker_loaded"
        case vendorOk = "vendor_ok"
        case modelOk = "model_ok"
        case zhG2pInstalled = "zh_g2p_installed"
        case idleUnloadMs = "idle_unload_ms"
        case rssMb = "rss_mb"
    }
}

public struct TTSChunkPayload: Codable, Sendable, Equatable {
    public var utteranceId: String
    public var chunkIndex: Int?
    public var sampleRate: Double
    public var channels: Int
    public var format: String
    public var pcmB64: String
    public var text: String?
    public var durationMs: Double?
    public var voice: String?
    public var rate: Double?

    enum CodingKeys: String, CodingKey {
        case text, voice, rate, channels, format
        case utteranceId = "utterance_id"
        case chunkIndex = "chunk_index"
        case sampleRate = "sample_rate"
        case pcmB64 = "pcm_b64"
        case durationMs = "duration_ms"
    }
}

public struct TTSDonePayload: Codable, Sendable, Equatable {
    public var utteranceId: String
    public var audioMs: Double?
    public var synthMs: Double?
    public var loadMs: Double?
    public var ttfaMs: Double?
    public var rtf: Double?
    public var chunks: Int?
    public var voice: String?
    public var rate: Double?

    enum CodingKeys: String, CodingKey {
        case rtf, chunks, voice, rate
        case utteranceId = "utterance_id"
        case audioMs = "audio_ms"
        case synthMs = "synth_ms"
        case loadMs = "load_ms"
        case ttfaMs = "ttfa_ms"
    }
}

public struct TTSStoppedPayload: Codable, Sendable, Equatable {
    public var utteranceId: String?
    public var reason: String?
    public var droppedChunks: Int?

    enum CodingKeys: String, CodingKey {
        case reason
        case utteranceId = "utterance_id"
        case droppedChunks = "dropped_chunks"
    }
}

public struct TTSStatePayload: Codable, Sendable, Equatable {
    public var state: String?
    public var workerLoaded: Bool?
    public var loadedVoice: String?
    public var voice: String?
    public var rate: Double?
    public var muted: Bool?
    public var activeUtteranceId: String?
    public var queueDepth: Int?
    public var rssMb: Double?
    public var stopping: Bool?

    enum CodingKeys: String, CodingKey {
        case state, voice, rate, muted, stopping
        case workerLoaded = "worker_loaded"
        case loadedVoice = "loaded_voice"
        case activeUtteranceId = "active_utterance_id"
        case queueDepth = "queue_depth"
        case rssMb = "rss_mb"
    }
}

public struct TTSPongPayload: Codable, Sendable, Equatable {
    public var ok: Bool?
    public var workerLoaded: Bool?
    public var voice: String?
    public var loadedVoice: String?
    public var rate: Double?
    public var muted: Bool?
    public var speaking: Bool?
    public var queueDepth: Int?
    public var rssMb: Double?
    public var uptimeMs: Int64?

    enum CodingKeys: String, CodingKey {
        case ok, voice, rate, muted, speaking
        case workerLoaded = "worker_loaded"
        case loadedVoice = "loaded_voice"
        case queueDepth = "queue_depth"
        case rssMb = "rss_mb"
        case uptimeMs = "uptime_ms"
    }
}

public struct TTSErrorPayload: Codable, Sendable, Equatable {
    public var code: String
    public var message: String
    public var utteranceId: String?

    enum CodingKeys: String, CodingKey {
        case code, message
        case utteranceId = "utterance_id"
    }
}

public struct StatusUpdatePayload: Codable, Sendable, Equatable {
    public var state: DiveStatus
    public var mode: DiveMode?
    public var actionSpeed: ActionSpeed?
    public var voiceMode: VoiceMode?
    public var muted: Bool?
    public var paused: Bool?
    public var dryRun: Bool?
    public var modelReady: Bool?
    public var asrReady: Bool?
    public var asrDegradedReason: String?
    public var ttsReady: Bool?
    public var ttsMuted: Bool?
    public var ttsVoice: String?
    public var ttsRate: Double?
    public var ttsDegradedReason: String?
    public var activeTask: String?
    public var activeTaskId: String?
    public var policyPreset: SandboxPolicyPreset?
    public var queueDepth: Int?
    public var droppedStaleFrames: Int?
    public var lastRoute: String?
    public var lastLatencyMs: Double?
    public var vlmCalls: Int?
    public var fastCommands: Int?
    public var activeBatchId: String?
    public var warning: String?

    enum CodingKeys: String, CodingKey {
        case state, mode
        case actionSpeed = "action_speed"
        case voiceMode = "voice_mode"
        case muted, paused
        case dryRun = "dry_run"
        case modelReady = "model_ready"
        case asrReady = "asr_ready"
        case asrDegradedReason = "asr_degraded_reason"
        case ttsReady = "tts_ready"
        case ttsMuted = "tts_muted"
        case ttsVoice = "tts_voice"
        case ttsRate = "tts_rate"
        case ttsDegradedReason = "tts_degraded_reason"
        case activeTask = "active_task"
        case activeTaskId = "active_task_id"
        case policyPreset = "policy_preset"
        case queueDepth = "queue_depth"
        case droppedStaleFrames = "dropped_stale_frames"
        case lastRoute = "last_route"
        case lastLatencyMs = "last_latency_ms"
        case vlmCalls = "vlm_calls"
        case fastCommands = "fast_commands"
        case activeBatchId = "active_batch_id"
        case warning
    }
}

public struct TakeoverAbortPayload: Codable, Sendable, Equatable {
    public var reason: String
    public var discardedBatchId: String
    public var deltaPx: Double?

    enum CodingKeys: String, CodingKey {
        case reason
        case discardedBatchId = "discarded_batch_id"
        case deltaPx = "delta_px"
    }

    public init(reason: String, discardedBatchId: String = "", deltaPx: Double? = nil) {
        self.reason = reason
        self.discardedBatchId = discardedBatchId
        self.deltaPx = deltaPx
    }
}

public struct PermissionFlags: Codable, Sendable, Equatable {
    public var screenRecording: Bool
    public var accessibility: Bool
    public var microphone: Bool

    enum CodingKeys: String, CodingKey {
        case screenRecording = "screen_recording"
        case accessibility, microphone
    }

    public init(screenRecording: Bool, accessibility: Bool, microphone: Bool) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.microphone = microphone
    }
}

public struct PermissionSnapshot: Sendable, Equatable {
    public var screenRecording: Bool
    public var accessibility: Bool
    public var microphoneStatus: String

    public var microphoneGranted: Bool { microphoneStatus == "authorized" }
    public var allGranted: Bool { screenRecording && accessibility && microphoneGranted }

    public var flags: PermissionFlags {
        PermissionFlags(screenRecording: screenRecording, accessibility: accessibility, microphone: microphoneGranted)
    }

    public init(screenRecording: Bool, accessibility: Bool, microphoneStatus: String) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.microphoneStatus = microphoneStatus
    }
}

public struct DisplayWireInfo: Codable, Sendable, Equatable {
    public var displayId: UInt32
    public var displayOriginXPt: Double
    public var displayOriginYPt: Double
    public var displayWidthPt: Double
    public var displayHeightPt: Double
    public var backingScale: Double

    enum CodingKeys: String, CodingKey {
        case displayId = "display_id"
        case displayOriginXPt = "display_origin_x_pt"
        case displayOriginYPt = "display_origin_y_pt"
        case displayWidthPt = "display_width_pt"
        case displayHeightPt = "display_height_pt"
        case backingScale = "backing_scale"
    }

    public init(from mapping: CaptureMapping) {
        self.displayId = mapping.displayId
        self.displayOriginXPt = Double(mapping.displayLogicalBounds.minX)
        self.displayOriginYPt = Double(mapping.displayLogicalBounds.minY)
        self.displayWidthPt = mapping.logicalWidth
        self.displayHeightPt = mapping.logicalHeight
        self.backingScale = mapping.backingScale
    }
}

public struct SessionHelloPayload: Codable, Sendable, Equatable {
    public var client: String
    public var clientVersion: String
    public var platform: String
    public var mode: DiveMode
    public var actionSpeed: ActionSpeed
    public var voiceMode: VoiceMode
    public var dryRun: Bool
    public var permissions: PermissionFlags
    public var display: DisplayWireInfo

    enum CodingKeys: String, CodingKey {
        case client
        case clientVersion = "client_version"
        case platform, mode
        case actionSpeed = "action_speed"
        case voiceMode = "voice_mode"
        case dryRun = "dry_run"
        case permissions, display
    }

    public init(
        client: String = "noca-dive-desktop",
        clientVersion: String = "0.1.0",
        platform: String = "macos",
        mode: DiveMode,
        actionSpeed: ActionSpeed,
        voiceMode: VoiceMode,
        dryRun: Bool,
        permissions: PermissionFlags,
        display: DisplayWireInfo
    ) {
        self.client = client
        self.clientVersion = clientVersion
        self.platform = platform
        self.mode = mode
        self.actionSpeed = actionSpeed
        self.voiceMode = voiceMode
        self.dryRun = dryRun
        self.permissions = permissions
        self.display = display
    }
}

public struct SessionCreatedModelInfo: Codable, Sendable, Equatable {
    public var name: String?
    public var specMode: String?
    public var ready: Bool?
    public var endpoint: String?
    public var contextPolicy: String?
    public var thinking: Bool?

    enum CodingKeys: String, CodingKey {
        case name
        case specMode = "spec_mode"
        case ready, endpoint
        case contextPolicy = "context_policy"
        case thinking
    }
}

public struct SessionCreatedASRInfo: Codable, Sendable, Equatable {
    public var engine: String?
    public var ready: Bool?
    public var degradedReason: String?

    enum CodingKeys: String, CodingKey {
        case engine, ready
        case degradedReason = "degraded_reason"
    }
}

public struct SessionCreatedTTSInfo: Codable, Sendable, Equatable {
    public var engine: String?
    public var ready: Bool?
    public var voice: String?
    public var rate: Double?
    public var muted: Bool?
    public var degradedReason: String?

    enum CodingKeys: String, CodingKey {
        case engine, ready, voice, rate, muted
        case degradedReason = "degraded_reason"
    }
}

public struct SessionCreatedSafetyInfo: Codable, Sendable, Equatable {
    public var confirmTimeoutMs: Int?
    public var defaultDecision: String?

    enum CodingKeys: String, CodingKey {
        case confirmTimeoutMs = "confirm_timeout_ms"
        case defaultDecision = "default_decision"
    }
}

public struct SessionCreatedFastIPCInfo: Codable, Sendable, Equatable {
    public var binSocket: String?
    public var frameShm: String?
    public var ttsShm: String?

    enum CodingKeys: String, CodingKey {
        case binSocket = "bin_socket"
        case frameShm = "frame_shm"
        case ttsShm = "tts_shm"
    }
}

public struct SessionCreatedPayload: Codable, Sendable, Equatable {
    public var sessionId: String
    public var mode: DiveMode?
    public var actionSpeed: ActionSpeed?
    public var voiceMode: VoiceMode?
    public var muted: Bool?
    public var dryRun: Bool?
    public var coordinateScale: String?
    public var model: SessionCreatedModelInfo?
    public var asr: SessionCreatedASRInfo?
    public var tts: SessionCreatedTTSInfo?
    public var safety: SessionCreatedSafetyInfo?
    public var fastIpc: SessionCreatedFastIPCInfo?

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case mode
        case actionSpeed = "action_speed"
        case voiceMode = "voice_mode"
        case muted
        case dryRun = "dry_run"
        case coordinateScale = "coordinate_scale"
        case model, asr, tts, safety
        case fastIpc = "fast_ipc"
    }
}

public struct SessionControlPayload: Codable, Sendable, Equatable {
    public var action: String
    public var value: String?

    public init(action: String, value: String? = nil) {
        self.action = action
        self.value = value
    }
}

public struct SessionPermissionsControlPayload: Codable, Sendable, Equatable {
    public var action: String = "update_permissions"
    public var value: PermissionFlags

    public init(value: PermissionFlags) {
        self.value = value
    }
}

public struct SessionEndPayload: Codable, Sendable, Equatable {
    public var reason: String

    public init(reason: String) {
        self.reason = reason
    }
}

public struct TextInputPayload: Codable, Sendable, Equatable {
    public var inputId: String
    public var text: String
    public var submit: Bool
    public var source: String

    enum CodingKeys: String, CodingKey {
        case inputId = "input_id"
        case text, submit, source
    }

    public init(inputId: String = "txt_\(UUID().uuidString.prefix(8))", text: String, submit: Bool = true, source: String = "typed") {
        self.inputId = inputId
        self.text = text
        self.submit = submit
        self.source = source
    }
}

public struct AuditRequestPayload: Codable, Sendable, Equatable {
    public var requestId: String
    public var limit: Int

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case limit
    }

    public init(requestId: String = "aud_\(UUID().uuidString.prefix(8))", limit: Int = 50) {
        self.requestId = requestId
        self.limit = limit
    }
}

public struct AuditWireEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: Int64
    public var tsMs: Int64
    public var sessionId: String?
    public var eventType: String
    public var route: String?
    public var summary: String
    public var riskTier: String?
    public var decision: String?
    public var latencyMs: Double?
    public var ok: Bool?

    enum CodingKeys: String, CodingKey {
        case id
        case tsMs = "ts_ms"
        case sessionId = "session_id"
        case eventType = "event_type"
        case route, summary
        case riskTier = "risk_tier"
        case decision
        case latencyMs = "latency_ms"
        case ok
    }

    public init(
        id: Int64,
        tsMs: Int64 = currentTimestampMs(),
        sessionId: String? = nil,
        eventType: String,
        route: String? = nil,
        summary: String,
        riskTier: String? = nil,
        decision: String? = nil,
        latencyMs: Double? = nil,
        ok: Bool? = true
    ) {
        self.id = id
        self.tsMs = tsMs
        self.sessionId = sessionId
        self.eventType = eventType
        self.route = route
        self.summary = summary
        self.riskTier = riskTier
        self.decision = decision
        self.latencyMs = latencyMs
        self.ok = ok
    }
}

public struct AuditResponsePayload: Codable, Sendable, Equatable {
    public var requestId: String
    public var entries: [AuditWireEntry]

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case entries
    }
}

public struct IPCEventEnvelope<Payload: Codable & Sendable>: Codable, Sendable {
    public var v: Int
    public var type: String
    public var seq: Int64
    public var sessionId: String
    public var tsMs: Int64
    public var payload: Payload

    enum CodingKeys: String, CodingKey {
        case v, type, seq
        case sessionId = "session_id"
        case tsMs = "ts_ms"
        case payload
    }

    public init(
        v: Int = kProtocolVersion,
        type: String,
        seq: Int64,
        sessionId: String,
        tsMs: Int64 = currentTimestampMs(),
        payload: Payload
    ) {
        self.v = v
        self.type = type
        self.seq = seq
        self.sessionId = sessionId
        self.tsMs = tsMs
        self.payload = payload
    }
}

public enum InboundBridgeEvent: Sendable {
    case sessionCreated(SessionCreatedPayload)
    case sessionEnd(SessionEndPayload)
    case statusUpdate(StatusUpdatePayload)
    case agentText(AgentTextPayload)
    case computerCommands(CommandBatchPayload)
    case ink(InkPayload)
    case annotationsClear(AnnotationsClearPayload)
    case inspectRequest(InspectRequestPayload)
    case asrReady(ASRReadyPayload)
    case asrState(ASRStatePayload)
    case asrPong(ASRPongPayload)
    case asrVad(ASRVadPayload)
    case asrPartial(ASRTranscriptPayload)
    case asrFinal(ASRTranscriptPayload)
    case asrError(ASRErrorPayload)
    case ttsReady(TTSReadyPayload)
    case ttsChunk(TTSChunkPayload)
    case ttsDone(TTSDonePayload)
    case ttsStopped(TTSStoppedPayload)
    case ttsState(TTSStatePayload)
    case ttsPong(TTSPongPayload)
    case ttsError(TTSErrorPayload)
    case safetyConfirmRequest(SafetyConfirmRequest)
    case takeoverAbort(TakeoverAbortPayload)
    case taskStatus(TaskSummary)
    case taskList(TaskListPayload)
    case policyState(PolicyConfigPayload)
    case auditResponse(AuditResponsePayload)
    case unknown(type: String)
}

public enum ProtocolParser {
    private struct EventHeader: Decodable {
        var v: Int?
        var type: String
    }

    public static func decodeInbound(_ data: Data) throws -> InboundBridgeEvent {
        let decoder = JSONDecoder()
        let header = try decoder.decode(EventHeader.self, from: data)
        switch header.type {
        case "session.created":
            return .sessionCreated(try decoder.decode(IPCEventEnvelope<SessionCreatedPayload>.self, from: data).payload)
        case "session.end":
            return .sessionEnd(try decoder.decode(IPCEventEnvelope<SessionEndPayload>.self, from: data).payload)
        case "status.update":
            return .statusUpdate(try decoder.decode(IPCEventEnvelope<StatusUpdatePayload>.self, from: data).payload)
        case "agent.text":
            return .agentText(try decoder.decode(IPCEventEnvelope<AgentTextPayload>.self, from: data).payload)
        case "computer.commands":
            return .computerCommands(try decoder.decode(IPCEventEnvelope<CommandBatchPayload>.self, from: data).payload)
        case "ink":
            return .ink(try decoder.decode(IPCEventEnvelope<InkPayload>.self, from: data).payload)
        case "annotations.clear":
            return .annotationsClear(try decoder.decode(IPCEventEnvelope<AnnotationsClearPayload>.self, from: data).payload)
        case "inspect.request":
            return .inspectRequest(try decoder.decode(IPCEventEnvelope<InspectRequestPayload>.self, from: data).payload)
        case "asr.ready":
            return .asrReady(try decoder.decode(IPCEventEnvelope<ASRReadyPayload>.self, from: data).payload)
        case "asr.state":
            return .asrState(try decoder.decode(IPCEventEnvelope<ASRStatePayload>.self, from: data).payload)
        case "asr.pong":
            return .asrPong(try decoder.decode(IPCEventEnvelope<ASRPongPayload>.self, from: data).payload)
        case "asr.vad":
            return .asrVad(try decoder.decode(IPCEventEnvelope<ASRVadPayload>.self, from: data).payload)
        case "asr.partial":
            return .asrPartial(try decoder.decode(IPCEventEnvelope<ASRTranscriptPayload>.self, from: data).payload)
        case "asr.final":
            return .asrFinal(try decoder.decode(IPCEventEnvelope<ASRTranscriptPayload>.self, from: data).payload)
        case "asr.error":
            return .asrError(try decoder.decode(IPCEventEnvelope<ASRErrorPayload>.self, from: data).payload)
        case "tts.ready":
            return .ttsReady(try decoder.decode(IPCEventEnvelope<TTSReadyPayload>.self, from: data).payload)
        case "tts.chunk":
            return .ttsChunk(try decoder.decode(IPCEventEnvelope<TTSChunkPayload>.self, from: data).payload)
        case "tts.done":
            return .ttsDone(try decoder.decode(IPCEventEnvelope<TTSDonePayload>.self, from: data).payload)
        case "tts.stopped":
            return .ttsStopped(try decoder.decode(IPCEventEnvelope<TTSStoppedPayload>.self, from: data).payload)
        case "tts.state":
            return .ttsState(try decoder.decode(IPCEventEnvelope<TTSStatePayload>.self, from: data).payload)
        case "tts.pong":
            return .ttsPong(try decoder.decode(IPCEventEnvelope<TTSPongPayload>.self, from: data).payload)
        case "tts.error":
            return .ttsError(try decoder.decode(IPCEventEnvelope<TTSErrorPayload>.self, from: data).payload)
        case "safety.confirm_request":
            return .safetyConfirmRequest(try decoder.decode(IPCEventEnvelope<SafetyConfirmRequest>.self, from: data).payload)
        case "takeover.abort":
            return .takeoverAbort(try decoder.decode(IPCEventEnvelope<TakeoverAbortPayload>.self, from: data).payload)
        case "task.status":
            return .taskStatus(try decoder.decode(IPCEventEnvelope<TaskSummary>.self, from: data).payload)
        case "task.list":
            return .taskList(try decoder.decode(IPCEventEnvelope<TaskListPayload>.self, from: data).payload)
        case "policy.status":
            return .policyState(try decoder.decode(IPCEventEnvelope<PolicyStatusWrapper>.self, from: data).payload.policy)
        case "policy.state", "policy.get":
            return .policyState(try decoder.decode(IPCEventEnvelope<PolicyConfigPayload>.self, from: data).payload)
        case "audit.response":
            return .auditResponse(try decoder.decode(IPCEventEnvelope<AuditResponsePayload>.self, from: data).payload)
        default:
            return .unknown(type: header.type)
        }
    }

    public static func encodeOutboundLine<P: Codable & Sendable>(
        type: String,
        seq: Int64,
        sessionId: String,
        payload: P
    ) throws -> Data {
        let env = IPCEventEnvelope(type: type, seq: seq, sessionId: sessionId, payload: payload)
        var data = try JSONEncoder().encode(env)
        data.append(0x0A)
        return data
    }
}

public func currentTimestampMs() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1000.0)
}
