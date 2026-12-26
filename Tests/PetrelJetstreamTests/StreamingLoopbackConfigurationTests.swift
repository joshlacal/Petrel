import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import Petrel
import PetrelFirehose
import PetrelJetstream
import Testing

@Suite("Streaming Loopback Configuration")
struct StreamingLoopbackConfigurationTests {
    @Test("Firehose and Jetstream configurations propagate allowsLoopback")
    func firehoseAndJetstreamPropagateAllowsLoopback() async throws {
        let wsURL = try #require(URL(string: "ws://127.0.0.1:2583/xrpc/com.atproto.sync.subscribeRepos"))
        let firehoseConfig = FirehoseSubscriptionConfiguration(url: wsURL, allowsLoopback: false)
        let firehoseFactory = try #require(firehoseConfig.sessionFactory as? URLSessionFirehoseWebSocketFactory)
        #expect(firehoseFactory.allowsLoopback == false)

        await #expect {
            _ = try await firehoseFactory.makeSession(url: wsURL)
        } throws: { error in
            if case NetworkError.securityViolation = error { return true }
            return false
        }

        let httpURL = try #require(URL(string: "http://127.0.0.1:6008"))
        let jetstreamClientConfig = JetstreamClientConfiguration(host: httpURL, allowsLoopback: false)
        let jetstreamTransport = try #require(jetstreamClientConfig.transport as? URLSessionJetstreamHTTPTransport)
        let jetstreamWSFactory = try #require(
            jetstreamClientConfig.sessionFactory as? URLSessionFirehoseWebSocketFactory
        )
        #expect(jetstreamTransport.allowsLoopback == false)
        #expect(jetstreamWSFactory.allowsLoopback == false)

        await #expect {
            _ = try await jetstreamTransport.data(for: URLRequest(url: httpURL))
        } throws: { error in
            if case NetworkError.securityViolation = error { return true }
            return false
        }

        let jetstreamSubConfig = JetstreamSubscriptionConfiguration(url: httpURL, allowsLoopback: true)
        let subTransport = try #require(jetstreamSubConfig.httpTransport as? URLSessionJetstreamHTTPTransport)
        let subFactory = try #require(jetstreamSubConfig.sessionFactory as? URLSessionFirehoseWebSocketFactory)
        #expect(subTransport.allowsLoopback == true)
        #expect(subFactory.allowsLoopback == true)
    }
}
