import CoreGraphics
import Darwin
import Foundation
import Testing
@testable import NocaDiveCore

@Suite("CoordinateMapper")
struct CoordinateMapperTests {
    @Test("Maps Retina 2x capture_px to Quartz logical points on secondary negative-origin display")
    func secondaryRetinaMapping() throws {
        let mapping = CaptureMapping(
            displayId: 2,
            displayLogicalBounds: CGRect(x: -1728, y: -120, width: 1728, height: 1117),
            captureWidthPx: 3456,
            captureHeightPx: 2234,
            backingScale: 2.0
        )
        let center = try mapping.toGlobalLogicalPoint(captureX: 1728, captureY: 1117, coordinateSpace: "pixels")
        #expect(abs(center.x - (-864.0)) < 0.001)
        #expect(abs(center.y - 438.5) < 0.001)

        let roundTrip = mapping.toCapturePoint(globalLogicalPoint: center)
        #expect(abs(roundTrip.x - 1728.0) < 0.01)
        #expect(abs(roundTrip.y - 1117.0) < 0.01)
    }

    @Test("Rejects 1000-grid and non-finite coordinates")
    func rejectsUnsupportedGridAndNaN() {
        let mapping = CaptureMapping(
            displayId: 1,
            displayLogicalBounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
            captureWidthPx: 1512,
            captureHeightPx: 982,
            backingScale: 2.0
        )
        #expect(throws: CoordinateError.unsupportedCoordinateSpace("1000")) {
            _ = try mapping.toGlobalLogicalPoint(captureX: 500, captureY: 500, coordinateSpace: "1000")
        }
        #expect(throws: CoordinateError.nonFiniteCoordinate) {
            _ = try mapping.toGlobalLogicalPoint(captureX: .nan, captureY: 100, coordinateSpace: "capture_px")
        }
    }

    @Test("Computes unscaled Retina backing-pixel inspect crop and clamps at edge")
    func inspectCropMath() throws {
        let mapping = CaptureMapping(
            displayId: 1,
            displayLogicalBounds: CGRect(x: 0, y: 0, width: 1000, height: 600),
            captureWidthPx: 1000,
            captureHeightPx: 600,
            backingScale: 2.0
        )
        let crop = try mapping.inspectCropRects(captureRect: CGRect(x: 920, y: 50, width: 150, height: 100))
        #expect(crop.sourceLogicalRect == CGRect(x: 920, y: 50, width: 80, height: 100))
        #expect(crop.backingRectPx == CGRect(x: 1840, y: 100, width: 160, height: 200))

        #expect(throws: CoordinateError.emptyInspectRect) {
            _ = try mapping.inspectCropRects(captureRect: CGRect(x: 1200, y: 10, width: 50, height: 50))
        }
    }
}

@Suite("TakeoverGuardAndPolicy")
struct TakeoverGuardAndPolicyTests {
    @Test("Enforces strictly >6px physical mouse move and ignores synthetic events")
    func mouseTakeoverThreshold() {
        var guardState = TakeoverGuard(thresholdPx: 6.0)
        guardState.beginExecution(anchor: CGPoint(x: 100, y: 100))

        // Exact 6.0 px stays ignored.
        #expect(guardState.evaluateMouseMove(location: CGPoint(x: 106, y: 100), userData: 0) == .ignore)

        // Synthetic move far away advances anchor and never aborts.
        #expect(guardState.evaluateMouseMove(location: CGPoint(x: 500, y: 500), userData: kSyntheticEventUserData) == .ignore)

        // 3-4-5 triangle = 5.0 px from new anchor stays ignored.
        #expect(guardState.evaluateMouseMove(location: CGPoint(x: 503, y: 504), userData: 0) == .ignore)

        // 6.1 px from anchor aborts immediately.
        let decision = guardState.evaluateMouseMove(location: CGPoint(x: 506.1, y: 500), userData: 0)
        if case .abort(.physicalMouseMove(let dist)) = decision {
            #expect(dist > 6.0)
        } else {
            Issue.record("Expected physical mouse move abort, got \(decision)")
        }
    }

    @Test("Physical keypress aborts only while executing and ignores synthetic keys")
    func keypressTakeover() {
        var guardState = TakeoverGuard()
        #expect(guardState.evaluateKeyEvent(userData: 0, keyCode: 36, isDown: true) == .ignore)

        guardState.beginExecution(anchor: .zero)
        #expect(guardState.evaluateKeyEvent(userData: kSyntheticEventUserData, keyCode: 36, isDown: true) == .ignore)
        #expect(guardState.evaluateKeyEvent(userData: 0, keyCode: 36, isDown: false) == .ignore)
        #expect(guardState.evaluateKeyEvent(userData: 0, keyCode: 49, isDown: true) == .abort(.physicalKeyPress(keyCode: 49)))
    }

    @Test("Double-Esc within 1s fires once, ignores repeats, and resets cleanly")
    func doubleEscape() {
        var detector = DoubleEscapeDetector(windowSeconds: 1.0)
        #expect(detector.registerEscape(at: 10.0, isRepeat: false) == false)
        #expect(detector.registerEscape(at: 10.2, isRepeat: true) == false)
        #expect(detector.registerEscape(at: 10.8, isRepeat: false) == true)
        // Third tap re-arms instead of double-firing.
        #expect(detector.registerEscape(at: 11.1, isRepeat: false) == false)
        // Outside 1s window re-arms.
        #expect(detector.registerEscape(at: 12.5, isRepeat: false) == false)
    }

    @Test("Guide Mode rejects all actuating commands with guide_mode_readonly")
    func guideModeRejectsActuation() async {
        let executor = ActionExecutor()
        let mapping = CaptureMapping(
            displayId: 1,
            displayLogicalBounds: CGRect(x: 0, y: 0, width: 1280, height: 800),
            captureWidthPx: 1280,
            captureHeightPx: 800,
            backingScale: 2.0
        )
        let batch = CommandBatchPayload(
            batchId: "bat_guide",
            commands: [
                ComputerCommand(cmdId: "c1", kind: .move, x: 100, y: 100),
                ComputerCommand(cmdId: "c2", kind: .click, button: "left", x: 100, y: 100, clicks: 1),
                ComputerCommand(cmdId: "c3", kind: .mouseDown, button: "left", x: 100, y: 100),
                ComputerCommand(cmdId: "c4", kind: .mouseUp, button: "left", x: 100, y: 100),
                ComputerCommand(cmdId: "c5", kind: .drag, x: 100, y: 100, toX: 200, toY: 200),
                ComputerCommand(cmdId: "c6", kind: .scroll, deltaY: -200),
                ComputerCommand(cmdId: "c7", kind: .type, text: "hello"),
                ComputerCommand(cmdId: "c8", kind: .key, key: "Return"),
                ComputerCommand(cmdId: "c9", kind: .hotkey, keys: ["Command", "b"]),
                ComputerCommand(cmdId: "c10", kind: .wait, ms: 50),
                ComputerCommand(cmdId: "c11", kind: .inspect, x: 10, y: 10, width: 100, height: 100)
            ]
        )

        let res = await executor.executeBatch(batch, mode: .guide, speed: .fast, dryRun: true, mapping: mapping)
        #expect(res.results.count == 11)
        for item in res.results.prefix(10) {
            #expect(item.ok == false)
            #expect(item.error == "guide_mode_readonly")
        }
        // Only inspect succeeded in Guide mode.
        #expect(res.results[10].ok == true)
        #expect(executor.dryRunLog.count == 1)
        #expect(executor.dryRunLog[0].kind == .inspect)
    }

    @Test("Pre-aborted execution discards queued commands in Act dry-run mode")
    func abortDiscardsQueue() async {
        let executor = ActionExecutor()
        let mapping = CaptureMapping(
            displayId: 1,
            displayLogicalBounds: CGRect(x: 0, y: 0, width: 1280, height: 800),
            captureWidthPx: 1280,
            captureHeightPx: 800,
            backingScale: 2.0
        )
        let batch = CommandBatchPayload(
            batchId: "bat_abort",
            commands: [
                ComputerCommand(cmdId: "c1", kind: .click, x: 200, y: 300),
                ComputerCommand(cmdId: "c2", kind: .type, text: "should not run")
            ]
        )
        // Trigger abort from the synthetic cursor hook on command 1.
        executor.onSyntheticCursorMove = { _ in
            _ = executor.abortInFlight(reason: "mouse_move")
        }
        let res = await executor.executeBatch(batch, mode: .act, speed: .balanced, dryRun: true, mapping: mapping)
        #expect(res.aborted == true)
        #expect(res.abortReason == "mouse_move")
        #expect(res.results[0].ok == false)
        #expect(res.results[1].ok == false)
        #expect(res.results[1].error == "aborted:mouse_move")
        #expect(executor.dryRunLog.filter { $0.kind == .type }.isEmpty)
    }
}

@Suite("ProtocolAndRouting")
struct ProtocolAndRoutingTests {
    @Test("Decodes v1 PROTOCOL.md ink primitives and validates geometry")
    func inkParsingAndValidation() throws {
        let json = """
        {
          "v": 1,
          "type": "ink",
          "seq": 7,
          "session_id": "sess_1",
          "ts_ms": 1798549571123,
          "payload": {
            "ink_id": "ink_1",
            "replace": true,
            "ttl_ms": 5000,
            "coordinate_scale": "pixels",
            "primitives": [
              { "kind": "ellipse", "x": 812, "y": 440, "rx": 28, "ry": 18, "stroke": "#22C55E", "fill": "#22C55E22" },
              { "kind": "rect", "x": 760, "y": 410, "width": 104, "height": 60, "stroke": "#3B82F6" },
              { "kind": "arrow", "x": 700, "y": 380, "to_x": 790, "to_y": 428, "stroke": "#F59E0B" },
              { "kind": "label", "x": 640, "y": 356, "text": "Bold header", "fg_color": "#FFFFFF", "bg_color": "#111827E6" },
              { "kind": "path", "points": [[100, 100], [160, 140], [220, 130]], "stroke": "#A855F7" },
              { "kind": "pulse", "x": 812, "y": 440, "radius": 24, "stroke": "#38BDF8" }
            ]
          }
        }
        """.data(using: .utf8)!

        let event = try ProtocolParser.decodeInbound(json)
        guard case .ink(let ink) = event else {
            Issue.record("Expected ink event")
            return
        }
        #expect(ink.replace == true)
        #expect(ink.ttlMs == 5000)
        #expect(ink.primitives.count == 6)
        #expect(ink.primitives.allSatisfy { $0.isValid })

        let badEllipse = InkPrimitive(kind: .ellipse, x: 10, y: 10, rx: -5, ry: 10)
        #expect(badEllipse.isValid == false)
        let badLabel = InkPrimitive(kind: .label, x: 10, y: 10, text: "")
        #expect(badLabel.isValid == false)
        let badPath = InkPrimitive(kind: .path, points: [[1, 2]])
        #expect(badPath.isValid == false)
        #expect(parseHexColor("#22C55E22") != nil)
        #expect(parseHexColor("invalid") == nil)
    }

    @Test("Decodes asr.state and asr.pong events matching asr/PROTOCOL.md v1")
    func asrStateAndPongDecoding() throws {
        let stateJSON = """
        {"v":1,"type":"asr.state","seq":2,"session_id":"asr_1","ts_ms":100,"payload":{"mode":"ptt","muted":false,"ptt_active":true,"language":"en","vad_threshold":0.5,"vad_off_threshold":0.35,"silence_hangover_ms":700,"in_speech":false,"rss_mb":84.12}}
        """.data(using: .utf8)!
        guard case .asrState(let asrState) = try ProtocolParser.decodeInbound(stateJSON) else {
            Issue.record("Expected asr.state event")
            return
        }
        #expect(asrState.mode == .ptt)
        #expect(asrState.pttActive == true)
        #expect(asrState.muted == false)
        #expect(asrState.inSpeech == false)

        let pongJSON = """
        {"v":1,"type":"asr.pong","seq":3,"session_id":"asr_1","ts_ms":101,"payload":{"ok":true,"mode":"vad","muted":true,"ptt_active":false,"mic_ready":true,"language":"en","rss_mb":81.2,"uptime_ms":4120}}
        """.data(using: .utf8)!
        guard case .asrPong(let pong) = try ProtocolParser.decodeInbound(pongJSON) else {
            Issue.record("Expected asr.pong event")
            return
        }
        #expect(pong.ok == true)
        #expect(pong.mode == .vad)
        #expect(pong.muted == true)
        #expect(pong.micReady == true)
        #expect(pong.uptimeMs == 4120)
    }

    @Test("FastCommandRouter matches deterministic phrases and leaves complex goals for VLM")
    func fastCommandRouting() {
        #expect(FastCommandRouter.route("stop") == .stop)
        #expect(FastCommandRouter.route("Pause.") == .pause)
        #expect(FastCommandRouter.route("resume") == .resume)
        #expect(FastCommandRouter.route("mute mic") == .mute)
        #expect(FastCommandRouter.route("unmute") == .unmute)
        #expect(FastCommandRouter.route("switch to guide mode") == .setMode(.guide))
        #expect(FastCommandRouter.route("act mode") == .setMode(.act))
        #expect(FastCommandRouter.route("clear annotations") == .clearAnnotations)
        #expect(FastCommandRouter.route("scroll down") == .scroll(dx: 0, dy: -420))
        #expect(FastCommandRouter.route("scroll up 250 px") == .scroll(dx: 0, dy: 250))
        #expect(FastCommandRouter.route("speed fast") == .setSpeed(.fast))
        #expect(FastCommandRouter.route("vad mode") == .setVoiceMode(.vad))
        #expect(FastCommandRouter.route("Open my spreadsheet and bold the header row") == nil)
        #expect(FastCommandRouter.route("scroll down and click Submit") == nil)
    }

    @Test("FrameDiffGate sends initial, skips static, rate-limits motion, and emits heartbeat")
    func frameDiffGateSampling() {
        var gate = FrameDiffGate(gridWidth: 4, gridHeight: 4, changeThreshold: 0.05, maxChangedFps: 4.0, idleHeartbeatSeconds: 3.0)
        let base = [UInt8](repeating: 40, count: 16)
        let changed = [UInt8](repeating: 140, count: 16)

        #expect(gate.evaluate(grid: base, timestamp: 1.0).reason == "initial")
        #expect(gate.evaluate(grid: base, timestamp: 1.5).shouldSend == false)
        #expect(gate.evaluate(grid: changed, timestamp: 1.1).reason == "rate_limited")
        #expect(gate.evaluate(grid: changed, timestamp: 1.3).reason == "changed")
        #expect(gate.evaluate(grid: changed, timestamp: 4.4).reason == "heartbeat")
    }

    @Test("BridgeClient exchanges NDJSON over a real Unix domain socket")
    func bridgeClientUnixSocketLoopback() async throws {
        let sockPath = "/tmp/noca-dive-test-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(sockPath) }

        let serverFd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(serverFd >= 0)
        defer { Darwin.close(serverFd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(sockPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: utf8)
            buf[utf8.count] = 0
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(rc == 0)
        #expect(Darwin.listen(serverFd, 1) == 0)

        let serverTask = Task.detached { () -> String in
            let conn = Darwin.accept(serverFd, nil, nil)
            defer { Darwin.close(conn) }
            var buf = [UInt8](repeating: 0, count: 4096)
            let n = Darwin.read(conn, &buf, buf.count)
            let received = n > 0 ? String(decoding: buf[0..<n], as: UTF8.self) : ""
            let reply = #"{"v":1,"type":"session.created","seq":1,"session_id":"sess_loop","ts_ms":1,"payload":{"session_id":"sess_loop","mode":"guide","coordinate_scale":"pixels"}}"# + "\n"
            _ = reply.withCString { Darwin.send(conn, $0, strlen($0), 0) }
            try? await Task.sleep(nanoseconds: 150_000_000)
            return received
        }

        final class Box: @unchecked Sendable {
            var sessionId: String?
            var connected = false
        }
        let box = Box()
        let client = BridgeClient(socketPath: sockPath)
        client.onConnectionChanged = { ok in
            if ok {
                box.connected = true
                client.send(type: "session.control", payload: SessionControlPayload(action: "ping"))
            }
        }
        client.onEvent = { ev in
            if case .sessionCreated(let created) = ev {
                box.sessionId = created.sessionId
            }
        }
        client.start()
        for _ in 0..<40 {
            if box.sessionId != nil { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        client.stop()
        let serverSaw = await serverTask.value

        #expect(box.connected == true)
        #expect(box.sessionId == "sess_loop")
        #expect(serverSaw.contains("\"type\":\"session.control\""))
        #expect(serverSaw.contains("\"action\":\"ping\""))
    }

    @Test("Decodes tts.* events and mic_silent diagnostic matching PROTOCOL.md v1")
    func ttsAndMicSilentDecoding() throws {
        let readyJSON = """
        {"v":1,"type":"tts.ready","seq":1,"session_id":"tts_1","ts_ms":100,"payload":{"engine":"neutts-mini-1","voice":"amelia","voices":[{"id":"amelia","label":"Amelia (EN)","language":"en","license":"CC0-1.0","installed":true}],"rate":1.0,"muted":false,"sample_rate":24000,"channels":1,"format":"s16le"}}
        """.data(using: .utf8)!
        guard case .ttsReady(let ready) = try ProtocolParser.decodeInbound(readyJSON) else {
            Issue.record("Expected tts.ready")
            return
        }
        #expect(ready.voice == "amelia")
        #expect(ready.sampleRate == 24_000)

        let chunkJSON = """
        {"v":1,"type":"tts.chunk","seq":2,"session_id":"tts_1","ts_ms":101,"payload":{"utterance_id":"u1","chunk_index":0,"sample_rate":24000,"channels":1,"format":"s16le","pcm_b64":"AAAQAA==","text":"Hi.","duration_ms":20.0,"voice":"amelia","rate":1.25}}
        """.data(using: .utf8)!
        guard case .ttsChunk(let chunk) = try ProtocolParser.decodeInbound(chunkJSON) else {
            Issue.record("Expected tts.chunk")
            return
        }
        #expect(chunk.utteranceId == "u1")
        #expect(chunk.rate == 1.25)

        let doneJSON = """
        {"v":1,"type":"tts.done","seq":3,"session_id":"tts_1","ts_ms":102,"payload":{"utterance_id":"u1","audio_ms":420.0,"synth_ms":180.0,"ttfa_ms":120.0,"rtf":0.42,"chunks":1}}
        """.data(using: .utf8)!
        guard case .ttsDone(let done) = try ProtocolParser.decodeInbound(doneJSON) else {
            Issue.record("Expected tts.done")
            return
        }
        #expect(done.chunks == 1)

        let stoppedJSON = """
        {"v":1,"type":"tts.stopped","seq":4,"session_id":"tts_1","ts_ms":103,"payload":{"utterance_id":"u1","reason":"barge_in","dropped_chunks":2}}
        """.data(using: .utf8)!
        guard case .ttsStopped(let stopped) = try ProtocolParser.decodeInbound(stoppedJSON) else {
            Issue.record("Expected tts.stopped")
            return
        }
        #expect(stopped.droppedChunks == 2)

        let errJSON = """
        {"v":1,"type":"asr.error","seq":5,"session_id":"asr_1","ts_ms":104,"payload":{"code":"mic_silent","peak":0.0,"duration_ms":2000,"message":"no audio signal"}}
        """.data(using: .utf8)!
        guard case .asrError(let asrErr) = try ProtocolParser.decodeInbound(errJSON) else {
            Issue.record("Expected asr.error")
            return
        }
        #expect(asrErr.code == "mic_silent")
        #expect(asrErr.durationMs == 2000)
        #expect(asrErr.peak == 0.0)
    }
}

@Suite("AudioPlayer")
struct AudioPlayerTests {
    @Test("Decodes s16le PCM accurately and rejects invalid inputs")
    func pcmDecode() {
        let raw: [UInt8] = [0x00, 0x00, 0x00, 0x40, 0x00, 0x80]
        let b64 = Data(raw).base64EncodedString()
        let decoded = PCMDecoder.decodeS16LE(base64: b64, channels: 1)
        #expect(decoded?.count == 1)
        #expect(decoded?[0].count == 3)
        #expect(abs((decoded?[0][0] ?? 9) - 0.0) < 0.0001)
        #expect(abs((decoded?[0][1] ?? 9) - 0.5) < 0.0001)
        #expect(abs((decoded?[0][2] ?? 9) - (-1.0)) < 0.0001)

        #expect(PCMDecoder.decodeS16LE(base64: "", channels: 1) == nil)
        #expect(PCMDecoder.decodeS16LE(base64: "AQ==", channels: 1) == nil)
        #expect(PCMDecoder.decodeS16LE(base64: "!!!notb64!!!", channels: 1) == nil)
    }

    @Test("Clamps playback rate to 0.75..1.75x and handles NaN safely")
    func rateClamping() {
        #expect(PCMDecoder.clampRate(0.2) == 0.75)
        #expect(PCMDecoder.clampRate(1.0) == 1.0)
        #expect(PCMDecoder.clampRate(1.35) == 1.35)
        #expect(PCMDecoder.clampRate(3.0) == 1.75)
        #expect(PCMDecoder.clampRate(.nan) == 1.0)
        #expect(PCMDecoder.clampRate(.infinity) == 1.0)
    }

    @Test("Barge-in stop flushes queued chunks and utterance switch prevents overlap")
    func bargeInQueueFlush() {
        let player = AudioPlayer(noAudio: true, initialRate: 1.2)
        let samples = Data([0x00, 0x00, 0x00, 0x20]).base64EncodedString()

        #expect(player.enqueueChunk(utteranceId: "u1", pcmBase64: samples) == true)
        #expect(player.enqueueChunk(utteranceId: "u1", pcmBase64: samples) == true)
        let snap1 = player.snapshot
        #expect(snap1.isPlaying == true)
        #expect(snap1.activeUtteranceId == "u1")
        #expect(snap1.queuedChunkCount == 2)
        #expect(snap1.playbackRate == 1.2)

        #expect(player.enqueueChunk(utteranceId: "u2", pcmBase64: samples) == true)
        let snap2 = player.snapshot
        #expect(snap2.activeUtteranceId == "u2")
        #expect(snap2.queuedChunkCount == 1)
        #expect(snap2.generation > snap1.generation)

        player.stopBargeIn()
        let snap3 = player.snapshot
        #expect(snap3.isPlaying == false)
        #expect(snap3.activeUtteranceId == nil)
        #expect(snap3.queuedChunkCount == 0)
        #expect(snap3.generation > snap2.generation)

        player.setMuted(true)
        #expect(player.enqueueChunk(utteranceId: "u3", pcmBase64: samples) == false)
        #expect(player.snapshot.isPlaying == false)
    }

    @Test("Zero-copy raw s16le enqueue updates state without base64 decode")
    func rawS16LEEnqueue() {
        let player = AudioPlayer(noAudio: true, initialRate: 1.0)
        let raw: [UInt8] = [0x00, 0x00, 0x00, 0x20, 0x00, 0x40, 0x00, 0xC0]
        let ok = raw.withUnsafeBufferPointer { buf in
            player.enqueueRawS16LE(utteranceId: "raw1", ptr: buf.baseAddress!, byteCount: buf.count)
        }
        #expect(ok == true)
        #expect(player.snapshot.isPlaying == true)
        #expect(player.snapshot.lastDecodedSampleCount == 4)
        player.stopBargeIn()
        #expect(player.snapshot.isPlaying == false)
    }
}

@Suite("FastIPCAndDirtyRect")
struct FastIPCAndDirtyRectTests {
    @Test("DirtyRectTracker computes exact changed bounding box and skips static frames")
    func dirtyRectExactBounds() {
        let w = 64, h = 48, stride = w * 4 + 16
        var frame = [UInt8](repeating: 32, count: stride * h)
        let tracker = DirtyRectTracker(pixelByteTolerance: 0)

        let first = frame.withUnsafeBufferPointer {
            tracker.diffAndUpdate(src: $0.baseAddress!, width: w, height: h, bytesPerRow: stride)
        }
        #expect(first.x == 0 && first.y == 0 && first.width == w && first.height == h)
        #expect(first.changeScore == 1.0)

        let staticRect = frame.withUnsafeBufferPointer {
            tracker.diffAndUpdate(src: $0.baseAddress!, width: w, height: h, bytesPerRow: stride)
        }
        #expect(staticRect.isEmpty)

        // Flip two pixels spanning (11, 7) .. (25, 19).
        frame[7 * stride + 11 * 4] = 240
        frame[19 * stride + 25 * 4] = 240
        let changed = frame.withUnsafeBufferPointer {
            tracker.diffAndUpdate(src: $0.baseAddress!, width: w, height: h, bytesPerRow: stride)
        }
        #expect(changed.y == 7)
        #expect(changed.height == 13)
        // Word alignment (UInt64 = 2 px) covers [10..25] inclusive.
        #expect(changed.x <= 11 && changed.x + changed.width >= 26)
        #expect(changed.width <= 16)
    }

    @Test("Fast protocol header sizes and little-endian round-trips match FAST_PROTOCOL.md")
    func wireHeaderRoundTrips() {
        #expect(NdFrameHeader.byteSize == 16)
        #expect(NdFrameMeta.byteSize == 88)
        #expect(NdInspectMeta.byteSize == 80)
        #expect(NdPcmHeader.byteSize == 32)
        #expect(NdAsrEventBin.byteSize == 24)
        #expect(NdFastCmd.byteSize == 16)
        #expect(NdTakeoverAbort.byteSize == 24)
        #expect(ShmFrameRegion.headerSize == 128)
        #expect(ShmPcmRing.headerSize == 64)

        var hdrBuf = [UInt8](repeating: 0, count: 16)
        hdrBuf.withUnsafeMutableBytes { raw in
            NdFrameHeader(kind: .frameReady, flags: 2, payloadLen: 88, seq: 7).write(to: raw.baseAddress!)
        }
        let parsed = hdrBuf.withUnsafeBytes { NdFrameHeader.read(from: $0.baseAddress!) }
        #expect(parsed?.kind == NdMsgKind.frameReady.rawValue)
        #expect(parsed?.payloadLen == 88)
        #expect(parsed?.seq == 7)
    }

    @Test("POSIX SHM double-buffer frame region and inspect slot preserve exact pixels and dirty rect")
    func shmFrameRoundTrip() throws {
        let name = "/ndf_t\(getpid())"
        let region = try ShmFrameRegion(name: name, create: true, slotCapacity: 64 * 1024, inspectCapacity: 16 * 1024)
        let mapping = CaptureMapping(
            displayId: 1,
            displayLogicalBounds: CGRect(x: 0, y: 0, width: 128, height: 64),
            captureWidthPx: 128,
            captureHeightPx: 64,
            backingScale: 2.0
        )
        var pixels = [UInt8](repeating: 0x5A, count: 128 * 64 * 4)
        pixels[4] = 0xEF
        let dirty = DirtyRect(x: 1, y: 0, width: 10, height: 4, changeScore: 0.0625)
        let published = try pixels.withUnsafeBytes { raw in
            try region.publishFrame(
                pixels: raw.baseAddress!,
                byteCount: raw.count,
                displayId: 1,
                widthPx: 128,
                heightPx: 64,
                strideBytes: 128 * 4,
                dirty: dirty,
                mapping: mapping,
                isFullFrame: false
            )
        }
        let got = region.readActiveFrame { meta, raw in
            (meta, raw[4], raw.count)
        }
        #expect(got?.0 == published)
        #expect(got?.0.dirtyX == 1 && got?.0.dirtyW == 10)
        #expect(got?.1 == 0xEF)
        #expect(got?.2 == pixels.count)

        #expect(throws: ShmError.self) {
            _ = try ShmFrameRegion(name: "/this_shm_name_is_far_too_long_for_macos_posix_limit", create: true)
        }
    }

    @Test("POSIX SHM PCM ring wraps cleanly and flushes instantly on generation bump")
    func shmPcmRingWrapAndFlush() throws {
        let name = "/nda_t\(getpid())"
        let ring = try ShmPcmRing(name: name, create: true, capacity: 64)
        let chunk1 = [UInt8](repeating: 0x11, count: 48)
        let chunk2 = [UInt8](repeating: 0x22, count: 32)
        let g0 = ring.generation

        #expect(chunk1.withUnsafeBytes { ring.write(ptr: $0.baseAddress!, byteCount: $0.count) } == true)
        var read1: [UInt8] = []
        let n1 = ring.readAvailable(expectedGeneration: g0) { ptr, count in
            read1 = Array(UnsafeBufferPointer(start: ptr, count: count))
        }
        #expect(n1 == 48 && read1 == chunk1)

        // Wrap around the 64-byte ring.
        #expect(chunk2.withUnsafeBytes { ring.write(ptr: $0.baseAddress!, byteCount: $0.count) } == true)
        var read2: [UInt8] = []
        let n2 = ring.readAvailable(expectedGeneration: g0) { ptr, count in
            read2 = Array(UnsafeBufferPointer(start: ptr, count: count))
        }
        #expect(n2 == 32 && read2 == chunk2)

        // Barge-in generation bump invalidates unread bytes immediately.
        #expect(chunk2.withUnsafeBytes { ring.write(ptr: $0.baseAddress!, byteCount: $0.count) } == true)
        let g1 = ring.bumpGenerationFlush()
        #expect(g1 == g0 + 1)
        #expect(ring.readAvailable(expectedGeneration: g0) { _, _ in } == 0)
        #expect(ring.readAvailable(expectedGeneration: g1) { _, _ in } == 0)
    }

    @Test("FastBinaryClient exchanges NDB2 framed binary messages over Unix socket")
    func fastBinarySocketLoopback() async throws {
        let sockPath = "/tmp/noca-fast-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(sockPath) }

        let serverFd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(serverFd >= 0)
        defer { Darwin.close(serverFd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(sockPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: utf8)
            buf[utf8.count] = 0
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(rc == 0 && Darwin.listen(serverFd, 1) == 0)

        let serverTask = Task.detached { () -> (UInt16, UInt32) in
            let conn = Darwin.accept(serverFd, nil, nil)
            defer { Darwin.close(conn) }
            var buf = [UInt8](repeating: 0, count: 256)
            let n = Darwin.read(conn, &buf, buf.count)
            guard n >= NdFrameHeader.byteSize,
                  let hdr = buf.withUnsafeBytes({ NdFrameHeader.read(from: $0.baseAddress!) }) else {
                return (0, 0)
            }
            // Send back a TTS_PCM_CHUNK frame (32B header + 4B PCM).
            let pcm: [UInt8] = [0x01, 0x02, 0x03, 0x04]
            var reply = [UInt8](repeating: 0, count: NdFrameHeader.byteSize + NdPcmHeader.byteSize + pcm.count)
            reply.withUnsafeMutableBytes { raw in
                let base = raw.baseAddress!
                NdFrameHeader(kind: .ttsPcmChunk, flags: 2, payloadLen: UInt32(NdPcmHeader.byteSize + pcm.count), seq: 1).write(to: base)
                NdPcmHeader(utteranceId: 9, generation: 1, chunkIndex: 0, byteLen: UInt32(pcm.count)).write(to: base.advanced(by: NdFrameHeader.byteSize))
                _ = pcm.withUnsafeBytes { memcpy(base.advanced(by: NdFrameHeader.byteSize + NdPcmHeader.byteSize), $0.baseAddress!, pcm.count) }
            }
            _ = reply.withUnsafeBytes { Darwin.send(conn, $0.baseAddress!, $0.count, 0) }
            try? await Task.sleep(nanoseconds: 100_000_000)
            return (hdr.kind, hdr.payloadLen)
        }

        final class Box: @unchecked Sendable {
            var gotUtterance: UInt64?
            var gotBytes = 0
        }
        let box = Box()
        let client = FastBinaryClient(socketPath: sockPath)
        client.onConnectionChanged = { ok in
            if ok {
                client.sendFastCmd(NdFastCmd(opcode: .clear))
            }
        }
        client.onMessage = { msg in
            if case .ttsPcmChunk(let hdr, let data) = msg {
                box.gotUtterance = hdr.utteranceId
                box.gotBytes = data.count
            }
        }
        client.start()
        for _ in 0..<40 {
            if box.gotUtterance != nil { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        client.stop()
        let seen = await serverTask.value
        #expect(seen.0 == NdMsgKind.fastCmd.rawValue && seen.1 == 16)
        #expect(box.gotUtterance == 9 && box.gotBytes == 4)
    }

    @Test("Decodes Phase 4 policy.status, task.status, and task.list events verbatim")
    func taskAndPolicyDecoding() throws {
        let policyJSON = """
        {"v":1,"type":"policy.status","seq":1,"session_id":"s1","ts_ms":1,"payload":{"policy":{"preset":"stay_on_site","allowed_domains":["docs.apple.com"],"allowed_apps":[],"max_steps":6}}}
        """.data(using: .utf8)!
        guard case .policyState(let policy) = try ProtocolParser.decodeInbound(policyJSON) else {
            Issue.record("Expected policyState")
            return
        }
        #expect(policy.preset == .stayOnSite)
        #expect(policy.allowedDomains == ["docs.apple.com"])
        #expect(policy.maxSteps == 6)

        let taskJSON = """
        {"v":1,"type":"task.status","seq":2,"session_id":"s1","ts_ms":2,"payload":{"task_id":"tsk_1","goal":"Export report","status":"running","policy_preset":"stay_on_site","step_count":2,"max_steps":6,"last_summary":"Clicked Export"}}
        """.data(using: .utf8)!
        guard case .taskStatus(let task) = try ProtocolParser.decodeInbound(taskJSON) else {
            Issue.record("Expected taskStatus")
            return
        }
        #expect(task.id == "tsk_1")
        #expect(task.step == 2 && task.maxSteps == 6)
        #expect(task.isActive == true)

        let listJSON = """
        {"v":1,"type":"task.list","seq":3,"session_id":"s1","ts_ms":3,"payload":{"tasks":[{"task_id":"tsk_1","goal":"Export report","status":"completed","policy_preset":"guide_only","step_count":1,"max_steps":1}]}}
        """.data(using: .utf8)!
        guard case .taskList(let list) = try ProtocolParser.decodeInbound(listJSON) else {
            Issue.record("Expected taskList")
            return
        }
        #expect(list.tasks.count == 1)
        #expect(list.tasks[0].isActive == false)
        #expect(list.tasks[0].policy.mappedDiveMode == .guide)
    }
}
