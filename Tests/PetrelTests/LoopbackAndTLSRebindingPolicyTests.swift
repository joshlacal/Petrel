import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
@testable import Petrel
import Synchronization
import Testing

@Suite("Loopback Blocking and Task-Level TLS Checks", .serialized)
struct LoopbackAndTLSRebindingPolicyTests {
    private let did = "did:plc:ewvi7nxzyoun6zhxrhs64oiz"

    private func isSecurityViolation(_ error: Error) -> Bool {
        if case NetworkError.securityViolation = error {
            return true
        }
        return false
    }

    private func expectSecurityViolation(
        _ body: () throws -> Void
    ) {
        do {
            try body()
            Issue.record("Expected NetworkError.securityViolation")
        } catch NetworkError.securityViolation {
            // Expected
        } catch {
            Issue.record("Expected NetworkError.securityViolation, got \(error)")
        }
    }

    private func expectSecurityViolation(
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            Issue.record("Expected NetworkError.securityViolation")
        } catch NetworkError.securityViolation {
            // Expected
        } catch {
            Issue.record("Expected NetworkError.securityViolation, got \(error)")
        }
    }

    // MARK: - DIDDocument and IdentityResolver loopback gating

    @Test(
        "DIDDocument.validatedServiceEndpoint rejects loopback endpoints when allowLoopback is false",
        arguments: [
            "http://localhost",
            "http://localhost:2583",
            "https://localhost",
            "http://127.0.0.1",
            "http://127.0.0.1:2583",
            "https://127.0.0.1",
            "http://::1",
            "http://[::1]",
            "http://[::1]:2583",
            "https://[::1]",
        ]
    )
    func validatedServiceEndpointRejectsLoopbackByDefault(_ endpoint: String) {
        #expect(DIDDocument.validatedServiceEndpoint(endpoint) == nil)
        #expect(DIDDocument.validatedServiceEndpoint(endpoint, allowLoopback: false) == nil)
    }

    @Test(
        "DIDDocument.validatedServiceEndpoint accepts valid loopback endpoints when allowLoopback is true",
        arguments: [
            "http://localhost",
            "http://localhost:2583",
            "https://localhost:8443",
            "http://127.0.0.1",
            "http://127.0.0.1:2583",
            "https://127.0.0.1:8443",
            "http://[::1]",
            "http://[::1]:2583",
            "https://[::1]:8443",
        ]
    )
    func validatedServiceEndpointAcceptsLoopbackWhenEnabled(_ endpoint: String) {
        #expect(DIDDocument.validatedServiceEndpoint(endpoint, allowLoopback: true)?.absoluteString == endpoint)
    }

    @Test(
        "IdentityResolver.resolveDIDToPDSURL rejects loopback PDS endpoints when allowsDevelopmentIdentifiers is false",
        arguments: [
            "http://localhost",
            "http://127.0.0.1",
            "http://::1",
            "http://[::1]",
            "https://localhost",
            "https://127.0.0.1",
        ]
    )
    func identityResolverRejectsLoopbackPDSWhenDevelopmentDisabled(_ endpoint: String) async throws {
        let http = MockIdentityHTTP()
        http.on(
            "plc.directory/\(did)",
            body: IdentityFixtures.document(did: did, handles: ["alice.example.com"], pds: endpoint)
        )
        let resolver = IdentityResolver.forTesting(
            http: http,
            dns: MockIdentityDNS(),
            options: .init(allowsDevelopmentIdentifiers: false)
        )

        await #expect(throws: IdentityError.invalidServiceEndpoint(did: did, id: "#atproto_pds")) {
            _ = try await resolver.resolveDIDToPDSURL(did: did)
        }
        await #expect(throws: IdentityError.invalidServiceEndpoint(did: did, id: "#atproto_pds")) {
            _ = try await resolver.resolveServiceEndpoint(for: did, service: .pds)
        }
        await #expect(throws: IdentityError.invalidServiceEndpoint(did: did, id: "#atproto_pds")) {
            _ = try await resolver.resolveDIDToHandleAndPDSURL(did: did)
        }
    }

    @Test("IdentityResolver.resolveDIDToPDSURL accepts loopback PDS endpoints when allowsDevelopmentIdentifiers is true")
    func identityResolverAcceptsLoopbackPDSWhenDevelopmentEnabled() async throws {
        let http = MockIdentityHTTP()
        let endpoint = "http://127.0.0.1:2583"
        http.on(
            "plc.directory/\(did)",
            body: IdentityFixtures.document(did: did, handles: ["alice.example.com"], pds: endpoint)
        )
        let resolver = IdentityResolver.forTesting(
            http: http,
            dns: MockIdentityDNS(),
            options: .init(allowsDevelopmentIdentifiers: true)
        )

        let resolved = try await resolver.resolveDIDToPDSURL(did: did)
        #expect(resolved.absoluteString == endpoint)
    }

    // MARK: - NetworkService loopback blocking

    @Test(
        "NetworkService URL and IP validators throw securityViolation for loopback hosts when loopback is disabled",
        arguments: [
            "http://localhost:2583/xrpc/test",
            "https://localhost:8443/xrpc/test",
            "http://127.0.0.1:2583/xrpc/test",
            "https://127.0.0.1:8443/xrpc/test",
            "http://[::1]:2583/xrpc/test",
            "https://[::1]:8443/xrpc/test",
        ]
    )
    func networkServiceRejectsLoopbackWhenDisabled(_ urlString: String) async throws {
        let url = try #require(URL(string: urlString))
        let host = try #require(url.host)

        expectSecurityViolation {
            _ = try NetworkService.validateURLSchemeHostAndLiteralIP(url, allowLoopback: false)
        }
        await expectSecurityViolation {
            _ = try await NetworkService.validateURL(url, allowLoopback: false)
        }
        await expectSecurityViolation {
            _ = try await NetworkService.validateAndResolveURL(url, allowLoopback: false)
        }
        await expectSecurityViolation {
            _ = try await NetworkService.resolveApprovedAddresses(
                host: host,
                isLocal: true,
                allowLoopback: false
            )
        }
        await expectSecurityViolation {
            _ = try await NetworkService.resolveApprovedAddresses(
                host: host,
                isLocal: false,
                allowLoopback: false
            )
        }
    }

    @Test("NetworkService.executeDataTask rejects loopback URLs when delegate.allowsLoopback is false")
    func executeDataTaskRejectsLoopbackWhenDisabled() async throws {
        let delegate = HardenedURLSessionDelegate(allowsLoopback: false)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let request = try URLRequest(url: #require(URL(string: "http://127.0.0.1:2583/xrpc/test")))
        await expectSecurityViolation {
            _ = try await NetworkService.executeDataTask(
                request,
                using: session,
                delegate: delegate
            )
        }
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
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let originURL = try #require(URL(string: "https://remote.example.com/xrpc/test"))
        let targetURL = try #require(URL(string: targetString))
        let task = session.dataTask(with: URLRequest(url: originURL))
        let rawResponse = HTTPURLResponse(
            url: originURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": targetString]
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
        #expect(resultHolder.withLock { $0 } == nil)
    }

    @Test("HardenedURLSessionDelegate.willPerformHTTPRedirection permits local-to-local redirect only when allowsLoopback is true")
    func redirectFromLocalToLocalRespectsAllowsLoopback() async throws {
        let originURL = try #require(URL(string: "http://localhost:3000/start"))
        let targetURL = try #require(URL(string: "http://127.0.0.1:3000/next"))
        let rawResponse = HTTPURLResponse(
            url: originURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": targetURL.absoluteString]
        )
        let response = try #require(rawResponse)

        // Allowed when allowsLoopback is true
        do {
            let delegate = HardenedURLSessionDelegate(allowsLoopback: true)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            let task = session.dataTask(with: URLRequest(url: originURL))
            let barrier = AsyncBarrier()
            let resultHolder = Mutex<URLRequest?>(nil)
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
            #expect(resultHolder.withLock { $0 }?.url == targetURL)
        }

        // Rejected when allowsLoopback is false
        do {
            let delegate = HardenedURLSessionDelegate(allowsLoopback: false)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            let task = session.dataTask(with: URLRequest(url: originURL))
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
            #expect(resultHolder.withLock { $0 } == nil)
        }
    }

    // MARK: - Darwin real URLSession TLS DNS-rebinding test

    #if canImport(Darwin) && os(macOS)
        @Test(
            "Real URLSession TLS handshake invokes task-level serverTrustIsApproved and cancels on DNS rebinding",
            arguments: ["10.0.0.1", "198.51.100.2"]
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
            #expect(!delegate.responds(to: #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))))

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

        static func start() throws -> LocalTLSHandshakeServer {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("petrel-tls-test-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

            let keyURL = tempDir.appendingPathComponent("key.pem")
            let certURL = tempDir.appendingPathComponent("cert.pem")

            let openssl = Process()
            openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            openssl.arguments = [
                "req", "-x509", "-newkey", "rsa:2048",
                "-keyout", keyURL.path,
                "-out", certURL.path,
                "-days", "1", "-nodes",
                "-subj", "/CN=127.0.0.1",
            ]
            openssl.standardOutput = Pipe()
            openssl.standardError = Pipe()
            try openssl.run()
            openssl.waitUntilExit()
            guard openssl.terminationStatus == 0 else {
                try? FileManager.default.removeItem(at: tempDir)
                throw URLError(.cannotOpenFile)
            }

            let script = """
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

            let stdoutPipe = Pipe()
            let server = Process()
            server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            server.arguments = ["-u", "-c", script, certURL.path, keyURL.path]
            server.standardOutput = stdoutPipe
            server.standardError = Pipe()
            try server.run()

            let handle = stdoutPipe.fileHandleForReading
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                if buffer.contains(UInt8(ascii: "\n")) { break }
            }
            let line = String(decoding: buffer, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let port = Int(line), port > 0 else {
                server.terminate()
                server.waitUntilExit()
                try? FileManager.default.removeItem(at: tempDir)
                throw URLError(.cannotConnectToHost)
            }
            return LocalTLSHandshakeServer(port: port, process: server, tempDir: tempDir)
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
