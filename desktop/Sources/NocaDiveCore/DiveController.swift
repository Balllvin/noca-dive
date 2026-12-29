import AppKit
import CoreGraphics
import Foundation

public struct DiveLaunchOptions: Sendable {
    public var dryRun: Bool = false
    public var noAudio: Bool = false
    public var fastIPC: Bool = false
    public var mode: DiveMode = .guide
    public var voiceMode: VoiceMode = .ptt
    public var actionSpeed: ActionSpeed = .balanced
    public var socketPath: String = BridgeClient.defaultSocketPath
    public var binSocketPath: String = FastBinaryClient.defaultSocketPath
    public var frameShmName: String? = ProcessInfo.processInfo.environment["NOCA_DIVE_FRAME_SHM"]
    public var ttsShmName: String? = ProcessInfo.processInfo.environment["NOCA_DIVE_TTS_SHM"]
    public var snapshotDir: String?
    public var exitAfterSeconds: TimeInterval?

    public init() {}

    public static func parse(arguments: [String]) -> DiveLaunchOptions {
        var opts = DiveLaunchOptions()
        var i = 1
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "--dry-run":
                opts.dryRun = true
            case "--no-audio":
                opts.noAudio = true
            case "--fast-ipc":
                opts.fastIPC = true
            case "--mode":
                if i + 1 < arguments.count, let m = DiveMode(rawValue: arguments[i + 1].lowercased()) {
                    opts.mode = m
                    i += 1
                }
            case "--voice":
                if i + 1 < arguments.count, let v = VoiceMode(rawValue: arguments[i + 1].lowercased()) {
                    opts.voiceMode = v
                    i += 1
                }
            case "--speed":
                if i + 1 < arguments.count, let s = ActionSpeed(rawValue: arguments[i + 1].lowercased()) {
                    opts.actionSpeed = s
                    i += 1
                }
            case "--socket":
                if i + 1 < arguments.count {
                    opts.socketPath = arguments[i + 1]
                    i += 1
                }
            case "--bin-socket":
                if i + 1 < arguments.count {
                    opts.binSocketPath = arguments[i + 1]
                    opts.fastIPC = true
                    i += 1
                }
            case "--frame-shm":
                if i + 1 < arguments.count {
                    opts.frameShmName = arguments[i + 1]
                    i += 1
                }
            case "--tts-shm":
                if i + 1 < arguments.count {
                    opts.ttsShmName = arguments[i + 1]
                    i += 1
                }
            case "--snapshot-dir":
                if i + 1 < arguments.count {
                    opts.snapshotDir = arguments[i + 1]
                    i += 1
                }
            case "--exit-after":
                if i + 1 < arguments.count, let secs = Double(arguments[i + 1]), secs > 0 {
                    opts.exitAfterSeconds = secs
                    i += 1
                }
            default:
                break
            }
            i += 1
        }
        return opts
    }
}

@MainActor
public final class DiveController: NSObject, DiveHUDDelegate {
    private let options: DiveLaunchOptions
    private var mapping: CaptureMapping
    private let hud: DiveHUD
    private let overlay: OverlayWindow
    private let capture = ScreenCaptureEngine()
    private let executor = ActionExecutor()
    private let inputGuard = InputGuard()
    private let audioPlayer: AudioPlayer
    private let bridge: BridgeClient
    private let fastClient: FastBinaryClient
    private var frameShm: ShmFrameRegion?
    private var ttsShm: ShmPcmRing?
    private var statusItem: NSStatusItem?

    private var state = HUDViewState()
    private var sessionActive = false
    private var frameCounter: Int64 = 0
    private var confirmTimer: Timer?
    private var activeBatchId: String = ""
    private var localAuditSeq: Int64 = 0

    public init(options: DiveLaunchOptions) {
        self.options = options
        self.mapping = ScreenCaptureEngine.displayMapping()
        self.hud = DiveHUD()
        self.overlay = OverlayWindow(mapping: mapping)
        self.audioPlayer = AudioPlayer(noAudio: options.noAudio)
        self.bridge = BridgeClient(socketPath: options.socketPath)
        self.fastClient = FastBinaryClient(socketPath: options.binSocketPath)
        super.init()

        state.mode = options.mode
        state.policy.preset = options.mode == .guide ? .guideOnly : .stayOnSite
        state.voiceMode = options.voiceMode
        state.actionSpeed = options.actionSpeed
        state.dryRun = options.dryRun
        state.permissions = PermissionDiagnostics.snapshot()

        hud.delegate = self
    }

    public func start() {
        setupMenuBarItem()
        wireCallbacks()

        hud.applyState(state)
        overlay.setState(status: state.status, mode: state.mode)
        overlay.show()
        hud.show()

        capture.setExcludedWindowNumbers([hud.windowNumber, overlay.windowNumber])
        attachShmIfConfigured(frameName: options.frameShmName, ttsName: options.ttsShmName)
        inputGuard.start()
        if options.fastIPC || FileManager.default.fileExists(atPath: options.binSocketPath) {
            fastClient.start()
        }
        bridge.start()

        if let dir = options.snapshotDir {
            Task { @MainActor in
                try? await self.writeVerificationSnapshots(to: dir)
                if let delay = self.options.exitAfterSeconds {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    NSApp.terminate(nil)
                }
            }
        } else if let delay = options.exitAfterSeconds {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                NSApp.terminate(nil)
            }
        }

        if state.permissions.screenRecording && !options.dryRun {
            startCaptureStream()
        }
    }

    public func shutdown() {
        confirmTimer?.invalidate()
        confirmTimer = nil
        audioPlayer.stopBargeIn()
        inputGuard.stop()
        fastClient.stop()
        bridge.send(type: "session.end", payload: SessionEndPayload(reason: "user_quit"))
        bridge.stop()
        capture.setShmFrameRegion(nil)
        frameShm = nil
        ttsShm = nil
        Task { await capture.stop() }
        overlay.hide()
        hud.hide()
    }

    private func setupMenuBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "NOCA Dive")
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Toggle HUD", action: #selector(menuToggleHUD), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Toggle Session (Ctrl+Space)", action: #selector(menuToggleSession), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Clear Annotations", action: #selector(menuClearInk), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit NOCA Dive", action: #selector(menuQuit), keyEquivalent: "q"))
        for menuItem in menu.items { menuItem.target = self }
        item.menu = menu
        statusItem = item
    }

    private func wireCallbacks() {
        executor.onSyntheticCursorMove = { [weak self] point in
            self?.inputGuard.updateSyntheticCursor(point)
        }
        executor.onExecutionStateChanged = { [weak self] executing, anchor in
            if executing {
                self?.inputGuard.beginExecution(anchor: anchor)
            } else {
                self?.inputGuard.endExecution()
            }
        }
        executor.inspectHandler = { [weak self] cmd, map in
            guard let self else { return .failure(ScreenCaptureError.noDisplayAvailable) }
            do {
                let x = cmd.x ?? 0
                let y = cmd.y ?? 0
                let w = cmd.width ?? 240
                let h = cmd.height ?? 160
                let crop = try await self.capture.inspect(x: x, y: y, width: w, height: h, displayId: map.displayId)
                let res = InspectResultPayload(
                    inspectId: cmd.cmdId ?? "ins_\(UUID().uuidString.prefix(8))",
                    sourceFrameId: "",
                    displayId: map.displayId,
                    ok: true,
                    error: "",
                    mimeType: crop.mime,
                    dataBase64: crop.data.base64EncodedString(),
                    coordinateScale: "pixels",
                    cropOriginXPx: x,
                    cropOriginYPx: y,
                    cropSourceWidthPx: w,
                    cropSourceHeightPx: h,
                    cropImageWidthPx: crop.widthPx,
                    cropImageHeightPx: crop.heightPx,
                    captureWidthPx: crop.mapping.captureWidthPx,
                    captureHeightPx: crop.mapping.captureHeightPx,
                    displayOriginXPt: Double(crop.mapping.displayLogicalBounds.minX),
                    displayOriginYPt: Double(crop.mapping.displayLogicalBounds.minY),
                    displayWidthPt: crop.mapping.logicalWidth,
                    displayHeightPt: crop.mapping.logicalHeight,
                    backingScale: crop.mapping.backingScale
                )
                self.bridge.send(type: "inspect.result", payload: res)
                return .success(())
            } catch {
                return .failure(error)
            }
        }

        inputGuard.onTakeoverAbort = { [weak self] reason in
            Task { @MainActor in self?.handleTakeoverAbort(reason) }
        }
        inputGuard.onToggleSession = { [weak self] in
            Task { @MainActor in self?.toggleSession() }
        }
        inputGuard.onToggleVoiceText = { [weak self] in
            Task { @MainActor in self?.hud.focusDraftField() }
        }

        capture.onFrame = { [weak self] frame in
            Task { @MainActor in self?.handleCapturedFrame(frame) }
        }
        capture.onShmFrameReady = { [weak self] meta in
            guard let self, self.fastClient.isConnected else { return }
            self.fastClient.sendFrameReady(meta)
        }
        let player = self.audioPlayer
        fastClient.onMessage = { [weak self] msg in
            switch msg {
            case .ttsPcmChunk(let hdr, let data):
                // Decode/enqueue directly on the IO thread for zero main-actor jitter.
                data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    _ = player.enqueueRawS16LE(
                        utteranceId: "u_\(hdr.utteranceId)",
                        ptr: base,
                        byteCount: raw.count,
                        sampleRate: Double(hdr.sampleRate),
                        channels: Int(hdr.channels)
                    )
                }
            default:
                Task { @MainActor in self?.handleFastMessage(msg) }
            }
        }
        capture.onError = { [weak self] error in
            Task { @MainActor in
                self?.state.warning = error.localizedDescription
                self?.pushAudit(eventType: "capture.error", route: "local", summary: error.localizedDescription, ok: false)
                self?.hud.applyState(self?.state ?? HUDViewState())
            }
        }

        bridge.onConnectionChanged = { [weak self] connected in
            Task { @MainActor in
                guard let self else { return }
                self.state.bridgeConnected = connected
                if connected {
                    self.sendHello()
                }
                self.hud.applyState(self.state)
            }
        }
        bridge.onEvent = { [weak self] event in
            Task { @MainActor in self?.handleBridgeEvent(event) }
        }
        bridge.onError = { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.state.warning = String(describing: error)
                self.hud.applyState(self.state)
            }
        }

        audioPlayer.onPlaybackStateChanged = { [weak self] playing in
            Task { @MainActor in
                guard let self else { return }
                self.state.ttsSpeaking = playing
                if playing {
                    self.state.status = .speaking
                } else if self.state.status == .speaking {
                    self.state.status = self.sessionActive ? .listening : .idle
                }
                self.overlay.setState(status: self.state.status, mode: self.state.mode)
                self.hud.applyState(self.state)
            }
        }
        audioPlayer.onError = { [weak self] message in
            Task { @MainActor in
                guard let self else { return }
                self.state.warning = message
                self.pushAudit(eventType: "tts.audio_error", route: "local", summary: message, ok: false)
                self.hud.applyState(self.state)
            }
        }
    }

    private func sendHello() {
        let perms = PermissionDiagnostics.snapshot()
        state.permissions = perms
        let hello = SessionHelloPayload(
            mode: state.mode,
            actionSpeed: state.actionSpeed,
            voiceMode: state.voiceMode,
            dryRun: state.dryRun,
            permissions: perms.flags,
            display: DisplayWireInfo(from: mapping)
        )
        bridge.send(type: "session.hello", payload: hello)
    }

    private func startCaptureStream() {
        Task {
            do {
                try await capture.start(displayId: mapping.displayId)
                try await capture.refreshSelfMask()
            } catch {
                await MainActor.run {
                    self.state.warning = "Capture: \(error)"
                    self.hud.applyState(self.state)
                }
            }
        }
    }

    private func handleCapturedFrame(_ frame: CapturedFrame) {
        guard sessionActive || options.dryRun else { return }
        frameCounter &+= 1
        mapping = frame.mapping
        let payload = FrameCapturePayload(
            frameId: String(format: "frm_%06lld", frameCounter),
            displayId: frame.mapping.displayId,
            mimeType: frame.mime,
            dataBase64: frame.data.base64EncodedString(),
            captureWidthPx: frame.mapping.captureWidthPx,
            captureHeightPx: frame.mapping.captureHeightPx,
            displayOriginXPt: Double(frame.mapping.displayLogicalBounds.minX),
            displayOriginYPt: Double(frame.mapping.displayLogicalBounds.minY),
            displayWidthPt: frame.mapping.logicalWidth,
            displayHeightPt: frame.mapping.logicalHeight,
            backingScale: frame.mapping.backingScale,
            changeScore: frame.changeScore,
            monotonicMs: Int64(ProcessInfo.processInfo.systemUptime * 1000.0)
        )
        bridge.send(type: "frame.capture", payload: payload)
    }

    private func handleBridgeEvent(_ event: InboundBridgeEvent) {
        switch event {
        case .sessionCreated(let created):
            sessionActive = true
            state.mode = created.mode ?? state.mode
            state.actionSpeed = created.actionSpeed ?? state.actionSpeed
            state.voiceMode = created.voiceMode ?? state.voiceMode
            state.muted = created.muted ?? state.muted
            state.modelReady = created.model?.ready ?? false
            state.asrReady = created.asr?.ready ?? false
            state.asrDegradedReason = created.asr?.degradedReason ?? ""
            state.ttsReady = created.tts?.ready ?? false
            state.ttsVoice = created.tts?.voice ?? state.ttsVoice
            state.ttsRate = created.tts?.rate ?? state.ttsRate
            state.ttsMuted = created.tts?.muted ?? state.ttsMuted
            state.ttsDegradedReason = created.tts?.degradedReason ?? ""
            if let fipc = created.fastIpc {
                attachShmIfConfigured(frameName: fipc.frameShm, ttsName: fipc.ttsShm)
                if let binPath = fipc.binSocket, !binPath.isEmpty, !fastClient.isConnected {
                    fastClient.start()
                }
            }
            audioPlayer.setRate(state.ttsRate)
            audioPlayer.setMuted(state.ttsMuted)
            state.status = .listening
            overlay.setState(status: state.status, mode: state.mode)
            pushAudit(eventType: "session.created", route: "bridge", summary: created.sessionId)
            hud.applyState(state)

        case .sessionEnd(let end):
            sessionActive = false
            state.status = .idle
            overlay.setState(status: .idle, mode: state.mode)
            pushAudit(eventType: "session.end", route: "bridge", summary: end.reason)
            hud.applyState(state)

        case .statusUpdate(let upd):
            state.status = upd.state
            state.mode = upd.mode ?? state.mode
            state.actionSpeed = upd.actionSpeed ?? state.actionSpeed
            state.voiceMode = upd.voiceMode ?? state.voiceMode
            state.muted = upd.muted ?? state.muted
            state.modelReady = upd.modelReady ?? state.modelReady
            state.asrReady = upd.asrReady ?? state.asrReady
            state.asrDegradedReason = upd.asrDegradedReason ?? state.asrDegradedReason
            state.ttsReady = upd.ttsReady ?? state.ttsReady
            state.ttsMuted = upd.ttsMuted ?? state.ttsMuted
            state.ttsVoice = upd.ttsVoice ?? state.ttsVoice
            if let rate = upd.ttsRate {
                state.ttsRate = rate
                audioPlayer.setRate(rate)
            }
            if let tm = upd.ttsMuted {
                audioPlayer.setMuted(tm)
            }
            state.ttsDegradedReason = upd.ttsDegradedReason ?? state.ttsDegradedReason
            if let preset = upd.policyPreset {
                state.policy.preset = preset
                state.mode = preset.mappedDiveMode
            }
            if let w = upd.warning { state.warning = w }
            overlay.setState(status: state.status, mode: state.mode, taskBanner: currentOverlayBanner())
            hud.applyState(state)

        case .agentText(let msg):
            state.agentText = msg.text
            overlay.showAgentToast(msg)
            hud.applyState(state)

        case .ink(let ink):
            overlay.applyInk(ink)
            pushAudit(eventType: "ink", route: "model", summary: "\(ink.primitives.count) primitives")

        case .annotationsClear(let payload):
            overlay.clearAnnotations()
            pushAudit(eventType: "annotations.clear", route: "local", summary: payload.reason ?? "clear")

        case .computerCommands(let batch):
            handleCommandBatch(batch)

        case .inspectRequest(let req):
            handleInspectRequest(req)

        case .asrReady(let ready):
            state.asrReady = true
            state.asrDegradedReason = ""
            pushAudit(eventType: "asr.ready", route: "tinyasr", summary: ready.model ?? "tinyasr")
            hud.applyState(state)

        case .asrState(let asrState):
            state.voiceMode = asrState.mode ?? state.voiceMode
            state.muted = asrState.muted ?? state.muted
            state.pttActive = asrState.pttActive ?? state.pttActive
            if asrState.stopping == true {
                state.asrReady = false
                state.asrDegradedReason = "TinyASR stopping"
            } else {
                state.asrReady = true
                state.asrDegradedReason = ""
            }
            hud.applyState(state)

        case .asrPong(let pong):
            if pong.ok == true {
                state.asrReady = true
                state.asrDegradedReason = ""
            }
            state.voiceMode = pong.mode ?? state.voiceMode
            state.muted = pong.muted ?? state.muted
            state.pttActive = pong.pttActive ?? state.pttActive
            hud.applyState(state)

        case .asrVad(let vad):
            if vad.event == "speech_start" {
                state.micSilentWarning = ""
                if state.voiceMode == .vad {
                    audioPlayer.stopBargeIn()
                }
                state.status = .listening
            }
            overlay.setState(status: state.status, mode: state.mode)
            hud.applyState(state)

        case .asrPartial(let partial):
            state.micSilentWarning = ""
            state.transcriptPartial = partial.text
            hud.applyState(state)

        case .asrFinal(let final):
            state.micSilentWarning = ""
            state.transcriptPartial = ""
            state.transcriptFinal = final.text
            pushAudit(eventType: "asr.final", route: "tinyasr", summary: final.text, latencyMs: final.latencyMs)
            hud.applyState(state)

        case .asrError(let err):
            if err.code == "mic_silent" {
                let durSec = Double(err.durationMs ?? 2000) / 1000.0
                let peak = err.peak ?? 0.0
                state.micSilentWarning = String(format: "Silent mic (peak %.3f for %.1fs). Check input or permissions.", peak, durSec)
                pushAudit(eventType: "asr.mic_silent", route: "tinyasr", summary: state.micSilentWarning, ok: false)
            } else {
                state.asrReady = false
                state.asrDegradedReason = err.message
                pushAudit(eventType: "asr.error", route: "tinyasr", summary: "\(err.code): \(err.message)", ok: false)
            }
            hud.applyState(state)

        case .ttsReady(let ready):
            state.ttsReady = true
            state.ttsDegradedReason = ""
            if let voices = ready.voices, !voices.isEmpty {
                state.ttsVoices = voices
            }
            if let voice = ready.voice { state.ttsVoice = voice }
            if let rate = ready.rate {
                state.ttsRate = rate
                audioPlayer.setRate(rate)
            }
            if let muted = ready.muted {
                state.ttsMuted = muted
                audioPlayer.setMuted(muted)
            }
            pushAudit(eventType: "tts.ready", route: "neutts", summary: ready.voice ?? "amelia")
            hud.applyState(state)

        case .ttsChunk(let chunk):
            state.ttsReady = true
            if let rate = chunk.rate {
                state.ttsRate = rate
                audioPlayer.setRate(rate)
            }
            if let voice = chunk.voice { state.ttsVoice = voice }
            _ = audioPlayer.enqueueChunk(
                utteranceId: chunk.utteranceId,
                pcmBase64: chunk.pcmB64,
                sampleRate: chunk.sampleRate,
                channels: chunk.channels,
                format: chunk.format
            )

        case .ttsDone(let done):
            audioPlayer.markUtteranceDone(utteranceId: done.utteranceId)
            pushAudit(eventType: "tts.done", route: "neutts", summary: "\(done.chunks ?? 0) chunks", latencyMs: done.ttfaMs)

        case .ttsStopped(let stopped):
            audioPlayer.stopBargeIn()
            state.ttsSpeaking = false
            if state.status == .speaking {
                state.status = sessionActive ? .listening : .idle
                overlay.setState(status: state.status, mode: state.mode)
            }
            pushAudit(eventType: "tts.stopped", route: "neutts", summary: stopped.reason ?? "stop")
            hud.applyState(state)

        case .ttsState(let ts):
            if ts.stopping == true || ts.state == "error" {
                state.ttsReady = false
            } else {
                state.ttsReady = true
                state.ttsDegradedReason = ""
            }
            if let voice = ts.voice { state.ttsVoice = voice }
            if let rate = ts.rate {
                state.ttsRate = rate
                audioPlayer.setRate(rate)
            }
            if let muted = ts.muted {
                state.ttsMuted = muted
                audioPlayer.setMuted(muted)
            }
            hud.applyState(state)

        case .ttsPong(let pong):
            if pong.ok == true {
                state.ttsReady = true
                state.ttsDegradedReason = ""
            }
            if let voice = pong.voice { state.ttsVoice = voice }
            if let rate = pong.rate {
                state.ttsRate = rate
                audioPlayer.setRate(rate)
            }
            if let muted = pong.muted {
                state.ttsMuted = muted
                audioPlayer.setMuted(muted)
            }
            hud.applyState(state)

        case .ttsError(let err):
            if err.code == "binary_missing" || err.code == "model_missing" || err.code == "hash_mismatch" {
                state.ttsReady = false
            }
            state.ttsDegradedReason = err.message
            pushAudit(eventType: "tts.error", route: "neutts", summary: "\(err.code): \(err.message)", ok: false)
            hud.applyState(state)

        case .safetyConfirmRequest(let req):
            presentConfirmRequest(req)

        case .takeoverAbort(let abort):
            _ = executor.abortInFlight(reason: abort.reason)
            clearConfirmTimer()
            state.pendingConfirm = nil
            state.status = .paused
            overlay.setState(status: .paused, mode: state.mode, taskBanner: currentOverlayBanner())
            pushAudit(eventType: "takeover.abort", route: "bridge", summary: abort.reason, ok: false)
            hud.applyState(state)

        case .taskStatus(let task):
            if let idx = state.tasks.firstIndex(where: { $0.id == task.id }) {
                state.tasks[idx] = task
            } else {
                state.tasks.insert(task, at: 0)
            }
            if state.tasks.count > 20 { state.tasks.removeLast(state.tasks.count - 20) }
            overlay.setState(status: state.status, mode: state.mode, taskBanner: currentOverlayBanner())
            hud.applyState(state)

        case .taskList(let list):
            state.tasks = list.tasks
            overlay.setState(status: state.status, mode: state.mode, taskBanner: currentOverlayBanner())
            hud.applyState(state)

        case .policyState(let policy):
            state.policy = policy
            state.mode = policy.preset.mappedDiveMode
            overlay.setState(status: state.status, mode: state.mode, taskBanner: currentOverlayBanner())
            hud.applyState(state)

        case .auditResponse:
            break

        case .unknown:
            break
        }
    }

    private func handleCommandBatch(_ batch: CommandBatchPayload) {
        activeBatchId = batch.batchId
        let effectiveMode = state.mode
        state.status = effectiveMode == .guide ? .thinking : .acting
        overlay.setState(status: state.status, mode: effectiveMode)
        hud.applyState(state)

        Task {
            let results = await executor.executeBatch(
                batch,
                mode: effectiveMode,
                speed: state.actionSpeed,
                dryRun: state.dryRun,
                mapping: mapping
            )
            await MainActor.run {
                self.bridge.send(type: "computer.command.results", payload: results)
                self.activeBatchId = ""
                let failed = results.results.filter { !$0.ok }.count
                self.pushAudit(
                    eventType: "computer.commands",
                    route: batch.route ?? "model",
                    summary: "\(results.results.count) cmds (\(failed) rejected/err)",
                    ok: failed == 0
                )
                if results.aborted {
                    self.state.status = .paused
                } else if self.state.status == .acting || self.state.status == .thinking {
                    self.state.status = self.sessionActive ? .listening : .idle
                }
                self.overlay.setState(status: self.state.status, mode: self.state.mode)
                self.hud.applyState(self.state)
            }
        }
    }

    private func handleInspectRequest(_ req: InspectRequestPayload) {
        if let shm = frameShm, fastClient.isConnected {
            Task {
                let numericId = UInt64(req.inspectId.filter(\.isNumber)) ?? UInt64(bitPattern: Int64(req.inspectId.hashValue))
                do {
                    let meta = try await capture.inspectRawToShm(
                        inspectId: numericId,
                        sourceFrameSeq: UInt64(max(0, frameCounter)),
                        x: req.x,
                        y: req.y,
                        width: req.width,
                        height: req.height,
                        displayId: req.displayId,
                        shm: shm
                    )
                    fastClient.sendInspectReady(meta)
                } catch {
                    let fail = NdInspectMeta(
                        inspectId: numericId,
                        sourceFrameSeq: UInt64(max(0, frameCounter)),
                        displayId: req.displayId ?? mapping.displayId,
                        cropOriginXPx: UInt32(max(0, req.x.rounded())),
                        cropOriginYPx: UInt32(max(0, req.y.rounded())),
                        cropSourceWPx: UInt32(max(1, req.width.rounded())),
                        cropSourceHPx: UInt32(max(1, req.height.rounded())),
                        cropImageWPx: 0,
                        cropImageHPx: 0,
                        captureWPx: UInt32(mapping.captureWidthPx),
                        captureHPx: UInt32(mapping.captureHeightPx),
                        strideBytes: 0,
                        dataLen: 0,
                        ok: 0
                    )
                    fastClient.sendInspectReady(fail)
                }
            }
            return
        }
        Task {
            do {
                let crop = try await capture.inspect(x: req.x, y: req.y, width: req.width, height: req.height, displayId: req.displayId)
                let res = InspectResultPayload(
                    inspectId: req.inspectId,
                    sourceFrameId: req.sourceFrameId ?? "",
                    displayId: crop.mapping.displayId,
                    ok: true,
                    error: "",
                    mimeType: crop.mime,
                    dataBase64: crop.data.base64EncodedString(),
                    coordinateScale: "pixels",
                    cropOriginXPx: req.x,
                    cropOriginYPx: req.y,
                    cropSourceWidthPx: req.width,
                    cropSourceHeightPx: req.height,
                    cropImageWidthPx: crop.widthPx,
                    cropImageHeightPx: crop.heightPx,
                    captureWidthPx: crop.mapping.captureWidthPx,
                    captureHeightPx: crop.mapping.captureHeightPx,
                    displayOriginXPt: Double(crop.mapping.displayLogicalBounds.minX),
                    displayOriginYPt: Double(crop.mapping.displayLogicalBounds.minY),
                    displayWidthPt: crop.mapping.logicalWidth,
                    displayHeightPt: crop.mapping.logicalHeight,
                    backingScale: crop.mapping.backingScale
                )
                bridge.send(type: "inspect.result", payload: res)
            } catch {
                let res = InspectResultPayload(
                    inspectId: req.inspectId,
                    sourceFrameId: req.sourceFrameId ?? "",
                    displayId: req.displayId ?? mapping.displayId,
                    ok: false,
                    error: String(describing: error),
                    mimeType: "image/png",
                    dataBase64: "",
                    coordinateScale: "pixels",
                    cropOriginXPx: req.x,
                    cropOriginYPx: req.y,
                    cropSourceWidthPx: req.width,
                    cropSourceHeightPx: req.height,
                    cropImageWidthPx: 0,
                    cropImageHeightPx: 0,
                    captureWidthPx: mapping.captureWidthPx,
                    captureHeightPx: mapping.captureHeightPx,
                    displayOriginXPt: Double(mapping.displayLogicalBounds.minX),
                    displayOriginYPt: Double(mapping.displayLogicalBounds.minY),
                    displayWidthPt: mapping.logicalWidth,
                    displayHeightPt: mapping.logicalHeight,
                    backingScale: mapping.backingScale
                )
                bridge.send(type: "inspect.result", payload: res)
            }
        }
    }

    private func presentConfirmRequest(_ req: SafetyConfirmRequest) {
        clearConfirmTimer()
        state.pendingConfirm = req
        state.confirmRemainingSeconds = max(1, req.timeoutMs / 1000)
        state.status = .confirming
        overlay.setState(status: .confirming, mode: state.mode)
        hud.applyState(state)

        confirmTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let active = self.state.pendingConfirm else { return }
                self.state.confirmRemainingSeconds -= 1
                if self.state.confirmRemainingSeconds <= 0 {
                    // Fail-closed: always default to reject on timeout.
                    self.resolveConfirm(confirmId: active.confirmId, decision: "reject", decidedBy: "timeout")
                } else {
                    self.hud.applyState(self.state)
                }
            }
        }
    }

    private func resolveConfirm(confirmId: String, decision: String, decidedBy: String) {
        clearConfirmTimer()
        state.pendingConfirm = nil
        state.confirmRemainingSeconds = 0
        let resp = SafetyConfirmResponse(confirmId: confirmId, decision: decision, decidedBy: decidedBy)
        bridge.send(type: "safety.confirm_response", payload: resp)
        pushAudit(eventType: "safety.confirm", route: "safety", summary: "\(decision) (\(decidedBy))", decision: decision, ok: decision == "approve")
        if decision == "reject_and_stop" {
            handleTakeoverAbort(.stopButton)
        } else {
            state.status = sessionActive ? .listening : .idle
            overlay.setState(status: state.status, mode: state.mode)
            hud.applyState(state)
        }
    }

    private func clearConfirmTimer() {
        confirmTimer?.invalidate()
        confirmTimer = nil
    }

    private func attachShmIfConfigured(frameName: String?, ttsName: String?) {
        if let frameName, !frameName.isEmpty, frameShm == nil {
            if let region = try? ShmFrameRegion(name: frameName, create: false) {
                frameShm = region
                capture.setShmFrameRegion(region)
            } else if let region = try? ShmFrameRegion(name: frameName, create: true) {
                frameShm = region
                capture.setShmFrameRegion(region)
            }
        }
        if let ttsName, !ttsName.isEmpty, ttsShm == nil {
            ttsShm = try? ShmPcmRing(name: ttsName, create: false)
        }
    }

    private func handleFastMessage(_ msg: InboundFastMessage) {
        switch msg {
        case .jsonEvent(let ev):
            Task { @MainActor in self.handleBridgeEvent(ev) }
        case .ttsPcmChunk(let hdr, let data):
            if let ring = ttsShm, hdr.generation < ring.generation { return }
            let utt = "u_\(hdr.utteranceId)"
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                _ = audioPlayer.enqueueRawS16LE(
                    utteranceId: utt,
                    ptr: base,
                    byteCount: raw.count,
                    sampleRate: Double(hdr.sampleRate),
                    channels: Int(hdr.channels)
                )
            }
        case .ttsPcmNotify(let hdr):
            guard let ring = ttsShm, hdr.generation >= ring.generation else { return }
            let utt = "u_\(hdr.utteranceId)"
            _ = ring.readAvailable(expectedGeneration: hdr.generation, maxBytes: Int(hdr.byteLen)) { ptr, count in
                _ = audioPlayer.enqueueRawS16LE(
                    utteranceId: utt,
                    ptr: ptr,
                    byteCount: count,
                    sampleRate: Double(hdr.sampleRate),
                    channels: Int(hdr.channels)
                )
            }
        case .asrEventBin(let ev, let text):
            Task { @MainActor in
                switch NdAsrEventKind(rawValue: ev.kind) {
                case .partial:
                    self.state.micSilentWarning = ""
                    self.state.transcriptPartial = text
                    self.hud.applyState(self.state)
                case .final:
                    self.state.micSilentWarning = ""
                    self.state.transcriptPartial = ""
                    self.state.transcriptFinal = text
                    self.pushAudit(eventType: "asr.final", route: "tinyasr-bin", summary: text, latencyMs: Double(ev.latencyUs) / 1000.0)
                    self.hud.applyState(self.state)
                case .speechStart:
                    self.state.micSilentWarning = ""
                    if self.state.voiceMode == .vad { self.audioPlayer.stopBargeIn() }
                    self.state.status = .listening
                    self.overlay.setState(status: .listening, mode: self.state.mode)
                    self.hud.applyState(self.state)
                case .micSilent:
                    self.state.micSilentWarning = text.isEmpty ? "Silent mic detected. Check input or permissions." : text
                    self.hud.applyState(self.state)
                default:
                    break
                }
            }
        case .takeoverAbort:
            Task { @MainActor in self.handleTakeoverAbort(.stopButton) }
        case .unknown:
            break
        }
    }

    private func handleTakeoverAbort(_ reason: TakeoverReason) {
        _ = executor.abortInFlight(reason: reason.wireReason)
        audioPlayer.stopBargeIn()
        ttsShm?.bumpGenerationFlush()
        if fastClient.isConnected {
            let code: NdTakeoverWireCode = switch reason {
            case .physicalMouseMove: .mouseMove
            case .physicalKeyPress: .keypress
            case .doubleEscape: .doubleEsc
            case .globalShortcut: .hotkeyStop
            case .stopButton: .hudStop
            }
            fastClient.sendTakeoverAbort(NdTakeoverAbort(
                tsNs: DispatchTime.now().uptimeNanoseconds,
                reason: code,
                deltaPx: Float(reason.deltaPx ?? 0),
                discardedBatchHash: UInt64(activeBatchId.hashValue & Int.max)
            ))
        }
        state.ttsSpeaking = false
        if let pending = state.pendingConfirm {
            clearConfirmTimer()
            state.pendingConfirm = nil
            bridge.send(type: "safety.confirm_response", payload: SafetyConfirmResponse(confirmId: pending.confirmId, decision: "reject", decidedBy: "takeover"))
        }
        bridge.send(type: "takeover.abort", payload: TakeoverAbortPayload(reason: reason.wireReason, discardedBatchId: activeBatchId, deltaPx: reason.deltaPx))
        activeBatchId = ""
        state.pttActive = false
        state.status = .paused
        overlay.setState(status: .paused, mode: state.mode)
        pushAudit(eventType: "takeover.abort", route: "guard", summary: reason.description, ok: false)
        hud.applyState(state)
    }

    private func toggleSession() {
        if sessionActive {
            bridge.send(type: "session.control", payload: SessionControlPayload(action: "stop"))
            handleTakeoverAbort(.globalShortcut)
            sessionActive = false
        } else {
            sessionActive = true
            state.status = .listening
            overlay.setState(status: .listening, mode: state.mode)
            bridge.send(type: "session.control", payload: SessionControlPayload(action: "resume"))
            if state.permissions.screenRecording && !options.dryRun {
                startCaptureStream()
            }
            hud.applyState(state)
        }
    }

    private func pushAudit(eventType: String, route: String, summary: String, decision: String? = nil, latencyMs: Double? = nil, ok: Bool = true) {
        _ = (eventType, route, summary, decision, latencyMs, ok)
        localAuditSeq &+= 1
    }

    private func currentOverlayBanner() -> String? {
        guard let active = state.tasks.first(where: { $0.isActive }) else { return nil }
        if active.maxSteps > 1 {
            return "Step \(max(1, active.step)) of \(active.maxSteps)  |  \(active.policy.shortLabel)  |  Esc x2 to stop"
        }
        return "\(active.policy.shortLabel)  |  Esc x2 to stop"
    }

    private func sendControlJSON<P: Codable & Sendable>(type: String, payload: P) {
        if fastClient.isConnected {
            fastClient.sendJSON(type: type, sessionId: bridge.currentSessionId(), payload: payload)
        } else {
            bridge.send(type: type, payload: payload)
        }
    }

    private func writeVerificationSnapshots(to dirPath: String) async throws {
        let dir = URL(fileURLWithPath: dirPath)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Default collapsed floating bar
        var collapsed = HUDViewState()
        collapsed.status = .idle
        collapsed.policy = PolicyConfigPayload(preset: .stayOnSite, allowedDomains: ["docs.apple.com"], maxSteps: 6)
        hud.applyState(collapsed)
        hud.setVoiceDrawerOpen(false)
        hud.setPermissionsDrawerOpen(false)
        hud.setExpanded(false)
        try hud.renderSnapshot(to: dir.appendingPathComponent("pill_collapsed.png"))

        // 2. Expanded spawner & sandbox drawer (Long running + Stay on site)
        var spawner = collapsed
        spawner.spawnMode = .longRunning
        spawner.policy = PolicyConfigPayload(preset: .stayOnSite, allowedDomains: ["numbers.apple.com", "docs.apple.com"], maxSteps: 6)
        spawner.permissions = PermissionSnapshot(screenRecording: true, accessibility: true, microphoneStatus: "authorized")
        hud.applyState(spawner)
        hud.setExpanded(true)
        try hud.renderSnapshot(to: dir.appendingPathComponent("panel_spawner_sandbox.png"))

        // 3. Expanded drawer with active + completed tasks
        var running = spawner
        running.status = .acting
        running.tasks = [
            TaskSummary(id: "t1", goal: "Update Q4 summary sheet and export PDF", status: "running", policy: .stayOnSite, step: 2, maxSteps: 6),
            TaskSummary(id: "t2", goal: "Review billing settings without submitting changes", status: "paused", policy: .readOnlyBrowser, step: 1, maxSteps: 4),
            TaskSummary(id: "t3", goal: "Highlight chart export button", status: "completed", policy: .guideOnly, step: 1, maxSteps: 1)
        ]
        hud.applyState(running)
        hud.setExpanded(true)
        try hud.renderSnapshot(to: dir.appendingPathComponent("panel_running_task.png"))

        // 4. Optional Voice & audio drawer expanded
        var voice = running
        voice.status = .speaking
        voice.ttsReady = true
        voice.ttsSpeaking = true
        voice.ttsVoice = "amelia"
        voice.ttsRate = 1.15
        voice.transcriptFinal = "Open my spreadsheet and bold the header row."
        voice.micSilentWarning = "No microphone signal detected for 2.0s. Check input device."
        hud.applyState(voice)
        hud.setExpanded(true)
        hud.setVoiceDrawerOpen(true)
        hud.setPermissionsDrawerOpen(true)
        try hud.renderSnapshot(to: dir.appendingPathComponent("panel_voice_drawer.png"))

        // 5. High-stakes single approval card
        var confirm = collapsed
        confirm.status = .confirming
        confirm.pendingConfirm = SafetyConfirmRequest(
            confirmId: "cfm_preview",
            riskTier: "tier2_confirm",
            summary: "Navigate to external domain evil.example",
            reason: "Needs approval: Stay on site flagged external domain. Untrusted screen text detected.",
            untrustedScreenFlag: false,
            timeoutMs: 30_000,
            defaultDecision: "reject"
        )
        confirm.confirmRemainingSeconds = 26
        hud.applyState(confirm)
        hud.setVoiceDrawerOpen(false)
        hud.setPermissionsDrawerOpen(false)
        hud.setExpanded(false)
        try hud.renderSnapshot(to: dir.appendingPathComponent("panel_confirm_card.png"))

        // 6. Clean OverlayWindow with Guide glow + honest top-center task banner
        overlay.setState(status: .acting, mode: .guide, taskBanner: "Step 2 of 6  |  Stay on site  |  Esc x2 to stop")
        overlay.applyInk(InkPayload(replace: true, primitives: [
            InkPrimitive(id: "e1", kind: .ellipse, x: 480, y: 260, rx: 86, ry: 32, text: "Export PDF", stroke: "#22B8CF", fill: "#22B8CF22", lineWidth: 2.5),
            InkPrimitive(id: "r1", kind: .rect, x: 760, y: 220, width: 220, height: 84, text: "Header row", stroke: "#20C997", fill: "#20C9971A", lineWidth: 2.0),
            InkPrimitive(id: "a1", kind: .arrow, x: 320, y: 400, toX: 430, toY: 292, text: "Step 1", stroke: "#F59E0B", lineWidth: 3.0),
            InkPrimitive(id: "p1", kind: .pulse, x: 480, y: 260, stroke: "#22B8CF", radius: 28)
        ]))
        try overlay.renderSnapshot(to: dir.appendingPathComponent("overlay_guide_ink.png"))

        hud.applyState(state)
    }

    // MARK: - DiveHUDDelegate

    public func hudDidSubmitPrompt(_ text: String, spawnMode: TaskSpawnMode, policy: PolicyConfigPayload, steeringTaskId: String?) {
        if let steerId = steeringTaskId {
            state.steeringTaskId = nil
            sendControlJSON(type: "task.steer", payload: TaskControlPayload(taskId: steerId, note: text))
            hud.applyState(state)
            return
        }
        state.policy = policy
        state.mode = policy.preset.mappedDiveMode
        if let fast = FastCommandRouter.route(text) {
            executeFastCommand(fast, raw: text)
            return
        }
        state.transcriptFinal = text
        if spawnMode == .longRunning {
            sendControlJSON(type: "task.spawn", payload: TaskSpawnPayload(goal: text, kind: .longRunning, policy: policy, maxSteps: policy.maxSteps))
        } else {
            sendControlJSON(type: "task.spawn", payload: TaskSpawnPayload(goal: text, kind: .oneTurn, policy: policy, maxSteps: 1))
        }
        state.status = .thinking
        overlay.setState(status: .thinking, mode: state.mode, taskBanner: currentOverlayBanner())
        hud.applyState(state)
    }

    public func hudDidUpdatePolicy(_ policy: PolicyConfigPayload) {
        state.policy = policy
        state.mode = policy.preset.mappedDiveMode
        sendControlJSON(type: "policy.set", payload: policy)
        overlay.setState(status: state.status, mode: state.mode, taskBanner: currentOverlayBanner())
        hud.applyState(state)
    }

    public func hudDidSelectSpawnMode(_ spawnMode: TaskSpawnMode) {
        state.spawnMode = spawnMode
        hud.applyState(state)
    }

    public func hudDidTaskAction(taskId: String, action: String) {
        let eventName = switch action {
        case "pause": "task.pause"
        case "resume": "task.resume"
        default: "task.cancel"
        }
        sendControlJSON(type: eventName, payload: TaskControlPayload(taskId: taskId))
        if action == "cancel" {
            audioPlayer.stopBargeIn()
            ttsShm?.bumpGenerationFlush()
        }
    }

    public func hudDidBeginSteer(taskId: String) {
        state.steeringTaskId = taskId
        hud.applyState(state)
    }

    public func hudDidCancelSteer() {
        state.steeringTaskId = nil
        hud.applyState(state)
    }

    public func hudDidSelectMode(_ mode: DiveMode) {
        state.mode = mode
        state.policy.preset = mode == .guide ? .guideOnly : state.policy.preset
        hudDidUpdatePolicy(state.policy)
    }

    public func hudDidSelectVoiceMode(_ voiceMode: VoiceMode) {
        state.voiceMode = voiceMode
        state.pttActive = false
        bridge.send(type: "session.control", payload: SessionControlPayload(action: "set_voice_mode", value: voiceMode.rawValue))
        hud.applyState(state)
    }

    public func hudDidSelectActionSpeed(_ speed: ActionSpeed) {
        state.actionSpeed = speed
        bridge.send(type: "session.control", payload: SessionControlPayload(action: "set_action_speed", value: speed.rawValue))
        hud.applyState(state)
    }

    public func hudDidToggleMute() {
        state.muted.toggle()
        bridge.send(type: "session.control", payload: SessionControlPayload(action: state.muted ? "mute" : "unmute"))
        hud.applyState(state)
    }

    public func hudDidSetPTTActive(_ active: Bool) {
        if active {
            audioPlayer.stopBargeIn()
            state.ttsSpeaking = false
            state.status = .listening
        }
        state.pttActive = active
        bridge.send(type: "session.control", payload: SessionControlPayload(action: active ? "start_ptt" : "stop_ptt"))
        overlay.setState(status: state.status, mode: state.mode)
        hud.applyState(state)
    }

    public func hudDidSelectTTSVoice(_ voiceId: String) {
        state.ttsVoice = voiceId
        bridge.send(type: "session.control", payload: SessionControlPayload(action: "set_tts_voice", value: voiceId))
        hud.applyState(state)
    }

    public func hudDidChangeTTSRate(_ rate: Double) {
        let rounded = (Double(PCMDecoder.clampRate(rate)) * 20.0).rounded() / 20.0
        state.ttsRate = rounded
        audioPlayer.setRate(rounded)
        bridge.send(type: "session.control", payload: SessionControlPayload(action: "set_tts_rate", value: String(format: "%.2f", rounded)))
        hud.applyState(state)
    }

    public func hudDidToggleTTSMute() {
        state.ttsMuted.toggle()
        audioPlayer.setMuted(state.ttsMuted)
        bridge.send(type: "session.control", payload: SessionControlPayload(action: state.ttsMuted ? "tts_mute" : "tts_unmute"))
        hud.applyState(state)
    }

    public func hudDidClickTTSStop() {
        audioPlayer.stopBargeIn()
        ttsShm?.bumpGenerationFlush()
        state.ttsSpeaking = false
        if state.status == .speaking {
            state.status = sessionActive ? .listening : .idle
        }
        if fastClient.isConnected {
            fastClient.sendFastCmd(NdFastCmd(opcode: .ttsStop))
        } else {
            bridge.send(type: "session.control", payload: SessionControlPayload(action: "tts_stop"))
        }
        overlay.setState(status: state.status, mode: state.mode)
        hud.applyState(state)
    }

    public func hudDidClickStop() {
        handleTakeoverAbort(.stopButton)
        bridge.send(type: "session.control", payload: SessionControlPayload(action: "stop"))
    }

    public func hudDidSubmitText(_ text: String) {
        if let fast = FastCommandRouter.route(text) {
            executeFastCommand(fast, raw: text)
            return
        }
        state.transcriptFinal = text
        bridge.send(type: "input.text.append", payload: TextInputPayload(text: text, submit: true, source: "typed"))
        pushAudit(eventType: "input.text", route: "bridge", summary: text)
        hud.applyState(state)
    }

    private func executeFastCommand(_ fast: FastCommandAction, raw: String) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        switch fast {
        case .stop:
            handleTakeoverAbort(.stopButton)
        case .pause:
            state.status = .paused
            overlay.setState(status: .paused, mode: state.mode)
            bridge.send(type: "session.control", payload: SessionControlPayload(action: "pause"))
        case .resume:
            state.status = .listening
            overlay.setState(status: .listening, mode: state.mode)
            bridge.send(type: "session.control", payload: SessionControlPayload(action: "resume"))
        case .mute:
            state.muted = true
            bridge.send(type: "session.control", payload: SessionControlPayload(action: "mute"))
        case .unmute:
            state.muted = false
            bridge.send(type: "session.control", payload: SessionControlPayload(action: "unmute"))
        case .setMode(let m):
            hudDidSelectMode(m)
        case .setVoiceMode(let v):
            hudDidSelectVoiceMode(v)
        case .setSpeed(let s):
            hudDidSelectActionSpeed(s)
        case .clearAnnotations:
            overlay.clearAnnotations()
            bridge.send(type: "session.control", payload: SessionControlPayload(action: "clear_annotations"))
        case .scroll(let dx, let dy):
            let batch = CommandBatchPayload(
                batchId: "fast_\(UUID().uuidString.prefix(8))",
                route: "fast",
                mode: state.mode,
                actionSpeed: state.actionSpeed,
                commands: [ComputerCommand(cmdId: "scroll_1", kind: .scroll, deltaX: dx, deltaY: dy)]
            )
            handleCommandBatch(batch)
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0
        pushAudit(eventType: "fast_command", route: "fast", summary: raw, latencyMs: ms, ok: true)
        hud.applyState(state)
    }

    public func hudDidRespondConfirm(confirmId: String, decision: String) {
        resolveConfirm(confirmId: confirmId, decision: decision, decidedBy: "user")
    }

    public func hudDidClickPermission(_ kind: PermissionKind) {
        switch kind {
        case .screenRecording: PermissionDiagnostics.requestScreenRecording()
        case .accessibility: PermissionDiagnostics.requestAccessibilityPrompt()
        case .microphone:
            Task {
                _ = await PermissionDiagnostics.requestMicrophone()
                await MainActor.run {
                    self.state.permissions = PermissionDiagnostics.snapshot()
                    self.bridge.send(type: "session.control", payload: SessionPermissionsControlPayload(value: self.state.permissions.flags))
                    self.hud.applyState(self.state)
                }
            }
        }
        PermissionDiagnostics.openSystemSettings(for: kind)
    }

    public func hudDidRequestAuditRefresh() {
        bridge.send(type: "audit.request", payload: AuditRequestPayload(limit: 40))
    }

    @objc private func menuToggleHUD() {
        if hud.panel.isVisible { hud.hide() } else { hud.show() }
    }

    @objc private func menuToggleSession() { toggleSession() }
    @objc private func menuClearInk() { overlay.clearAnnotations() }
    @objc private func menuQuit() { NSApp.terminate(nil) }
}
