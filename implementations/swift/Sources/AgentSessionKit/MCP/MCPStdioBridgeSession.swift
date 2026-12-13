import Darwin
import Foundation

/// One run of the stdio bridge: the client's stdin and stdout on one side,
/// a sequence of socket connections to the app on the other.
///
/// The bridge outlives any single connection. The app closes a socket when it
/// quits, restarts, updates, or reclaims an idle client, and an MCP client does
/// not respawn a stdio server that exited mid-session — every later tool call
/// fails until the user starts a new session. So the process stays, and the
/// next request line connects again:
///
/// - **Reconnect on demand.** Nothing reconnects while the client is silent,
///   so an idle bridge holds no connection slot. The line that needs the
///   socket waits up to `reconnectTimeout` for the app to come back.
/// - **Replay the handshake.** The client's `initialize` request and
///   `notifications/initialized` are remembered and sent first on every new
///   connection; that `initialize` response is swallowed, since the client
///   already has one.
/// - **Answer what the app cannot.** A request that was in flight when the
///   connection closed, and one sent while the app is away, each get a
///   JSON-RPC error with their own id, so the client never waits on a reply
///   that will not come. Nothing is re-sent after a connection took it: the
///   app may have acted on it.
///
/// To know which requests are unanswered the bridge reads the `id` and
/// `method` of each line in both directions. Lines are still forwarded byte
/// for byte; a line it cannot decode is forwarded untouched.
final class MCPStdioBridgeSession: @unchecked Sendable {
    /// JSON-RPC error codes the bridge answers with on the app's behalf, next
    /// to the listener's own `-32098` (no free client slot).
    enum ErrorCode {
        static let notRunning = -32_097
        static let connectionLost = -32_096
    }

    /// A partial line this long without a newline is not MCP traffic.
    static let maximumBufferedBytes = 64 * 1024 * 1024
    /// How long a replayed `initialize` may go unanswered before the line that
    /// caused the reconnect is sent anyway.
    static let handshakeTimeout: TimeInterval = 5

    private enum Failure {
        case notRunning
        case connectionLost
        case connectionLimit
    }

    private struct Envelope: Decodable {
        let id: MCPJSON?
        let method: String?
    }

    /// One socket connection and the thread reading it.
    private final class Link: @unchecked Sendable {
        let fd: Int32
        let generation: Int
        let isFirst: Bool
        let readerDone = DispatchSemaphore(value: 0)
        let handshakeAnswered = DispatchSemaphore(value: 0)

        private let ioLock = NSLock()
        private var isClosed = false

        // Guarded by the session's `stateLock`.
        var swallowedID: Data?
        var hasEnded = false
        var wasRejected = false

        init(fd: Int32, generation: Int, isFirst: Bool) {
            self.fd = fd
            self.generation = generation
            self.isFirst = isFirst
        }

        /// Writes hold `ioLock`, so the descriptor cannot be closed (and its
        /// number reused) underneath one.
        func write(_ data: Data) -> Bool {
            ioLock.lock()
            defer { ioLock.unlock() }
            guard !isClosed else { return false }
            return MCPStdioBridgeSession.writeAll(data, to: fd)
        }

        func shutdown(_ how: Int32) {
            ioLock.lock()
            defer { ioLock.unlock() }
            guard !isClosed else { return }
            _ = Darwin.shutdown(fd, how)
        }

        func close() {
            ioLock.lock()
            defer { ioLock.unlock() }
            guard !isClosed else { return }
            isClosed = true
            Darwin.close(fd)
        }
    }

    private let config: MCPStdioBridgeConfig
    private let path: String
    private let input: Int32
    private let output: Int32
    private let standardError: FileHandle

    private let stateLock = NSLock()
    /// The connection whose requests may still be answered.
    private var liveGeneration: Int?
    /// Requests sent on the live connection and not yet answered, by id.
    private var pending: [Data: MCPJSON] = [:]
    private var exitCode: Int32?
    private let finished = DispatchSemaphore(value: 0)
    private let outputLock = NSLock()

    // Touched only by the input thread.
    private var link: Link?
    private var generation = 0
    private var initializeRequest: (line: Data, id: MCPJSON)?
    private var initializedNotification: Data?
    private var lastReconnectFailed = false
    private var lastFailure: Failure = .notRunning

    init(config: MCPStdioBridgeConfig, path: String, input: Int32, output: Int32, standardError: FileHandle) {
        self.config = config
        self.path = path
        self.input = input
        self.output = output
        self.standardError = standardError
    }

    /// Runs until the client closes stdin (or stdout), or the first
    /// connection is refused.
    func run() -> Int32 {
        guard let fd = MCPStdioBridge.connect(to: path) else {
            standardError.write(Data((config.notRunningMessage(path) + "\n").utf8))
            return MCPStdioBridge.ExitCode.notRunning
        }
        link = startLink(fd: fd, isFirst: true)

        // stdin runs on its own thread with blocking reads: it is a pipe owned
        // by the MCP client, and the process must be able to exit while that
        // read is still parked.
        let thread = Thread { [self] in pumpInput() }
        thread.name = "com.astroqore.AgentSessionKit.mcp.stdio"
        thread.start()

        finished.wait()
        stateLock.lock()
        defer { stateLock.unlock() }
        return exitCode ?? MCPStdioBridge.ExitCode.ok
    }

    private func finish(_ code: Int32) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard exitCode == nil else { return }
        exitCode = code
        finished.signal()
    }

    // MARK: - Client → app

    private func pumpInput() {
        var buffer = Data()
        var scanned = 0
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        reading: while true {
            let count = chunk.withUnsafeMutableBytes { read(input, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            buffer.append(contentsOf: chunk[0..<count])
            while let newline = buffer[scanned...].firstIndex(of: 0x0A) {
                let line = Data(buffer[0..<newline])
                buffer.removeSubrange(0...newline)
                scanned = 0
                forward(line)
            }
            scanned = buffer.count
            if buffer.count > Self.maximumBufferedBytes { break reading }
        }

        // The client closed stdin: that is how it shuts its server down. A
        // last line without a newline is passed on as it is.
        if let link {
            if !buffer.isEmpty { _ = link.write(buffer) }
            // Half-close so the app sees EOF and releases the connection while
            // still being able to flush whatever it was mid-reply on.
            link.shutdown(SHUT_WR)
            link.readerDone.wait()
        }
        finish(MCPStdioBridge.ExitCode.ok)
    }

    private func forward(_ line: Data) {
        let envelope = try? JSONDecoder().decode(Envelope.self, from: line)
        let id = envelope?.id.flatMap { $0.isNull ? nil : $0 }
        let key = id.flatMap { try? $0.serialized() }
        if envelope?.method == "initialize", let id {
            initializeRequest = (line, id)
        } else if envelope?.method == "notifications/initialized" {
            initializedNotification = line
        }
        // Only a request is answered for; a notification or a response to a
        // request of the app's own is sent when a connection takes it.
        let request: (key: Data, id: MCPJSON)? = {
            guard envelope?.method != nil, let id, let key else { return nil }
            return (key, id)
        }()

        var framed = line
        framed.append(0x0A)
        for _ in 0..<2 {
            guard let link = liveLink() else {
                if let request { answer(request.id, failure: lastFailure) }
                return
            }
            if let request, !register(request, generation: link.generation) {
                // The connection ended between the check and now.
                retire(link)
                continue
            }
            if link.write(framed) { return }

            // Not every byte left, so the app never saw this line: it is safe
            // to try once more on a new connection.
            let orphans = endLive(generation: link.generation)
            retire(link)
            guard var orphans else {
                // The reader ended this connection first and has answered
                // every request registered on it, this one included.
                if request != nil { return }
                continue
            }
            if let request { orphans[request.key] = nil }
            for orphan in orphans.values { answer(orphan, failure: .connectionLost) }
        }
        if let request { answer(request.id, failure: lastFailure) }
    }

    /// The current connection, or a new one. `nil` when the app cannot be
    /// reached; `lastFailure` then says why.
    private func liveLink() -> Link? {
        if let link {
            if !hasEnded(link) { return link }
            retire(link)
        }
        guard let timeout = config.reconnectTimeout else { return nil }

        // After one full wait the app is taken to be away: later lines try
        // once and fail at once, until a connection succeeds again.
        let deadline = Date().addingTimeInterval(lastReconnectFailed ? 0 : max(0, timeout))
        var delay: TimeInterval = 0.05
        var descriptor = MCPStdioBridge.connect(to: path)
        while descriptor == nil {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            Thread.sleep(forTimeInterval: min(delay, remaining))
            delay = min(delay * 2, 0.5)
            descriptor = MCPStdioBridge.connect(to: path)
        }
        guard let descriptor else {
            lastReconnectFailed = true
            lastFailure = .notRunning
            return nil
        }
        lastReconnectFailed = false
        let link = startLink(fd: descriptor, isFirst: false)
        self.link = link

        if let initializeRequest, let key = try? initializeRequest.id.serialized() {
            stateLock.lock()
            link.swallowedID = key
            stateLock.unlock()
            var sent = link.write(initializeRequest.line + Data([0x0A]))
            if sent {
                _ = link.handshakeAnswered.wait(timeout: .now() + Self.handshakeTimeout)
                if let initializedNotification {
                    sent = link.write(initializedNotification + Data([0x0A]))
                }
            }
            if !sent || hasEnded(link) {
                retire(link)
                return nil
            }
        }
        return link
    }

    private func startLink(fd: Int32, isFirst: Bool) -> Link {
        generation += 1
        let link = Link(fd: fd, generation: generation, isFirst: isFirst)
        stateLock.lock()
        liveGeneration = link.generation
        stateLock.unlock()
        let thread = Thread { [self] in pumpOutput(link) }
        thread.name = "com.astroqore.AgentSessionKit.mcp.stdio.socket"
        thread.start()
        return link
    }

    /// Stop using `link`: wake its reader if it is still parked, and wait for
    /// it, so every request sent on it has been answered before the next
    /// connection starts.
    private func retire(_ link: Link) {
        link.shutdown(SHUT_RDWR)
        link.readerDone.wait()
        stateLock.lock()
        lastFailure = link.wasRejected ? .connectionLimit : .connectionLost
        stateLock.unlock()
        if self.link === link { self.link = nil }
    }

    private func hasEnded(_ link: Link) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return link.hasEnded
    }

    private func register(_ request: (key: Data, id: MCPJSON), generation: Int) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard liveGeneration == generation else { return false }
        pending[request.key] = request.id
        return true
    }

    /// Takes the unanswered requests of connection `generation`, once: the
    /// reader and the writer can both notice a connection ending, and only
    /// the first of them answers for it.
    private func endLive(generation: Int) -> [Data: MCPJSON]? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard liveGeneration == generation else { return nil }
        liveGeneration = nil
        let orphans = pending
        pending = [:]
        return orphans
    }

    // MARK: - App → client

    private func pumpOutput(_ link: Link) {
        let rejection = MCPSocketServer.connectionLimitFrame
        var buffer = Data()
        var scanned = 0
        var isFirstLine = true
        var wasRejected = false
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        reading: while true {
            let count = chunk.withUnsafeMutableBytes { read(link.fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            buffer.append(contentsOf: chunk[0..<count])
            while let newline = buffer[scanned...].firstIndex(of: 0x0A) {
                let line = Data(buffer[0..<newline])
                buffer.removeSubrange(0...newline)
                scanned = 0
                // A full listener sends one private frame and closes. It is
                // the app refusing this bridge, never a message for the client.
                if isFirstLine, line + Data([0x0A]) == rejection {
                    wasRejected = true
                    break reading
                }
                isFirstLine = false
                guard deliver(line, from: link) else { break reading }
            }
            scanned = buffer.count
            if buffer.count > Self.maximumBufferedBytes { break reading }
        }
        // A line cut off by the connection closing is dropped: forwarding it
        // would glue it to the next message the client reads.
        ended(link, wasRejected: wasRejected)
    }

    /// Forward one line from the app. `false` when the client is gone.
    private func deliver(_ line: Data, from link: Link) -> Bool {
        if let envelope = try? JSONDecoder().decode(Envelope.self, from: line),
           envelope.method == nil,
           let id = envelope.id, !id.isNull,
           let key = try? id.serialized() {
            stateLock.lock()
            if link.swallowedID == key {
                link.swallowedID = nil
                stateLock.unlock()
                link.handshakeAnswered.signal()
                return true
            }
            if liveGeneration == link.generation { pending[key] = nil }
            stateLock.unlock()
        }
        var framed = line
        framed.append(0x0A)
        return writeOutput(framed)
    }

    private func ended(_ link: Link, wasRejected: Bool) {
        stateLock.lock()
        link.hasEnded = true
        link.wasRejected = wasRejected
        stateLock.unlock()
        let orphans = endLive(generation: link.generation)
        link.close()

        if link.isFirst, wasRejected {
            standardError.write(Data((config.connectionLimitMessage() + "\n").utf8))
            finish(MCPStdioBridge.ExitCode.connectionLimit)
        } else if config.reconnectTimeout == nil {
            // The host asked for the one-connection bridge: the socket closing
            // ends the session.
            finish(MCPStdioBridge.ExitCode.ok)
        } else {
            for orphan in (orphans ?? [:]).values {
                answer(orphan, failure: wasRejected ? .connectionLimit : .connectionLost)
            }
        }
        link.handshakeAnswered.signal()
        link.readerDone.signal()
    }

    // MARK: - Output

    private func answer(_ id: MCPJSON, failure: Failure) {
        let error: MCPRPCError
        switch failure {
        case .notRunning:
            error = MCPRPCError(code: ErrorCode.notRunning, message: config.notRunningMessage(path))
        case .connectionLost:
            error = MCPRPCError(code: ErrorCode.connectionLost, message: config.connectionLostMessage())
        case .connectionLimit:
            error = MCPRPCError(
                code: MCPSocketServer.connectionLimitError.code,
                message: config.connectionLimitMessage()
            )
        }
        _ = writeOutput(MCPResponse(id: id, error: error).framed())
    }

    /// Whole lines only, one writer at a time: responses from the socket and
    /// the bridge's own errors share the client's stdout.
    private func writeOutput(_ data: Data) -> Bool {
        outputLock.lock()
        let written = Self.writeAll(data, to: output)
        outputLock.unlock()
        // The client stopped reading: nothing is left to serve.
        if !written { finish(MCPStdioBridge.ExitCode.ok) }
        return written
    }

    static func writeAll(_ data: Data, to destination: Int32) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard var base = raw.baseAddress else { return true }
            var remaining = raw.count
            while remaining > 0 {
                let written = Darwin.write(destination, base, remaining)
                if written > 0 {
                    remaining -= written
                    base = base.advanced(by: written)
                    continue
                }
                if written < 0, errno == EINTR { continue }
                return false
            }
            return true
        }
    }
}
