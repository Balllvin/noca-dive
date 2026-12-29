import Foundation

public enum FastCommandAction: Sendable, Equatable {
    case stop
    case pause
    case resume
    case mute
    case unmute
    case setMode(DiveMode)
    case setVoiceMode(VoiceMode)
    case setSpeed(ActionSpeed)
    case clearAnnotations
    case scroll(dx: Double, dy: Double)
}

/// Deterministic zero-VLM fast command router matching concise anchored phrases
/// (Freefall/Skydive dual-route pattern). Complex multi-clause utterances return `nil`
/// and flow to NOCA-1.2-E2B via the runtime bridge.
public enum FastCommandRouter {
    public static let defaultScrollDelta: Double = 420.0

    public static func route(_ rawText: String) -> FastCommandAction? {
        let normalized = rawText
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:"))
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")

        guard !normalized.isEmpty else { return nil }

        switch normalized {
        case "stop", "halt", "abort", "cancel":
            return .stop
        case "pause", "hold on":
            return .pause
        case "resume", "continue":
            return .resume
        case "mute", "mute mic", "mute microphone":
            return .mute
        case "unmute", "unmute mic", "unmute microphone":
            return .unmute
        case "guide", "guide mode", "switch to guide", "switch to guide mode":
            return .setMode(.guide)
        case "act", "act mode", "switch to act", "switch to act mode":
            return .setMode(.act)
        case "ptt", "ptt mode", "push to talk", "push to talk mode":
            return .setVoiceMode(.ptt)
        case "vad", "vad mode", "continuous voice", "hands free":
            return .setVoiceMode(.vad)
        case "speed deliberate", "deliberate speed", "slow speed", "action speed deliberate":
            return .setSpeed(.deliberate)
        case "speed balanced", "balanced speed", "normal speed", "action speed balanced":
            return .setSpeed(.balanced)
        case "speed fast", "fast speed", "action speed fast":
            return .setSpeed(.fast)
        case "clear", "clear ink", "clear annotations", "clear overlay", "erase", "erase overlay":
            return .clearAnnotations
        case "scroll down", "page down":
            return .scroll(dx: 0, dy: -defaultScrollDelta)
        case "scroll up", "page up":
            return .scroll(dx: 0, dy: defaultScrollDelta)
        case "scroll left":
            return .scroll(dx: defaultScrollDelta, dy: 0)
        case "scroll right":
            return .scroll(dx: -defaultScrollDelta, dy: 0)
        default:
            break
        }

        if let amount = parseScrollAmount(normalized, prefix: "scroll down ") {
            return .scroll(dx: 0, dy: -amount)
        }
        if let amount = parseScrollAmount(normalized, prefix: "scroll up ") {
            return .scroll(dx: 0, dy: amount)
        }
        return nil
    }

    private static func parseScrollAmount(_ text: String, prefix: String) -> Double? {
        guard text.hasPrefix(prefix) else { return nil }
        let tail = text.dropFirst(prefix.count)
        let parts = tail.split(separator: " ")
        guard let first = parts.first,
              parts.count <= 2,
              let value = Double(first),
              value.isFinite,
              value > 0,
              value <= 5000 else {
            return nil
        }
        if parts.count == 2 {
            let unit = String(parts[1])
            guard unit == "px" || unit == "pixels" || unit == "pixel" else { return nil }
        }
        return value
    }
}
