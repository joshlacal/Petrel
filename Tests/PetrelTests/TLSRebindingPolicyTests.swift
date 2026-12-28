import Foundation
@testable import Petrel
import Synchronization
import Testing
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

#if canImport(Darwin)
    extension HardenedURLSessionDelegate {
        /// Keep the Objective-C callback selector in a synchronous context.
        /// These tests check which delegate method URLSession will dispatch.
        var handlesSessionAuthenticationChallenges: Bool {
            responds(to: #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:)))
        }
    }
#endif

@Suite("Redirect Origin and Task-Level TLS Rebinding Policy", .serialized)
struct TLSRebindingPolicyTests {
    private func isSecurityViolation(_ error: Error) -> Bool {
        if case NetworkError.securityViolation = error {
            return true
        }
        return false
    }

    private func evaluateRedirect(
        delegate: HardenedURLSessionDelegate,
        originURL: URL,
        targetURL: URL
    ) async throws -> URLRequest? {
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let task = session.dataTask(with: URLRequest(url: originURL))
        let rawResponse = HTTPURLResponse(
            url: originURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": targetURL.absoluteString]
        )
        let response = try #require(rawResponse)
        let barrier = AsyncBarrier()
        let resultHolder = Mutex<URLRequest?>(URLRequest(url: targetURL))
        delegate.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: targetURL)
        ) { redirected in
            resultHolder.withLock { $0 = redirected }
            barrier.signal()
        }
        try await barrier.waitUntilSignaled()
        return resultHolder.withLock { $0 }
    }

    // MARK: - Redirect origin checks

    @Test(
        "HardenedURLSessionDelegate.willPerformHTTPRedirection rejects remote-to-loopback redirects",
        arguments: [
            "http://127.0.0.1:8080/internal",
            "https://127.0.0.1:8443/internal",
            "http://localhost:8080/internal",
            "https://localhost:8443/internal",
            "http://[::1]:8080/internal",
            "https://[::1]:8443/internal",
        ],
        [true, false]
    )
    func redirectFromRemoteToLoopbackIsRejected(_ targetString: String, _ allowsLoopback: Bool) async throws {
        let delegate = HardenedURLSessionDelegate(allowsLoopback: allowsLoopback)
        let originURL = try #require(URL(string: "https://remote.example.com/xrpc/test"))
        let targetURL = try #require(URL(string: targetString))
        let result = try await evaluateRedirect(delegate: delegate, originURL: originURL, targetURL: targetURL)
        #expect(result == nil)
    }

    @Test("HardenedURLSessionDelegate.willPerformHTTPRedirection permits local-to-local redirect only when enabled")
    func redirectFromLocalToLocalRespectsAllowsLoopback() async throws {
        let originURL = try #require(URL(string: "http://localhost:3000/start"))
        let targetURL = try #require(URL(string: "http://127.0.0.1:3000/next"))

        let allowed = try await evaluateRedirect(
            delegate: HardenedURLSessionDelegate(allowsLoopback: true),
            originURL: originURL,
            targetURL: targetURL
        )
        #expect(allowed?.url == targetURL)

        let rejected = try await evaluateRedirect(
            delegate: HardenedURLSessionDelegate(allowsLoopback: false),
            originURL: originURL,
            targetURL: targetURL
        )
        #expect(rejected == nil)
    }

    // MARK: - Rotating DNS answers during TLS handshake

    @Test("serverTrustIsApproved accepts rotating public DNS answers and rejects private rebinding")
    func serverTrustAcceptsRotatingPublicDNSAndRejectsPrivateRebinding() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://cdn.example.com/xrpc/test"))

        let rotatingDelegate = HardenedURLSessionDelegate(
            allowsLoopback: false,
            resolver: { _ in ["93.184.216.35", "93.184.216.36"] }
        )
        let rotatingTask = session.dataTask(with: url)
        rotatingDelegate.contextManager.setApprovedAddresses(["93.184.216.34"], for: rotatingTask)
        let rotatingOK = await rotatingDelegate.serverTrustIsApproved(for: rotatingTask, host: "cdn.example.com")
        #expect(rotatingOK == true)
        #expect(rotatingDelegate.contextManager.getContext(for: rotatingTask).approvedAddresses.contains("93.184.216.35"))

        let rebindingDelegate = HardenedURLSessionDelegate(
            allowsLoopback: false,
            resolver: { _ in ["93.184.216.35", "10.0.0.1"] }
        )
        let rebindingTask = session.dataTask(with: url)
        rebindingDelegate.contextManager.setApprovedAddresses(["93.184.216.34"], for: rebindingTask)
        let rebindingOK = await rebindingDelegate.serverTrustIsApproved(for: rebindingTask, host: "cdn.example.com")
        #expect(rebindingOK == false)
    }

    // MARK: - Darwin real URLSession TLS DNS-rebinding test

    #if canImport(Darwin) && os(macOS)
        @Test(
            "Real URLSession TLS handshake invokes task-level serverTrustIsApproved and cancels on private DNS rebinding",
            arguments: ["10.0.0.1", "127.0.0.1"]
        )
        func realURLSessionTLSHandshakeCancelsOnDNSRebinding(_ reboundIP: String) async throws {
            let server = try LocalTLSHandshakeServer.start()
            defer { server.stop() }

            let resolverCalled = Mutex(false)
            let resolvedHost = Mutex<String?>(nil)
            let delegate = HardenedURLSessionDelegate(
                allowsLoopback: false,
                resolver: { host in
                    resolverCalled.withLock { $0 = true }
                    resolvedHost.withLock { $0 = host }
                    return [reboundIP]
                }
            )
            #expect(!delegate.handlesSessionAuthenticationChallenges)

            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            let url = try #require(URL(string: "https://127.0.0.1:\(server.port)/rebind"))
            let task = session.dataTask(with: url)

            let completionResult: Result<(Data, URLResponse), Error> = await withCheckedContinuation { continuation in
                delegate.contextManager.register(task) { result in
                    continuation.resume(returning: result)
                }
                delegate.contextManager.setApprovedAddresses(["93.184.216.34"], for: task)
                task.resume()
            }

            #expect(resolverCalled.withLock { $0 } == true)
            #expect(resolvedHost.withLock { $0 } == "127.0.0.1")
            switch completionResult {
            case .success:
                Issue.record("Expected TLS handshake to fail with NetworkError.securityViolation")
            case let .failure(error):
                #expect(isSecurityViolation(error))
            }
        }
    #endif
}

#if canImport(Darwin) && os(macOS)
    /// Ephemeral local TLS server for verifying that Apple `URLSession` delivers server-trust
    /// challenges to `HardenedURLSessionDelegate`'s task-level handler during a real handshake.
    private final class LocalTLSHandshakeServer {
        let port: Int
        private let process: Process
        private let tempDir: URL

        private init(port: Int, process: Process, tempDir: URL) {
            self.port = port
            self.process = process
            self.tempDir = tempDir
        }

        private static let pythonScript = """
        import socket, ssl, sys
        cert, key = sys.argv[1], sys.argv[2]
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(certfile=cert, keyfile=key)
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind(("127.0.0.1", 0))
        sock.listen(5)
        print(sock.getsockname()[1], flush=True)
        while True:
            conn, _ = sock.accept()
            try:
                with ctx.wrap_socket(conn, server_side=True) as tls:
                    tls.settimeout(2.0)
                    try:
                        tls.recv(1024)
                    except OSError:
                        pass
            except OSError:
                pass
            finally:
                try:
                    conn.close()
                except OSError:
                    pass
        """

        static func start() throws -> LocalTLSHandshakeServer {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("petrel-tls-test-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let keyURL = tempDir.appendingPathComponent("key.pem")
            let certURL = tempDir.appendingPathComponent("cert.pem")
            try generateCertificate(keyURL: keyURL, certURL: certURL, tempDir: tempDir)

            let stdoutPipe = Pipe()
            let server = Process()
            server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            server.arguments = ["-u", "-c", pythonScript, certURL.path, keyURL.path]
            server.standardOutput = stdoutPipe
            server.standardError = Pipe()
            try server.run()

            guard let port = readBoundPort(from: stdoutPipe.fileHandleForReading), port > 0 else {
                server.terminate()
                server.waitUntilExit()
                try? FileManager.default.removeItem(at: tempDir)
                throw URLError(.cannotConnectToHost)
            }
            return LocalTLSHandshakeServer(port: port, process: server, tempDir: tempDir)
        }

        private static func generateCertificate(keyURL: URL, certURL: URL, tempDir: URL) throws {
            let openssl = Process()
            openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            openssl.arguments = [
                "req", "-x509", "-newkey", "rsa:2048",
                "-keyout", keyURL.path, "-out", certURL.path,
                "-days", "1", "-nodes", "-subj", "/CN=127.0.0.1",
            ]
            openssl.standardOutput = Pipe()
            openssl.standardError = Pipe()
            try openssl.run()
            openssl.waitUntilExit()
            guard openssl.terminationStatus == 0 else {
                try? FileManager.default.removeItem(at: tempDir)
                throw URLError(.cannotOpenFile)
            }
        }

        private static func readBoundPort(from handle: FileHandle) -> Int? {
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                if buffer.contains(UInt8(ascii: "\n")) { break }
            }
            let line = (String(bytes: buffer, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return Int(line)
        }

        func stop() {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
            try? FileManager.default.removeItem(at: tempDir)
        }
    }
#endif
