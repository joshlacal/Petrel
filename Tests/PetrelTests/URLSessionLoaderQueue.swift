import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Runs a block on the queue that URLSession calls `startLoading` on, where that matters.
///
/// Never call this from `startLoading` itself: on Linux, URLSession deadlocks if a task is
/// created on its own queue.
enum URLSessionLoaderQueue {
    static func run(_ block: @escaping @Sendable () -> Void) {
        #if canImport(FoundationNetworking)
            LoaderQueueURLProtocol.run(block)
        #else
            block()
        #endif
    }
}

#if canImport(FoundationNetworking)
    /// The protocol client in swift-corelibs-foundation reads the session's task registry
    /// on the calling thread without synchronization, so a client callback made from any
    /// other thread can crash while a concurrent request changes that registry. Every
    /// session's work queue targets one shared serial queue, so a load on a private
    /// session runs the block serialized with all registry changes.
    private final class LoaderQueueURLProtocol: URLProtocol {
        private static let lock = NSLock()
        private nonisolated(unsafe) static var blocks: [String: @Sendable () -> Void] = [:]
        private static let session: URLSession = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [LoaderQueueURLProtocol.self]
            return URLSession(configuration: configuration)
        }()

        static func run(_ block: @escaping @Sendable () -> Void) {
            let id = UUID().uuidString
            lock.withLock { blocks[id] = block }
            session.dataTask(with: URL(string: "loader-queue://block/\(id)")!) { _, _, _ in }.resume()
        }

        override static func canInit(with request: URLRequest) -> Bool {
            request.url?.scheme == "loader-queue"
        }

        override static func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            let id = request.url?.lastPathComponent ?? ""
            Self.lock.withLock { Self.blocks.removeValue(forKey: id) }?()
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }
#endif
