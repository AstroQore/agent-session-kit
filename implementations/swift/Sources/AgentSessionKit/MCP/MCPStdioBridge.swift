import Darwin
import Foundation

/// How a host binary presents its stdio bridge: the flag that selects the
/// mode, the environment variable that overrides the socket, and where the
/// socket lives by default.
///
/// All three are the host's vocabulary, not the package's — the flag appears
/// in every user's MCP client config, and the environment key is how a second
/// build points at a temporary socket during tests.
public struct MCPStdioBridgeConfig: Sendable {
    /// The argv token that puts the binary into bridge mode, e.g. `--mcp-stdio`.
    public let flag: String
    /// Environment variable that overrides `defaultSocketPath`.
    public let envKey: String
    /// Where the running app's listener is expected to be, resolved lazily.
    ///
    /// A closure rather than a stored `String` because some hosts derive
    /// their default from the real home directory — `RealHomeDirectory`,
    /// not `NSHomeDirectory()`, inside a sandboxed app — which can only be
    /// looked up correctly at the point the socket path is actually needed,
    /// not when the config happens to be built. Resolving lazily means a
    /// host never has to rebuild its config just because that lookup would
    /// have returned something different.
    public let defaultSocketPath: @Sendable () -> String
    /// What to print on stderr when nothing is listening. Given the socket
    /// path; the host owns the wording because only it can name the app the
    /// user is supposed to launch.
    public let notRunningMessage: @Sendable (String) -> String
    /// What to print when the app is alive but has no client slot left. The
    /// socket listener sends a private transport control frame before closing;
    /// the bridge consumes that frame and turns it into an actionable process
    /// failure instead of an empty successful stdout stream.
    public let connectionLimitMessage: @Sendable () -> String
    /// The error a request gets when the app closed the connection before
    /// answering it — the app quit, restarted, or was updated mid-call. The
    /// bridge cannot know whether the app acted on the request, so it does
    /// not send it again; the wording should tell the caller to.
    public let connectionLostMessage: @Sendable () -> String
    /// How long a request waits for the app to accept a new connection after
    /// the previous one closed, in seconds. The app closes a connection when
    /// it quits, restarts, or reclaims an idle client
    /// (`MCPSocketServer.idleTimeout`); the bridge then stays alive and the
    /// next request connects again. When the wait runs out the request is
    /// answered with `notRunningMessage` as a JSON-RPC error, and later
    /// requests fail at once until a connection succeeds.
    ///
    /// `nil` restores the one-connection bridge: the process exits zero as
    /// soon as the socket closes.
    public let reconnectTimeout: TimeInterval?

    public static let defaultReconnectTimeout: TimeInterval = 5

    /// Primary initializer. `defaultSocketPath` is called each time
    /// ``MCPStdioBridge/socketPath(_:environment:)`` needs it — not cached.
    public init(
        flag: String,
        envKey: String,
        defaultSocketPath: @escaping @Sendable () -> String,
        notRunningMessage: @escaping @Sendable (String) -> String = { path in
            "No MCP server is listening on \(path). Start the app that serves it first."
        },
        connectionLimitMessage: @escaping @Sendable () -> String = {
            "The MCP server has no free client slots. Close stale MCP clients and try again."
        },
        connectionLostMessage: @escaping @Sendable () -> String = {
            "The MCP server closed the connection before answering. Send the request again."
        },
        reconnectTimeout: TimeInterval? = MCPStdioBridgeConfig.defaultReconnectTimeout
    ) {
        self.flag = flag
        self.envKey = envKey
        self.defaultSocketPath = defaultSocketPath
        self.notRunningMessage = notRunningMessage
        self.connectionLimitMessage = connectionLimitMessage
        self.connectionLostMessage = connectionLostMessage
        self.reconnectTimeout = reconnectTimeout
    }

    /// Backward-compatible convenience initializer for a default socket path
    /// that is already a fixed `String` — wrapped in a closure that always
    /// returns it.
    public init(
        flag: String,
        envKey: String,
        defaultSocketPath: String,
        notRunningMessage: @escaping @Sendable (String) -> String = { path in
            "No MCP server is listening on \(path). Start the app that serves it first."
        },
        connectionLimitMessage: @escaping @Sendable () -> String = {
            "The MCP server has no free client slots. Close stale MCP clients and try again."
        },
        connectionLostMessage: @escaping @Sendable () -> String = {
            "The MCP server closed the connection before answering. Send the request again."
        },
        reconnectTimeout: TimeInterval? = MCPStdioBridgeConfig.defaultReconnectTimeout
    ) {
        self.init(
            flag: flag,
            envKey: envKey,
            defaultSocketPath: { defaultSocketPath },
            notRunningMessage: notRunningMessage,
            connectionLimitMessage: connectionLimitMessage,
            connectionLostMessage: connectionLostMessage,
            reconnectTimeout: reconnectTimeout
        )
    }
}

/// The stdio mode: run the host binary as a plain stdio MCP server that
/// forwards to the running app's Unix socket.
///
/// MCP clients spawn a command and speak newline-delimited JSON-RPC over its
/// stdin/stdout. `MCPSocketServer` speaks the same framing over a Unix
/// socket, so every line is forwarded byte for byte, in both directions —
/// no reframing, and therefore nothing that can corrupt a message the bridge
/// did not understand.
///
/// The process lives as long as the client keeps stdin open, not as long as
/// one socket does. When the app closes the connection (it quit, restarted,
/// or reclaimed an idle client) the next request connects again, replays the
/// client's `initialize` handshake, and carries on; a request the app can no
/// longer answer gets a JSON-RPC error instead of silence. An MCP client does
/// not respawn a stdio server that exits mid-session, so exiting there would
/// fail every later tool call. See `MCPStdioBridgeSession` for the rules and
/// ``MCPStdioBridgeConfig/reconnectTimeout`` to turn this off.
///
/// One command configures every client:
///
/// ```
/// /Applications/YourApp.app/Contents/MacOS/YourApp --mcp-stdio
/// ```
///
/// The process installs no status item, opens no window, and touches nothing
/// on disk except the socket it connects to.
///
/// The primary API is static — `MCPStdioBridge.isRequested`,
/// `MCPStdioBridge.socketPath`, `MCPStdioBridge.run` — because a host's
/// `main.swift` runs before any instance would exist to hang them off of.
/// The instance API (`init(config:)` plus unlabeled `isRequested`,
/// `socketPath`, and `run`) is a thin convenience over the same statics for
/// hosts that would rather hold one configured value than thread `config`
/// through every call.
public struct MCPStdioBridge: Sendable {
    public enum ExitCode {
        public static let ok: Int32 = 0
        /// Nothing was listening — almost always "the app is not running".
        public static let notRunning: Int32 = 1
        /// The app is running, but its listener deliberately refused this
        /// bridge because every client slot is occupied.
        public static let connectionLimit: Int32 = 2
    }

    /// Whether `arguments` selects bridge mode.
    public static func isRequested(
        _ config: MCPStdioBridgeConfig,
        arguments: [String] = CommandLine.arguments
    ) -> Bool {
        arguments.dropFirst().contains(config.flag)
    }

    public static func socketPath(
        _ config: MCPStdioBridgeConfig,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let override = environment[config.envKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let override, !override.isEmpty { return override }
        return config.defaultSocketPath()
    }

    /// Connect, pump both directions, return an exit code.
    ///
    /// Returns zero when the client closes stdin (or stops reading stdout):
    /// that is the client shutting its server down. The socket closing does
    /// not end the run unless `reconnectTimeout` is `nil`; see the type's
    /// discussion. Failing to connect at the start, and the listener refusing
    /// that first connection for lack of a client slot, are non-zero and
    /// write to stderr, so a client that cannot be served at all sees a failed
    /// server rather than one whose every call errors.
    public static func run(
        _ config: MCPStdioBridgeConfig,
        socketPath path: String,
        input: Int32 = STDIN_FILENO,
        output: Int32 = STDOUT_FILENO,
        standardError: FileHandle = .standardError
    ) -> Int32 {
        MCPStdioBridgeSession(
            config: config, path: path, input: input, output: output, standardError: standardError
        ).run()
    }

    /// Resolve the socket from the environment and run — the shape a host's
    /// `main.swift` wants.
    public static func run(
        _ config: MCPStdioBridgeConfig,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        input: Int32 = STDIN_FILENO,
        output: Int32 = STDOUT_FILENO,
        standardError: FileHandle = .standardError
    ) -> Int32 {
        run(
            config,
            socketPath: socketPath(config, environment: environment),
            input: input,
            output: output,
            standardError: standardError
        )
    }

    // MARK: - Instance API

    /// This instance's configuration, as given to ``init(config:)``.
    public let config: MCPStdioBridgeConfig

    /// Wraps `config` for callers that would rather hold one configured
    /// value than pass `config` to every static call below.
    public init(config: MCPStdioBridgeConfig) {
        self.config = config
    }

    /// Whether `arguments` selects bridge mode. Wraps
    /// ``isRequested(_:arguments:)`` with ``config``.
    public func isRequested(arguments: [String] = CommandLine.arguments) -> Bool {
        Self.isRequested(config, arguments: arguments)
    }

    /// Wraps ``socketPath(_:environment:)`` with ``config``.
    public func socketPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        Self.socketPath(config, environment: environment)
    }

    /// Connect to `path`, pump both directions, return an exit code. Wraps
    /// ``run(_:socketPath:input:output:standardError:)`` with ``config``.
    public func run(
        socketPath path: String,
        input: Int32 = STDIN_FILENO,
        output: Int32 = STDOUT_FILENO,
        standardError: FileHandle = .standardError
    ) -> Int32 {
        Self.run(config, socketPath: path, input: input, output: output, standardError: standardError)
    }

    /// Resolve the socket from the environment and run. Wraps
    /// ``run(_:environment:input:output:standardError:)`` with ``config`` —
    /// the shape a host's `main.swift` wants:
    ///
    /// ```swift
    /// let bridge = MCPStdioBridge(config: config)
    /// if bridge.isRequested() { exit(bridge.run()) }
    /// ```
    public func run(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        input: Int32 = STDIN_FILENO,
        output: Int32 = STDOUT_FILENO,
        standardError: FileHandle = .standardError
    ) -> Int32 {
        Self.run(config, environment: environment, input: input, output: output, standardError: standardError)
    }

    // MARK: - Plumbing

    /// A blocking, connected socket, or `nil` when nobody accepted within
    /// `timeout` seconds.
    ///
    /// The connect itself is non-blocking: an `AF_UNIX` connect against a
    /// listener whose backlog is full parks until a slot opens, and a caller
    /// that promised an answer by a deadline cannot wait on that.
    static func connect(to path: String, timeout: TimeInterval = 5) -> Int32? {
        guard var address = MCPSocketServer.unixAddress(for: path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        MCPSocketServer.setNoSIGPIPE(fd)
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            guard errno == EINPROGRESS || errno == EAGAIN || errno == EALREADY || errno == EINTR else {
                close(fd)
                return nil
            }
            let deadline = Date().addingTimeInterval(max(0, timeout))
            var isConnected = false
            while true {
                let remaining = max(0, deadline.timeIntervalSinceNow)
                var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&descriptor, 1, Int32(min(remaining * 1_000, Double(Int32.max))))
                if ready < 0, errno == EINTR { continue }
                if ready > 0 {
                    var pending: Int32 = 0
                    var length = socklen_t(MemoryLayout<Int32>.size)
                    isConnected = getsockopt(fd, SOL_SOCKET, SO_ERROR, &pending, &length) == 0 && pending == 0
                }
                break
            }
            guard isConnected else {
                close(fd)
                return nil
            }
        }
        // Reads and writes on the bridge are blocking by design.
        _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        return fd
    }
}
