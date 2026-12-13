import Darwin
import Foundation
import XCTest
@testable import AgentSessionKit

/// The stdio bridge, exercised through real pipes against a real socket.
///
/// Two things are asserted: that framing survives the trip in both directions
/// (including a second message sent while the first is still being answered),
/// and that the bridge outlives a connection — the app reclaiming an idle
/// client, quitting, or restarting must cost the client at most one errored
/// request, never the rest of its session.
final class MCPStdioBridgeTests: XCTestCase {
    private var directory: URL!
    private var socketPath: String!
    private var socketServer: MCPSocketServer!

    private func config(
        defaultSocketPath: String = "/tmp/askit-default.sock",
        reconnectTimeout: TimeInterval? = 0.3
    ) -> MCPStdioBridgeConfig {
        MCPStdioBridgeConfig(
            flag: "--mcp-stdio",
            envKey: "AGENT_SESSION_KIT_MCP_SOCKET",
            defaultSocketPath: defaultSocketPath,
            notRunningMessage: { "TestApp is not running (socket \($0) not found)." },
            connectionLostMessage: { "TestApp closed the connection. Send the request again." },
            reconnectTimeout: reconnectTimeout
        )
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("askbr-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        socketPath = directory.appendingPathComponent("s.sock").path
    }

    override func tearDownWithError() throws {
        socketServer?.stop()
        socketServer = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try super.tearDownWithError()
    }

    func testBridgeModeIsSelectedByTheHostsOwnFlag() {
        let config = config()
        XCTAssertTrue(MCPStdioBridge.isRequested(config, arguments: ["/bin/app", "--mcp-stdio"]))
        XCTAssertFalse(MCPStdioBridge.isRequested(config, arguments: ["/bin/app"]))
        // argv[0] is the executable path, never a flag.
        XCTAssertFalse(MCPStdioBridge.isRequested(config, arguments: ["--mcp-stdio"]))
    }

    func testSocketPathPrefersTheEnvironmentOverride() {
        let config = config()
        XCTAssertEqual(
            MCPStdioBridge.socketPath(
                config, environment: ["AGENT_SESSION_KIT_MCP_SOCKET": "/tmp/custom.sock"]
            ),
            "/tmp/custom.sock"
        )
        // A blank override is a misconfiguration, not a request for a blank path.
        XCTAssertEqual(
            MCPStdioBridge.socketPath(config, environment: ["AGENT_SESSION_KIT_MCP_SOCKET": "   "]),
            config.defaultSocketPath()
        )
        XCTAssertEqual(MCPStdioBridge.socketPath(config, environment: [:]), config.defaultSocketPath())
    }

    func testDefaultSocketPathAcceptsAClosure() {
        let config = MCPStdioBridgeConfig(
            flag: "--mcp-stdio",
            envKey: "AGENT_SESSION_KIT_MCP_SOCKET",
            defaultSocketPath: { "/tmp/computed-default.sock" }
        )
        XCTAssertEqual(MCPStdioBridge.socketPath(config, environment: [:]), "/tmp/computed-default.sock")
    }

    func testDefaultSocketPathClosureIsResolvedOnlyWhenAsked() {
        let counter = CallCounter()
        let config = MCPStdioBridgeConfig(
            flag: "--mcp-stdio",
            envKey: "AGENT_SESSION_KIT_MCP_SOCKET",
            defaultSocketPath: { "/tmp/lazy-\(counter.increment()).sock" }
        )
        XCTAssertEqual(counter.count, 0, "must not be resolved until something asks for it")
        _ = MCPStdioBridge.socketPath(config, environment: [:])
        XCTAssertEqual(counter.count, 1)
    }

    func testInstanceAPIWrapsTheStaticFunctions() {
        let bridge = MCPStdioBridge(config: config())
        XCTAssertTrue(bridge.isRequested(arguments: ["/bin/app", "--mcp-stdio"]))
        XCTAssertFalse(bridge.isRequested(arguments: ["/bin/app"]))
        XCTAssertEqual(
            bridge.socketPath(environment: ["AGENT_SESSION_KIT_MCP_SOCKET": "/tmp/custom.sock"]),
            "/tmp/custom.sock"
        )
        XCTAssertEqual(bridge.socketPath(environment: [:]), bridge.config.defaultSocketPath())
    }

    func testInstanceRunWrapsTheStaticRun() {
        let bridge = MCPStdioBridge(config: config())
        let code = bridge.run(socketPath: socketPath, input: STDIN_FILENO, output: STDOUT_FILENO)
        XCTAssertEqual(code, MCPStdioBridge.ExitCode.notRunning)
    }

    func testConnectingToNothingExitsNonZeroWithTheHostsMessage() throws {
        let errorFile = directory.appendingPathComponent("stderr.txt")
        FileManager.default.createFile(atPath: errorFile.path, contents: Data())
        let handle = try FileHandle(forWritingTo: errorFile)

        let code = MCPStdioBridge.run(
            config(),
            socketPath: socketPath,
            input: STDIN_FILENO,
            output: STDOUT_FILENO,
            standardError: handle
        )
        try handle.close()

        XCTAssertEqual(code, MCPStdioBridge.ExitCode.notRunning)
        let message = try String(contentsOf: errorFile, encoding: .utf8)
        XCTAssertTrue(message.contains("TestApp is not running"), message)
        XCTAssertTrue(message.contains(socketPath), message)
    }

    func testTwoMessagesPumpEachWayThroughTheBridge() throws {
        let socket = MCPSocketServer(handler: EchoBridgeHandler(), socketPath: socketPath)
        try socket.start()
        socketServer = socket

        let toBridge = Pipe()
        let fromBridge = Pipe()
        let finished = expectation(description: "bridge exits")

        let path = socketPath!
        let inputFD = toBridge.fileHandleForReading.fileDescriptor
        let outputFD = fromBridge.fileHandleForWriting.fileDescriptor
        let config = config()
        Thread.detachNewThread {
            let code = MCPStdioBridge.run(
                config, socketPath: path, input: inputFD, output: outputFD
            )
            XCTAssertEqual(code, MCPStdioBridge.ExitCode.ok)
            // Let the reader see EOF once the pump is done.
            try? fromBridge.fileHandleForWriting.close()
            finished.fulfill()
        }

        let reader = LineReader(fd: fromBridge.fileHandleForReading.fileDescriptor)

        try write(MCPSocketTestClient.line(id: 1, method: "initialize"), to: toBridge)
        let initialize = try reader.next()
        XCTAssertEqual(initialize["id"]?.intValue, 1)
        XCTAssertEqual(initialize["result"]?["method"]?.stringValue, "initialize")

        try write(MCPSocketTestClient.line(id: 2, method: "tools/list"), to: toBridge)
        let tools = try reader.next()
        XCTAssertEqual(tools["id"]?.intValue, 2)
        XCTAssertEqual(tools["result"]?["method"]?.stringValue, "tools/list")

        // Closing stdin is how an MCP client shuts its server down.
        try toBridge.fileHandleForWriting.close()
        wait(for: [finished], timeout: 10)
    }

    func testCapacityRejectionIsNonzeroAndActionable() throws {
        let socket = MCPSocketServer(
            handler: EchoBridgeHandler(),
            socketPath: socketPath,
            maximumConnections: 16
        )
        try socket.start()
        socketServer = socket
        var clients: [MCPSocketTestClient] = []
        defer { clients.forEach { $0.close() } }
        for id in 1...16 {
            let client = try MCPSocketTestClient(path: socketPath)
            _ = try client.request(id: id)
            clients.append(client)
        }

        let input = Pipe()
        let output = Pipe()
        let errorFile = directory.appendingPathComponent("capacity-stderr.txt")
        FileManager.default.createFile(atPath: errorFile.path, contents: Data())
        let errorHandle = try FileHandle(forWritingTo: errorFile)
        let code = MCPStdioBridge.run(
            config(),
            socketPath: socketPath,
            input: input.fileHandleForReading.fileDescriptor,
            output: output.fileHandleForWriting.fileDescriptor,
            standardError: errorHandle
        )
        try input.fileHandleForWriting.close()
        try output.fileHandleForWriting.close()
        try errorHandle.close()

        XCTAssertEqual(code, MCPStdioBridge.ExitCode.connectionLimit)
        XCTAssertEqual(output.fileHandleForReading.readDataToEndOfFile(), Data())
        let message = try String(contentsOf: errorFile, encoding: .utf8)
        XCTAssertTrue(message.contains("no free client slots"), message)
    }

    // MARK: - Outliving a connection

    func testIdleReclaimIsFollowedByAReconnectThatReplaysTheHandshake() throws {
        let handler = RecordingBridgeHandler()
        let socket = MCPSocketServer(handler: handler, socketPath: socketPath, idleTimeout: 0.05)
        try socket.start()
        socketServer = socket
        let bridge = startBridge(config())

        try write(MCPSocketTestClient.line(id: 1, method: "initialize"), to: bridge.input)
        XCTAssertEqual(try bridge.reader.next()["id"]?.intValue, 1)
        try write(MCPSocketTestClient.line(id: nil, method: "notifications/initialized"), to: bridge.input)

        // The app reclaims the idle client. The bridge holds no slot meanwhile.
        try waitUntil("the idle connection is reclaimed") { socket.connectionCount == 0 }
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(socket.connectionCount, 0, "an idle bridge must not reconnect on its own")

        try write(MCPSocketTestClient.line(id: 2, method: "tools/list"), to: bridge.input)
        let tools = try bridge.reader.next()
        XCTAssertEqual(tools["id"]?.intValue, 2, "the replayed initialize's response must not reach the client")
        XCTAssertEqual(tools["result"]?["method"]?.stringValue, "tools/list")
        // The handshake is replayed before the request. The listener handles
        // the lines of one connection concurrently, so only `initialize` —
        // whose answer the bridge waits for — has a fixed place.
        try waitUntil("the app saw the replayed handshake") { handler.methods.count == 5 }
        let methods = handler.methods
        XCTAssertEqual(Array(methods.prefix(3)), ["initialize", "notifications/initialized", "initialize"])
        XCTAssertEqual(methods.suffix(2).sorted(), ["notifications/initialized", "tools/list"])

        try bridge.input.fileHandleForWriting.close()
        wait(for: [bridge.finished], timeout: 10)
        XCTAssertEqual(bridge.exitCode.value, MCPStdioBridge.ExitCode.ok)
    }

    func testARequestWhileTheAppIsAwayIsAnsweredAndTheNextOneReconnects() throws {
        let first = MCPSocketServer(handler: EchoBridgeHandler(), socketPath: socketPath)
        try first.start()
        socketServer = first
        let bridge = startBridge(config())

        try write(MCPSocketTestClient.line(id: 1, method: "initialize"), to: bridge.input)
        XCTAssertEqual(try bridge.reader.next()["id"]?.intValue, 1)

        first.stop()
        try write(MCPSocketTestClient.line(id: 2, method: "tools/call"), to: bridge.input)
        let away = try bridge.reader.next()
        XCTAssertEqual(away["id"]?.intValue, 2)
        XCTAssertEqual(away["error"]?["code"]?.intValue, MCPStdioBridgeSession.ErrorCode.notRunning)
        XCTAssertTrue(away["error"]?["message"]?.stringValue?.contains("TestApp is not running") ?? false)

        // A notification has nobody to answer to: it is dropped, not an error.
        try write(MCPSocketTestClient.line(id: nil, method: "notifications/cancelled"), to: bridge.input)

        // The app comes back on the same socket path.
        let second = MCPSocketServer(handler: EchoBridgeHandler(), socketPath: socketPath)
        try second.start()
        socketServer = second
        try write(MCPSocketTestClient.line(id: 3, method: "tools/call"), to: bridge.input)
        let back = try bridge.reader.next()
        XCTAssertEqual(back["id"]?.intValue, 3)
        XCTAssertEqual(back["result"]?["method"]?.stringValue, "tools/call")

        try bridge.input.fileHandleForWriting.close()
        wait(for: [bridge.finished], timeout: 10)
        XCTAssertEqual(bridge.exitCode.value, MCPStdioBridge.ExitCode.ok)
    }

    func testARequestWaitsForAnAppThatIsRestarting() throws {
        let first = MCPSocketServer(handler: EchoBridgeHandler(), socketPath: socketPath)
        try first.start()
        socketServer = first
        let bridge = startBridge(config(reconnectTimeout: 5))

        try write(MCPSocketTestClient.line(id: 1, method: "initialize"), to: bridge.input)
        XCTAssertEqual(try bridge.reader.next()["id"]?.intValue, 1)

        first.stop()
        try write(MCPSocketTestClient.line(id: 2, method: "tools/call"), to: bridge.input)
        // The app is back a moment after the request was sent.
        Thread.sleep(forTimeInterval: 0.3)
        let second = MCPSocketServer(handler: EchoBridgeHandler(), socketPath: socketPath)
        try second.start()
        socketServer = second

        let answered = try bridge.reader.next()
        XCTAssertEqual(answered["id"]?.intValue, 2)
        XCTAssertEqual(answered["result"]?["method"]?.stringValue, "tools/call")

        try bridge.input.fileHandleForWriting.close()
        wait(for: [bridge.finished], timeout: 10)
    }

    func testARequestInFlightWhenTheAppClosesIsAnsweredWithAnError() throws {
        let first = MCPSocketServer(handler: HangingBridgeHandler(), socketPath: socketPath)
        try first.start()
        socketServer = first
        let bridge = startBridge(config())

        try write(MCPSocketTestClient.line(id: 1, method: "initialize"), to: bridge.input)
        XCTAssertEqual(try bridge.reader.next()["id"]?.intValue, 1)
        try write(MCPSocketTestClient.line(id: 2, method: "hang"), to: bridge.input)
        try waitUntil("the app took the request") { first.connectionCount == 1 }
        Thread.sleep(forTimeInterval: 0.1)

        first.stop()
        let lost = try bridge.reader.next()
        XCTAssertEqual(lost["id"]?.intValue, 2)
        XCTAssertEqual(lost["error"]?["code"]?.intValue, MCPStdioBridgeSession.ErrorCode.connectionLost)
        XCTAssertTrue(lost["error"]?["message"]?.stringValue?.contains("Send the request again") ?? false)

        // It is not sent again: the app may have acted on it.
        let recorder = RecordingBridgeHandler()
        let second = MCPSocketServer(handler: recorder, socketPath: socketPath)
        try second.start()
        socketServer = second
        try write(MCPSocketTestClient.line(id: 3, method: "tools/list"), to: bridge.input)
        XCTAssertEqual(try bridge.reader.next()["id"]?.intValue, 3)
        XCTAssertFalse(recorder.methods.contains("hang"), "\(recorder.methods)")

        try bridge.input.fileHandleForWriting.close()
        wait(for: [bridge.finished], timeout: 10)
    }

    func testAFullListenerOnReconnectAnswersTheRequestAndKeepsTheBridge() throws {
        for sendsInitialize in [true, false] {
            let first = MCPSocketServer(handler: EchoBridgeHandler(), socketPath: socketPath, maximumConnections: 1)
            try first.start()
            socketServer = first
            let bridge = startBridge(config())

            if sendsInitialize {
                try write(MCPSocketTestClient.line(id: 1, method: "initialize"), to: bridge.input)
            } else {
                try write(MCPSocketTestClient.line(id: 1, method: "ping"), to: bridge.input)
            }
            XCTAssertEqual(try bridge.reader.next()["id"]?.intValue, 1)

            // The app restarts and another client takes its only slot.
            first.stop()
            let second = MCPSocketServer(handler: EchoBridgeHandler(), socketPath: socketPath, maximumConnections: 1)
            try second.start()
            socketServer = second
            let other = try MCPSocketTestClient(path: socketPath)
            _ = try other.request(id: 90)

            try write(MCPSocketTestClient.line(id: 2, method: "tools/call"), to: bridge.input)
            let full = try bridge.reader.next()
            XCTAssertEqual(full["id"]?.intValue, 2)
            XCTAssertEqual(full["error"]?["code"]?.intValue, -32_098, "initialize: \(sendsInitialize)")
            XCTAssertTrue(full["error"]?["message"]?.stringValue?.contains("no free client slots") ?? false)

            other.close()
            try waitUntil("the slot is free again") { second.connectionCount == 0 }
            try write(MCPSocketTestClient.line(id: 3, method: "tools/call"), to: bridge.input)
            let served = try bridge.reader.next()
            XCTAssertEqual(served["id"]?.intValue, 3)
            XCTAssertEqual(served["result"]?["method"]?.stringValue, "tools/call")

            try bridge.input.fileHandleForWriting.close()
            wait(for: [bridge.finished], timeout: 10)
            second.stop()
        }
    }

    func testAnInitializeThatReconnectsIsSentOnce() throws {
        let first = MCPSocketServer(handler: EchoBridgeHandler(), socketPath: socketPath)
        try first.start()
        socketServer = first
        let bridge = startBridge(config())
        try waitUntil("the bridge connected") { first.connectionCount == 1 }

        // The app restarts before the client has said anything.
        first.stop()
        let recorder = RecordingBridgeHandler()
        let second = MCPSocketServer(handler: recorder, socketPath: socketPath)
        try second.start()
        socketServer = second

        try write(MCPSocketTestClient.line(id: 1, method: "initialize"), to: bridge.input)
        let initialize = try bridge.reader.next()
        XCTAssertEqual(initialize["id"]?.intValue, 1)
        XCTAssertEqual(initialize["result"]?["method"]?.stringValue, "initialize")
        try write(MCPSocketTestClient.line(id: nil, method: "notifications/initialized"), to: bridge.input)
        try write(MCPSocketTestClient.line(id: 2, method: "tools/list"), to: bridge.input)
        XCTAssertEqual(try bridge.reader.next()["id"]?.intValue, 2)
        try waitUntil("the app saw all three lines") { recorder.methods.count >= 3 }
        XCTAssertEqual(recorder.methods.sorted(), ["initialize", "notifications/initialized", "tools/list"])

        try bridge.input.fileHandleForWriting.close()
        wait(for: [bridge.finished], timeout: 10)
    }

    func testAnInitializedNotificationSentWhileTheAppIsAwayIsStillReplayed() throws {
        let first = MCPSocketServer(handler: EchoBridgeHandler(), socketPath: socketPath)
        try first.start()
        socketServer = first
        let bridge = startBridge(config())
        try write(MCPSocketTestClient.line(id: 1, method: "initialize"), to: bridge.input)
        XCTAssertEqual(try bridge.reader.next()["id"]?.intValue, 1)

        // The app goes away between the two halves of the handshake. Nothing
        // answers a notification, so the client never sends it again.
        first.stop()
        try write(MCPSocketTestClient.line(id: nil, method: "notifications/initialized"), to: bridge.input)
        try write(MCPSocketTestClient.line(id: 2, method: "tools/list"), to: bridge.input)
        XCTAssertNotNil(try bridge.reader.next()["error"])

        let recorder = RecordingBridgeHandler()
        let second = MCPSocketServer(handler: recorder, socketPath: socketPath)
        try second.start()
        socketServer = second
        try write(MCPSocketTestClient.line(id: 3, method: "tools/list"), to: bridge.input)
        XCTAssertEqual(try bridge.reader.next()["id"]?.intValue, 3)
        try waitUntil("the app saw the whole handshake") { recorder.methods.count >= 3 }
        XCTAssertEqual(recorder.methods.sorted(), ["initialize", "notifications/initialized", "tools/list"])

        try bridge.input.fileHandleForWriting.close()
        wait(for: [bridge.finished], timeout: 10)
    }

    func testAReplySentJustBeforeTheAppClosesIsDeliveredAndNotAnsweredTwice() throws {
        let listener = try RawListener(path: socketPath)
        defer { listener.close() }
        let bridge = startBridge(config())
        let first = try listener.accept()

        try write(MCPSocketTestClient.line(id: 1, method: "tools/call"), to: bridge.input)
        _ = try first.readLine()
        // The app answers and closes at once; the client's next request is
        // already on its way and may be written to the dying connection.
        try first.write(MCPResponse(id: 1, result: ["from": "app"]).framed())
        first.close()
        try write(MCPSocketTestClient.line(id: 2, method: "tools/call"), to: bridge.input)

        let second = try listener.accept()
        let resent = try second.readLine()
        XCTAssertEqual(resent["id"]?.intValue, 2)
        try second.write(MCPResponse(id: 2, result: ["from": "app"]).framed())

        var seen: [Int: MCPJSON] = [:]
        for _ in 0..<2 {
            let line = try bridge.reader.next()
            seen[line["id"]?.intValue ?? -1] = line
        }
        XCTAssertEqual(seen[1]?["result"]?["from"]?.stringValue, "app", "the app's own reply must arrive")
        XCTAssertEqual(seen[2]?["result"]?["from"]?.stringValue, "app")
        XCTAssertThrowsError(try bridge.reader.next(timeout: 0.3), "nothing is answered twice")

        second.close()
        try bridge.input.fileHandleForWriting.close()
        wait(for: [bridge.finished], timeout: 10)
    }

    func testAListenerThatNeverAcceptsDoesNotParkARequestPastItsDeadline() throws {
        let first = MCPSocketServer(handler: EchoBridgeHandler(), socketPath: socketPath)
        try first.start()
        socketServer = first
        let bridge = startBridge(config())
        try write(MCPSocketTestClient.line(id: 1, method: "ping"), to: bridge.input)
        XCTAssertEqual(try bridge.reader.next()["id"]?.intValue, 1)
        first.stop()

        // Alive, but not accepting, and its backlog is full.
        let listener = try RawListener(path: socketPath, backlog: 1)
        defer { listener.close() }
        let fillers = listener.fillBacklog()
        defer { fillers.forEach { Darwin.close($0) } }

        let started = Date()
        try write(MCPSocketTestClient.line(id: 2, method: "tools/call"), to: bridge.input)
        let answered = try bridge.reader.next(timeout: 5)
        XCTAssertEqual(answered["id"]?.intValue, 2)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        // Either the connect was refused or it was never accepted; both are
        // an answer, and neither is the app's.
        XCTAssertNotNil(answered["error"])

        try bridge.input.fileHandleForWriting.close()
        wait(for: [bridge.finished], timeout: 10)
    }

    func testWithoutAReconnectTimeoutTheBridgeExitsWhenTheSocketCloses() throws {
        let socket = MCPSocketServer(
            handler: EchoBridgeHandler(),
            socketPath: socketPath,
            idleTimeout: 0.05
        )
        try socket.start()
        socketServer = socket
        let bridge = startBridge(config(reconnectTimeout: nil))

        wait(for: [bridge.finished], timeout: 5)
        XCTAssertEqual(bridge.exitCode.value, MCPStdioBridge.ExitCode.ok)
        try bridge.input.fileHandleForWriting.close()
        XCTAssertEqual(socket.connectionCount, 0)
    }

    // MARK: - Helpers

    private struct RunningBridge {
        let input: Pipe
        let reader: LineReader
        let finished: XCTestExpectation
        let exitCode: ExitCodeBox
    }

    private func startBridge(_ config: MCPStdioBridgeConfig) -> RunningBridge {
        let toBridge = Pipe()
        let fromBridge = Pipe()
        let finished = expectation(description: "bridge exits")
        let exitCode = ExitCodeBox()
        let path = socketPath!
        let inputFD = toBridge.fileHandleForReading.fileDescriptor
        let outputFD = fromBridge.fileHandleForWriting.fileDescriptor
        Thread.detachNewThread {
            exitCode.value = MCPStdioBridge.run(config, socketPath: path, input: inputFD, output: outputFD)
            try? fromBridge.fileHandleForWriting.close()
            finished.fulfill()
        }
        return RunningBridge(
            input: toBridge,
            reader: LineReader(fd: fromBridge.fileHandleForReading.fileDescriptor, keeping: fromBridge),
            finished: finished,
            exitCode: exitCode
        )
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { throw LineReader.Failure(message: "Timed out waiting until \(what).") }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    private func write(_ line: Data, to pipe: Pipe) throws {
        var framed = line
        framed.append(0x0A)
        try pipe.fileHandleForWriting.write(contentsOf: framed)
    }
}

/// A thread-safe counter, used to prove a `defaultSocketPath` closure was
/// invoked lazily rather than at config-build time.
private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

/// A bare listening socket the test drives by hand: it accepts when told to
/// and answers exactly what the test writes, which a real `MCPSocketServer`
/// cannot be made to do.
private final class RawListener {
    final class Peer {
        private let reader: LineReader
        private let fd: Int32
        private var isClosed = false

        init(fd: Int32) {
            self.fd = fd
            self.reader = LineReader(fd: fd)
        }

        func readLine() throws -> MCPJSON { try reader.next() }

        func write(_ data: Data) throws {
            let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            guard written == data.count else { throw LineReader.Failure(message: "write failed: \(errno)") }
        }

        func close() {
            guard !isClosed else { return }
            isClosed = true
            Darwin.close(fd)
        }
    }

    private let fd: Int32
    private let path: String

    init(path: String, backlog: Int32 = 8) throws {
        guard var address = MCPSocketServer.unixAddress(for: path) else {
            throw LineReader.Failure(message: "Socket path too long: \(path)")
        }
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        self.path = path
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, backlog) == 0 else {
            throw LineReader.Failure(message: "bind/listen failed: \(errno)")
        }
    }

    func accept(timeout: TimeInterval = 10) throws -> Peer {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&descriptor, 1, Int32(timeout * 1_000)) > 0 else {
            throw LineReader.Failure(message: "Nobody connected within \(timeout)s.")
        }
        let peer = Darwin.accept(fd, nil, nil)
        guard peer >= 0 else { throw LineReader.Failure(message: "accept failed: \(errno)") }
        MCPSocketServer.setNoSIGPIPE(peer)
        return Peer(fd: peer)
    }

    /// Connections nobody will accept, opened without blocking, so the next
    /// connect finds the backlog full.
    func fillBacklog(count: Int = 16) -> [Int32] {
        guard var address = MCPSocketServer.unixAddress(for: path) else { return [] }
        return (0..<count).compactMap { _ in
            let filler = socket(AF_UNIX, SOCK_STREAM, 0)
            guard filler >= 0 else { return nil }
            MCPSocketServer.setNonBlocking(filler)
            _ = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(filler, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            return filler
        }
    }

    func close() {
        Darwin.close(fd)
        try? FileManager.default.removeItem(atPath: path)
    }
}

private final class ExitCodeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int32?

    var value: Int32? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}

/// Echoes like `EchoBridgeHandler` and keeps every method it was sent, in
/// order, across all connections.
private final class RecordingBridgeHandler: MCPLineHandler, @unchecked Sendable {
    private let lock = NSLock()
    private var received: [String] = []

    var methods: [String] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    func handle(line: Data) async -> Data? {
        guard let request = try? MCPRequest.decode(line: line) else { return nil }
        lock.withLock { received.append(request.method) }
        guard let id = request.id else { return nil }
        return MCPResponse(id: id, result: ["method": .string(request.method)]).framed()
    }
}

/// Answers everything except `hang`, which it never answers.
private struct HangingBridgeHandler: MCPLineHandler {
    func handle(line: Data) async -> Data? {
        guard let request = try? MCPRequest.decode(line: line), let id = request.id else {
            return nil
        }
        if request.method == "hang" {
            try? await Task.sleep(for: .seconds(30))
            return nil
        }
        return MCPResponse(id: id, result: ["method": .string(request.method)]).framed()
    }
}

private struct EchoBridgeHandler: MCPLineHandler {
    func handle(line: Data) async -> Data? {
        guard let request = try? MCPRequest.decode(line: line), let id = request.id else {
            return nil
        }
        return MCPResponse(id: id, result: ["method": .string(request.method)]).framed()
    }
}

/// Blocking newline reader over a raw descriptor.
private final class LineReader {
    struct Failure: Error { let message: String }

    private let fd: Int32
    private let pipe: Pipe?
    private var buffer = Data()

    /// `keeping` holds the pipe open for as long as the reader lives.
    init(fd: Int32, keeping pipe: Pipe? = nil) {
        self.fd = fd
        self.pipe = pipe
    }

    /// The next line, or a failure after `timeout`: a bridge that stops
    /// answering must fail the test rather than hang the suite.
    func next(timeout: TimeInterval = 10) throws -> MCPJSON {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                return try JSONDecoder().decode(MCPJSON.self, from: line)
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remaining = Int32(max(0, deadline.timeIntervalSinceNow) * 1_000)
            let ready = poll(&descriptor, 1, remaining)
            guard ready > 0 else { throw Failure(message: "No line from the bridge within \(timeout)s.") }
            var chunk = [UInt8](repeating: 0, count: 8_192)
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            guard count > 0 else { throw Failure(message: "The bridge closed before answering.") }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }
}
