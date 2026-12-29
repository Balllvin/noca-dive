import AppKit
import Foundation

public struct HUDViewState: Sendable {
    public var status: DiveStatus = .idle
    public var mode: DiveMode = .act
    public var spawnMode: TaskSpawnMode = .oneTurn
    public var policy: PolicyConfigPayload = PolicyConfigPayload(preset: .stayOnSite, allowedDomains: ["example.com"], allowedApps: ["Numbers"], maxSteps: 6)
    public var tasks: [TaskSummary] = []
    public var steeringTaskId: String?

    public var voiceMode: VoiceMode = .ptt
    public var actionSpeed: ActionSpeed = .balanced
    public var muted: Bool = false
    public var pttActive: Bool = false
    public var dryRun: Bool = false
    public var bridgeConnected: Bool = false
    public var asrReady: Bool = false
    public var asrDegradedReason: String = ""
    public var micSilentWarning: String = ""
    public var ttsReady: Bool = false
    public var ttsMuted: Bool = false
    public var ttsSpeaking: Bool = false
    public var ttsVoice: String = "amelia"
    public var ttsVoices: [TTSVoiceOption] = kDefaultTTSVoices
    public var ttsRate: Double = 1.0
    public var ttsDegradedReason: String = ""
    public var modelReady: Bool = false
    public var transcriptPartial: String = ""
    public var transcriptFinal: String = ""
    public var agentText: String = ""
    public var permissions: PermissionSnapshot = PermissionSnapshot(screenRecording: false, accessibility: false, microphoneStatus: "not_determined")
    public var pendingConfirm: SafetyConfirmRequest?
    public var confirmRemainingSeconds: Int = 0
    public var warning: String = ""

    public init() {}

    public var hasActiveRun: Bool {
        status == .listening || status == .thinking || status == .acting || status == .speaking || status == .confirming
            || tasks.contains(where: { $0.isActive })
    }
}

public protocol DiveHUDDelegate: AnyObject {
    @MainActor func hudDidSubmitPrompt(_ text: String, spawnMode: TaskSpawnMode, policy: PolicyConfigPayload, steeringTaskId: String?)
    @MainActor func hudDidUpdatePolicy(_ policy: PolicyConfigPayload)
    @MainActor func hudDidSelectSpawnMode(_ spawnMode: TaskSpawnMode)
    @MainActor func hudDidTaskAction(taskId: String, action: String)
    @MainActor func hudDidBeginSteer(taskId: String)
    @MainActor func hudDidCancelSteer()
    @MainActor func hudDidSelectVoiceMode(_ voiceMode: VoiceMode)
    @MainActor func hudDidSelectActionSpeed(_ speed: ActionSpeed)
    @MainActor func hudDidToggleMute()
    @MainActor func hudDidSetPTTActive(_ active: Bool)
    @MainActor func hudDidSelectTTSVoice(_ voiceId: String)
    @MainActor func hudDidChangeTTSRate(_ rate: Double)
    @MainActor func hudDidToggleTTSMute()
    @MainActor func hudDidClickTTSStop()
    @MainActor func hudDidClickStop()
    @MainActor func hudDidRespondConfirm(confirmId: String, decision: String)
    @MainActor func hudDidClickPermission(_ kind: PermissionKind)
}

private enum DivePalette {
    static let shellBg = NSColor(calibratedRed: 0.075, green: 0.078, blue: 0.090, alpha: 0.92)
    static let shellBorder = NSColor(calibratedWhite: 1.0, alpha: 0.11)
    static let hairline = NSColor(calibratedWhite: 1.0, alpha: 0.09)
    static let subtleFill = NSColor(calibratedWhite: 1.0, alpha: 0.07)
    static let primaryText = NSColor(calibratedRed: 0.96, green: 0.965, blue: 0.975, alpha: 1.0)
    static let secondaryText = NSColor(calibratedRed: 0.72, green: 0.74, blue: 0.78, alpha: 1.0)
    static let mutedText = NSColor(calibratedRed: 0.59, green: 0.62, blue: 0.67, alpha: 1.0)
    static let accentBlue = NSColor(calibratedRed: 0.18, green: 0.44, blue: 0.92, alpha: 1.0)
    static let dangerRed = NSColor(calibratedRed: 0.78, green: 0.22, blue: 0.22, alpha: 1.0)
    static let approveGreen = NSColor(calibratedRed: 0.12, green: 0.54, blue: 0.30, alpha: 1.0)
    static let amberTint = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 0.075)
    static let amberBorder = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 0.34)
    static let amberText = NSColor(calibratedRed: 0.99, green: 0.84, blue: 0.45, alpha: 1.0)
    static let amberIcon = NSColor(calibratedRed: 0.98, green: 0.70, blue: 0.14, alpha: 1.0)
    static let okGreen = NSColor(calibratedRed: 0.22, green: 0.82, blue: 0.50, alpha: 1.0)
    static let cyan = NSColor(calibratedRed: 0.13, green: 0.72, blue: 0.81, alpha: 1.0)
    static let mint = NSColor(calibratedRed: 0.13, green: 0.79, blue: 0.59, alpha: 1.0)
}

private final class FloatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class HairlineView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = DivePalette.hairline.cgColor
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 1).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private final class StyledPillButton: NSButton {
    init(title: String, fillColor: NSColor, textColor: NSColor, target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        bezelStyle = .regularSquare
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = fillColor.cgColor
        self.target = target
        self.action = action
        setStyledTitle(title, color: textColor, weight: .semibold, size: 12.5)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        contentTintColor = textColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setStyledTitle(_ title: String, color: NSColor, weight: NSFont.Weight = .medium, size: CGFloat = 12.5) {
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: color
        ])
    }

    func setFill(_ color: NSColor) {
        layer?.backgroundColor = color.cgColor
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: max(base.width + 20, 56), height: 30)
    }
}

private final class FlatTextField: NSTextField {
    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        textColor = DivePalette.primaryText
        font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        lineBreakMode = .byTruncatingTail
        usesSingleLineMode = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

@MainActor
public final class DiveHUD: NSObject, NSTextFieldDelegate {
    public let panel: NSPanel
    public weak var delegate: DiveHUDDelegate?

    private let effectView = NSVisualEffectView()
    private let rootStack = NSStackView()

    // Collapsed top command bar (<= 3 primary controls)
    private let statusDot = NSView()
    private let promptField = FlatTextField()
    private let quickPolicyPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let primaryButton: StyledPillButton
    private let expandButton = NSButton()

    // Steer banner (shown inline only when steering an active task)
    private let steerBar = NSStackView()
    private let steerLabel = NSTextField(labelWithString: "")
    private let steerCancelButton = NSButton(title: "Cancel", target: nil, action: nil)

    // High-stakes single approval card
    private let confirmCard = NSView()
    private let confirmTitleLabel = NSTextField(wrappingLabelWithString: "")
    private let confirmRuleLabel = NSTextField(wrappingLabelWithString: "")
    private let confirmCountdownLabel = NSTextField(labelWithString: "")
    private let confirmDenyButton: StyledPillButton
    private let confirmStopButton: StyledPillButton
    private let confirmAllowButton: StyledPillButton

    // Expanded workspace drawer
    private let drawerStack = NSStackView()
    private let spawnModeControl = NSSegmentedControl(labels: ["One turn", "Long running"], trackingMode: .selectOne, target: nil, action: nil)
    private let stepCountLabel = NSTextField(labelWithString: "Max 6 steps")
    private let stepCountStepper = NSStepper()
    private let stepCapRow = NSStackView()

    private let drawerPolicyPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let scopeRow = NSStackView()
    private let scopeTitleLabel = NSTextField(labelWithString: "Allowed domains")
    private let scopeFieldContainer = NSView()
    private let scopeField = FlatTextField()
    private let policySummaryLabel = NSTextField(wrappingLabelWithString: "")

    private let tasksSection = NSStackView()
    private let tasksListStack = NSStackView()
    private let emptyTasksLabel = NSTextField(labelWithString: "No tasks running. Type an instruction above and press Return.")

    // Optional collapsible: Voice & audio
    private let voiceToggleButton = NSButton()
    private let voiceDrawer = NSStackView()
    private let voiceModeControl = NSSegmentedControl(labels: ["PTT", "VAD"], trackingMode: .selectOne, target: nil, action: nil)
    private let pttButton = NSButton(title: "Hold to speak", target: nil, action: nil)
    private let micMuteButton = NSButton()
    private let transcriptLabel = NSTextField(wrappingLabelWithString: "Ready for voice input.")
    private let micWarningLabel = NSTextField(wrappingLabelWithString: "")
    private let ttsVoicePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let ttsRateLabel = NSTextField(labelWithString: "1.00x")
    private let ttsRateStepper = NSStepper()
    private let ttsMuteButton = NSButton()
    private let ttsStopButton = NSButton()

    // Optional collapsible: Permissions
    private let permToggleButton = NSButton()
    private let permDrawer = NSStackView()
    private let permScreenButton = NSButton()
    private let permAccessButton = NSButton()
    private let permMicButton = NSButton()

    private let hintLabel = NSTextField(labelWithString: "Ctrl+Space toggle  |  Cmd+D focus  |  Esc x2 stop")

    private var isExpanded = false
    private var voiceDrawerOpen = false
    private var permDrawerOpen = false
    private var currentState = HUDViewState()
    private var currentConfirmId: String?

    private let hudWidth: CGFloat = 560
    private let innerWidth: CGFloat = 532

    public override init() {
        let initialFrame = NSRect(x: 40, y: 40, width: 560, height: 52)
        let panel = FloatingHUDPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.sharingType = .none
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        self.panel = panel

        self.primaryButton = StyledPillButton(title: "Run", fillColor: DivePalette.accentBlue, textColor: .white, target: nil, action: nil)
        self.confirmDenyButton = StyledPillButton(title: "Deny", fillColor: DivePalette.subtleFill, textColor: DivePalette.primaryText, target: nil, action: nil)
        self.confirmStopButton = StyledPillButton(title: "Stop task", fillColor: DivePalette.subtleFill, textColor: DivePalette.primaryText, target: nil, action: nil)
        self.confirmAllowButton = StyledPillButton(title: "Allow once", fillColor: DivePalette.approveGreen, textColor: .white, target: nil, action: nil)

        super.init()
        buildUI()
        positionTopCenter()
        applyState(currentState)
    }

    public var windowNumber: Int { panel.windowNumber }
    public var isDraftFieldFocused: Bool {
        guard let editor = promptField.currentEditor() else { return false }
        return panel.firstResponder === editor || panel.firstResponder === promptField
    }

    public var reduceMotionEnabled: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    public func show() { panel.orderFrontRegardless() }
    public func hide() { panel.orderOut(nil) }

    public func setExpanded(_ expanded: Bool) {
        isExpanded = expanded
        drawerStack.isHidden = !expanded
        quickPolicyPopup.isHidden = expanded
        let sym = expanded ? "chevron.up" : "chevron.down"
        expandButton.image = NSImage(systemSymbolName: sym, accessibilityDescription: expanded ? "Collapse" : "Expand")
        resizeToFit(preserveTopEdge: true)
    }

    public func setVoiceDrawerOpen(_ open: Bool) {
        voiceDrawerOpen = open
        voiceDrawer.isHidden = !open
        updateDisclosureButton(voiceToggleButton, title: "Voice and audio", expanded: open)
        resizeToFit(preserveTopEdge: true)
    }

    public func setPermissionsDrawerOpen(_ open: Bool) {
        permDrawerOpen = open
        permDrawer.isHidden = !open
        updateDisclosureButton(permToggleButton, title: "Permissions", expanded: open)
        resizeToFit(preserveTopEdge: true)
    }

    public func focusDraftField() {
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeFirstResponder(promptField)
    }

    public func clearDraftField() {
        promptField.stringValue = ""
    }

    public func applyState(_ state: HUDViewState) {
        currentState = state
        let isRunning = state.hasActiveRun

        statusDot.layer?.backgroundColor = statusColor(state.status, preset: state.policy.preset).cgColor
        statusDot.setAccessibilityLabel(state.status.displayName)

        if let steering = state.steeringTaskId {
            steerBar.isHidden = false
            let title = state.tasks.first(where: { $0.id == steering })?.goal ?? steering
            steerLabel.stringValue = "Steering: \(title)"
            promptField.placeholderString = "Send steering note..."
            primaryButton.setStyledTitle("Steer", color: .white, weight: .semibold)
            primaryButton.setFill(DivePalette.accentBlue)
        } else {
            steerBar.isHidden = true
            promptField.placeholderString = "Tell NOCA what to do..."
            if isRunning {
                primaryButton.setStyledTitle("Stop", color: .white, weight: .semibold)
                primaryButton.setFill(DivePalette.dangerRed)
            } else {
                primaryButton.setStyledTitle("Run", color: .white, weight: .semibold)
                primaryButton.setFill(DivePalette.accentBlue)
            }
        }

        syncPolicyPopups(preset: state.policy.preset)
        spawnModeControl.selectedSegment = state.spawnMode == .oneTurn ? 0 : 1
        stepCapRow.isHidden = state.spawnMode != .longRunning
        stepCountStepper.integerValue = max(1, min(50, state.policy.maxSteps))
        stepCountLabel.stringValue = "Max \(stepCountStepper.integerValue) steps"
        policySummaryLabel.stringValue = state.policy.preset.plainSummary

        switch state.policy.preset {
        case .stayOnSite:
            scopeRow.isHidden = false
            scopeTitleLabel.stringValue = "Allowed domains"
            scopeField.placeholderString = "example.com, docs.apple.com"
            if panel.firstResponder !== scopeField.currentEditor() {
                scopeField.stringValue = state.policy.allowedDomains.joined(separator: ", ")
            }
        case .appScoped:
            scopeRow.isHidden = false
            scopeTitleLabel.stringValue = "Allowed apps"
            scopeField.placeholderString = "Numbers, Safari"
            if panel.firstResponder !== scopeField.currentEditor() {
                scopeField.stringValue = state.policy.allowedApps.joined(separator: ", ")
            }
        case .guideOnly, .readOnlyBrowser, .allowAll:
            scopeRow.isHidden = true
        }

        rebuildTasksList(state.tasks)

        // Voice & audio drawer
        voiceModeControl.selectedSegment = state.voiceMode == .ptt ? 0 : 1
        pttButton.isHidden = state.voiceMode != .ptt
        pttButton.attributedTitle = NSAttributedString(
            string: state.pttActive ? "Listening" : "Speak",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: state.pttActive ? DivePalette.accentBlue : DivePalette.primaryText
            ]
        )
        let micSym = state.muted ? "mic.slash.fill" : "mic.fill"
        micMuteButton.image = NSImage(systemSymbolName: micSym, accessibilityDescription: state.muted ? "Unmute microphone" : "Mute microphone")
        micMuteButton.contentTintColor = state.muted ? DivePalette.dangerRed : DivePalette.secondaryText

        if !state.transcriptPartial.isEmpty {
            transcriptLabel.stringValue = state.transcriptPartial
            transcriptLabel.textColor = DivePalette.secondaryText
        } else if !state.transcriptFinal.isEmpty {
            transcriptLabel.stringValue = state.transcriptFinal
            transcriptLabel.textColor = DivePalette.primaryText
        } else {
            transcriptLabel.stringValue = state.voiceMode == .ptt
                ? "Tap Speak when ready. Audio stays local."
                : "Continuous VAD listening is active."
            transcriptLabel.textColor = DivePalette.mutedText
        }

        if !state.micSilentWarning.isEmpty {
            micWarningLabel.stringValue = state.micSilentWarning
            micWarningLabel.isHidden = false
        } else {
            micWarningLabel.isHidden = true
        }

        let installed = state.ttsVoices.filter { $0.installed != false }
        let choices = installed.isEmpty ? kDefaultTTSVoices : installed
        let existingIds = ttsVoicePopup.itemArray.compactMap { $0.representedObject as? String }
        let desiredIds = choices.map(\.id)
        if existingIds != desiredIds {
            ttsVoicePopup.removeAllItems()
            for v in choices {
                ttsVoicePopup.addItem(withTitle: v.label)
                ttsVoicePopup.lastItem?.representedObject = v.id
            }
        }
        if let idx = desiredIds.firstIndex(of: state.ttsVoice) {
            ttsVoicePopup.selectItem(at: idx)
        }
        let roundedRate = (Double(PCMDecoder.clampRate(state.ttsRate)) * 20.0).rounded() / 20.0
        ttsRateStepper.doubleValue = roundedRate
        ttsRateLabel.stringValue = String(format: "%.2fx", roundedRate)
        let spkSym = state.ttsMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
        ttsMuteButton.image = NSImage(systemSymbolName: spkSym, accessibilityDescription: state.ttsMuted ? "Unmute audio" : "Mute audio")
        ttsMuteButton.contentTintColor = state.ttsMuted ? DivePalette.dangerRed : DivePalette.secondaryText
        ttsStopButton.isHidden = !state.ttsSpeaking

        // Permissions
        updatePermissionButton(permScreenButton, label: "Screen", granted: state.permissions.screenRecording)
        updatePermissionButton(permAccessButton, label: "Accessibility", granted: state.permissions.accessibility)
        updatePermissionButton(permMicButton, label: "Microphone", granted: state.permissions.microphoneGranted)

        // Approval card
        if let confirm = state.pendingConfirm {
            currentConfirmId = confirm.confirmId
            confirmCard.isHidden = false
            confirmTitleLabel.stringValue = confirm.summary
            let detail = confirm.reason?.isEmpty == false ? confirm.reason! : confirm.riskTier
            let injectNote = confirm.untrustedScreenFlag == true ? " (untrusted screen text flagged)" : ""
            confirmRuleLabel.stringValue = "\(detail)\(injectNote)"
            confirmCountdownLabel.stringValue = "Denies automatically in \(max(0, state.confirmRemainingSeconds))s"
        } else {
            currentConfirmId = nil
            confirmCard.isHidden = true
        }

        resizeToFit(preserveTopEdge: true)
    }

    public func renderSnapshot(to url: URL) throws {
        effectView.layoutSubtreeIfNeeded()
        resizeToFit(preserveTopEdge: false)
        effectView.layoutSubtreeIfNeeded()
        let size = effectView.bounds.size
        guard size.width > 0, size.height > 0,
              let rep = effectView.bitmapImageRepForCachingDisplay(in: effectView.bounds) else {
            return
        }
        effectView.cacheDisplay(in: effectView.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try png.write(to: url, options: .atomic)
        }
    }

    // MARK: - Build UI

    private func buildUI() {
        effectView.frame = NSRect(x: 0, y: 0, width: hudWidth, height: 52)
        effectView.autoresizingMask = [.width, .height]
        effectView.material = .hudWindow
        effectView.state = .active
        effectView.blendingMode = .behindWindow
        effectView.appearance = NSAppearance(named: .darkAqua)
        effectView.wantsLayer = true
        effectView.layer?.backgroundColor = NSColor(calibratedRed: 0.06, green: 0.065, blue: 0.08, alpha: 0.96).cgColor
        effectView.layer?.cornerRadius = 14
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 1
        effectView.layer?.borderColor = DivePalette.shellBorder.cgColor
        panel.contentView = effectView

        let tintView = NSView()
        tintView.wantsLayer = true
        tintView.layer?.backgroundColor = NSColor(calibratedRed: 0.075, green: 0.080, blue: 0.095, alpha: 0.72).cgColor
        tintView.translatesAutoresizingMaskIntoConstraints = false
        effectView.addSubview(tintView)
        NSLayoutConstraint.activate([
            tintView.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            tintView.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
            tintView.topAnchor.constraint(equalTo: effectView.topAnchor),
            tintView.bottomAnchor.constraint(equalTo: effectView.bottomAnchor)
        ])

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 10
        rootStack.edgeInsets = NSEdgeInsets(top: 11, left: 14, bottom: 11, right: 14)
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        effectView.addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: effectView.topAnchor),
            rootStack.bottomAnchor.constraint(lessThanOrEqualTo: effectView.bottomAnchor),
            rootStack.widthAnchor.constraint(equalToConstant: hudWidth)
        ])

        let topBar = buildCollapsedBar()
        rootStack.addArrangedSubview(topBar)
        topBar.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        buildSteerBar()
        rootStack.addArrangedSubview(steerBar)
        steerBar.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        buildConfirmCard()
        rootStack.addArrangedSubview(confirmCard)
        confirmCard.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        buildDrawer()
        rootStack.addArrangedSubview(drawerStack)
        drawerStack.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
    }

    private func buildCollapsedBar() -> NSStackView {
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4
        statusDot.layer?.backgroundColor = DivePalette.mutedText.cgColor
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8)
        ])

        promptField.placeholderAttributedString = NSAttributedString(
            string: "Tell NOCA what to do...",
            attributes: [
                .font: NSFont.systemFont(ofSize: 13.5, weight: .regular),
                .foregroundColor: DivePalette.mutedText
            ]
        )
        promptField.delegate = self
        promptField.target = self
        promptField.action = #selector(primaryClicked)
        promptField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        promptField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        configurePolicyPopup(quickPolicyPopup, action: #selector(quickPolicyChanged))
        quickPolicyPopup.widthAnchor.constraint(equalToConstant: 112).isActive = true

        primaryButton.target = self
        primaryButton.action = #selector(primaryClicked)

        expandButton.isBordered = false
        expandButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "Expand")
        expandButton.imagePosition = .imageOnly
        expandButton.contentTintColor = DivePalette.secondaryText
        expandButton.target = self
        expandButton.action = #selector(expandToggled)
        expandButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            expandButton.widthAnchor.constraint(equalToConstant: 24),
            expandButton.heightAnchor.constraint(equalToConstant: 24)
        ])

        let row = NSStackView(views: [statusDot, promptField, quickPolicyPopup, primaryButton, expandButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: 30).isActive = true
        return row
    }

    private func buildSteerBar() {
        steerLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        steerLabel.textColor = DivePalette.cyan
        steerLabel.lineBreakMode = .byTruncatingTail
        steerCancelButton.isBordered = false
        steerCancelButton.target = self
        steerCancelButton.action = #selector(cancelSteerClicked)
        steerCancelButton.attributedTitle = NSAttributedString(string: "Cancel", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: DivePalette.secondaryText
        ])
        let spacer = NSView()
        steerBar.setViews([steerLabel, spacer, steerCancelButton], in: .leading)
        steerBar.orientation = .horizontal
        steerBar.alignment = .centerY
        steerBar.spacing = 8
        steerBar.isHidden = true
    }

    private func buildConfirmCard() {
        confirmCard.wantsLayer = true
        confirmCard.layer?.cornerRadius = 10
        confirmCard.layer?.backgroundColor = DivePalette.amberTint.cgColor
        confirmCard.layer?.borderWidth = 0.75
        confirmCard.layer?.borderColor = DivePalette.amberBorder.cgColor
        confirmCard.isHidden = true
        confirmCard.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Approval required")
        icon.contentTintColor = DivePalette.amberIcon
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16)
        ])

        confirmTitleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        confirmTitleLabel.textColor = DivePalette.primaryText
        confirmTitleLabel.preferredMaxLayoutWidth = innerWidth - 52

        confirmRuleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        confirmRuleLabel.textColor = DivePalette.amberText
        confirmRuleLabel.preferredMaxLayoutWidth = innerWidth - 28

        confirmCountdownLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        confirmCountdownLabel.textColor = DivePalette.secondaryText

        confirmDenyButton.target = self
        confirmDenyButton.action = #selector(confirmDenyClicked)
        confirmStopButton.target = self
        confirmStopButton.action = #selector(confirmStopClicked)
        confirmAllowButton.target = self
        confirmAllowButton.action = #selector(confirmAllowClicked)

        let titleRow = NSStackView(views: [icon, confirmTitleLabel])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 8

        let spacer = NSView()
        let actionRow = NSStackView(views: [confirmCountdownLabel, spacer, confirmDenyButton, confirmStopButton, confirmAllowButton])
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 8
        actionRow.widthAnchor.constraint(equalToConstant: innerWidth - 28).isActive = true

        let inner = NSStackView(views: [titleRow, confirmRuleLabel, actionRow])
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 8
        inner.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        inner.translatesAutoresizingMaskIntoConstraints = false
        confirmCard.addSubview(inner)

        NSLayoutConstraint.activate([
            inner.leadingAnchor.constraint(equalTo: confirmCard.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: confirmCard.trailingAnchor),
            inner.topAnchor.constraint(equalTo: confirmCard.topAnchor),
            inner.bottomAnchor.constraint(equalTo: confirmCard.bottomAnchor)
        ])
    }

    private func buildDrawer() {
        drawerStack.orientation = .vertical
        drawerStack.alignment = .leading
        drawerStack.spacing = 12
        drawerStack.isHidden = true
        drawerStack.translatesAutoresizingMaskIntoConstraints = false

        let topRule = HairlineView()
        drawerStack.addArrangedSubview(topRule)
        topRule.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        // Mode & Policy row
        spawnModeControl.controlSize = .regular
        spawnModeControl.segmentStyle = .rounded
        spawnModeControl.target = self
        spawnModeControl.action = #selector(spawnModeChanged)

        stepCountLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        stepCountLabel.textColor = DivePalette.secondaryText
        stepCountStepper.controlSize = .small
        stepCountStepper.minValue = 1
        stepCountStepper.maxValue = 50
        stepCountStepper.increment = 1
        stepCountStepper.integerValue = 6
        stepCountStepper.valueWraps = false
        stepCountStepper.target = self
        stepCountStepper.action = #selector(stepCapChanged)

        stepCapRow.setViews([stepCountLabel, stepCountStepper], in: .leading)
        stepCapRow.orientation = .horizontal
        stepCapRow.alignment = .centerY
        stepCapRow.spacing = 4
        stepCapRow.isHidden = true

        configurePolicyPopup(drawerPolicyPopup, action: #selector(drawerPolicyChanged))
        drawerPolicyPopup.widthAnchor.constraint(equalToConstant: 136).isActive = true

        let modeSpacer = NSView()
        let policyRow = NSStackView(views: [spawnModeControl, stepCapRow, modeSpacer, drawerPolicyPopup])
        policyRow.orientation = .horizontal
        policyRow.alignment = .centerY
        policyRow.spacing = 10
        drawerStack.addArrangedSubview(policyRow)
        policyRow.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        // Contextual scope row (flat fill, no border+fill stack)
        scopeTitleLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        scopeTitleLabel.textColor = DivePalette.secondaryText
        scopeTitleLabel.widthAnchor.constraint(equalToConstant: 108).isActive = true

        scopeFieldContainer.wantsLayer = true
        scopeFieldContainer.layer?.cornerRadius = 7
        scopeFieldContainer.layer?.backgroundColor = DivePalette.subtleFill.cgColor
        scopeFieldContainer.translatesAutoresizingMaskIntoConstraints = false
        scopeFieldContainer.heightAnchor.constraint(equalToConstant: 28).isActive = true

        scopeField.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        scopeField.delegate = self
        scopeField.target = self
        scopeField.action = #selector(scopeEdited)
        scopeField.translatesAutoresizingMaskIntoConstraints = false
        scopeFieldContainer.addSubview(scopeField)
        NSLayoutConstraint.activate([
            scopeField.leadingAnchor.constraint(equalTo: scopeFieldContainer.leadingAnchor, constant: 10),
            scopeField.trailingAnchor.constraint(equalTo: scopeFieldContainer.trailingAnchor, constant: -10),
            scopeField.centerYAnchor.constraint(equalTo: scopeFieldContainer.centerYAnchor)
        ])

        scopeRow.setViews([scopeTitleLabel, scopeFieldContainer], in: .leading)
        scopeRow.orientation = .horizontal
        scopeRow.alignment = .centerY
        scopeRow.spacing = 8
        drawerStack.addArrangedSubview(scopeRow)
        scopeRow.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        policySummaryLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        policySummaryLabel.textColor = DivePalette.secondaryText
        policySummaryLabel.preferredMaxLayoutWidth = innerWidth
        drawerStack.addArrangedSubview(policySummaryLabel)

        let taskRule = HairlineView()
        drawerStack.addArrangedSubview(taskRule)
        taskRule.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        // Active & recent tasks section
        tasksSection.orientation = .vertical
        tasksSection.alignment = .leading
        tasksSection.spacing = 6

        let tasksHeader = NSTextField(labelWithString: "Tasks")
        tasksHeader.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        tasksHeader.textColor = DivePalette.primaryText

        emptyTasksLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        emptyTasksLabel.textColor = DivePalette.mutedText

        tasksListStack.orientation = .vertical
        tasksListStack.alignment = .leading
        tasksListStack.spacing = 0

        tasksSection.addArrangedSubview(tasksHeader)
        tasksSection.addArrangedSubview(emptyTasksLabel)
        tasksSection.addArrangedSubview(tasksListStack)
        drawerStack.addArrangedSubview(tasksSection)
        tasksSection.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        let extrasRule = HairlineView()
        drawerStack.addArrangedSubview(extrasRule)
        extrasRule.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        // Optional disclosure row: Voice & audio + Permissions (both collapsed by default)
        voiceToggleButton.isBordered = false
        voiceToggleButton.target = self
        voiceToggleButton.action = #selector(toggleVoiceDrawer)
        updateDisclosureButton(voiceToggleButton, title: "Voice and audio", expanded: false)

        permToggleButton.isBordered = false
        permToggleButton.target = self
        permToggleButton.action = #selector(togglePermDrawer)
        updateDisclosureButton(permToggleButton, title: "Permissions", expanded: false)

        let discSpacer = NSView()
        let discRow = NSStackView(views: [voiceToggleButton, permToggleButton, discSpacer])
        discRow.orientation = .horizontal
        discRow.alignment = .centerY
        discRow.spacing = 18
        drawerStack.addArrangedSubview(discRow)
        discRow.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        buildVoiceDrawer()
        drawerStack.addArrangedSubview(voiceDrawer)
        voiceDrawer.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        buildPermDrawer()
        drawerStack.addArrangedSubview(permDrawer)
        permDrawer.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        hintLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        hintLabel.textColor = DivePalette.mutedText
        drawerStack.addArrangedSubview(hintLabel)
    }

    private func buildVoiceDrawer() {
        voiceDrawer.orientation = .vertical
        voiceDrawer.alignment = .leading
        voiceDrawer.spacing = 10
        voiceDrawer.isHidden = true

        let inLabel = NSTextField(labelWithString: "Input")
        inLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        inLabel.textColor = DivePalette.secondaryText
        inLabel.widthAnchor.constraint(equalToConstant: 52).isActive = true

        voiceModeControl.controlSize = .regular
        voiceModeControl.target = self
        voiceModeControl.action = #selector(voiceModeChanged)

        pttButton.bezelStyle = .regularSquare
        pttButton.isBordered = false
        pttButton.wantsLayer = true
        pttButton.layer?.cornerRadius = 6
        pttButton.layer?.backgroundColor = DivePalette.subtleFill.cgColor
        pttButton.target = self
        pttButton.action = #selector(pttToggled)
        pttButton.heightAnchor.constraint(equalToConstant: 26).isActive = true
        pttButton.widthAnchor.constraint(equalToConstant: 82).isActive = true

        micMuteButton.isBordered = false
        micMuteButton.imagePosition = .imageOnly
        micMuteButton.target = self
        micMuteButton.action = #selector(muteToggled)
        micMuteButton.widthAnchor.constraint(equalToConstant: 26).isActive = true

        let inSpacer = NSView()
        let inRow = NSStackView(views: [inLabel, voiceModeControl, pttButton, inSpacer, micMuteButton])
        inRow.orientation = .horizontal
        inRow.alignment = .centerY
        inRow.spacing = 8
        inRow.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        transcriptLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        transcriptLabel.preferredMaxLayoutWidth = innerWidth

        micWarningLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        micWarningLabel.textColor = DivePalette.amberText
        micWarningLabel.preferredMaxLayoutWidth = innerWidth
        micWarningLabel.isHidden = true

        let outLabel = NSTextField(labelWithString: "Output")
        outLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        outLabel.textColor = DivePalette.secondaryText
        outLabel.widthAnchor.constraint(equalToConstant: 52).isActive = true

        ttsVoicePopup.controlSize = .regular
        ttsVoicePopup.font = NSFont.systemFont(ofSize: 12.5)
        ttsVoicePopup.target = self
        ttsVoicePopup.action = #selector(ttsVoiceChanged)
        ttsVoicePopup.widthAnchor.constraint(equalToConstant: 140).isActive = true

        ttsRateLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        ttsRateLabel.textColor = DivePalette.primaryText
        ttsRateLabel.alignment = .right
        ttsRateLabel.widthAnchor.constraint(equalToConstant: 42).isActive = true

        ttsRateStepper.controlSize = .small
        ttsRateStepper.minValue = Double(PCMDecoder.minRate)
        ttsRateStepper.maxValue = Double(PCMDecoder.maxRate)
        ttsRateStepper.increment = 0.05
        ttsRateStepper.valueWraps = false
        ttsRateStepper.doubleValue = 1.0
        ttsRateStepper.target = self
        ttsRateStepper.action = #selector(ttsRateChanged)

        ttsStopButton.isBordered = false
        ttsStopButton.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "Stop speaking")
        ttsStopButton.imagePosition = .imageOnly
        ttsStopButton.contentTintColor = DivePalette.amberIcon
        ttsStopButton.target = self
        ttsStopButton.action = #selector(ttsStopClicked)
        ttsStopButton.widthAnchor.constraint(equalToConstant: 24).isActive = true
        ttsStopButton.isHidden = true

        ttsMuteButton.isBordered = false
        ttsMuteButton.imagePosition = .imageOnly
        ttsMuteButton.target = self
        ttsMuteButton.action = #selector(ttsMuteToggled)
        ttsMuteButton.widthAnchor.constraint(equalToConstant: 26).isActive = true

        let outSpacer = NSView()
        let outRow = NSStackView(views: [outLabel, ttsVoicePopup, ttsRateLabel, ttsRateStepper, outSpacer, ttsStopButton, ttsMuteButton])
        outRow.orientation = .horizontal
        outRow.alignment = .centerY
        outRow.spacing = 8
        outRow.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        voiceDrawer.addArrangedSubview(inRow)
        voiceDrawer.addArrangedSubview(transcriptLabel)
        voiceDrawer.addArrangedSubview(micWarningLabel)
        voiceDrawer.addArrangedSubview(outRow)
    }

    private func buildPermDrawer() {
        permDrawer.orientation = .horizontal
        permDrawer.alignment = .centerY
        permDrawer.spacing = 12
        permDrawer.isHidden = true

        configurePermButton(permScreenButton, action: #selector(openScreenPerm))
        configurePermButton(permAccessButton, action: #selector(openAccessPerm))
        configurePermButton(permMicButton, action: #selector(openMicPerm))

        permDrawer.addArrangedSubview(permScreenButton)
        permDrawer.addArrangedSubview(permAccessButton)
        permDrawer.addArrangedSubview(permMicButton)
    }

    private func rebuildTasksList(_ tasks: [TaskSummary]) {
        for view in tasksListStack.arrangedSubviews {
            tasksListStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        emptyTasksLabel.isHidden = !tasks.isEmpty
        tasksListStack.isHidden = tasks.isEmpty

        let visible = Array(tasks.prefix(4))
        for (idx, task) in visible.enumerated() {
            if idx > 0 {
                let sep = HairlineView()
                tasksListStack.addArrangedSubview(sep)
                sep.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
            }
            let row = makeTaskRow(task)
            tasksListStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        }
    }

    private func makeTaskRow(_ task: TaskSummary) -> NSStackView {
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        dot.layer?.backgroundColor = taskDotColor(task.status).cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7)
        ])

        let title = NSTextField(labelWithString: task.goal)
        title.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        title.textColor = DivePalette.primaryText
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentHuggingPriority(.init(1), for: .horizontal)

        let policyTag = NSTextField(labelWithString: task.policy.shortLabel)
        policyTag.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        policyTag.textColor = DivePalette.secondaryText
        policyTag.alignment = .right
        policyTag.setContentHuggingPriority(.required, for: .horizontal)
        policyTag.setContentCompressionResistancePriority(.required, for: .horizontal)
        policyTag.translatesAutoresizingMaskIntoConstraints = false
        policyTag.widthAnchor.constraint(equalToConstant: 78).isActive = true

        let stepText = task.isActive && task.maxSteps > 1 ? "\(task.step)/\(task.maxSteps)" : ""
        let stepTag = NSTextField(labelWithString: stepText)
        stepTag.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        stepTag.textColor = DivePalette.secondaryText
        stepTag.alignment = .right
        stepTag.setContentHuggingPriority(.required, for: .horizontal)
        stepTag.setContentCompressionResistancePriority(.required, for: .horizontal)
        stepTag.translatesAutoresizingMaskIntoConstraints = false
        stepTag.widthAnchor.constraint(equalToConstant: 32).isActive = true

        var views: [NSView] = [dot, title, policyTag, stepTag]
        if task.isActive {
            let pauseTitle = task.status == "paused" ? "Resume" : "Pause"
            let pauseAction = task.status == "paused" ? "resume" : "pause"
            let pauseBtn = makeRowLinkButton(pauseTitle, taskId: task.id, actionName: pauseAction)
            pauseBtn.alignment = .right
            pauseBtn.translatesAutoresizingMaskIntoConstraints = false
            pauseBtn.widthAnchor.constraint(equalToConstant: 52).isActive = true

            let steerBtn = makeRowLinkButton("Steer", taskId: task.id, actionName: "steer")
            steerBtn.alignment = .right
            steerBtn.translatesAutoresizingMaskIntoConstraints = false
            steerBtn.widthAnchor.constraint(equalToConstant: 36).isActive = true

            let stopBtn = makeRowLinkButton("Stop", taskId: task.id, actionName: "cancel", color: NSColor(calibratedRed: 0.96, green: 0.45, blue: 0.45, alpha: 1.0))
            stopBtn.alignment = .right
            stopBtn.translatesAutoresizingMaskIntoConstraints = false
            stopBtn.widthAnchor.constraint(equalToConstant: 30).isActive = true

            views.append(pauseBtn)
            views.append(steerBtn)
            views.append(stopBtn)
        } else {
            let doneTag = NSTextField(labelWithString: task.status.capitalized)
            doneTag.font = NSFont.systemFont(ofSize: 12, weight: .regular)
            doneTag.textColor = DivePalette.mutedText
            doneTag.alignment = .right
            doneTag.setContentHuggingPriority(.required, for: .horizontal)
            doneTag.setContentCompressionResistancePriority(.required, for: .horizontal)
            doneTag.translatesAutoresizingMaskIntoConstraints = false
            doneTag.widthAnchor.constraint(equalToConstant: 134).isActive = true
            views.append(doneTag)
        }

        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 7, left: 0, bottom: 7, right: 0)
        return row
    }

    private func makeRowLinkButton(_ title: String, taskId: String, actionName: String, color: NSColor = DivePalette.secondaryText) -> NSButton {
        let btn = NSButton(title: title, target: self, action: #selector(taskRowAction(_:)))
        btn.isBordered = false
        btn.identifier = NSUserInterfaceItemIdentifier("\(actionName)|\(taskId)")
        btn.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: color
        ])
        btn.setContentHuggingPriority(.required, for: .horizontal)
        return btn
    }

    private func configurePolicyPopup(_ popup: NSPopUpButton, action: Selector) {
        popup.removeAllItems()
        for preset in SandboxPolicyPreset.allCases {
            popup.addItem(withTitle: preset.shortLabel)
            popup.lastItem?.representedObject = preset.rawValue
        }
        popup.controlSize = .regular
        popup.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        popup.target = self
        popup.action = action
    }

    private func syncPolicyPopups(preset: SandboxPolicyPreset) {
        for popup in [quickPolicyPopup, drawerPolicyPopup] {
            if let idx = SandboxPolicyPreset.allCases.firstIndex(of: preset) {
                popup.selectItem(at: idx)
            }
        }
    }

    private func configurePermButton(_ btn: NSButton, action: Selector) {
        btn.isBordered = false
        btn.imagePosition = .imageLeading
        btn.target = self
        btn.action = action
    }

    private func updatePermissionButton(_ btn: NSButton, label: String, granted: Bool) {
        let color = granted ? DivePalette.okGreen : DivePalette.amberIcon
        let sym = granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
        btn.image = NSImage(systemSymbolName: sym, accessibilityDescription: granted ? "\(label) granted" : "\(label) missing")
        btn.contentTintColor = color
        btn.attributedTitle = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: DivePalette.primaryText
        ])
    }

    private func updateDisclosureButton(_ btn: NSButton, title: String, expanded: Bool) {
        let sym = expanded ? "chevron.down" : "chevron.right"
        let full = NSMutableAttributedString(string: "\(title) ", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: DivePalette.secondaryText
        ])
        if let img = NSImage(systemSymbolName: sym, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)) {
            let attach = NSTextAttachment()
            attach.image = img
            full.append(NSAttributedString(attachment: attach))
        }
        btn.attributedTitle = full
        btn.contentTintColor = DivePalette.secondaryText
    }

    private func statusColor(_ status: DiveStatus, preset: SandboxPolicyPreset) -> NSColor {
        switch status {
        case .idle: DivePalette.mutedText
        case .listening: NSColor(calibratedRed: 0.38, green: 0.65, blue: 0.98, alpha: 1.0)
        case .thinking: NSColor(calibratedRed: 0.48, green: 0.54, blue: 0.96, alpha: 1.0)
        case .acting: preset == .guideOnly ? DivePalette.cyan : DivePalette.accentBlue
        case .speaking: DivePalette.mint
        case .confirming: DivePalette.amberIcon
        case .paused: NSColor(calibratedRed: 0.92, green: 0.70, blue: 0.03, alpha: 1.0)
        case .blocked, .error: NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.27, alpha: 1.0)
        }
    }

    private func taskDotColor(_ rawStatus: String) -> NSColor {
        switch rawStatus {
        case "running": DivePalette.accentBlue
        case "paused": NSColor(calibratedRed: 0.92, green: 0.70, blue: 0.03, alpha: 1.0)
        case "confirming": DivePalette.amberIcon
        case "completed": DivePalette.okGreen
        case "blocked", "failed": NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.27, alpha: 1.0)
        default: DivePalette.mutedText
        }
    }

    private func collectPolicyFromUI(presetOverride: SandboxPolicyPreset? = nil) -> PolicyConfigPayload {
        var next = currentState.policy
        if let p = presetOverride {
            next.preset = p
        }
        let tokens = scopeField.stringValue
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if next.preset == .stayOnSite {
            next.allowedDomains = tokens
        } else if next.preset == .appScoped {
            next.allowedApps = tokens
        }
        next.maxSteps = max(1, min(50, stepCountStepper.integerValue))
        return next
    }

    private func resizeToFit(preserveTopEdge: Bool) {
        rootStack.layoutSubtreeIfNeeded()
        let targetHeight = max(52, rootStack.fittingSize.height)
        var frame = panel.frame
        if preserveTopEdge {
            let topY = frame.maxY
            frame.size = NSSize(width: hudWidth, height: targetHeight)
            frame.origin.y = topY - targetHeight
        } else {
            frame.size = NSSize(width: hudWidth, height: targetHeight)
        }
        panel.setFrame(frame, display: true)
    }

    private func positionTopCenter() {
        guard let screen = NSScreen.main else { return }
        let vis = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: vis.midX - hudWidth / 2, y: vis.maxY - panel.frame.height - 16))
    }

    // MARK: - Actions

    @objc private func primaryClicked() {
        let text = promptField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty && currentState.hasActiveRun && currentState.steeringTaskId == nil {
            delegate?.hudDidClickStop()
            return
        }
        guard !text.isEmpty else { return }
        let policy = collectPolicyFromUI()
        let steerId = currentState.steeringTaskId
        promptField.stringValue = ""
        delegate?.hudDidSubmitPrompt(text, spawnMode: currentState.spawnMode, policy: policy, steeringTaskId: steerId)
    }

    @objc private func expandToggled() {
        setExpanded(!isExpanded)
    }

    @objc private func quickPolicyChanged() {
        guard let raw = quickPolicyPopup.selectedItem?.representedObject as? String,
              let preset = SandboxPolicyPreset(rawValue: raw) else { return }
        let updated = collectPolicyFromUI(presetOverride: preset)
        delegate?.hudDidUpdatePolicy(updated)
    }

    @objc private func drawerPolicyChanged() {
        guard let raw = drawerPolicyPopup.selectedItem?.representedObject as? String,
              let preset = SandboxPolicyPreset(rawValue: raw) else { return }
        let updated = collectPolicyFromUI(presetOverride: preset)
        delegate?.hudDidUpdatePolicy(updated)
    }

    @objc private func spawnModeChanged() {
        let next: TaskSpawnMode = spawnModeControl.selectedSegment == 0 ? .oneTurn : .longRunning
        delegate?.hudDidSelectSpawnMode(next)
    }

    @objc private func stepCapChanged() {
        let updated = collectPolicyFromUI()
        stepCountLabel.stringValue = "Max \(updated.maxSteps) steps"
        delegate?.hudDidUpdatePolicy(updated)
    }

    @objc private func scopeEdited() {
        delegate?.hudDidUpdatePolicy(collectPolicyFromUI())
    }

    @objc private func taskRowAction(_ sender: NSButton) {
        guard let idStr = sender.identifier?.rawValue else { return }
        let parts = idStr.split(separator: "|", maxSplits: 1)
        guard parts.count == 2 else { return }
        let action = String(parts[0])
        let taskId = String(parts[1])
        if action == "steer" {
            delegate?.hudDidBeginSteer(taskId: taskId)
            focusDraftField()
        } else {
            delegate?.hudDidTaskAction(taskId: taskId, action: action)
        }
    }

    @objc private func cancelSteerClicked() {
        delegate?.hudDidCancelSteer()
    }

    @objc private func toggleVoiceDrawer() {
        setVoiceDrawerOpen(!voiceDrawerOpen)
    }

    @objc private func togglePermDrawer() {
        setPermissionsDrawerOpen(!permDrawerOpen)
    }

    @objc private func voiceModeChanged() {
        delegate?.hudDidSelectVoiceMode(voiceModeControl.selectedSegment == 0 ? .ptt : .vad)
    }

    @objc private func pttToggled() {
        delegate?.hudDidSetPTTActive(!currentState.pttActive)
    }

    @objc private func muteToggled() {
        delegate?.hudDidToggleMute()
    }

    @objc private func ttsVoiceChanged() {
        guard let voiceId = ttsVoicePopup.selectedItem?.representedObject as? String else { return }
        delegate?.hudDidSelectTTSVoice(voiceId)
    }

    @objc private func ttsRateChanged() {
        let rate = (Double(PCMDecoder.clampRate(ttsRateStepper.doubleValue)) * 20.0).rounded() / 20.0
        ttsRateLabel.stringValue = String(format: "%.2fx", rate)
        delegate?.hudDidChangeTTSRate(rate)
    }

    @objc private func ttsMuteToggled() {
        delegate?.hudDidToggleTTSMute()
    }

    @objc private func ttsStopClicked() {
        delegate?.hudDidClickTTSStop()
    }

    @objc private func confirmDenyClicked() {
        guard let id = currentConfirmId else { return }
        delegate?.hudDidRespondConfirm(confirmId: id, decision: "reject")
    }

    @objc private func confirmStopClicked() {
        guard let id = currentConfirmId else { return }
        delegate?.hudDidRespondConfirm(confirmId: id, decision: "reject_and_stop")
    }

    @objc private func confirmAllowClicked() {
        guard let id = currentConfirmId else { return }
        delegate?.hudDidRespondConfirm(confirmId: id, decision: "approve")
    }

    @objc private func openScreenPerm() { delegate?.hudDidClickPermission(.screenRecording) }
    @objc private func openAccessPerm() { delegate?.hudDidClickPermission(.accessibility) }
    @objc private func openMicPerm() { delegate?.hudDidClickPermission(.microphone) }
}
