import AppKit
import Foundation

public struct HUDViewState: Sendable {
    public var status: DiveStatus = .idle
    public var mode: DiveMode = .guide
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
    public var auditEntries: [AuditWireEntry] = []
    public var warning: String = ""

    public init() {}
}

public protocol DiveHUDDelegate: AnyObject {
    @MainActor func hudDidSelectMode(_ mode: DiveMode)
    @MainActor func hudDidSelectVoiceMode(_ voiceMode: VoiceMode)
    @MainActor func hudDidSelectActionSpeed(_ speed: ActionSpeed)
    @MainActor func hudDidToggleMute()
    @MainActor func hudDidSetPTTActive(_ active: Bool)
    @MainActor func hudDidSelectTTSVoice(_ voiceId: String)
    @MainActor func hudDidChangeTTSRate(_ rate: Double)
    @MainActor func hudDidToggleTTSMute()
    @MainActor func hudDidClickTTSStop()
    @MainActor func hudDidClickStop()
    @MainActor func hudDidSubmitText(_ text: String)
    @MainActor func hudDidRespondConfirm(confirmId: String, decision: String)
    @MainActor func hudDidClickPermission(_ kind: PermissionKind)
    @MainActor func hudDidRequestAuditRefresh()
}

/// Non-activating borderless floating NSPanel that can become key when the user
/// presses `Cmd+D` or clicks the draft text field, while remaining excluded from
/// ScreenCaptureKit captures (`sharingType = .none`).
private final class FloatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
public final class DiveHUD: NSObject, NSTextFieldDelegate {
    public let panel: NSPanel
    public weak var delegate: DiveHUDDelegate?

    private let effectView = NSVisualEffectView()
    private let rootStack = NSStackView()

    private let statusDot = NSView()
    private let statusLabel = NSTextField(labelWithString: "Idle")
    private let dryRunBadge = NSTextField(labelWithString: "Dry run")
    private let modeControl = NSSegmentedControl(labels: ["Guide", "Act"], trackingMode: .selectOne, target: nil, action: nil)
    private let pttButton = NSButton(title: "PTT", target: nil, action: nil)
    private let muteButton = NSButton()
    private let stopButton = NSButton(title: "Stop", target: nil, action: nil)
    private let expandButton = NSButton()

    private let confirmContainer = NSView()
    private let confirmTitleLabel = NSTextField(wrappingLabelWithString: "")
    private let confirmMetaLabel = NSTextField(labelWithString: "")
    private let confirmRejectButton = NSButton(title: "Reject", target: nil, action: nil)
    private let confirmRejectStopButton = NSButton(title: "Reject & Stop", target: nil, action: nil)
    private let confirmApproveButton = NSButton(title: "Approve", target: nil, action: nil)

    private let drawerContainer = NSStackView()
    private let speedControl = NSSegmentedControl(labels: ["Deliberate", "Balanced", "Fast"], trackingMode: .selectOne, target: nil, action: nil)
    private let voiceControl = NSSegmentedControl(labels: ["PTT", "VAD"], trackingMode: .selectOne, target: nil, action: nil)
    private let ttsVoicePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let ttsRateStepper = NSStepper()
    private let ttsRateLabel = NSTextField(labelWithString: "1.00x")
    private let ttsMuteButton = NSButton()
    private let ttsStopButton = NSButton()
    private let micWarningPill = NSView()
    private let micWarningLabel = NSTextField(labelWithString: "")
    private let connLabel = NSTextField(labelWithString: "Bridge offline")
    private let transcriptLabel = NSTextField(wrappingLabelWithString: "Ready for voice or text input.")
    private let agentLabel = NSTextField(wrappingLabelWithString: "")
    private let draftField = NSTextField()
    private let sendButton = NSButton(title: "Send", target: nil, action: nil)
    private let permScreenButton = NSButton(title: "Screen", target: nil, action: nil)
    private let permAccessButton = NSButton(title: "Access", target: nil, action: nil)
    private let permMicButton = NSButton(title: "Mic", target: nil, action: nil)
    private let auditToggleButton = NSButton(title: "Recent actions", target: nil, action: nil)
    private let auditScroll = NSScrollView()
    private let auditTextView = NSTextView()

    private var isExpanded = false
    private var showAudit = false
    private var currentState = HUDViewState()
    private var currentConfirmId: String?

    private let hudWidth: CGFloat = 468

    public override init() {
        let initialFrame = NSRect(x: 40, y: 40, width: 468, height: 52)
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

        super.init()
        buildUI()
        positionTopCenter()
        applyState(currentState)
    }

    public var windowNumber: Int { panel.windowNumber }
    public var isDraftFieldFocused: Bool {
        guard let editor = draftField.currentEditor() else { return false }
        return panel.firstResponder === editor || panel.firstResponder === draftField
    }

    public func show() {
        panel.orderFrontRegardless()
    }

    public func hide() {
        panel.orderOut(nil)
    }

    public func setExpanded(_ expanded: Bool) {
        isExpanded = expanded
        drawerContainer.isHidden = !expanded
        let symbol = expanded ? "chevron.up" : "chevron.down"
        expandButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: expanded ? "Collapse" : "Expand")
        resizeToFit(preserveTopEdge: true)
    }

    public func focusDraftField() {
        if !isExpanded {
            setExpanded(true)
        }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeFirstResponder(draftField)
    }

    public func clearDraftField() {
        draftField.stringValue = ""
    }

    public func setShowAudit(_ visible: Bool) {
        showAudit = visible
        auditScroll.isHidden = !visible
        updateAuditToggleTitle(visible: visible)
        if visible {
            delegate?.hudDidRequestAuditRefresh()
        }
        resizeToFit(preserveTopEdge: true)
    }

    private func updateAuditToggleTitle(visible: Bool) {
        auditToggleButton.attributedTitle = NSAttributedString(
            string: visible ? "Hide actions" : "Recent actions",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor(calibratedWhite: 0.94, alpha: 1.0)
            ]
        )
    }

    public func applyState(_ state: HUDViewState) {
        currentState = state

        statusDot.layer?.backgroundColor = statusColor(state.status).cgColor
        statusLabel.stringValue = state.status.displayName
        dryRunBadge.isHidden = !state.dryRun

        modeControl.selectedSegment = state.mode == .guide ? 0 : 1
        voiceControl.selectedSegment = state.voiceMode == .ptt ? 0 : 1
        switch state.actionSpeed {
        case .deliberate: speedControl.selectedSegment = 0
        case .balanced: speedControl.selectedSegment = 1
        case .fast: speedControl.selectedSegment = 2
        }

        pttButton.isHidden = state.voiceMode != .ptt
        pttButton.title = state.pttActive ? "Listening" : "PTT"
        pttButton.contentTintColor = state.pttActive ? NSColor.systemBlue : NSColor.labelColor

        let micSymbol = state.muted ? "mic.slash.fill" : "mic.fill"
        muteButton.image = NSImage(systemSymbolName: micSymbol, accessibilityDescription: state.muted ? "Unmute" : "Mute")
        muteButton.contentTintColor = state.muted ? NSColor.systemRed : NSColor.secondaryLabelColor

        let connParts: [String] = [
            state.bridgeConnected ? "Bridge connected" : "Bridge offline",
            state.modelReady ? "NOCA ready" : "Model idle",
            state.asrReady ? "TinyASR ready" : (state.asrDegradedReason.isEmpty ? "ASR offline" : "ASR off"),
            state.ttsReady ? "NeuTTS ready" : (state.ttsDegradedReason.isEmpty ? "TTS offline" : "TTS off")
        ]
        connLabel.stringValue = connParts.joined(separator: "  |  ")

        let usableVoices = state.ttsVoices.filter { $0.installed != false }
        let displayedVoices = usableVoices.isEmpty ? kDefaultTTSVoices : usableVoices
        let desiredIds = displayedVoices.map(\.id)
        let existingIds = ttsVoicePopup.itemArray.compactMap { $0.representedObject as? String }
        if existingIds != desiredIds {
            ttsVoicePopup.removeAllItems()
            for v in displayedVoices {
                ttsVoicePopup.addItem(withTitle: v.label)
                ttsVoicePopup.lastItem?.representedObject = v.id
            }
        }
        if let idx = desiredIds.firstIndex(of: state.ttsVoice) {
            ttsVoicePopup.selectItem(at: idx)
        }
        let clampedRate = Double(PCMDecoder.clampRate(state.ttsRate))
        let roundedRate = (clampedRate * 20.0).rounded() / 20.0
        ttsRateStepper.doubleValue = roundedRate
        ttsRateLabel.stringValue = String(format: "%.2fx", roundedRate)

        let spkSymbol = state.ttsMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
        ttsMuteButton.image = NSImage(systemSymbolName: spkSymbol, accessibilityDescription: state.ttsMuted ? "Unmute voice output" : "Mute voice output")
        ttsMuteButton.contentTintColor = state.ttsMuted ? NSColor.systemRed : NSColor.secondaryLabelColor
        ttsStopButton.isHidden = !state.ttsSpeaking

        if !state.micSilentWarning.isEmpty {
            micWarningLabel.stringValue = state.micSilentWarning
            micWarningPill.isHidden = false
        } else {
            micWarningPill.isHidden = true
        }

        if !state.transcriptPartial.isEmpty {
            transcriptLabel.stringValue = state.transcriptPartial
            transcriptLabel.textColor = NSColor.secondaryLabelColor
        } else if !state.transcriptFinal.isEmpty {
            transcriptLabel.stringValue = state.transcriptFinal
            transcriptLabel.textColor = NSColor.labelColor
        } else {
            transcriptLabel.stringValue = state.voiceMode == .ptt ? "Hold or tap PTT to speak, or press Cmd+D to type." : "Continuous VAD listening active."
            transcriptLabel.textColor = NSColor.tertiaryLabelColor
        }

        if !state.agentText.isEmpty {
            agentLabel.stringValue = state.agentText
            agentLabel.textColor = NSColor(calibratedRed: 0.35, green: 0.80, blue: 0.98, alpha: 1.0)
            agentLabel.isHidden = false
        } else if !state.warning.isEmpty {
            agentLabel.stringValue = state.warning
            agentLabel.textColor = NSColor.systemYellow
            agentLabel.isHidden = false
        } else {
            agentLabel.isHidden = true
        }

        updatePermissionPill(permScreenButton, label: "Screen", granted: state.permissions.screenRecording)
        updatePermissionPill(permAccessButton, label: "Access", granted: state.permissions.accessibility)
        updatePermissionPill(permMicButton, label: "Mic", granted: state.permissions.microphoneGranted)

        if let confirm = state.pendingConfirm {
            currentConfirmId = confirm.confirmId
            confirmContainer.isHidden = false
            confirmTitleLabel.stringValue = confirm.summary
            let flagNote = confirm.untrustedScreenFlag == true ? "  |  Untrusted screen text detected" : ""
            confirmMetaLabel.stringValue = "\(confirm.riskTier)  |  Default reject in \(max(0, state.confirmRemainingSeconds))s\(flagNote)"
        } else {
            currentConfirmId = nil
            confirmContainer.isHidden = true
        }

        renderAuditEntries(state.auditEntries)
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

    private func buildUI() {
        effectView.frame = NSRect(x: 0, y: 0, width: hudWidth, height: 52)
        effectView.autoresizingMask = [.width, .height]
        effectView.material = .hudWindow
        effectView.state = .active
        effectView.blendingMode = .behindWindow
        effectView.wantsLayer = true
        effectView.layer?.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.11, alpha: 0.88).cgColor
        effectView.layer?.cornerRadius = 14
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 1
        effectView.layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.14).cgColor
        effectView.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = effectView

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 8
        rootStack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        effectView.addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: effectView.topAnchor),
            rootStack.bottomAnchor.constraint(lessThanOrEqualTo: effectView.bottomAnchor),
            rootStack.widthAnchor.constraint(equalToConstant: hudWidth)
        ])

        let headerRow = buildHeaderRow()
        rootStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalToConstant: hudWidth - 24).isActive = true

        buildConfirmBar()
        rootStack.addArrangedSubview(confirmContainer)
        confirmContainer.widthAnchor.constraint(equalToConstant: hudWidth - 24).isActive = true

        buildDrawer()
        rootStack.addArrangedSubview(drawerContainer)
        drawerContainer.widthAnchor.constraint(equalToConstant: hudWidth - 24).isActive = true
    }

    private func buildHeaderRow() -> NSStackView {
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4.5
        statusDot.layer?.backgroundColor = NSColor.systemGray.cgColor
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 9),
            statusDot.heightAnchor.constraint(equalToConstant: 9)
        ])

        statusLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        statusLabel.textColor = .labelColor
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)

        dryRunBadge.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
        dryRunBadge.textColor = NSColor(calibratedRed: 0.98, green: 0.75, blue: 0.14, alpha: 1.0)
        dryRunBadge.setContentHuggingPriority(.required, for: .horizontal)
        dryRunBadge.isHidden = true

        modeControl.segmentStyle = .rounded
        modeControl.controlSize = .small
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.setWidth(52, forSegment: 0)
        modeControl.setWidth(44, forSegment: 1)

        pttButton.bezelStyle = .rounded
        pttButton.controlSize = .small
        pttButton.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        pttButton.target = self
        pttButton.action = #selector(pttToggled)

        muteButton.isBordered = false
        muteButton.imagePosition = .imageOnly
        muteButton.target = self
        muteButton.action = #selector(muteToggled)
        muteButton.translatesAutoresizingMaskIntoConstraints = false
        muteButton.widthAnchor.constraint(equalToConstant: 24).isActive = true

        stopButton.bezelStyle = .rounded
        stopButton.controlSize = .small
        stopButton.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        stopButton.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "Stop")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.white]))
        stopButton.imagePosition = .imageLeading
        stopButton.bezelColor = NSColor(calibratedRed: 0.72, green: 0.18, blue: 0.18, alpha: 1.0)
        stopButton.contentTintColor = .white
        stopButton.attributedTitle = NSAttributedString(string: "Stop", attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ])
        stopButton.target = self
        stopButton.action = #selector(stopClicked)

        expandButton.isBordered = false
        expandButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "Expand")
        expandButton.imagePosition = .imageOnly
        expandButton.contentTintColor = NSColor.secondaryLabelColor
        expandButton.target = self
        expandButton.action = #selector(expandToggled)
        expandButton.translatesAutoresizingMaskIntoConstraints = false
        expandButton.widthAnchor.constraint(equalToConstant: 22).isActive = true

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [statusDot, statusLabel, dryRunBadge, spacer, modeControl, pttButton, muteButton, stopButton, expandButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 30).isActive = true
        return row
    }

    private func buildConfirmBar() {
        confirmContainer.wantsLayer = true
        confirmContainer.layer?.cornerRadius = 10
        confirmContainer.layer?.backgroundColor = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 0.14).cgColor
        confirmContainer.layer?.borderWidth = 1
        confirmContainer.layer?.borderColor = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 0.55).cgColor
        confirmContainer.isHidden = true
        confirmContainer.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Confirmation required")
        icon.contentTintColor = NSColor(calibratedRed: 0.98, green: 0.72, blue: 0.16, alpha: 1.0)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 16).isActive = true

        confirmTitleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        confirmTitleLabel.textColor = .white
        confirmTitleLabel.lineBreakMode = .byWordWrapping

        confirmMetaLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        confirmMetaLabel.textColor = NSColor(calibratedRed: 0.98, green: 0.85, blue: 0.52, alpha: 1.0)

        confirmRejectButton.bezelStyle = .rounded
        confirmRejectButton.controlSize = .small
        confirmRejectButton.target = self
        confirmRejectButton.action = #selector(confirmRejectClicked)

        confirmRejectStopButton.bezelStyle = .rounded
        confirmRejectStopButton.controlSize = .small
        confirmRejectStopButton.target = self
        confirmRejectStopButton.action = #selector(confirmRejectStopClicked)

        confirmApproveButton.bezelStyle = .rounded
        confirmApproveButton.controlSize = .small
        confirmApproveButton.keyEquivalent = ""
        confirmApproveButton.bezelColor = NSColor(calibratedRed: 0.12, green: 0.56, blue: 0.28, alpha: 1.0)
        confirmApproveButton.contentTintColor = .white
        confirmApproveButton.attributedTitle = NSAttributedString(string: "Approve", attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ])
        confirmApproveButton.target = self
        confirmApproveButton.action = #selector(confirmApproveClicked)

        let btnRow = NSStackView(views: [confirmRejectButton, confirmRejectStopButton, confirmApproveButton])
        btnRow.orientation = .horizontal
        btnRow.spacing = 6

        let topRow = NSStackView(views: [icon, confirmTitleLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .top
        topRow.spacing = 6

        let inner = NSStackView(views: [topRow, confirmMetaLabel, btnRow])
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 5
        inner.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        inner.translatesAutoresizingMaskIntoConstraints = false
        confirmContainer.addSubview(inner)

        NSLayoutConstraint.activate([
            inner.leadingAnchor.constraint(equalTo: confirmContainer.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: confirmContainer.trailingAnchor),
            inner.topAnchor.constraint(equalTo: confirmContainer.topAnchor),
            inner.bottomAnchor.constraint(equalTo: confirmContainer.bottomAnchor)
        ])
    }

    private func buildDrawer() {
        drawerContainer.orientation = .vertical
        drawerContainer.alignment = .leading
        drawerContainer.spacing = 8
        drawerContainer.isHidden = true
        drawerContainer.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        drawerContainer.addArrangedSubview(divider)
        divider.widthAnchor.constraint(equalToConstant: hudWidth - 24).isActive = true

        let speedLabel = NSTextField(labelWithString: "Action speed")
        speedLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        speedLabel.textColor = .secondaryLabelColor
        speedControl.controlSize = .small
        speedControl.target = self
        speedControl.action = #selector(speedChanged)

        let voiceLabel = NSTextField(labelWithString: "Voice")
        voiceLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        voiceLabel.textColor = .secondaryLabelColor
        voiceControl.controlSize = .small
        voiceControl.target = self
        voiceControl.action = #selector(voiceModeChanged)

        let spacer1 = NSView()
        let controlsRow = NSStackView(views: [speedLabel, speedControl, spacer1, voiceLabel, voiceControl])
        controlsRow.orientation = .horizontal
        controlsRow.alignment = .centerY
        controlsRow.spacing = 6
        drawerContainer.addArrangedSubview(controlsRow)
        controlsRow.widthAnchor.constraint(equalToConstant: hudWidth - 24).isActive = true

        let ttsLabel = NSTextField(labelWithString: "Output")
        ttsLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        ttsLabel.textColor = .secondaryLabelColor

        ttsVoicePopup.controlSize = .small
        ttsVoicePopup.font = NSFont.systemFont(ofSize: 11.5)
        ttsVoicePopup.target = self
        ttsVoicePopup.action = #selector(ttsVoiceChanged)
        ttsVoicePopup.widthAnchor.constraint(equalToConstant: 122).isActive = true

        ttsRateStepper.controlSize = .small
        ttsRateStepper.minValue = Double(PCMDecoder.minRate)
        ttsRateStepper.maxValue = Double(PCMDecoder.maxRate)
        ttsRateStepper.increment = 0.05
        ttsRateStepper.valueWraps = false
        ttsRateStepper.doubleValue = 1.0
        ttsRateStepper.target = self
        ttsRateStepper.action = #selector(ttsRateChanged)

        ttsRateLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        ttsRateLabel.textColor = .labelColor
        ttsRateLabel.alignment = .right
        ttsRateLabel.widthAnchor.constraint(equalToConstant: 38).isActive = true

        ttsMuteButton.isBordered = false
        ttsMuteButton.imagePosition = .imageOnly
        ttsMuteButton.target = self
        ttsMuteButton.action = #selector(ttsMuteToggled)
        ttsMuteButton.widthAnchor.constraint(equalToConstant: 24).isActive = true

        ttsStopButton.isBordered = false
        ttsStopButton.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "Stop speaking")
        ttsStopButton.imagePosition = .imageOnly
        ttsStopButton.contentTintColor = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 1.0)
        ttsStopButton.target = self
        ttsStopButton.action = #selector(ttsStopClicked)
        ttsStopButton.widthAnchor.constraint(equalToConstant: 22).isActive = true
        ttsStopButton.isHidden = true

        let ttsSpacer = NSView()
        let ttsRow = NSStackView(views: [ttsLabel, ttsVoicePopup, ttsRateLabel, ttsRateStepper, ttsSpacer, ttsStopButton, ttsMuteButton])
        ttsRow.orientation = .horizontal
        ttsRow.alignment = .centerY
        ttsRow.spacing = 6
        drawerContainer.addArrangedSubview(ttsRow)
        ttsRow.widthAnchor.constraint(equalToConstant: hudWidth - 24).isActive = true

        micWarningPill.wantsLayer = true
        micWarningPill.layer?.cornerRadius = 8
        micWarningPill.layer?.backgroundColor = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 0.16).cgColor
        micWarningPill.layer?.borderWidth = 1
        micWarningPill.layer?.borderColor = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 0.60).cgColor
        micWarningPill.isHidden = true
        micWarningPill.translatesAutoresizingMaskIntoConstraints = false

        let micWarnIcon = NSImageView()
        micWarnIcon.image = NSImage(systemSymbolName: "mic.badge.xmark", accessibilityDescription: "Silent microphone")
        micWarnIcon.contentTintColor = NSColor(calibratedRed: 0.98, green: 0.72, blue: 0.16, alpha: 1.0)
        micWarnIcon.widthAnchor.constraint(equalToConstant: 14).isActive = true
        micWarnIcon.heightAnchor.constraint(equalToConstant: 14).isActive = true

        micWarningLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        micWarningLabel.textColor = NSColor(calibratedRed: 0.98, green: 0.85, blue: 0.52, alpha: 1.0)

        let micWarnStack = NSStackView(views: [micWarnIcon, micWarningLabel])
        micWarnStack.orientation = .horizontal
        micWarnStack.alignment = .centerY
        micWarnStack.spacing = 6
        micWarnStack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        micWarnStack.translatesAutoresizingMaskIntoConstraints = false
        micWarningPill.addSubview(micWarnStack)
        NSLayoutConstraint.activate([
            micWarnStack.leadingAnchor.constraint(equalTo: micWarningPill.leadingAnchor),
            micWarnStack.trailingAnchor.constraint(equalTo: micWarningPill.trailingAnchor),
            micWarnStack.topAnchor.constraint(equalTo: micWarningPill.topAnchor),
            micWarnStack.bottomAnchor.constraint(equalTo: micWarningPill.bottomAnchor)
        ])
        drawerContainer.addArrangedSubview(micWarningPill)
        micWarningPill.widthAnchor.constraint(equalToConstant: hudWidth - 24).isActive = true

        connLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        connLabel.textColor = .tertiaryLabelColor
        drawerContainer.addArrangedSubview(connLabel)

        transcriptLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        transcriptLabel.maximumNumberOfLines = 3
        transcriptLabel.preferredMaxLayoutWidth = hudWidth - 24
        drawerContainer.addArrangedSubview(transcriptLabel)

        agentLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        agentLabel.textColor = NSColor.systemCyan
        agentLabel.maximumNumberOfLines = 2
        agentLabel.preferredMaxLayoutWidth = hudWidth - 24
        agentLabel.isHidden = true
        drawerContainer.addArrangedSubview(agentLabel)

        draftField.placeholderString = "Send instruction or fast command (Cmd+D)"
        draftField.font = NSFont.systemFont(ofSize: 12.5)
        draftField.bezelStyle = .roundedBezel
        draftField.focusRingType = .default
        draftField.delegate = self
        draftField.target = self
        draftField.action = #selector(submitDraft)

        sendButton.bezelStyle = .rounded
        sendButton.controlSize = .small
        sendButton.target = self
        sendButton.action = #selector(submitDraft)

        let inputRow = NSStackView(views: [draftField, sendButton])
        inputRow.orientation = .horizontal
        inputRow.alignment = .centerY
        inputRow.spacing = 6
        drawerContainer.addArrangedSubview(inputRow)
        inputRow.widthAnchor.constraint(equalToConstant: hudWidth - 24).isActive = true

        configurePermissionButton(permScreenButton, action: #selector(openScreenPerm))
        configurePermissionButton(permAccessButton, action: #selector(openAccessPerm))
        configurePermissionButton(permMicButton, action: #selector(openMicPerm))

        auditToggleButton.bezelStyle = .inline
        auditToggleButton.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        updateAuditToggleTitle(visible: false)
        auditToggleButton.target = self
        auditToggleButton.action = #selector(toggleAudit)

        let permSpacer = NSView()
        let permRow = NSStackView(views: [permScreenButton, permAccessButton, permMicButton, permSpacer, auditToggleButton])
        permRow.orientation = .horizontal
        permRow.alignment = .centerY
        permRow.spacing = 6
        drawerContainer.addArrangedSubview(permRow)
        permRow.widthAnchor.constraint(equalToConstant: hudWidth - 24).isActive = true

        auditTextView.isEditable = false
        auditTextView.isSelectable = true
        auditTextView.drawsBackground = false
        auditTextView.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        auditTextView.textColor = .secondaryLabelColor
        auditTextView.textContainerInset = NSSize(width: 6, height: 6)

        auditScroll.hasVerticalScroller = true
        auditScroll.drawsBackground = true
        auditScroll.backgroundColor = NSColor(calibratedWhite: 0.05, alpha: 0.45)
        auditScroll.borderType = .bezelBorder
        auditScroll.documentView = auditTextView
        auditScroll.isHidden = true
        auditScroll.translatesAutoresizingMaskIntoConstraints = false
        auditScroll.heightAnchor.constraint(equalToConstant: 86).isActive = true
        drawerContainer.addArrangedSubview(auditScroll)
        auditScroll.widthAnchor.constraint(equalToConstant: hudWidth - 24).isActive = true

        let shortcutHint = NSTextField(labelWithString: "Ctrl+Space session  |  Cmd+D text  |  Esc x2 abort")
        shortcutHint.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        shortcutHint.textColor = .tertiaryLabelColor
        drawerContainer.addArrangedSubview(shortcutHint)
    }

    private func configurePermissionButton(_ btn: NSButton, action: Selector) {
        btn.bezelStyle = .inline
        btn.controlSize = .small
        btn.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        btn.imagePosition = .imageLeading
        btn.target = self
        btn.action = action
    }

    private func updatePermissionPill(_ btn: NSButton, label: String, granted: Bool) {
        let color = granted ? NSColor(calibratedRed: 0.20, green: 0.80, blue: 0.45, alpha: 1.0) : NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 1.0)
        let icon = granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
        btn.image = NSImage(systemSymbolName: icon, accessibilityDescription: granted ? "\(label) granted" : "\(label) missing")
        btn.contentTintColor = color
        btn.attributedTitle = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: color
        ])
    }

    private func renderAuditEntries(_ entries: [AuditWireEntry]) {
        guard !entries.isEmpty else {
            auditTextView.string = "No recorded actions yet. Raw video and audio are never retained."
            return
        }
        let lines = entries.prefix(40).map { entry -> String in
            let route = entry.route ?? "-"
            let latency = entry.latencyMs.map { String(format: "%.0fms", $0) } ?? "--"
            let statusMark = (entry.ok == false) ? "ERR" : "OK "
            return "\(statusMark) [\(route)] \(entry.eventType): \(entry.summary) (\(latency))"
        }
        auditTextView.string = lines.joined(separator: "\n")
    }

    private func statusColor(_ status: DiveStatus) -> NSColor {
        switch status {
        case .idle: .systemGray
        case .listening: .systemBlue
        case .thinking: .systemIndigo
        case .acting: .systemGreen
        case .speaking: NSColor(calibratedRed: 0.16, green: 0.80, blue: 0.68, alpha: 1.0)
        case .confirming: NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 1.0)
        case .paused: .systemYellow
        case .blocked, .error: .systemRed
        }
    }

    private func resizeToFit(preserveTopEdge: Bool) {
        rootStack.layoutSubtreeIfNeeded()
        let targetHeight = max(50, rootStack.fittingSize.height)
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
        let x = vis.midX - hudWidth / 2
        let y = vis.maxY - panel.frame.height - 14
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    @objc private func modeChanged() {
        delegate?.hudDidSelectMode(modeControl.selectedSegment == 0 ? .guide : .act)
    }

    @objc private func voiceModeChanged() {
        delegate?.hudDidSelectVoiceMode(voiceControl.selectedSegment == 0 ? .ptt : .vad)
    }

    @objc private func speedChanged() {
        let speed: ActionSpeed = switch speedControl.selectedSegment {
        case 0: .deliberate
        case 2: .fast
        default: .balanced
        }
        delegate?.hudDidSelectActionSpeed(speed)
    }

    @objc private func pttToggled() {
        delegate?.hudDidSetPTTActive(!currentState.pttActive)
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

    @objc private func muteToggled() {
        delegate?.hudDidToggleMute()
    }

    @objc private func stopClicked() {
        delegate?.hudDidClickStop()
    }

    @objc private func expandToggled() {
        setExpanded(!isExpanded)
    }

    @objc private func submitDraft() {
        let text = draftField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draftField.stringValue = ""
        delegate?.hudDidSubmitText(text)
    }

    @objc private func confirmRejectClicked() {
        guard let id = currentConfirmId else { return }
        delegate?.hudDidRespondConfirm(confirmId: id, decision: "reject")
    }

    @objc private func confirmRejectStopClicked() {
        guard let id = currentConfirmId else { return }
        delegate?.hudDidRespondConfirm(confirmId: id, decision: "reject_and_stop")
    }

    @objc private func confirmApproveClicked() {
        guard let id = currentConfirmId else { return }
        delegate?.hudDidRespondConfirm(confirmId: id, decision: "approve")
    }

    @objc private func openScreenPerm() { delegate?.hudDidClickPermission(.screenRecording) }
    @objc private func openAccessPerm() { delegate?.hudDidClickPermission(.accessibility) }
    @objc private func openMicPerm() { delegate?.hudDidClickPermission(.microphone) }

    @objc private func toggleAudit() {
        setShowAudit(!showAudit)
    }
}
