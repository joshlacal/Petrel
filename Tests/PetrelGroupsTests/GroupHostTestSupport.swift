#if DEBUG
    import Foundation
    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif
    @testable import Petrel
    import Testing

    protocol MockHostBackend: AnyObject, Sendable {
        func serves(host: String) -> Bool
        func handle(_ request: URLRequest, body: Data) -> (HTTPURLResponse, Data)
    }

    final class GroupsMockURLProtocol: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        private nonisolated(unsafe) static var backends: [any MockHostBackend] = []

        static func install(_ newBackends: [any MockHostBackend]) {
            lock.withLock { backends = newBackends }
        }

        override static func canInit(with _: URLRequest) -> Bool {
            true
        }

        override static func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            let host = request.url?.host?.lowercased() ?? ""
            let backend = Self.lock.withLock { Self.backends.first(where: { $0.serves(host: host) }) }
            guard let backend else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
                return
            }
            let body = readBody(of: request)
            let (response, data) = backend.handle(request, body: body)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        private func readBody(of request: URLRequest) -> Data {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            return data
        }
    }

    final class GroupsInMemorySecureStorage: SecureStorage, @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String: Data] = [:]

        private func fullKey(_ key: String, _ namespace: String, _ accessGroup: String?) -> String {
            "\(namespace)|\(accessGroup ?? "")|\(key)"
        }

        func store(key: String, value: Data, namespace: String, accessGroup: String?) throws {
            lock.withLock { items[fullKey(key, namespace, accessGroup)] = value }
        }

        func retrieve(key: String, namespace: String, accessGroup: String?) throws -> Data {
            try lock.withLock {
                guard let data = items[fullKey(key, namespace, accessGroup)] else {
                    throw KeychainError.itemRetrievalError(status: -25300)
                }
                return data
            }
        }

        func delete(key: String, namespace: String, accessGroup: String?) throws {
            lock.withLock { _ = items.removeValue(forKey: fullKey(key, namespace, accessGroup)) }
        }

        func deleteAll(namespace: String, accessGroup: String?) throws {
            lock.withLock {
                let prefix = "\(namespace)|\(accessGroup ?? "")|"
                items = items.filter { !$0.key.hasPrefix(prefix) }
            }
        }

        func storeDPoPKeyRepresentation(_ representation: Data, keyTag: String, accessGroup: String?) throws {
            try store(key: keyTag, value: representation, namespace: "dpopkeys", accessGroup: accessGroup)
        }

        func retrieveDPoPKeyRepresentation(keyTag: String, accessGroup: String?) throws -> Data {
            try retrieve(key: keyTag, namespace: "dpopkeys", accessGroup: accessGroup)
        }

        func deleteDPoPKey(keyTag: String, accessGroup: String?) throws {
            try delete(key: keyTag, namespace: "dpopkeys", accessGroup: accessGroup)
        }
    }

    actor GroupsTestProcessGate {
        static let shared = GroupsTestProcessGate()
        private var locked = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        private func acquire() async {
            while locked {
                await withCheckedContinuation { waiters.append($0) }
            }
            locked = true
        }

        private func release() {
            locked = false
            if !waiters.isEmpty {
                let next = waiters.removeFirst()
                next.resume()
            }
        }

        nonisolated func withExclusive<T>(_ body: () async throws -> T) async throws -> T {
            await acquire()
            do {
                let result = try await body()
                await release()
                return result
            } catch {
                await release()
                throw error
            }
        }
    }

    func withGroupsMockNetwork<T>(
        _ backends: [any MockHostBackend],
        _ body: () async throws -> T
    ) async throws -> T {
        try await GroupsTestProcessGate.shared.withExclusive {
            let storage = GroupsInMemorySecureStorage()
            KeychainManager._setStorageOverride(storage)
            GroupsMockURLProtocol.install(backends)
            NetworkService.setNetworkTestProtocolClasses([GroupsMockURLProtocol.self])
            NetworkService.dnsResolverOverride = { host in
                host == "localhost" || host == "127.0.0.1" || host == "::1" ? ["127.0.0.1"] : ["93.184.216.34"]
            }
            defer {
                NetworkService.dnsResolverOverride = nil
                NetworkService.setNetworkTestProtocolClasses(nil)
                GroupsMockURLProtocol.install([])
                KeychainManager._setStorageOverride(nil)
            }
            return try await body()
        }
    }

    final class ScriptedDIDResolver: DIDResolving, @unchecked Sendable {
        private let lock = NSLock()
        private var handles: [String: String] = [:]
        private var sequences: [String: [Result<(String, URL), Error>]] = [:]
        private var callCounts: [String: Int] = [:]

        func register(did: String, handle: String, pds: URL) {
            lock.withLock {
                handles[handle] = did
                sequences[did] = [.success((handle, pds))]
            }
        }

        func setSequence(for did: String, results: [Result<(String, URL), Error>]) {
            lock.withLock {
                sequences[did] = results
                callCounts[did] = 0
            }
        }

        func lookupCount(for did: String) -> Int {
            lock.withLock { callCounts[did] ?? 0 }
        }

        func resolveHandleToDID(handle: String) async throws -> String {
            guard let did = lock.withLock({ handles[handle] }) else {
                throw NetworkError.requestFailed
            }
            return did
        }

        func resolveDIDToPDSURL(did: String) async throws -> URL {
            try await resolveDIDToHandleAndPDSURL(did: did).1
        }

        func resolveDIDToHandleAndPDSURL(did: String) async throws -> (String, URL) {
            let next: Result<(String, URL), Error>? = lock.withLock {
                let count = callCounts[did] ?? 0
                callCounts[did] = count + 1
                guard let seq = sequences[did], !seq.isEmpty else { return nil }
                return seq[min(count, seq.count - 1)]
            }
            guard let next else { throw NetworkError.requestFailed }
            return try next.get()
        }
    }

    enum GroupsTestClientFactory {
        static let clientID = "https://app.example.test/oauth/client-metadata.json"
        static let redirectURI = "test.example.app:/callback"

        static func makeFounderClient(
            namespace: String,
            backend: MockFounderPDSAndGroupHost,
            resolver: ScriptedDIDResolver
        ) async throws -> ATProtoClient {
            let pdsURL = try #require(URL(string: "https://\(backend.founderPDSHost)"))
            resolver.register(did: backend.founderDID, handle: "founder.test", pds: pdsURL)
            let client = try await ATProtoClient(
                baseURL: pdsURL,
                oauthConfig: OAuthConfig(
                    clientId: clientID,
                    redirectUri: redirectURI,
                    scope: "atproto rpc:org.atgrp.internal.provisionGroup?aud=did:web:\(backend.groupHostName)%23atgrp"
                ),
                namespace: namespace,
                authMode: .publicOAuth,
                didResolver: resolver
            )
            let founderKey = OAuthEphemeralDPoPKey()
            _ = try await client.adoptOAuthSession(
                OAuthAdoptedSession(
                    did: backend.founderDID,
                    handle: "founder.test",
                    pdsURL: pdsURL,
                    accessToken: "founder-access",
                    refreshToken: "founder-refresh",
                    tokenType: "DPoP",
                    expiresIn: 3600,
                    scope: "atproto rpc:org.atgrp.internal.provisionGroup?aud=did:web:\(backend.groupHostName)%23atgrp"
                ),
                ephemeralKey: founderKey
            )
            return client
        }
    }
#endif
