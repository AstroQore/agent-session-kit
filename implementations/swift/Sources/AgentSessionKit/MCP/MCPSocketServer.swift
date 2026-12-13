import Darwin
import Dispatch
import Foundation

public enum MCPSocketError: Error, Sendable, Equatable {
    /// `sockaddr_un.sun_path` is 104 bytes on macOS. A home directory deep
    /// enough to overflow it is rare but not impossible, and the failure mode
    /// without this check is a silently truncated path.
    case pathTooLong(String)
    case socketCreationFailed(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)
    case staleSocketNotRemovable(String)
    /// Something is already answering on this path — almost always a second
    /// copy of the host app (a source build alongside the installed one).
    case socketOwnedByAnotherInstance(String)

    public var message: String {
        switch self {
        case let .pathTooLong(path):
            return "The socket path is too long for a Unix domain socket: \(path)"
        case let .socketCreationFailed(code):
            return "Creating the MCP socket failed (errno \(code))."
        case let .bindFailed(code):
            return "Binding the MCP socket failed (errno \(code))."
        case let .listenFailed(code):
            return "Listening on the MCP socket failed (errno \(code))."
        case let .staleSocketNotRemovable(path):
            return "A stale MCP socket at \(path) could not be removed."
        case let .socketOwnedByAnotherInstance(path):
            return "Another instance already owns the MCP socket at \(path). "
                + "Quit the other copy — agents are still being served by it."
        }
    }
}

/// Whatever answers a framed JSON-RPC line.
///
/// The transport knows nothing about MCP methods, tools, or resources: it
/// reframes bytes into lines and hands each one over. `nil` means "no reply"
/// — a JSON-RPC notification — and the connection stays open.
public protocol MCPLineHandler: Sendable {
    func handle(line: Data) async -> Data?
}

/// What the listener is doing, for a settings surface.
public enum MCPSocketServerStatus: String, Sendable, Equatable {
    case stopped
    case listening
    /// Another live server holds the path, so this one deliberately did not
    /// bind: unlinking a socket someone is answering on would silently cut
    /// every agent attached to the other instance.
    case conflict
}

/// One live local client, suitable for a host diagnostics surface.
///
/// The peer pid comes from the Unix socket itself (`LOCAL_PEERPID`), never a
/// process-list scrape. It may be nil when the kernel cannot provide it. No
/// command line or path is exposed: those can contain user or credential data.
public struct MCPClientConnectionInfo: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let processID: Int32?
    public let connectedAt: Date
    public let lastActivityAt: Date

    init(id: UUID, processID: Int32?, connectedAt: Date, lastActivityAt: Date) {
        self.id = id
        self.processID = processID
        self.connectedAt = connectedAt
        self.lastActivityAt = lastActivityAt
    }

    func withActivity(at date: Date) -> MCPClientConnectionInfo {
        MCPClientConnectionInfo(
            id: id,
            processID: processID,
            connectedAt: connectedAt,
            lastActivityAt: date
        )
    }
}

/// A newline-delimited JSON-RPC listener on a Unix domain socket.
///
/// **No TCP, no port, no token.** The socket file is created with mode 0600,
/// and the caller is expected to place it inside a 0700 directory, so the
/// filesystem is the whole authentication story: a process that can open it
/// is already running as the user, and a token file would only add a secret
/// to leak. Nothing is ever bound to a network interface.
///
/// This is POSIX rather than `Network.framework` on purpose. `NWListener`
/// can carry `NWEndpoint.unix`, but it owns the socket file's creation, which
/// makes the "unlink the stale one, bind under a tight umask, chmod" sequence
/// that guarantees 0600 impossible to state directly.
public final class MCPSocketServer: @unchecked Sendable {
    /// Framing cap. A single JSON-RPC line larger than this is a client bug,
    /// and buffering it would let one connection grow without bound.
    public static let maximumLineBytes = 4 * 1024 * 1024
    /// Concurrent clients. Desktop clients may keep one stdio bridge per open
    /// task, so sixteen is not a realistic ceiling. Sixty-four stays well below
    /// the process descriptor budget while leaving room for a real task board.
    public static let maximumConnections = 64
    /// Idle expiry is opt-in. A library cannot assume every client connects
    /// again after an intentional EOF; hosts whose clients do can pass a
    /// timeout explicitly. `MCPStdioBridge` does: it stays alive without a
    /// connection and reconnects on its next request.
    public static let defaultIdleTimeout: TimeInterval? = nil
    static let connectionLimitError = MCPRPCError(
        code: -32_098,
        message: "The MCP server has reached its client connection limit."
    )
    static let connectionLimitFrame = MCPResponse(
        id: .null,
        error: connectionLimitError
    ).framed()

    public let socketPath: String

    private let handler: any MCPLineHandler
    /// Called once, immediately before the first filesystem touch, so the
    /// host can create and lock down the directory the socket goes in. The
    /// server never creates a directory itself: chmod-ing a path it was
    /// merely handed is not its business.
    private let ensureDirectory: @Sendable () throws -> Void
    private let maximumConnectionCount: Int
    private let idleTimeout: TimeInterval?
    private let acceptQueue = DispatchQueue(label: "com.astroqore.AgentSessionKit.mcp.accept")
    private let stateLock = NSLock()

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private struct ConnectionRecord {
        let connection: Connection
        var info: MCPClientConnectionInfo
    }
    private var connections: [UUID: ConnectionRecord] = [:]
    private var didBindSocketFile = false
    private var statusValue: MCPSocketServerStatus = .stopped

    /// Called on the accept queue whenever a client connects or disconnects,
    /// with the live connection count. A settings surface uses it to show
    /// whether anything is attached without polling.
    public var onConnectionChange: (@Sendable (Int, Date) -> Void)?
    /// Richer connection snapshots for hosts that show and manage clients.
    /// Emitted on connect, activity, disconnect, idle expiry, and stop.
    public var onConnectionsChange: (@Sendable ([MCPClientConnectionInfo]) -> Void)?

    /// - Parameters:
    ///   - handler: answers each framed line.
    ///   - socketPath: where to bind. No default: the package does not pick
    ///     a location under the user's home on its host's behalf.
    ///   - ensureDirectory: run before the first filesystem touch of
    ///     `start()`. Create the socket's parent directory here (0700) and
    ///     throw to abort the start.
    public init(
        handler: any MCPLineHandler,
        socketPath: String,
        maximumConnections: Int = MCPSocketServer.maximumConnections,
        idleTimeout: TimeInterval? = MCPSocketServer.defaultIdleTimeout,
        ensureDirectory: @escaping @Sendable () throws -> Void = {}
    ) {
        self.handler = handler
        self.socketPath = socketPath
        self.maximumConnectionCount = max(1, maximumConnections)
        self.idleTimeout = idleTimeout.flatMap { $0 > 0 ? $0 : nil }
        self.ensureDirectory = ensureDirectory
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return listenFD >= 0
    }

    /// `.conflict` outlives the failed `start()` on purpose: it is the one
    /// failure the user can act on, and the Settings pane reads it to say who
    /// actually owns the socket.
    public var status: MCPSocketServerStatus {
        stateLock.lock()
        defer { stateLock.unlock() }
        return statusValue
    }

    public var connectionCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return connections.count
    }

    public var clientConnections: [MCPClientConnectionInfo] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return connectionSnapshotLocked()
    }

    /// Disconnect one exact accepted socket. The peer process is not killed;
    /// its bridge simply observes EOF and exits, which is the same safe path as
    /// the host app shutting down.
    @discardableResult
    public func disconnectClient(id: UUID) -> Bool {
        stateLock.lock()
        guard let record = connections.removeValue(forKey: id) else {
            stateLock.unlock()
            return false
        }
        let snapshot = connectionSnapshotLocked()
        stateLock.unlock()
        record.connection.close()
        publishConnectionChange(snapshot, at: Date())
        return true
    }

    // MARK: - Lifecycle

    public func start() throws {
        stateLock.lock()
        let alreadyRunning = listenFD >= 0
        stateLock.unlock()
        guard !alreadyRunning else { return }

        // One byte is reserved for the terminating NUL. Checked before
        // anything touches the filesystem, so an unusable path fails as
        // itself rather than as whatever the first syscall happened to hit.
        guard var address = Self.unixAddress(for: socketPath) else {
            throw MCPSocketError.pathTooLong(socketPath)
        }

        // The host's hook, not our own mkdir: only the caller knows which
        // directory is *its* to create and force to 0700, and chmod-ing a
        // path we were merely handed is not this server's business.
        try ensureDirectory()

        // A socket file left behind by a crash refuses `bind` with EADDRINUSE
        // forever, so it has to go — but a *live* server's socket looks
        // identical on disk, and unlinking that one would leave the other
        // instance accepting on an inode no client can reach any more. Ask
        // first: a connect that succeeds means someone is answering.
        if FileManager.default.fileExists(atPath: socketPath) {
            guard !Self.isAnyoneListening(atPath: socketPath) else {
                stateLock.lock()
                statusValue = .conflict
                stateLock.unlock()
                KitLog.warn(
                    "MCP server did not start: \(KitLog.sanitize(socketPath)) is served by another instance."
                )
                throw MCPSocketError.socketOwnedByAnotherInstance(socketPath)
            }
            do {
                try FileManager.default.removeItem(atPath: socketPath)
            } catch {
                throw MCPSocketError.staleSocketNotRemovable(socketPath)
            }
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MCPSocketError.socketCreationFailed(errno) }
        Self.setNoSIGPIPE(fd)

        // The window between `bind` (which creates the file) and `chmod` is
        // the only moment the socket could be group/other-accessible, so the
        // umask closes it and the chmod makes the final mode explicit rather
        // than umask-dependent.
        let previousMask = umask(0o177)
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(previousMask)
        guard bindResult == 0 else {
            let code = errno
            close(fd)
            throw MCPSocketError.bindFailed(code)
        }
        chmod(socketPath, 0o600)

        guard listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            try? FileManager.default.removeItem(atPath: socketPath)
            throw MCPSocketError.listenFailed(code)
        }

        Self.setNonBlocking(fd)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in self?.acceptPending() }
        source.setCancelHandler { close(fd) }

        stateLock.lock()
        listenFD = fd
        acceptSource = source
        didBindSocketFile = true
        statusValue = .listening
        stateLock.unlock()

        source.resume()
        KitLog.info("MCP server listening on \(KitLog.sanitize(socketPath))")
    }

    public func stop() {
        stateLock.lock()
        let source = acceptSource
        let openConnections = connections.values.map(\.connection)
        let shouldUnlink = didBindSocketFile
        acceptSource = nil
        connections = [:]
        listenFD = -1
        didBindSocketFile = false
        statusValue = .stopped
        stateLock.unlock()

        source?.cancel()
        for connection in openConnections { connection.close() }
        publishConnectionChange([], at: Date())
        // Only remove a socket file this instance actually created: a `stop`
        // during a failed start must not delete a healthy server's socket.
        if shouldUnlink {
            try? FileManager.default.removeItem(atPath: socketPath)
        }
    }

    // MARK: - Accept

    private func acceptPending() {
        while true {
            var address = sockaddr()
            var length = socklen_t(MemoryLayout<sockaddr>.size)
            let clientFD = accept(currentListenFD(), &address, &length)
            guard clientFD >= 0 else {
                // EAGAIN/EWOULDBLOCK simply means the backlog drained.
                return
            }
            guard connectionCount < maximumConnectionCount else {
                Self.writeConnectionLimitFrame(to: clientFD)
                close(clientFD)
                KitLog.warn("MCP server refused a connection: too many clients.")
                continue
            }
            Self.setNonBlocking(clientFD)
            Self.setNoSIGPIPE(clientFD)
            open(clientFD: clientFD)
        }
    }

    /// A peer can vanish between our poll and our write; without this, that
    /// write raises SIGPIPE and the *host process* dies with no crash report
    /// (observed as Vibe Bar's recurring silent exits). With it, the write
    /// fails with EPIPE and the connection teardown path runs instead. Hosts
    /// should still ignore SIGPIPE process-wide — this is defense in depth
    /// for every host of this package.
    static func setNoSIGPIPE(_ fd: Int32) {
        var value: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &value, socklen_t(MemoryLayout<Int32>.size))
    }

    private func currentListenFD() -> Int32 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return listenFD
    }

    private func open(clientFD: Int32) {
        let id = UUID()
        let now = Date()
        let connection = Connection(fd: clientFD, handler: handler, idleTimeout: idleTimeout)
        connection.onClose = { [weak self] in
            self?.connectionClosed(id: id)
        }
        connection.onActivity = { [weak self] at in
            self?.connectionActivity(id: id, at: at)
        }

        stateLock.lock()
        connections[id] = ConnectionRecord(
            connection: connection,
            info: MCPClientConnectionInfo(
                id: id,
                processID: Self.peerProcessID(clientFD),
                connectedAt: now,
                lastActivityAt: now
            )
        )
        let snapshot = connectionSnapshotLocked()
        stateLock.unlock()

        connection.resume()
        publishConnectionChange(snapshot, at: now)
    }

    private func connectionClosed(id: UUID) {
        stateLock.lock()
        guard connections.removeValue(forKey: id) != nil else {
            stateLock.unlock()
            return
        }
        let snapshot = connectionSnapshotLocked()
        stateLock.unlock()
        publishConnectionChange(snapshot, at: Date())
    }

    private func connectionActivity(id: UUID, at: Date) {
        stateLock.lock()
        guard var record = connections[id] else {
            stateLock.unlock()
            return
        }
        record.info = record.info.withActivity(at: at)
        connections[id] = record
        let snapshot = connectionSnapshotLocked()
        stateLock.unlock()
        publishConnectionChange(snapshot, at: at)
    }

    private func connectionSnapshotLocked() -> [MCPClientConnectionInfo] {
        connections.values.map(\.info).sorted {
            if $0.connectedAt != $1.connectedAt { return $0.connectedAt < $1.connectedAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    private func publishConnectionChange(_ snapshot: [MCPClientConnectionInfo], at: Date) {
        onConnectionChange?(snapshot.count, at)
        onConnectionsChange?(snapshot)
    }

    private static func peerProcessID(_ fd: Int32) -> Int32? {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 else {
            return nil
        }
        return Int32(pid)
    }

    private static func writeConnectionLimitFrame(to fd: Int32) {
        var remaining = connectionLimitFrame
        while !remaining.isEmpty {
            let written = remaining.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(fd, base, raw.count)
            }
            if written > 0 {
                remaining = remaining.dropFirst(written)
                continue
            }
            if errno == EINTR { continue }
            return
        }
    }

    static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }

    // MARK: - Address + liveness

    /// `nil` when the path cannot fit in `sun_path`.
    private static func unixAddress(for path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) - 1 else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            guard let base = raw.baseAddress else { return }
            base.initializeMemory(as: UInt8.self, repeating: 0, count: raw.count)
            base.copyMemory(from: bytes, byteCount: bytes.count)
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }

    /// Is a server actually accepting on this path?
    ///
    /// The filesystem cannot answer this — a socket inode looks the same
    /// whether its server is alive or was killed — so ask the kernel with a
    /// throwaway connect. `ECONNREFUSED` (nobody is listening) and `ENOENT`
    /// (the file went away underneath us) both mean the inode is stale and
    /// safe to unlink; a completed handshake means it is not.
    ///
    /// Non-blocking, because an `AF_UNIX` connect against a server whose
    /// backlog is full parks until a slot opens, and a busy peer is still a
    /// live peer — `poll` bounds that wait.
    static func isAnyoneListening(atPath path: String, timeoutMilliseconds: Int32 = 250) -> Bool {
        guard var address = unixAddress(for: path) else { return false }
        // Not a socket at all (a plain file left at the path) can never be a
        // live listener; that is the one shape safe to call stale up front.
        var info = stat()
        if stat(path, &info) == 0, (info.st_mode & S_IFMT) != S_IFSOCK { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        // Cannot even make a probe socket (EMFILE, ENOBUFS…): we know nothing,
        // so leave the path alone rather than unlink a possibly live listener.
        guard fd >= 0 else { return true }
        defer { close(fd) }
        setNonBlocking(fd)

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result == 0 { return true }
        // Only a definitive refusal / vanished path proves the inode is stale.
        // Anything still pending after the timeout, or any probe error, is
        // treated as occupied: a slow or busy peer is a live peer, and
        // guessing wrong here would unlink a socket agents are attached to.
        guard errno == EINPROGRESS || errno == EAGAIN || errno == EALREADY else {
            return !(errno == ECONNREFUSED || errno == ENOENT)
        }

        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&descriptor, 1, timeoutMilliseconds) > 0 else { return true }
        var pending: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &pending, &length) == 0 else { return true }
        return !(pending == ECONNREFUSED || pending == ENOENT)
    }
}

// MARK: - One client

/// One accepted client: a read source that reframes bytes into lines, and a
/// serial queue that both parses and writes, so replies from concurrent
/// handler tasks can never interleave mid-line.
private final class Connection: @unchecked Sendable {
    private let fd: Int32
    private let handler: any MCPLineHandler
    private let idleTimeout: TimeInterval?
    private let queue: DispatchQueue
    private var source: DispatchSourceRead?
    private var idleTimer: DispatchSourceTimer?
    private var buffer = Data()
    private var isClosed = false
    /// Requests handed to `handler.handle` whose reply has not been written yet.
    private var inFlight = 0
    /// The peer half-closed its side (`shutdown(SHUT_WR)` or EOF). We stop
    /// reading, but keep the descriptor open until every in-flight reply is
    /// on the wire — a scripted client that writes `initialize` +
    /// `tools/list` and closes stdin must still get both answers.
    private var peerFinished = false

    var onClose: (@Sendable () -> Void)?
    var onActivity: (@Sendable (Date) -> Void)?

    init(fd: Int32, handler: any MCPLineHandler, idleTimeout: TimeInterval?) {
        self.fd = fd
        self.handler = handler
        self.idleTimeout = idleTimeout
        self.queue = DispatchQueue(label: "com.astroqore.AgentSessionKit.mcp.connection.\(fd)")
    }

    func resume() {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        self.source = source
        source.resume()
        armIdleTimer()
    }

    func close() {
        // Strong capture on purpose: `stop()` drops the server's references
        // right after calling this, and a weakly captured close would let the
        // connection deallocate with its descriptor still open.
        queue.async { self.closeOnQueue() }
    }

    deinit {
        // Belt and braces: never leak an accepted descriptor.
        if !isClosed { Darwin.close(fd) }
    }

    /// Stop listening for input without closing the descriptor, so replies
    /// still in flight can be written. `closeOnQueue` owns the descriptor.
    private func stopReading() {
        source?.cancel()
        source = nil
    }

    private func closeOnQueue() {
        guard !isClosed else { return }
        isClosed = true
        stopReading()
        idleTimer?.cancel()
        idleTimer = nil
        Darwin.close(fd)
        buffer = Data()
        onClose?()
    }

    /// Close once the peer is done *and* nothing is still being answered.
    private func closeIfDrained() {
        if peerFinished, inFlight == 0 { closeOnQueue() }
    }

    private func readAvailable() {
        guard !isClosed else { return }
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                noteActivity()
                buffer.append(contentsOf: chunk[0..<count])
                if !drainLines() { return }
                continue
            }
            if count == 0 {
                // Orderly shutdown by the peer: finish what is in flight
                // first. Stop the read source now, or EOF keeps it firing.
                peerFinished = true
                stopReading()
                closeIfDrained()
                return
            }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            closeOnQueue()
            return
        }
    }

    /// Returns false when the connection was closed while draining.
    private func drainLines() -> Bool {
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex..<newline])
            buffer.removeSubrange(buffer.startIndex...newline)
            guard !line.isEmpty else { continue }
            dispatch(line: line)
            if isClosed { return false }
        }
        if buffer.count > MCPSocketServer.maximumLineBytes {
            // Never parsed, so there is no id to answer under; say so once and
            // hang up rather than buffering the rest of whatever this is.
            write(
                MCPResponse(
                    id: .null,
                    error: .invalidRequest(
                        "A single JSON-RPC line may not exceed \(MCPSocketServer.maximumLineBytes) bytes."
                    )
                ).framed()
            )
            closeOnQueue()
            return false
        }
        return true
    }

    private func dispatch(line: Data) {
        let handler = self.handler
        inFlight += 1
        Task { [weak self] in
            let reply = await handler.handle(line: line)
            self?.queue.async { [weak self] in
                guard let self else { return }
                if let reply {
                    self.noteActivity()
                    self.write(reply)
                }
                self.inFlight -= 1
                self.closeIfDrained()
            }
        }
    }

    private func write(_ data: Data) {
        guard !isClosed else { return }
        var remaining = data
        while !remaining.isEmpty {
            let written = remaining.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(fd, base, raw.count)
            }
            if written > 0 {
                remaining = remaining.dropFirst(written)
                continue
            }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK {
                // The client stopped reading. Wait briefly for room rather
                // than spinning; a client that never drains gets hung up on.
                var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                if poll(&descriptor, 1, 5_000) > 0 { continue }
                closeOnQueue()
                return
            }
            closeOnQueue()
            return
        }
    }

    private func noteActivity() {
        let now = Date()
        onActivity?(now)
        armIdleTimer()
    }

    private func armIdleTimer() {
        guard let idleTimeout, !isClosed else { return }
        let timer: DispatchSourceTimer
        if let idleTimer {
            timer = idleTimer
        } else {
            timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in
                guard let self, !self.isClosed else { return }
                if self.inFlight > 0 {
                    self.armIdleTimer()
                } else {
                    self.closeOnQueue()
                }
            }
            idleTimer = timer
            timer.resume()
        }
        timer.schedule(deadline: .now() + idleTimeout, leeway: .seconds(1))
    }
}
