import CNocaShm
import Darwin
import Foundation

// MARK: - v2 Fast Protocol Constants (`bridge-rs/FAST_PROTOCOL.md`)

public let kNdFrameMagic: UInt32 = 0x4E44_4232     // "NDB2"
public let kNdShmFrameMagic: UInt32 = 0x4E44_4652  // "NDFR"
public let kNdShmPcmMagic: UInt32 = 0x4E44_5043    // "NDPC"
public let kNdFastProtocolVersion: UInt32 = 2
public let kNdInvalidSlot: UInt32 = 0xFFFF_FFFF

public let kNdDefaultFrameSlotCapacity: Int = 32 * 1024 * 1024   // 32 MiB
public let kNdDefaultInspectCapacity: Int = 8 * 1024 * 1024      // 8 MiB
public let kNdDefaultPcmRingCapacity: Int = 1024 * 1024          // 1 MiB (power of two)

public enum NdMsgKind: UInt16, Sendable {
    case jsonEvent = 0x0001
    case frameReady = 0x0002
    case inspectReady = 0x0003
    case ttsPcmChunk = 0x0010
    case ttsPcmNotify = 0x0011
    case asrPcmChunk = 0x0020
    case asrEventBin = 0x0021
    case fastCmd = 0x0030
    case takeoverAbort = 0x0040
}

public enum NdPixelFormat: UInt32, Sendable {
    case bgra8 = 1
    case rgba8 = 2
    case rgb8 = 3
}

public enum NdFastCmdOpcode: UInt16, Sendable {
    case stop = 1
    case pause = 2
    case resume = 3
    case mute = 4
    case unmute = 5
    case guide = 6
    case act = 7
    case clear = 8
    case scroll = 9
    case speed = 10
    case pttStart = 11
    case pttStop = 12
    case ttsStop = 13
}

public enum NdTakeoverWireCode: UInt16, Sendable {
    case mouseMove = 1
    case keypress = 2
    case doubleEsc = 3
    case hotkeyStop = 4
    case hudStop = 5
}

public enum NdAsrEventKind: UInt16, Sendable {
    case partial = 1
    case final = 2
    case speechStart = 3
    case speechEnd = 4
    case micSilent = 5
}

// MARK: - Little-endian fixed-layout wire & SHM structs

public struct NdFrameHeader: Sendable, Equatable {
    public var magic: UInt32 = kNdFrameMagic
    public var kind: UInt16
    public var flags: UInt16
    public var payloadLen: UInt32
    public var seq: UInt32

    public static let byteSize = 16

    public init(kind: NdMsgKind, flags: UInt16 = 0, payloadLen: UInt32, seq: UInt32) {
        self.kind = kind.rawValue
        self.flags = flags
        self.payloadLen = payloadLen
        self.seq = seq
    }

    public func write(to ptr: UnsafeMutableRawPointer) {
        ptr.storeBytes(of: magic.littleEndian, toByteOffset: 0, as: UInt32.self)
        ptr.storeBytes(of: kind.littleEndian, toByteOffset: 4, as: UInt16.self)
        ptr.storeBytes(of: flags.littleEndian, toByteOffset: 6, as: UInt16.self)
        ptr.storeBytes(of: payloadLen.littleEndian, toByteOffset: 8, as: UInt32.self)
        ptr.storeBytes(of: seq.littleEndian, toByteOffset: 12, as: UInt32.self)
    }

    public static func read(from ptr: UnsafeRawPointer) -> NdFrameHeader? {
        let magic = UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
        guard magic == kNdFrameMagic else { return nil }
        let kind = UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: 4, as: UInt16.self))
        let flags = UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: 6, as: UInt16.self))
        let len = UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
        let seq = UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
        return NdFrameHeader(rawMagic: magic, kind: kind, flags: flags, payloadLen: len, seq: seq)
    }

    private init(rawMagic: UInt32, kind: UInt16, flags: UInt16, payloadLen: UInt32, seq: UInt32) {
        self.magic = rawMagic
        self.kind = kind
        self.flags = flags
        self.payloadLen = payloadLen
        self.seq = seq
    }
}

public struct NdFrameMeta: Sendable, Equatable {
    public var frameSeq: UInt64
    public var monotonicNs: UInt64
    public var slotIdx: UInt32
    public var displayId: UInt32
    public var captureWidthPx: UInt32
    public var captureHeightPx: UInt32
    public var strideBytes: UInt32
    public var pixelFormat: UInt32
    public var dirtyX: UInt32
    public var dirtyY: UInt32
    public var dirtyW: UInt32
    public var dirtyH: UInt32
    public var displayOriginXPt: Float
    public var displayOriginYPt: Float
    public var displayWidthPt: Float
    public var displayHeightPt: Float
    public var backingScale: Float
    public var changeScore: Float
    public var dataLen: UInt32
    public var flags: UInt32

    /// Exact byte size: 2*8 + 10*4 + 6*4 + 2*4 = 88 bytes.
    public static let byteSize = 88

    public init(
        frameSeq: UInt64,
        monotonicNs: UInt64,
        slotIdx: UInt32,
        displayId: UInt32,
        captureWidthPx: UInt32,
        captureHeightPx: UInt32,
        strideBytes: UInt32,
        pixelFormat: NdPixelFormat = .bgra8,
        dirtyX: UInt32,
        dirtyY: UInt32,
        dirtyW: UInt32,
        dirtyH: UInt32,
        displayOriginXPt: Float,
        displayOriginYPt: Float,
        displayWidthPt: Float,
        displayHeightPt: Float,
        backingScale: Float,
        changeScore: Float,
        dataLen: UInt32,
        flags: UInt32
    ) {
        self.frameSeq = frameSeq
        self.monotonicNs = monotonicNs
        self.slotIdx = slotIdx
        self.displayId = displayId
        self.captureWidthPx = captureWidthPx
        self.captureHeightPx = captureHeightPx
        self.strideBytes = strideBytes
        self.pixelFormat = pixelFormat.rawValue
        self.dirtyX = dirtyX
        self.dirtyY = dirtyY
        self.dirtyW = dirtyW
        self.dirtyH = dirtyH
        self.displayOriginXPt = displayOriginXPt
        self.displayOriginYPt = displayOriginYPt
        self.displayWidthPt = displayWidthPt
        self.displayHeightPt = displayHeightPt
        self.backingScale = backingScale
        self.changeScore = changeScore
        self.dataLen = dataLen
        self.flags = flags
    }

    public func write(to ptr: UnsafeMutableRawPointer) {
        ptr.storeBytes(of: frameSeq.littleEndian, toByteOffset: 0, as: UInt64.self)
        ptr.storeBytes(of: monotonicNs.littleEndian, toByteOffset: 8, as: UInt64.self)
        ptr.storeBytes(of: slotIdx.littleEndian, toByteOffset: 16, as: UInt32.self)
        ptr.storeBytes(of: displayId.littleEndian, toByteOffset: 20, as: UInt32.self)
        ptr.storeBytes(of: captureWidthPx.littleEndian, toByteOffset: 24, as: UInt32.self)
        ptr.storeBytes(of: captureHeightPx.littleEndian, toByteOffset: 28, as: UInt32.self)
        ptr.storeBytes(of: strideBytes.littleEndian, toByteOffset: 32, as: UInt32.self)
        ptr.storeBytes(of: pixelFormat.littleEndian, toByteOffset: 36, as: UInt32.self)
        ptr.storeBytes(of: dirtyX.littleEndian, toByteOffset: 40, as: UInt32.self)
        ptr.storeBytes(of: dirtyY.littleEndian, toByteOffset: 44, as: UInt32.self)
        ptr.storeBytes(of: dirtyW.littleEndian, toByteOffset: 48, as: UInt32.self)
        ptr.storeBytes(of: dirtyH.littleEndian, toByteOffset: 52, as: UInt32.self)
        ptr.storeBytes(of: displayOriginXPt.bitPattern.littleEndian, toByteOffset: 56, as: UInt32.self)
        ptr.storeBytes(of: displayOriginYPt.bitPattern.littleEndian, toByteOffset: 60, as: UInt32.self)
        ptr.storeBytes(of: displayWidthPt.bitPattern.littleEndian, toByteOffset: 64, as: UInt32.self)
        ptr.storeBytes(of: displayHeightPt.bitPattern.littleEndian, toByteOffset: 68, as: UInt32.self)
        ptr.storeBytes(of: backingScale.bitPattern.littleEndian, toByteOffset: 72, as: UInt32.self)
        ptr.storeBytes(of: changeScore.bitPattern.littleEndian, toByteOffset: 76, as: UInt32.self)
        ptr.storeBytes(of: dataLen.littleEndian, toByteOffset: 80, as: UInt32.self)
        ptr.storeBytes(of: flags.littleEndian, toByteOffset: 84, as: UInt32.self)
    }

    public static func read(from ptr: UnsafeRawPointer) -> NdFrameMeta {
        NdFrameMeta(
            frameSeq: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 0, as: UInt64.self)),
            monotonicNs: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 8, as: UInt64.self)),
            slotIdx: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 16, as: UInt32.self)),
            displayId: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 20, as: UInt32.self)),
            captureWidthPx: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 24, as: UInt32.self)),
            captureHeightPx: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 28, as: UInt32.self)),
            strideBytes: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 32, as: UInt32.self)),
            pixelFormat: NdPixelFormat(rawValue: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 36, as: UInt32.self))) ?? .bgra8,
            dirtyX: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 40, as: UInt32.self)),
            dirtyY: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 44, as: UInt32.self)),
            dirtyW: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 48, as: UInt32.self)),
            dirtyH: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 52, as: UInt32.self)),
            displayOriginXPt: Float(bitPattern: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 56, as: UInt32.self))),
            displayOriginYPt: Float(bitPattern: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 60, as: UInt32.self))),
            displayWidthPt: Float(bitPattern: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 64, as: UInt32.self))),
            displayHeightPt: Float(bitPattern: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 68, as: UInt32.self))),
            backingScale: Float(bitPattern: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 72, as: UInt32.self))),
            changeScore: Float(bitPattern: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 76, as: UInt32.self))),
            dataLen: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 80, as: UInt32.self)),
            flags: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 84, as: UInt32.self))
        )
    }
}

public struct NdInspectMeta: Sendable, Equatable {
    public var inspectId: UInt64
    public var sourceFrameSeq: UInt64
    public var displayId: UInt32
    public var pixelFormat: UInt32
    public var cropOriginXPx: UInt32
    public var cropOriginYPx: UInt32
    public var cropSourceWPx: UInt32
    public var cropSourceHPx: UInt32
    public var cropImageWPx: UInt32
    public var cropImageHPx: UInt32
    public var captureWPx: UInt32
    public var captureHPx: UInt32
    public var strideBytes: UInt32
    public var dataLen: UInt32
    public var ok: UInt32
    public var reserved0: UInt32 = 0
    public var reserved1: UInt64 = 0

    public static let byteSize = 80

    public init(
        inspectId: UInt64,
        sourceFrameSeq: UInt64,
        displayId: UInt32,
        pixelFormat: NdPixelFormat = .bgra8,
        cropOriginXPx: UInt32,
        cropOriginYPx: UInt32,
        cropSourceWPx: UInt32,
        cropSourceHPx: UInt32,
        cropImageWPx: UInt32,
        cropImageHPx: UInt32,
        captureWPx: UInt32,
        captureHPx: UInt32,
        strideBytes: UInt32,
        dataLen: UInt32,
        ok: UInt32
    ) {
        self.inspectId = inspectId
        self.sourceFrameSeq = sourceFrameSeq
        self.displayId = displayId
        self.pixelFormat = pixelFormat.rawValue
        self.cropOriginXPx = cropOriginXPx
        self.cropOriginYPx = cropOriginYPx
        self.cropSourceWPx = cropSourceWPx
        self.cropSourceHPx = cropSourceHPx
        self.cropImageWPx = cropImageWPx
        self.cropImageHPx = cropImageHPx
        self.captureWPx = captureWPx
        self.captureHPx = captureHPx
        self.strideBytes = strideBytes
        self.dataLen = dataLen
        self.ok = ok
    }

    public func write(to ptr: UnsafeMutableRawPointer) {
        ptr.storeBytes(of: inspectId.littleEndian, toByteOffset: 0, as: UInt64.self)
        ptr.storeBytes(of: sourceFrameSeq.littleEndian, toByteOffset: 8, as: UInt64.self)
        ptr.storeBytes(of: displayId.littleEndian, toByteOffset: 16, as: UInt32.self)
        ptr.storeBytes(of: pixelFormat.littleEndian, toByteOffset: 20, as: UInt32.self)
        ptr.storeBytes(of: cropOriginXPx.littleEndian, toByteOffset: 24, as: UInt32.self)
        ptr.storeBytes(of: cropOriginYPx.littleEndian, toByteOffset: 28, as: UInt32.self)
        ptr.storeBytes(of: cropSourceWPx.littleEndian, toByteOffset: 32, as: UInt32.self)
        ptr.storeBytes(of: cropSourceHPx.littleEndian, toByteOffset: 36, as: UInt32.self)
        ptr.storeBytes(of: cropImageWPx.littleEndian, toByteOffset: 40, as: UInt32.self)
        ptr.storeBytes(of: cropImageHPx.littleEndian, toByteOffset: 44, as: UInt32.self)
        ptr.storeBytes(of: captureWPx.littleEndian, toByteOffset: 48, as: UInt32.self)
        ptr.storeBytes(of: captureHPx.littleEndian, toByteOffset: 52, as: UInt32.self)
        ptr.storeBytes(of: strideBytes.littleEndian, toByteOffset: 56, as: UInt32.self)
        ptr.storeBytes(of: dataLen.littleEndian, toByteOffset: 60, as: UInt32.self)
        ptr.storeBytes(of: ok.littleEndian, toByteOffset: 64, as: UInt32.self)
        ptr.storeBytes(of: reserved0.littleEndian, toByteOffset: 68, as: UInt32.self)
        ptr.storeBytes(of: reserved1.littleEndian, toByteOffset: 72, as: UInt64.self)
    }

    public static func read(from ptr: UnsafeRawPointer) -> NdInspectMeta {
        NdInspectMeta(
            inspectId: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 0, as: UInt64.self)),
            sourceFrameSeq: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 8, as: UInt64.self)),
            displayId: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 16, as: UInt32.self)),
            pixelFormat: NdPixelFormat(rawValue: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 20, as: UInt32.self))) ?? .bgra8,
            cropOriginXPx: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 24, as: UInt32.self)),
            cropOriginYPx: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 28, as: UInt32.self)),
            cropSourceWPx: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 32, as: UInt32.self)),
            cropSourceHPx: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 36, as: UInt32.self)),
            cropImageWPx: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 40, as: UInt32.self)),
            cropImageHPx: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 44, as: UInt32.self)),
            captureWPx: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 48, as: UInt32.self)),
            captureHPx: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 52, as: UInt32.self)),
            strideBytes: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 56, as: UInt32.self)),
            dataLen: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 60, as: UInt32.self)),
            ok: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 64, as: UInt32.self))
        )
    }
}

public struct NdPcmHeader: Sendable, Equatable {
    public var utteranceId: UInt64
    public var generation: UInt64
    public var chunkIndex: UInt32
    public var sampleRate: UInt32
    public var byteLen: UInt32
    public var channels: UInt16
    public var format: UInt16

    public static let byteSize = 32

    public init(
        utteranceId: UInt64,
        generation: UInt64,
        chunkIndex: UInt32,
        sampleRate: UInt32 = 24_000,
        byteLen: UInt32,
        channels: UInt16 = 1,
        format: UInt16 = 1
    ) {
        self.utteranceId = utteranceId
        self.generation = generation
        self.chunkIndex = chunkIndex
        self.sampleRate = sampleRate
        self.byteLen = byteLen
        self.channels = channels
        self.format = format
    }

    public func write(to ptr: UnsafeMutableRawPointer) {
        ptr.storeBytes(of: utteranceId.littleEndian, toByteOffset: 0, as: UInt64.self)
        ptr.storeBytes(of: generation.littleEndian, toByteOffset: 8, as: UInt64.self)
        ptr.storeBytes(of: chunkIndex.littleEndian, toByteOffset: 16, as: UInt32.self)
        ptr.storeBytes(of: sampleRate.littleEndian, toByteOffset: 20, as: UInt32.self)
        ptr.storeBytes(of: byteLen.littleEndian, toByteOffset: 24, as: UInt32.self)
        ptr.storeBytes(of: channels.littleEndian, toByteOffset: 28, as: UInt16.self)
        ptr.storeBytes(of: format.littleEndian, toByteOffset: 30, as: UInt16.self)
    }

    public static func read(from ptr: UnsafeRawPointer) -> NdPcmHeader {
        NdPcmHeader(
            utteranceId: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 0, as: UInt64.self)),
            generation: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 8, as: UInt64.self)),
            chunkIndex: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 16, as: UInt32.self)),
            sampleRate: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 20, as: UInt32.self)),
            byteLen: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 24, as: UInt32.self)),
            channels: UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: 28, as: UInt16.self)),
            format: UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: 30, as: UInt16.self))
        )
    }
}

public struct NdAsrEventBin: Sendable, Equatable {
    public var utteranceId: UInt64
    public var latencyUs: UInt32
    public var kind: UInt16
    public var stabilityQ16: UInt16
    public var stableBytes: UInt16
    public var flags: UInt16
    public var textLen: UInt32

    public static let byteSize = 24

    public static func read(from ptr: UnsafeRawPointer) -> NdAsrEventBin {
        NdAsrEventBin(
            utteranceId: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 0, as: UInt64.self)),
            latencyUs: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)),
            kind: UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: 12, as: UInt16.self)),
            stabilityQ16: UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: 14, as: UInt16.self)),
            stableBytes: UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: 16, as: UInt16.self)),
            flags: UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: 18, as: UInt16.self)),
            textLen: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 20, as: UInt32.self))
        )
    }
}

public struct NdFastCmd: Sendable, Equatable {
    public var opcode: UInt16
    public var flags: UInt16
    public var arg0: Int32
    public var arg1: Int32
    public var reserved: UInt32 = 0

    public static let byteSize = 16

    public init(opcode: NdFastCmdOpcode, flags: UInt16 = 0, arg0: Int32 = 0, arg1: Int32 = 0) {
        self.opcode = opcode.rawValue
        self.flags = flags
        self.arg0 = arg0
        self.arg1 = arg1
    }

    public func write(to ptr: UnsafeMutableRawPointer) {
        ptr.storeBytes(of: opcode.littleEndian, toByteOffset: 0, as: UInt16.self)
        ptr.storeBytes(of: flags.littleEndian, toByteOffset: 2, as: UInt16.self)
        ptr.storeBytes(of: arg0.littleEndian, toByteOffset: 4, as: Int32.self)
        ptr.storeBytes(of: arg1.littleEndian, toByteOffset: 8, as: Int32.self)
        ptr.storeBytes(of: reserved.littleEndian, toByteOffset: 12, as: UInt32.self)
    }
}

public struct NdTakeoverAbort: Sendable, Equatable {
    public var tsNs: UInt64
    public var reason: UInt16
    public var reserved: UInt16 = 0
    public var deltaPx: Float
    public var discardedBatchHash: UInt64

    public static let byteSize = 24

    public init(tsNs: UInt64, reason: NdTakeoverWireCode, deltaPx: Float = 0, discardedBatchHash: UInt64 = 0) {
        self.tsNs = tsNs
        self.reason = reason.rawValue
        self.deltaPx = deltaPx
        self.discardedBatchHash = discardedBatchHash
    }

    public func write(to ptr: UnsafeMutableRawPointer) {
        ptr.storeBytes(of: tsNs.littleEndian, toByteOffset: 0, as: UInt64.self)
        ptr.storeBytes(of: reason.littleEndian, toByteOffset: 8, as: UInt16.self)
        ptr.storeBytes(of: reserved.littleEndian, toByteOffset: 10, as: UInt16.self)
        ptr.storeBytes(of: deltaPx.bitPattern.littleEndian, toByteOffset: 12, as: UInt32.self)
        ptr.storeBytes(of: discardedBatchHash.littleEndian, toByteOffset: 16, as: UInt64.self)
    }
}

// MARK: - POSIX SHM Validation & Helpers

public enum ShmError: Error, CustomStringConvertible {
    case nameTooLong(String)
    case openFailed(String, Int32)
    case truncateFailed(String, Int32)
    case mmapFailed(String, Int32)
    case invalidHeader(String)
    case bufferTooSmall(required: Int, capacity: Int)

    public var description: String {
        switch self {
        case .nameTooLong(let n): "POSIX shm_open name must be <31 bytes on macOS: '\(n)'"
        case .openFailed(let n, let e): "shm_open('\(n)') failed: \(String(cString: strerror(e)))"
        case .truncateFailed(let n, let e): "ftruncate('\(n)') failed: \(String(cString: strerror(e)))"
        case .mmapFailed(let n, let e): "mmap('\(n)') failed: \(String(cString: strerror(e)))"
        case .invalidHeader(let msg): "Invalid SHM header: \(msg)"
        case .bufferTooSmall(let r, let c): "SHM slot too small (need \(r)B, capacity \(c)B)"
        }
    }
}

@inline(__always)
private func atomicLoadU64Acquire(_ ptr: UnsafeMutableRawPointer, offset: Int) -> UInt64 {
    noca_atomic_load_u64_acq(ptr, Int32(offset))
}

@inline(__always)
private func atomicStoreU64Release(_ ptr: UnsafeMutableRawPointer, offset: Int, value: UInt64) {
    noca_atomic_store_u64_rel(ptr, Int32(offset), value)
}

@inline(__always)
private func atomicLoadU32Acquire(_ ptr: UnsafeMutableRawPointer, offset: Int) -> UInt32 {
    noca_atomic_load_u32_acq(ptr, Int32(offset))
}

@inline(__always)
private func atomicStoreU32Release(_ ptr: UnsafeMutableRawPointer, offset: Int, value: UInt32) {
    noca_atomic_store_u32_rel(ptr, Int32(offset), value)
}

@inline(__always)
private func atomicAddU64AcqRel(_ ptr: UnsafeMutableRawPointer, offset: Int, delta: UInt64) -> UInt64 {
    noca_atomic_add_u64_acqrel(ptr, Int32(offset), delta)
}

private func validateShmName(_ name: String) throws {
    let utf8 = name.utf8
    guard !utf8.isEmpty, name.hasPrefix("/"), utf8.count < 31 else {
        throw ShmError.nameTooLong(name)
    }
}

// MARK: - Double-Buffered Video Frame SHM (`NDFR`)

public final class ShmFrameRegion: @unchecked Sendable {
    public let name: String
    public let slotCapacity: Int
    public let inspectCapacity: Int
    public let totalSize: Int
    public let inspectOffset: Int
    private let base: UnsafeMutableRawPointer
    private let ownsUnlink: Bool
    private var frameSeq: UInt64 = 0

    public static let headerSize = 128

    private static func slotOffset(slot: Int, slotCapacity: Int) -> Int {
        headerSize + slot * (NdFrameMeta.byteSize + slotCapacity)
    }

    public init(
        name: String,
        create: Bool,
        slotCapacity: Int = kNdDefaultFrameSlotCapacity,
        inspectCapacity: Int = kNdDefaultInspectCapacity
    ) throws {
        try validateShmName(name)
        let inspectOff = Self.headerSize + 2 * (NdFrameMeta.byteSize + slotCapacity)
        let total = inspectOff + NdInspectMeta.byteSize + inspectCapacity
        let flags: Int32 = create ? (O_CREAT | O_RDWR) : O_RDWR
        let fd = noca_shm_open(name, flags, UInt32(S_IRUSR | S_IWUSR))
        guard fd >= 0 else { throw ShmError.openFailed(name, errno) }
        defer { Darwin.close(fd) }

        if create {
            guard ftruncate(fd, off_t(total)) == 0 else {
                let err = errno
                shm_unlink(name)
                throw ShmError.truncateFailed(name, err)
            }
        }
        guard let mapped = mmap(nil, total, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
              mapped != MAP_FAILED else {
            let err = errno
            if create { shm_unlink(name) }
            throw ShmError.mmapFailed(name, err)
        }

        self.name = name
        self.slotCapacity = slotCapacity
        self.inspectCapacity = inspectCapacity
        self.inspectOffset = inspectOff
        self.totalSize = total
        self.base = mapped
        self.ownsUnlink = create

        if create {
            mapped.storeBytes(of: kNdShmFrameMagic.littleEndian, toByteOffset: 0, as: UInt32.self)
            mapped.storeBytes(of: kNdFastProtocolVersion.littleEndian, toByteOffset: 4, as: UInt32.self)
            mapped.storeBytes(of: UInt32(2).littleEndian, toByteOffset: 8, as: UInt32.self)
            mapped.storeBytes(of: UInt32(0).littleEndian, toByteOffset: 12, as: UInt32.self)
            mapped.storeBytes(of: UInt64(slotCapacity).littleEndian, toByteOffset: 16, as: UInt64.self)
            mapped.storeBytes(of: UInt64(inspectOff).littleEndian, toByteOffset: 24, as: UInt64.self)
            mapped.storeBytes(of: UInt64(inspectCapacity).littleEndian, toByteOffset: 32, as: UInt64.self)
            atomicStoreU64Release(mapped, offset: 40, value: 0)
            atomicStoreU32Release(mapped, offset: 48, value: 1)
            atomicStoreU32Release(mapped, offset: 52, value: kNdInvalidSlot)
        } else {
            let magic = UInt32(littleEndian: mapped.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            guard magic == kNdShmFrameMagic else {
                munmap(mapped, total)
                throw ShmError.invalidHeader("expected NDFR magic, got \(String(magic, radix: 16))")
            }
        }
    }

    deinit {
        munmap(base, totalSize)
        if ownsUnlink {
            shm_unlink(name)
        }
    }

    /// Lock-free double-buffer publish of raw BGRA8/RGBA8/RGB8 frame pixels + dirty rect.
    public func publishFrame(
        pixels: UnsafeRawPointer,
        byteCount: Int,
        displayId: UInt32,
        widthPx: Int,
        heightPx: Int,
        strideBytes: Int,
        pixelFormat: NdPixelFormat = .bgra8,
        dirty: DirtyRect,
        mapping: CaptureMapping,
        monotonicNs: UInt64 = DispatchTime.now().uptimeNanoseconds,
        isFullFrame: Bool
    ) throws -> NdFrameMeta {
        guard byteCount <= slotCapacity else {
            throw ShmError.bufferTooSmall(required: byteCount, capacity: slotCapacity)
        }
        let currentActive = atomicLoadU32Acquire(base, offset: 48)
        let readerSlot = atomicLoadU32Acquire(base, offset: 52)
        var targetSlot: Int = currentActive == 0 ? 1 : 0
        if targetSlot == Int(readerSlot) {
            targetSlot = currentActive == 0 ? 0 : 1
        }
        let slotBase = base.advanced(by: Self.slotOffset(slot: targetSlot, slotCapacity: slotCapacity))
        let pixelDst = slotBase.advanced(by: NdFrameMeta.byteSize)
        memcpy(pixelDst, pixels, byteCount)

        frameSeq &+= 1
        let flags: UInt32 = (isFullFrame ? 1 : 0) | (dirty.isEmpty ? 0 : 2)
        let meta = NdFrameMeta(
            frameSeq: frameSeq,
            monotonicNs: monotonicNs,
            slotIdx: UInt32(targetSlot),
            displayId: displayId,
            captureWidthPx: UInt32(widthPx),
            captureHeightPx: UInt32(heightPx),
            strideBytes: UInt32(strideBytes),
            pixelFormat: pixelFormat,
            dirtyX: UInt32(max(0, dirty.x)),
            dirtyY: UInt32(max(0, dirty.y)),
            dirtyW: UInt32(max(0, dirty.width)),
            dirtyH: UInt32(max(0, dirty.height)),
            displayOriginXPt: Float(mapping.displayLogicalBounds.minX),
            displayOriginYPt: Float(mapping.displayLogicalBounds.minY),
            displayWidthPt: Float(mapping.logicalWidth),
            displayHeightPt: Float(mapping.logicalHeight),
            backingScale: Float(mapping.backingScale),
            changeScore: Float(dirty.changeScore),
            dataLen: UInt32(byteCount),
            flags: flags
        )
        meta.write(to: slotBase)
        atomicStoreU32Release(base, offset: 48, value: UInt32(targetSlot))
        atomicStoreU64Release(base, offset: 40, value: frameSeq)
        return meta
    }

    public func readActiveFrame<R>(_ body: (NdFrameMeta, UnsafeRawBufferPointer) -> R) -> R? {
        let slot = atomicLoadU32Acquire(base, offset: 48)
        guard slot == 0 || slot == 1 else { return nil }
        atomicStoreU32Release(base, offset: 52, value: slot)
        defer { atomicStoreU32Release(base, offset: 52, value: kNdInvalidSlot) }
        let slotBase = base.advanced(by: Self.slotOffset(slot: Int(slot), slotCapacity: slotCapacity))
        let meta = NdFrameMeta.read(from: slotBase)
        let len = min(Int(meta.dataLen), slotCapacity)
        let raw = UnsafeRawBufferPointer(start: slotBase.advanced(by: NdFrameMeta.byteSize), count: len)
        return body(meta, raw)
    }

    public func publishInspect(
        pixels: UnsafeRawPointer,
        byteCount: Int,
        meta: NdInspectMeta
    ) throws -> NdInspectMeta {
        guard byteCount <= inspectCapacity else {
            throw ShmError.bufferTooSmall(required: byteCount, capacity: inspectCapacity)
        }
        let slotBase = base.advanced(by: inspectOffset)
        if byteCount > 0 {
            memcpy(slotBase.advanced(by: NdInspectMeta.byteSize), pixels, byteCount)
        }
        var out = meta
        out.dataLen = UInt32(byteCount)
        out.write(to: slotBase)
        return out
    }
}

// MARK: - SPSC Audio PCM Ring SHM (`NDPC`)

public final class ShmPcmRing: @unchecked Sendable {
    public let name: String
    public let capacity: Int
    public let totalSize: Int
    private let base: UnsafeMutableRawPointer
    private let dataBase: UnsafeMutableRawPointer
    private let mask: UInt64
    private let ownsUnlink: Bool

    public static let headerSize = 64

    public init(name: String, create: Bool, capacity: Int = kNdDefaultPcmRingCapacity) throws {
        try validateShmName(name)
        guard capacity > 0, (capacity & (capacity - 1)) == 0 else {
            throw ShmError.invalidHeader("PCM ring capacity must be a power of two")
        }
        let total = Self.headerSize + capacity
        let flags: Int32 = create ? (O_CREAT | O_RDWR) : O_RDWR
        let fd = noca_shm_open(name, flags, UInt32(S_IRUSR | S_IWUSR))
        guard fd >= 0 else { throw ShmError.openFailed(name, errno) }
        defer { Darwin.close(fd) }

        if create {
            guard ftruncate(fd, off_t(total)) == 0 else {
                let err = errno
                shm_unlink(name)
                throw ShmError.truncateFailed(name, err)
            }
        }
        guard let mapped = mmap(nil, total, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
              mapped != MAP_FAILED else {
            let err = errno
            if create { shm_unlink(name) }
            throw ShmError.mmapFailed(name, err)
        }

        self.name = name
        self.capacity = capacity
        self.totalSize = total
        self.base = mapped
        self.dataBase = mapped.advanced(by: Self.headerSize)
        self.mask = UInt64(capacity - 1)
        self.ownsUnlink = create

        if create {
            mapped.storeBytes(of: kNdShmPcmMagic.littleEndian, toByteOffset: 0, as: UInt32.self)
            mapped.storeBytes(of: kNdFastProtocolVersion.littleEndian, toByteOffset: 4, as: UInt32.self)
            mapped.storeBytes(of: UInt32(24_000).littleEndian, toByteOffset: 8, as: UInt32.self)
            mapped.storeBytes(of: UInt16(1).littleEndian, toByteOffset: 12, as: UInt16.self)
            mapped.storeBytes(of: UInt16(1).littleEndian, toByteOffset: 14, as: UInt16.self)
            mapped.storeBytes(of: UInt32(capacity).littleEndian, toByteOffset: 16, as: UInt32.self)
            mapped.storeBytes(of: UInt32(0).littleEndian, toByteOffset: 20, as: UInt32.self)
            atomicStoreU64Release(mapped, offset: 24, value: 0)
            atomicStoreU64Release(mapped, offset: 32, value: 0)
            atomicStoreU64Release(mapped, offset: 40, value: 0)
        } else {
            let magic = UInt32(littleEndian: mapped.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            guard magic == kNdShmPcmMagic else {
                munmap(mapped, total)
                throw ShmError.invalidHeader("expected NDPC magic, got \(String(magic, radix: 16))")
            }
        }
    }

    deinit {
        munmap(base, totalSize)
        if ownsUnlink {
            shm_unlink(name)
        }
    }

    public var generation: UInt64 {
        atomicLoadU64Acquire(base, offset: 40)
    }

    /// Bumps generation and resets read_pos = write_pos (<1 us barge-in flush).
    @discardableResult
    public func bumpGenerationFlush() -> UInt64 {
        let next = atomicAddU64AcqRel(base, offset: 40, delta: 1)
        let wp = atomicLoadU64Acquire(base, offset: 24)
        atomicStoreU64Release(base, offset: 32, value: wp)
        return next
    }

    public func write(ptr: UnsafeRawPointer, byteCount: Int) -> Bool {
        guard byteCount > 0, byteCount <= capacity else { return false }
        let wp = atomicLoadU64Acquire(base, offset: 24)
        let rp = atomicLoadU64Acquire(base, offset: 32)
        if wp &- rp + UInt64(byteCount) > UInt64(capacity) {
            return false
        }
        let start = Int(wp & mask)
        let first = min(byteCount, capacity - start)
        memcpy(dataBase.advanced(by: start), ptr, first)
        if byteCount > first {
            memcpy(dataBase, ptr.advanced(by: first), byteCount - first)
        }
        atomicStoreU64Release(base, offset: 24, value: wp &+ UInt64(byteCount))
        return true
    }

    public func readAvailable(expectedGeneration: UInt64, maxBytes: Int? = nil, _ body: (UnsafePointer<UInt8>, Int) -> Void) -> Int {
        guard generation == expectedGeneration else {
            return 0
        }
        let wp = atomicLoadU64Acquire(base, offset: 24)
        let rp = atomicLoadU64Acquire(base, offset: 32)
        let available = Int(wp &- rp)
        guard available > 0 else { return 0 }
        let toRead = min(available, maxBytes ?? available)
        let start = Int(rp & mask)
        let first = min(toRead, capacity - start)
        if toRead == first {
            body(dataBase.advanced(by: start).assumingMemoryBound(to: UInt8.self), first)
        } else {
            var scratch = [UInt8](repeating: 0, count: toRead)
            scratch.withUnsafeMutableBytes { dst in
                guard let baseDst = dst.baseAddress else { return }
                memcpy(baseDst, dataBase.advanced(by: start), first)
                memcpy(baseDst.advanced(by: first), dataBase, toRead - first)
                body(baseDst.assumingMemoryBound(to: UInt8.self), toRead)
            }
        }
        if generation == expectedGeneration {
            atomicStoreU64Release(base, offset: 32, value: rp &+ UInt64(toRead))
        }
        return toRead
    }
}

// MARK: - Binary Length-Prefixed Unix Domain Socket Client (`bridge.bin.sock`)

public enum InboundFastMessage: Sendable {
    case jsonEvent(InboundBridgeEvent)
    case ttsPcmChunk(NdPcmHeader, Data)
    case ttsPcmNotify(NdPcmHeader)
    case asrEventBin(NdAsrEventBin, String)
    case takeoverAbort(UInt16)
    case unknown(UInt16)
}

public final class FastBinaryClient: @unchecked Sendable {
    public let socketPath: String
    private let ioQueue = DispatchQueue(label: "noca-dive.fast.io", qos: .userInteractive)
    private let writeQueue = DispatchQueue(label: "noca-dive.fast.write", qos: .userInteractive)
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var running = false
    private var seq: UInt32 = 0

    public var onMessage: (@Sendable (InboundFastMessage) -> Void)?
    public var onConnectionChanged: (@Sendable (Bool) -> Void)?
    public var onError: (@Sendable (Error) -> Void)?

    public static var defaultSocketPath: String {
        if let env = ProcessInfo.processInfo.environment["NOCA_DIVE_BIN_SOCKET"], !env.isEmpty {
            return env
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.local/state/noca-dive/run/bridge.bin.sock"
    }

    public init(socketPath: String = FastBinaryClient.defaultSocketPath) {
        self.socketPath = socketPath
    }

    deinit { stop() }

    public var isConnected: Bool {
        lock.withLock { fd >= 0 }
    }

    public func start() {
        let shouldStart = lock.withLock { () -> Bool in
            guard !running else { return false }
            running = true
            return true
        }
        guard shouldStart else { return }
        ioQueue.async { [weak self] in self?.connectLoop() }
    }

    public func stop() {
        let activeFd = lock.withLock { () -> Int32 in
            running = false
            let cur = fd
            fd = -1
            return cur
        }
        if activeFd >= 0 {
            Darwin.shutdown(activeFd, SHUT_RDWR)
            Darwin.close(activeFd)
        }
    }

    public func sendFrameReady(_ meta: NdFrameMeta) {
        var bytes = [UInt8](repeating: 0, count: NdFrameHeader.byteSize + NdFrameMeta.byteSize)
        let s = nextSeq()
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            NdFrameHeader(kind: .frameReady, flags: 2, payloadLen: UInt32(NdFrameMeta.byteSize), seq: s).write(to: base)
            meta.write(to: base.advanced(by: NdFrameHeader.byteSize))
        }
        enqueueWrite(bytes)
    }

    public func sendInspectReady(_ meta: NdInspectMeta) {
        var bytes = [UInt8](repeating: 0, count: NdFrameHeader.byteSize + NdInspectMeta.byteSize)
        let s = nextSeq()
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            NdFrameHeader(kind: .inspectReady, flags: 2, payloadLen: UInt32(NdInspectMeta.byteSize), seq: s).write(to: base)
            meta.write(to: base.advanced(by: NdFrameHeader.byteSize))
        }
        enqueueWrite(bytes)
    }

    public func sendFastCmd(_ cmd: NdFastCmd) {
        var bytes = [UInt8](repeating: 0, count: NdFrameHeader.byteSize + NdFastCmd.byteSize)
        let s = nextSeq()
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            NdFrameHeader(kind: .fastCmd, flags: 1, payloadLen: UInt32(NdFastCmd.byteSize), seq: s).write(to: base)
            cmd.write(to: base.advanced(by: NdFrameHeader.byteSize))
        }
        enqueueWrite(bytes)
    }

    public func sendTakeoverAbort(_ abort: NdTakeoverAbort) {
        var bytes = [UInt8](repeating: 0, count: NdFrameHeader.byteSize + NdTakeoverAbort.byteSize)
        let s = nextSeq()
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            NdFrameHeader(kind: .takeoverAbort, flags: 1, payloadLen: UInt32(NdTakeoverAbort.byteSize), seq: s).write(to: base)
            abort.write(to: base.advanced(by: NdFrameHeader.byteSize))
        }
        enqueueWrite(bytes)
    }

    public func sendJSON<P: Codable & Sendable>(type: String, sessionId: String, payload: P) {
        guard var json = try? ProtocolParser.encodeOutboundLine(type: type, seq: Int64(nextSeq()), sessionId: sessionId, payload: payload) else {
            return
        }
        if json.last == 0x0A { json.removeLast() }
        var packet = [UInt8](repeating: 0, count: NdFrameHeader.byteSize + json.count)
        let s = nextSeq()
        packet.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            NdFrameHeader(kind: .jsonEvent, flags: 0, payloadLen: UInt32(json.count), seq: s).write(to: base)
            json.copyBytes(to: base.advanced(by: NdFrameHeader.byteSize).assumingMemoryBound(to: UInt8.self), count: json.count)
        }
        enqueueWrite(packet)
    }

    private func nextSeq() -> UInt32 {
        lock.withLock {
            seq &+= 1
            return seq
        }
    }

    private func enqueueWrite(_ bytes: [UInt8]) {
        let activeFd = lock.withLock { fd }
        guard activeFd >= 0 else { return }
        writeQueue.async { [weak self] in
            bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                var sent = 0
                while sent < raw.count {
                    let n = Darwin.send(activeFd, base.advanced(by: sent), raw.count - sent, MSG_NOSIGNAL)
                    if n > 0 {
                        sent += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        self?.onError?(BridgeError.sendFailed(errno))
                        return
                    }
                }
            }
        }
    }

    private func connectLoop() {
        while lock.withLock({ running }) {
            do {
                let sock = try openSocket(path: socketPath)
                lock.withLock { fd = sock; seq = 0 }
                onConnectionChanged?(true)
                readFrames(sock: sock)
                lock.withLock { if fd == sock { fd = -1 } }
                Darwin.close(sock)
                onConnectionChanged?(false)
            } catch {
                onError?(error)
            }
            if !lock.withLock({ running }) { break }
            Thread.sleep(forTimeInterval: 1.0)
        }
    }

    private func openSocket(path: String) throws -> Int32 {
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { throw BridgeError.connectFailed(path, errno) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        guard utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(sock)
            throw BridgeError.invalidSocketPath(path)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: utf8)
            buf[utf8.count] = 0
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let err = errno
            Darwin.close(sock)
            throw BridgeError.connectFailed(path, err)
        }
        var nosigpipe: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
        return sock
    }

    private func readExact(sock: Int32, dst: UnsafeMutablePointer<UInt8>, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.read(sock, dst.advanced(by: offset), count - offset)
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    private func readFrames(sock: Int32) {
        var headerBuf = [UInt8](repeating: 0, count: NdFrameHeader.byteSize)
        while lock.withLock({ running }) {
            let gotHeader = headerBuf.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
                return readExact(sock: sock, dst: base, count: NdFrameHeader.byteSize)
            }
            guard gotHeader else { return }
            guard let header = headerBuf.withUnsafeBytes({ raw in
                raw.baseAddress.flatMap { NdFrameHeader.read(from: $0) }
            }) else {
                onError?(ShmError.invalidHeader("bad NDB2 magic"))
                return
            }
            let len = Int(header.payloadLen)
            guard len <= kMaxNDJSONLineBytes else {
                onError?(BridgeError.lineTooLarge(len))
                return
            }
            var payload = [UInt8](repeating: 0, count: len)
            if len > 0 {
                let gotPayload = payload.withUnsafeMutableBytes { raw -> Bool in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
                    return readExact(sock: sock, dst: base, count: len)
                }
                guard gotPayload else { return }
            }
            dispatch(kind: header.kind, payload: payload)
        }
    }

    private func dispatch(kind: UInt16, payload: [UInt8]) {
        guard let msgKind = NdMsgKind(rawValue: kind) else {
            onMessage?(.unknown(kind))
            return
        }
        switch msgKind {
        case .jsonEvent:
            if let ev = try? ProtocolParser.decodeInbound(Data(payload)) {
                onMessage?(.jsonEvent(ev))
            }
        case .ttsPcmChunk:
            guard payload.count >= NdPcmHeader.byteSize else { return }
            let pcmHeader = payload.withUnsafeBytes { NdPcmHeader.read(from: $0.baseAddress!) }
            let pcmData = Data(payload.dropFirst(NdPcmHeader.byteSize))
            onMessage?(.ttsPcmChunk(pcmHeader, pcmData))
        case .ttsPcmNotify:
            guard payload.count >= NdPcmHeader.byteSize else { return }
            let pcmHeader = payload.withUnsafeBytes { NdPcmHeader.read(from: $0.baseAddress!) }
            onMessage?(.ttsPcmNotify(pcmHeader))
        case .asrEventBin:
            guard payload.count >= NdAsrEventBin.byteSize else { return }
            let ev = payload.withUnsafeBytes { NdAsrEventBin.read(from: $0.baseAddress!) }
            let textEnd = min(payload.count, NdAsrEventBin.byteSize + Int(ev.textLen))
            let text = String(decoding: payload[NdAsrEventBin.byteSize..<textEnd], as: UTF8.self)
            onMessage?(.asrEventBin(ev, text))
        case .takeoverAbort:
            guard payload.count >= 10 else { return }
            let reason = payload.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt16.self)) }
            onMessage?(.takeoverAbort(reason))
        default:
            onMessage?(.unknown(kind))
        }
    }
}
