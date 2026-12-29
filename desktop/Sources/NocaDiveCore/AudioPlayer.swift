import AVFoundation
import Foundation

public enum PCMDecoder {
    public static let defaultSampleRate: Double = 24_000
    public static let minRate: Float = 0.75
    public static let maxRate: Float = 1.75

    public static func clampRate(_ rate: Double) -> Float {
        guard rate.isFinite else { return 1.0 }
        return min(maxRate, max(minRate, Float(rate)))
    }

    public static func decodeS16LEBytes(
        ptr: UnsafePointer<UInt8>,
        byteCount: Int,
        channels: Int = 1,
        into output: inout [[Float]]
    ) -> Int {
        guard channels >= 1, byteCount > 0 else { return 0 }
        let bytesPerFrame = channels * 2
        guard byteCount % bytesPerFrame == 0 else { return 0 }
        let frameCount = byteCount / bytesPerFrame
        if output.count != channels {
            output = Array(repeating: [Float](repeating: 0, count: frameCount), count: channels)
        } else {
            for ch in 0..<channels where output[ch].count != frameCount {
                output[ch] = [Float](repeating: 0, count: frameCount)
            }
        }
        var offset = 0
        for frame in 0..<frameCount {
            for ch in 0..<channels {
                let lo = UInt16(ptr[offset])
                let hi = UInt16(ptr[offset + 1])
                let sample = Int16(bitPattern: lo | (hi << 8))
                output[ch][frame] = Float(sample) / 32768.0
                offset += 2
            }
        }
        return frameCount
    }

    /// Decodes base64-encoded little-endian signed 16-bit PCM into normalized Float32 samples (`[-1, 1]`).
    /// Returns `nil` for empty strings, invalid base64, or truncated/odd byte lengths.
    public static func decodeS16LE(base64: String, channels: Int = 1) -> [[Float]]? {
        guard channels >= 1, !base64.isEmpty,
              let data = Data(base64Encoded: base64),
              !data.isEmpty else {
            return nil
        }
        var planar: [[Float]] = []
        let frames = data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            return decodeS16LEBytes(ptr: base, byteCount: raw.count, channels: channels, into: &planar)
        }
        return frames > 0 ? planar : nil
    }

    public static func applyEdgeFade(_ samples: inout [Float], fadeIn: Bool, fadeOut: Bool, rampFrames: Int = 48) {
        let count = samples.count
        guard count > 1 else { return }
        let ramp = min(rampFrames, count / 2)
        guard ramp > 0 else { return }
        if fadeIn {
            for i in 0..<ramp {
                samples[i] *= Float(i) / Float(ramp)
            }
        }
        if fadeOut {
            for i in 0..<ramp {
                samples[count - 1 - i] *= Float(i) / Float(ramp)
            }
        }
    }

    public static func makePCMBuffer(
        planarSamples: [[Float]],
        sampleRate: Double
    ) -> AVAudioPCMBuffer? {
        guard let first = planarSamples.first, !first.isEmpty, sampleRate > 0 else {
            return nil
        }
        let channels = AVAudioChannelCount(planarSamples.count)
        let frameCount = AVAudioFrameCount(first.count)
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return nil
        }
        buffer.frameLength = frameCount
        guard let channelData = buffer.floatChannelData else { return nil }
        for (ch, samples) in planarSamples.enumerated() {
            let dst = channelData[ch]
            samples.withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                dst.update(from: base, count: samples.count)
            }
        }
        return buffer
    }
}

public struct AudioPlayerSnapshot: Sendable, Equatable {
    public let isPlaying: Bool
    public let muted: Bool
    public let noAudio: Bool
    public let playbackRate: Float
    public let activeUtteranceId: String?
    public let queuedChunkCount: Int
    public let lastDecodedSampleCount: Int
    public let generation: UInt64
}

/// Real-time 24 kHz mono s16le TTS player backed by `AVAudioEngine`,
/// `AVAudioPlayerNode`, and pitch-preserving `AVAudioUnitTimePitch` (0.75-1.75x).
/// Supports immediate barge-in cancellation and silent `--no-audio` verification mode.
public final class AudioPlayer: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var timePitch: AVAudioUnitTimePitch?
    private var configuredSampleRate: Double = 0
    private var configuredChannels: AVAudioChannelCount = 0

    private var muted: Bool = false
    private var noAudio: Bool
    private var playbackRate: Float = 1.0
    private var activeUtteranceId: String?
    private var queuedChunkCount: Int = 0
    private var isPlaying: Bool = false
    private var lastDecodedSampleCount: Int = 0
    private var utteranceDone: Bool = false
    private var generation: UInt64 = 0

    public var onPlaybackStateChanged: (@Sendable (Bool) -> Void)?
    public var onError: (@Sendable (String) -> Void)?

    public init(noAudio: Bool = false, initialRate: Double = 1.0) {
        self.noAudio = noAudio
        self.playbackRate = PCMDecoder.clampRate(initialRate)
    }

    deinit {
        stopBargeIn()
        engine?.stop()
    }

    public var snapshot: AudioPlayerSnapshot {
        lock.withLock {
            AudioPlayerSnapshot(
                isPlaying: isPlaying,
                muted: muted,
                noAudio: noAudio,
                playbackRate: playbackRate,
                activeUtteranceId: activeUtteranceId,
                queuedChunkCount: queuedChunkCount,
                lastDecodedSampleCount: lastDecodedSampleCount,
                generation: generation
            )
        }
    }

    public func setNoAudio(_ enabled: Bool) {
        lock.withLock { noAudio = enabled }
    }

    public func setMuted(_ value: Bool) {
        let shouldStop = lock.withLock { () -> Bool in
            muted = value
            return value
        }
        if shouldStop {
            stopBargeIn()
        }
    }

    public func setRate(_ rate: Double) {
        let clamped = PCMDecoder.clampRate(rate)
        let pitchNode = lock.withLock { () -> AVAudioUnitTimePitch? in
            playbackRate = clamped
            return timePitch
        }
        pitchNode?.rate = clamped
    }

    /// Zero-copy raw s16le enqueue directly from SHM ring or binary socket bytes
    /// (zero base64 decode, zero JSON allocations).
    @discardableResult
    public func enqueueRawS16LE(
        utteranceId: String,
        ptr: UnsafePointer<UInt8>,
        byteCount: Int,
        sampleRate: Double = PCMDecoder.defaultSampleRate,
        channels: Int = 1
    ) -> Bool {
        let isMuted = lock.withLock { muted }
        guard !isMuted else { return false }

        let (needsReset, isFirstChunk, silent) = lock.withLock { () -> (Bool, Bool, Bool) in
            let switching = activeUtteranceId != nil && activeUtteranceId != utteranceId
            let first = switching || activeUtteranceId == nil
            return (switching, first, noAudio)
        }
        if needsReset {
            stopBargeIn()
        }

        let bytesPerFrame = max(2, channels * 2)
        guard byteCount > 0, byteCount % bytesPerFrame == 0 else {
            onError?("Invalid raw s16le PCM byte length: \(byteCount)")
            return false
        }
        let sampleCount = byteCount / bytesPerFrame

        if silent {
            let becamePlaying = lock.withLock { () -> Bool in
                let wasPlaying = isPlaying
                activeUtteranceId = utteranceId
                utteranceDone = false
                queuedChunkCount += 1
                lastDecodedSampleCount = sampleCount
                isPlaying = true
                return !wasPlaying
            }
            if becamePlaying { onPlaybackStateChanged?(true) }
            return true
        }

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount)),
              let channelData = buffer.floatChannelData else {
            onError?("Failed to allocate AVAudioPCMBuffer")
            return false
        }
        buffer.frameLength = AVAudioFrameCount(sampleCount)

        // Direct Int16 -> Float32 conversion straight into AVAudioPCMBuffer (no intermediate [[Float]]).
        var offset = 0
        for frame in 0..<sampleCount {
            for ch in 0..<channels {
                let lo = UInt16(ptr[offset])
                let hi = UInt16(ptr[offset + 1])
                let sample = Int16(bitPattern: lo | (hi << 8))
                channelData[ch][frame] = Float(sample) / 32768.0
                offset += 2
            }
        }
        if isFirstChunk {
            let ramp = min(48, sampleCount / 2)
            if ramp > 0 {
                for ch in 0..<channels {
                    for i in 0..<ramp {
                        channelData[ch][i] *= Float(i) / Float(ramp)
                    }
                }
            }
        }

        let (gen, becamePlaying, rate) = lock.withLock { () -> (UInt64, Bool, Float) in
            let wasPlaying = isPlaying
            activeUtteranceId = utteranceId
            utteranceDone = false
            queuedChunkCount += 1
            lastDecodedSampleCount = sampleCount
            isPlaying = true
            return (generation, !wasPlaying, playbackRate)
        }

        do {
            let player = try ensureEngineReady(sampleRate: sampleRate, channels: AVAudioChannelCount(channels), rate: rate)
            player.scheduleBuffer(buffer) { [weak self] in
                self?.handleChunkCompleted(generation: gen, utteranceId: utteranceId)
            }
            if !player.isPlaying {
                player.play()
            }
            if becamePlaying {
                onPlaybackStateChanged?(true)
            }
            return true
        } catch {
            lock.withLock {
                if generation == gen {
                    queuedChunkCount = max(0, queuedChunkCount - 1)
                    if queuedChunkCount == 0 {
                        isPlaying = false
                        activeUtteranceId = nil
                    }
                }
            }
            onError?("AudioEngine error: \(error.localizedDescription)")
            return false
        }
    }

    /// Decodes and enqueues a `tts.chunk` frame. Starting a different `utteranceId`
    /// while audio is active automatically cancels the prior utterance to prevent overlap.
    @discardableResult
    public func enqueueChunk(
        utteranceId: String,
        pcmBase64: String,
        sampleRate: Double = PCMDecoder.defaultSampleRate,
        channels: Int = 1,
        format: String = "s16le"
    ) -> Bool {
        guard format.lowercased() == "s16le" else {
            onError?("Unsupported TTS PCM format: \(format)")
            return false
        }
        let isMuted = lock.withLock { muted }
        guard !isMuted else { return false }

        guard var planar = PCMDecoder.decodeS16LE(base64: pcmBase64, channels: channels) else {
            onError?("Invalid s16le base64 audio chunk")
            return false
        }

        let (needsReset, isFirstChunk, silent) = lock.withLock { () -> (Bool, Bool, Bool) in
            let switching = activeUtteranceId != nil && activeUtteranceId != utteranceId
            let first = switching || activeUtteranceId == nil
            return (switching, first, noAudio)
        }
        if needsReset {
            stopBargeIn()
        }

        if isFirstChunk {
            for ch in 0..<planar.count {
                PCMDecoder.applyEdgeFade(&planar[ch], fadeIn: true, fadeOut: false, rampFrames: 48)
            }
        }

        let sampleCount = planar[0].count
        let (gen, becamePlaying, rate) = lock.withLock { () -> (UInt64, Bool, Float) in
            let wasPlaying = isPlaying
            activeUtteranceId = utteranceId
            utteranceDone = false
            queuedChunkCount += 1
            lastDecodedSampleCount = sampleCount
            isPlaying = true
            return (generation, !wasPlaying, playbackRate)
        }

        if silent {
            if becamePlaying { onPlaybackStateChanged?(true) }
            return true
        }

        guard let buffer = PCMDecoder.makePCMBuffer(planarSamples: planar, sampleRate: sampleRate) else {
            onError?("Failed to allocate AVAudioPCMBuffer")
            return false
        }

        do {
            let player = try ensureEngineReady(sampleRate: sampleRate, channels: AVAudioChannelCount(channels), rate: rate)
            player.scheduleBuffer(buffer) { [weak self] in
                self?.handleChunkCompleted(generation: gen, utteranceId: utteranceId)
            }
            if !player.isPlaying {
                player.play()
            }
            if becamePlaying {
                onPlaybackStateChanged?(true)
            }
            return true
        } catch {
            lock.withLock {
                if generation == gen {
                    queuedChunkCount = max(0, queuedChunkCount - 1)
                    if queuedChunkCount == 0 {
                        isPlaying = false
                        activeUtteranceId = nil
                    }
                }
            }
            onError?("AudioEngine error: \(error.localizedDescription)")
            return false
        }
    }

    public func markUtteranceDone(utteranceId: String) {
        let shouldFinishNow = lock.withLock { () -> Bool in
            guard activeUtteranceId == utteranceId else { return false }
            utteranceDone = true
            if noAudio || queuedChunkCount == 0 {
                activeUtteranceId = nil
                queuedChunkCount = 0
                isPlaying = false
                utteranceDone = false
                return true
            }
            return false
        }
        if shouldFinishNow {
            onPlaybackStateChanged?(false)
        }
    }

    /// Immediately halts scheduled TTS playback, drops all queued chunks, and invalidates
    /// completion callbacks so barge-in silences audio within milliseconds.
    public func stopBargeIn() {
        let (wasPlaying, player) = lock.withLock { () -> (Bool, AVAudioPlayerNode?) in
            let prev = isPlaying
            generation &+= 1
            activeUtteranceId = nil
            queuedChunkCount = 0
            isPlaying = false
            utteranceDone = false
            return (prev, playerNode)
        }
        if let player {
            player.stop()
            player.reset()
        }
        if wasPlaying {
            onPlaybackStateChanged?(false)
        }
    }

    private func handleChunkCompleted(generation completedGen: UInt64, utteranceId: String) {
        let becameIdle = lock.withLock { () -> Bool in
            guard generation == completedGen, activeUtteranceId == utteranceId else {
                return false
            }
            queuedChunkCount = max(0, queuedChunkCount - 1)
            if queuedChunkCount == 0 && utteranceDone {
                activeUtteranceId = nil
                isPlaying = false
                utteranceDone = false
                return true
            }
            return false
        }
        if becameIdle {
            onPlaybackStateChanged?(false)
        }
    }

    private func ensureEngineReady(
        sampleRate: Double,
        channels: AVAudioChannelCount,
        rate: Float
    ) throws -> AVAudioPlayerNode {
        if let existing = lock.withLock({ () -> AVAudioPlayerNode? in
            if let engine, let playerNode, let timePitch,
               configuredSampleRate == sampleRate,
               configuredChannels == channels {
                timePitch.rate = rate
                if !engine.isRunning {
                    try? engine.start()
                }
                return playerNode
            }
            return nil
        }) {
            return existing
        }

        let newEngine = AVAudioEngine()
        let newPlayer = AVAudioPlayerNode()
        let newPitch = AVAudioUnitTimePitch()
        newPitch.rate = rate
        newPitch.pitch = 0

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: false
        ) else {
            throw NSError(domain: "NocaDiveAudio", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid audio format"])
        }

        newEngine.attach(newPlayer)
        newEngine.attach(newPitch)
        newEngine.connect(newPlayer, to: newPitch, format: format)
        newEngine.connect(newPitch, to: newEngine.mainMixerNode, format: format)
        newEngine.prepare()
        try newEngine.start()

        lock.withLock {
            engine?.stop()
            engine = newEngine
            playerNode = newPlayer
            timePitch = newPitch
            configuredSampleRate = sampleRate
            configuredChannels = channels
        }
        return newPlayer
    }
}
