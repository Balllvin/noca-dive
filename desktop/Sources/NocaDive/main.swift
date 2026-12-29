import AppKit
import CoreGraphics
import Foundation
import NocaDiveCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let options: DiveLaunchOptions
    private var controller: DiveController?

    init(options: DiveLaunchOptions) {
        self.options = options
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = DiveController(options: options)
        self.controller = controller
        controller.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutdown()
    }
}

func runFastIPCBenchmark() {
    let w = 1280, h = 800, stride = w * 4
    var pixels = [UInt8](repeating: 48, count: stride * h)
    for y in 0..<h {
        let row = y * stride
        for x in 0..<w {
            let p = row + x * 4
            pixels[p] = UInt8((x &+ y) & 0xFF)
            pixels[p + 1] = UInt8((y * 2) & 0xFF)
            pixels[p + 2] = UInt8((x / 5) & 0xFF)
            pixels[p + 3] = 255
        }
    }

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    let data = Data(pixels)
    let provider = CGDataProvider(data: data as CFData)!
    let cgImage = CGImage(
        width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
        space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
    )!

    let iterations = 30
    // BEFORE: JPEG encode + base64
    var jpegB64Ms: [Double] = []
    var jpegBytes = 0
    for _ in 0..<iterations {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let jpeg = try! ScreenCaptureEngine.encode(image: cgImage, mime: "image/jpeg", jpegQuality: 0.72)
        let b64 = jpeg.base64EncodedString()
        let dt = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0
        jpegBytes = b64.utf8.count
        jpegB64Ms.append(dt)
    }

    // AFTER: DirtyRectTracker + POSIX SHM double-buffer publish (zero encode, zero base64)
    let tracker = DirtyRectTracker(pixelByteTolerance: 0)
    let shm = try! ShmFrameRegion(name: "/ndf_b\(getpid())", create: true, slotCapacity: 8 * 1024 * 1024, inspectCapacity: 1024 * 1024)
    let mapping = CaptureMapping(
        displayId: 1,
        displayLogicalBounds: CGRect(x: 0, y: 0, width: w, height: h),
        captureWidthPx: w,
        captureHeightPx: h,
        backingScale: 2.0
    )
    _ = pixels.withUnsafeBufferPointer {
        tracker.diffAndUpdate(src: $0.baseAddress!, width: w, height: h, bytesPerRow: stride)
    }

    var staticDiffMs: [Double] = []
    var dirtyDiffMs: [Double] = []
    var shmPublishMs: [Double] = []
    var totalAfterMs: [Double] = []

    for i in 0..<iterations {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let dStatic = pixels.withUnsafeBufferPointer {
            tracker.diffAndUpdate(src: $0.baseAddress!, width: w, height: h, bytesPerRow: stride)
        }
        let t1 = DispatchTime.now().uptimeNanoseconds
        staticDiffMs.append(Double(t1 &- t0) / 1_000_000.0)
        _ = dStatic

        // Mutate a 100x40 UI button region.
        let toggle: UInt8 = i % 2 == 0 ? 220 : 40
        for y in 24..<64 {
            let row = y * stride
            for x in 1040..<1140 {
                pixels[row + x * 4] = toggle
            }
        }
        let t2 = DispatchTime.now().uptimeNanoseconds
        let dChanged = pixels.withUnsafeBufferPointer {
            tracker.diffAndUpdate(src: $0.baseAddress!, width: w, height: h, bytesPerRow: stride)
        }
        let t3 = DispatchTime.now().uptimeNanoseconds
        dirtyDiffMs.append(Double(t3 &- t2) / 1_000_000.0)

        let t4 = DispatchTime.now().uptimeNanoseconds
        _ = try! pixels.withUnsafeBytes { raw in
            try shm.publishFrame(
                pixels: raw.baseAddress!,
                byteCount: raw.count,
                displayId: 1,
                widthPx: w,
                heightPx: h,
                strideBytes: stride,
                dirty: dChanged,
                mapping: mapping,
                isFullFrame: false
            )
        }
        let t5 = DispatchTime.now().uptimeNanoseconds
        shmPublishMs.append(Double(t5 &- t4) / 1_000_000.0)
        totalAfterMs.append(Double((t3 &- t2) &+ (t5 &- t4)) / 1_000_000.0)
    }

    // Audio PCM: 40 ms @ 24 kHz mono s16le (960 samples = 1,920 bytes)
    let pcm = [UInt8](repeating: 0x12, count: 1920)
    let pcmB64 = Data(pcm).base64EncodedString()
    let jsonLine = "{\"v\":1,\"type\":\"tts.chunk\",\"seq\":1,\"session_id\":\"s\",\"ts_ms\":1,\"payload\":{\"utterance_id\":\"u1\",\"chunk_index\":0,\"sample_rate\":24000,\"channels\":1,\"format\":\"s16le\",\"pcm_b64\":\"\(pcmB64)\"}}".data(using: .utf8)!
    let audioIters = 1000
    let player = AudioPlayer(noAudio: true, initialRate: 1.0)

    let ta0 = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<audioIters {
        if case .ttsChunk(let c) = try! ProtocolParser.decodeInbound(jsonLine) {
            _ = player.enqueueChunk(utteranceId: c.utteranceId, pcmBase64: c.pcmB64, sampleRate: c.sampleRate, channels: c.channels, format: c.format)
        }
    }
    let ta1 = DispatchTime.now().uptimeNanoseconds
    let beforePcmUs = Double(ta1 &- ta0) / Double(audioIters) / 1000.0

    let ring = try! ShmPcmRing(name: "/nda_b\(getpid())", create: true, capacity: 64 * 1024)
    let tb0 = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<audioIters {
        let gen = ring.generation
        _ = pcm.withUnsafeBytes { ring.write(ptr: $0.baseAddress!, byteCount: $0.count) }
        _ = ring.readAvailable(expectedGeneration: gen) { ptr, count in
            _ = player.enqueueRawS16LE(utteranceId: "u1", ptr: ptr, byteCount: count, sampleRate: 24_000, channels: 1)
        }
    }
    let tb1 = DispatchTime.now().uptimeNanoseconds
    let afterPcmUs = Double(tb1 &- tb0) / Double(audioIters) / 1000.0

    let tc0 = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<audioIters {
        player.stopBargeIn()
        ring.bumpGenerationFlush()
    }
    let tc1 = DispatchTime.now().uptimeNanoseconds
    let bargeInUs = Double(tc1 &- tc0) / Double(audioIters) / 1000.0

    func avg(_ xs: [Double]) -> Double { xs.reduce(0, +) / Double(max(1, xs.count)) }
    func p50(_ xs: [Double]) -> Double { let s = xs.sorted(); return s[s.count / 2] }

    print(String(format: "BENCH_FRAME 1280x800 BGRA8 (%d iters)", iterations))
    print(String(format: "  BEFORE jpeg+b64:       p50=%.3f ms  avg=%.3f ms  payload_b64=%d B", p50(jpegB64Ms), avg(jpegB64Ms), jpegBytes))
    print(String(format: "  AFTER  static diff:    p50=%.3f ms  avg=%.3f ms  (0 B sent)", p50(staticDiffMs), avg(staticDiffMs)))
    print(String(format: "  AFTER  dirty diff:     p50=%.3f ms  avg=%.3f ms  (100x40 bbox)", p50(dirtyDiffMs), avg(dirtyDiffMs)))
    print(String(format: "  AFTER  shm publish:    p50=%.3f ms  avg=%.3f ms", p50(shmPublishMs), avg(shmPublishMs)))
    print(String(format: "  AFTER  diff+shm total: p50=%.3f ms  avg=%.3f ms  speedup=%.2fx", p50(totalAfterMs), avg(totalAfterMs), avg(jpegB64Ms) / max(0.0001, avg(totalAfterMs))))
    print(String(format: "BENCH_AUDIO 40ms 24kHz mono s16le (%d iters)", audioIters))
    print(String(format: "  BEFORE json+b64+enq:   avg=%.2f us", beforePcmUs))
    print(String(format: "  AFTER  shm+raw+enq:    avg=%.2f us  speedup=%.2fx", afterPcmUs, beforePcmUs / max(0.001, afterPcmUs)))
    print(String(format: "  AFTER  barge-in flush: avg=%.3f us", bargeInUs))
}

if CommandLine.arguments.contains("--bench") {
    runFastIPCBenchmark()
    exit(0)
}

let opts = DiveLaunchOptions.parse(arguments: CommandLine.arguments)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate(options: opts)
app.delegate = delegate
app.run()
