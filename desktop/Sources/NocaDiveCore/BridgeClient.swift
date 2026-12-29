import Darwin
import Foundation

public enum BridgeError: Error, CustomStringConvertible {
    case invalidSocketPath(String)
    case connectFailed(String, Int32)
    case sendFailed(Int32)
    case lineTooLarge(Int)

    public var description: String {
        switch self {
        case .invalidSocketPath(let p): "Invalid Unix socket path: \(p)"
        case .connectFailed(let p, let err): "Failed to connect to \(p): \(String(cString: strerror(err)))"
        case .sendFailed(let err): "Socket write failed: \(String(cString: strerror(err)))"
        case .lineTooLarge(let n): "NDJSON line exceeded 16 MiB cap (\(n) bytes)"
        }
    }
}

/// Ordered, full-duplex Unix Domain Socket NDJSON client matching `bridge/PROTOCOL.md` v1.
/// Default path: `$NOCA_DIVE_SOCKET`, else `$HOME/.local/state/noca-dive/run/bridge.sock`.
public final class BridgeClient: @unchecked Sendable {
    public let socketPath: String
    private let ioQueue = DispatchQueue(label: "noca-dive.bridge.io", qos: .userInteractive)
    private let writeQueue = DispatchQueue(label: "noca-dive.bridge.write", qos: .userInteractive)
    private let lock = NSLock()

    private var fd: Int32 = -1
    private var running = false
    private var seqCounter: Int64 = 0
    private var sessionId: String = ""
    private var reconnectWorkItem: DispatchWorkItem?

    public var onEvent: (@Sendable (InboundBridgeEvent) -> Void)?
    public var onConnectionChanged: (@Sendable (Bool) -> Void)?
    public var onError: (@Sendable (Error) -> Void)?

    public static var defaultSocketPath: String {
        if let env = ProcessInfo.processInfo.environment["NOCA_DIVE_SOCKET"], !env.isEmpty {
            return env
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.local/state/noca-dive/run/bridge.sock"
    }

    public init(socketPath: String = BridgeClient.defaultSocketPath) {
        self.socketPath = socketPath
    }

    deinit {
        stop()
    }

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fd >= 0
    }

    public func currentSessionId() -> String {
        lock.lock()
        defer { lock.unlock() }
        return sessionId
    }

    public func setSessionId(_ id: String) {
        lock.lock()
        sessionId = id
        lock.unlock()
    }

    public func start() {
        lock.lock()
        guard !running else {
            lock.unlock()
            return
        }
        running = true
        lock.unlock()
        ioQueue.async { [weak self] in
            self?.connectAndReadLoop()
        }
    }

    public func stop() {
        lock.lock()
        running = false
        let currentFd = fd
        fd = -1
        let item = reconnectWorkItem
        reconnectWorkItem = nil
        lock.unlock()
        item?.cancel()
        if currentFd >= 0 {
            Darwin.shutdown(currentFd, SHUT_RDWR)
            Darwin.close(currentFd)
        }
    }

    public func send<P: Codable & Sendable>(type: String, payload: P) {
        lock.lock()
        let activeFd = fd
        seqCounter &+= 1
        let seq = seqCounter
        let sid = sessionId
        lock.unlock()
        guard activeFd >= 0 else { return }

        let line: Data
        do {
            line = try ProtocolParser.encodeOutboundLine(type: type, seq: seq, sessionId: sid, payload: payload)
        } catch {
            onError?(error)
            return
        }
        guard line.count <= kMaxNDJSONLineBytes else {
            onError?(BridgeError.lineTooLarge(line.count))
            return
        }

        writeQueue.async { [weak self] in
            guard let self else { return }
            self.writeAll(fd: activeFd, data: line)
        }
    }

    private func writeAll(fd targetFd: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(targetFd, base.advanced(by: sent), raw.count - sent, MSG_NOSIGNAL)
                if n > 0 {
                    sent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    onError?(BridgeError.sendFailed(errno))
                    return
                }
            }
        }
    }

    private func connectAndReadLoop() {
        while isRunning() {
            do {
                let sock = try openUnixSocket(path: socketPath)
                lock.lock()
                fd = sock
                seqCounter = 0
                lock.unlock()
                onConnectionChanged?(true)
                readLines(from: sock)
                closeSocket(sock)
                onConnectionChanged?(false)
            } catch {
                onError?(error)
            }
            if !isRunning() { break }
            Thread.sleep(forTimeInterval: 1.0)
        }
    }

    private func openUnixSocket(path: String) throws -> Int32 {
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw BridgeError.connectFailed(path, errno)
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count < maxLen else {
            Darwin.close(sock)
            throw BridgeError.invalidSocketPath(path)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: utf8)
            buf[utf8.count] = 0
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(sock, sockPtr, addrLen)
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

    private func readLines(from sock: Int32) {
        var buffer = Data()
        var scratch = [UInt8](repeating: 0, count: 65_536)
        while isRunning() {
            let n = Darwin.read(sock, &scratch, scratch.count)
            if n > 0 {
                buffer.append(contentsOf: scratch[0..<n])
                if buffer.count > kMaxNDJSONLineBytes {
                    onError?(BridgeError.lineTooLarge(buffer.count))
                    buffer.removeAll(keepingCapacity: false)
                    return
                }
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<nl)
                    buffer.removeSubrange(buffer.startIndex...nl)
                    if lineData.isEmpty { continue }
                    do {
                        let event = try ProtocolParser.decodeInbound(lineData)
                        if case .sessionCreated(let created) = event {
                            setSessionId(created.sessionId)
                        }
                        onEvent?(event)
                    } catch {
                        onError?(error)
                    }
                }
            } else if n == 0 {
                return
            } else if errno == EINTR {
                continue
            } else {
                return
            }
        }
    }

    private func closeSocket(_ sock: Int32) {
        lock.lock()
        if fd == sock { fd = -1 }
        lock.unlock()
        Darwin.close(sock)
    }

    private func isRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }
}
