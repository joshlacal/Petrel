import Foundation
@testable import Petrel
import Synchronization
import Testing
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@Suite("FileSink Per-Task Lock Isolation Tests")
struct FileSinkConcurrencyTests {
    private struct SimulatedWriteError: Error, Equatable {
        let code: Int
    }

    private func makeTempFileURL(prefix: String = "filesink_test") -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)_\(UUID().uuidString).tmp")
    }

    private func makeHTTPResponse(url: URL, statusCode: Int) throws -> HTTPURLResponse {
        try #require(HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        ))
    }

    #if DEBUG
        @Test("Blocked FileSink write does not stall register, setApprovedAddresses, getContext, or in-memory append on another task")
        func blockedFileSinkWriteDoesNotStallUnrelatedTasks() async throws {
            let delegate = HardenedURLSessionDelegate()
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            let url1 = try #require(URL(string: "https://pds.example.com/segment/1"))
            let url2 = try #require(URL(string: "https://pds.example.com/metadata/2"))
            let sinkURL = makeTempFileURL(prefix: "blocked_write")
            defer { try? FileManager.default.removeItem(at: sinkURL) }

            let gate = RetrievalGate()
            let writeCompleted = Mutex(false)

            delegate.contextManager.setFileSinkWriteOverride { _, _ in
                gate.enter()
                writeCompleted.withLock { $0 = true }
            }

            let streamingTask = session.dataTask(with: url1)
            delegate.contextManager.register(streamingTask, fileSinkURL: sinkURL) { _ in }
            try delegate.contextManager.setResponse(makeHTTPResponse(url: url1, statusCode: 200), for: streamingTask)

            // Start a streaming chunk write on a background thread that blocks inside FileSink's lock.
            let writeFinished = AsyncBarrier()
            DispatchQueue.global(qos: .userInitiated).async {
                delegate.urlSession(session, dataTask: streamingTask, didReceive: Data("segment-chunk".utf8))
                writeFinished.signal()
            }

            try await gate.waitUntilHeld()
            defer { gate.release() }

            // While streamingTask is blocked in FileSink.write(_:), unrelated TaskContextManager
            // operations must complete immediately without waiting for the write to finish.
            let otherTask = session.dataTask(with: url2)
            let otherCompleted = Mutex<Result<(Data, URLResponse), Error>?>(nil)
            delegate.contextManager.register(otherTask) { result in
                otherCompleted.withLock { $0 = result }
            }
            delegate.contextManager.setApprovedAddresses(["93.184.216.34"], for: otherTask)
            let contextBeforeAppend = delegate.contextManager.getContext(for: otherTask)
            #expect(contextBeforeAppend.approvedAddresses == ["93.184.216.34"])

            try delegate.contextManager.setResponse(makeHTTPResponse(url: url2, statusCode: 200), for: otherTask)
            let appendErr = delegate.contextManager.append(Data("hello-metadata".utf8), for: otherTask)
            #expect(appendErr == nil)

            // Prove streamingTask's FileSink write was still blocked when all operations on otherTask completed.
            #expect(writeCompleted.withLock { !$0 })

            delegate.contextManager.finish(otherTask, error: nil)
            let otherResult = otherCompleted.withLock { $0 }
            guard case let .success((data, _)) = otherResult else {
                Issue.record("Expected otherTask to succeed while streamingTask write was blocked, got: \(String(describing: otherResult))")
                return
            }
            #expect(data == Data("hello-metadata".utf8))

            // Now release the blocked write and verify clean completion.
            gate.release()
            try await writeFinished.waitUntilSignaled()
            #expect(writeCompleted.withLock { $0 })
            delegate.contextManager.finish(streamingTask, error: nil)
        }

        @Test("finish(_:error:) serializes with an in-flight FileSink write and surfaces its error")
        func finishSerializesWithInFlightWriteAndSurfacesError() async throws {
            let delegate = HardenedURLSessionDelegate()
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            let url = try #require(URL(string: "https://pds.example.com/segment/race"))
            let sinkURL = makeTempFileURL(prefix: "inflight_race")
            defer { try? FileManager.default.removeItem(at: sinkURL) }

            let gate = RetrievalGate()
            let expectedError = SimulatedWriteError(code: 28)

            delegate.contextManager.setFileSinkWriteOverride { targetURL, data in
                _ = FileManager.default.createFile(atPath: targetURL.path, contents: data)
                gate.enter()
                throw expectedError
            }

            let task = session.dataTask(with: url)
            let completionBarrier = AsyncBarrier()
            let completionResult = Mutex<Result<(Data, URLResponse), Error>?>(nil)
            delegate.contextManager.register(task, fileSinkURL: sinkURL) { result in
                completionResult.withLock { $0 = result }
                completionBarrier.signal()
            }
            try delegate.contextManager.setResponse(makeHTTPResponse(url: url, statusCode: 200), for: task)

            let writeFinished = AsyncBarrier()
            DispatchQueue.global(qos: .userInitiated).async {
                delegate.urlSession(session, dataTask: task, didReceive: Data("partial-bytes".utf8))
                writeFinished.signal()
            }

            try await gate.waitUntilHeld()
            defer { gate.release() }

            // Start finish concurrently while the write still holds FileSink's per-task lock.
            let finishStarted = AsyncBarrier()
            DispatchQueue.global(qos: .userInitiated).async {
                finishStarted.signal()
                delegate.contextManager.finish(task, error: nil)
            }
            try await finishStarted.waitUntilSignaled()

            // Give finish a brief window; it must remain blocked on FileSink.close() until the write completes.
            try await Task.sleep(nanoseconds: 20_000_000)
            #expect(completionResult.withLock { $0 == nil })

            gate.release()
            try await writeFinished.waitUntilSignaled()
            try await completionBarrier.waitUntilSignaled()

            let result = completionResult.withLock { $0 }
            guard case let .failure(error) = result else {
                Issue.record("Expected finish to surface the in-flight write error, got: \(String(describing: result))")
                return
            }
            #expect(error as? SimulatedWriteError == expectedError)
            #expect(!FileManager.default.fileExists(atPath: sinkURL.path))
        }

        @Test("Mid-stream FileSink write error cancels task, surfaces underlying error, and removes partial file")
        func midStreamWriteErrorCancelsAndRemovesPartialFile() async throws {
            let delegate = HardenedURLSessionDelegate()
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            let url = try #require(URL(string: "https://pds.example.com/segment/diskfull"))
            let sinkURL = makeTempFileURL(prefix: "midstream_err")
            defer { try? FileManager.default.removeItem(at: sinkURL) }

            let chunkCount = Mutex(0)
            let diskFullError = SimulatedWriteError(code: 28)

            delegate.contextManager.setFileSinkWriteOverride { targetURL, data in
                let index = chunkCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                if index == 1 {
                    _ = FileManager.default.createFile(atPath: targetURL.path, contents: data)
                    return
                }
                throw diskFullError
            }

            let task = session.dataTask(with: url)
            let completionBarrier = AsyncBarrier()
            let resultHolder = Mutex<Result<(Data, URLResponse), Error>?>(nil)
            delegate.contextManager.register(task, fileSinkURL: sinkURL) { result in
                resultHolder.withLock { $0 = result }
                completionBarrier.signal()
            }
            try delegate.contextManager.setResponse(makeHTTPResponse(url: url, statusCode: 200), for: task)

            delegate.urlSession(session, dataTask: task, didReceive: Data("first-chunk".utf8))
            #expect(FileManager.default.fileExists(atPath: sinkURL.path))

            // Second chunk fails; didReceive cancels the task, which causes URLSession to invoke
            // didCompleteWithError -> finish(_:error:) without any manual finish call.
            delegate.urlSession(session, dataTask: task, didReceive: Data("second-chunk".utf8))
            try await completionBarrier.waitUntilSignaled()

            let result = resultHolder.withLock { $0 }
            guard case let .failure(error) = result else {
                Issue.record("Expected finish to fail with diskFullError, got: \(String(describing: result))")
                return
            }
            #expect(error as? SimulatedWriteError == diskFullError)
            #expect(!FileManager.default.fileExists(atPath: sinkURL.path))
        }
    #endif
}

extension FileSinkConcurrencyTests {
    @Test("Real FileSink open/write failure cancels task and surfaces underlying error")
    func realFileSinkWriteErrorSurfacesUnderlyingError() async throws {
        let delegate = HardenedURLSessionDelegate()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let url = try #require(URL(string: "https://pds.example.com/segment/badpath"))
        let nonexistentParent = FileManager.default.temporaryDirectory
            .appendingPathComponent("nonexistent_dir_\(UUID().uuidString)")
            .appendingPathComponent("segment.tmp")

        let task = session.dataTask(with: url)
        let completionBarrier = AsyncBarrier()
        let resultHolder = Mutex<Result<(Data, URLResponse), Error>?>(nil)
        delegate.contextManager.register(task, fileSinkURL: nonexistentParent) { result in
            resultHolder.withLock { $0 = result }
            completionBarrier.signal()
        }
        try delegate.contextManager.setResponse(makeHTTPResponse(url: url, statusCode: 200), for: task)

        delegate.urlSession(session, dataTask: task, didReceive: Data("bytes".utf8))
        try await completionBarrier.waitUntilSignaled()

        let result = resultHolder.withLock { $0 }
        guard case let .failure(error) = result else {
            Issue.record("Expected finish to surface FileHandle open error, got: \(String(describing: result))")
            return
        }
        // Must surface the underlying FileHandle error rather than URLError(.cancelled).
        #expect((error as? URLError)?.code != .cancelled)
        #expect(!FileManager.default.fileExists(atPath: nonexistentParent.path))
    }

    @Test("Zero-byte 2xx streaming response creates an empty destination file")
    func zeroByte2xxResponseCreatesEmptyFile() throws {
        let delegate = HardenedURLSessionDelegate()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let url = try #require(URL(string: "https://pds.example.com/segment/empty"))
        let sinkURL = makeTempFileURL(prefix: "empty_200")
        defer { try? FileManager.default.removeItem(at: sinkURL) }

        let task = session.dataTask(with: url)
        let resultHolder = Mutex<Result<(Data, URLResponse), Error>?>(nil)
        delegate.contextManager.register(task, fileSinkURL: sinkURL) { result in
            resultHolder.withLock { $0 = result }
        }
        try delegate.contextManager.setResponse(makeHTTPResponse(url: url, statusCode: 200), for: task)

        delegate.contextManager.finish(task, error: nil)
        let result = resultHolder.withLock { $0 }
        guard case let .success((data, response)) = result else {
            Issue.record("Expected 0-byte 200 response to succeed, got: \(String(describing: result))")
            return
        }
        #expect(data.isEmpty)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(FileManager.default.fileExists(atPath: sinkURL.path))
        let fileContents = try Data(contentsOf: sinkURL)
        #expect(fileContents.isEmpty)
    }

    @Test("Non-2xx streaming response truncates diagnostics to maxErrorBytes and cleans up sink file")
    func non2xxResponseTruncatesDiagnosticsAndCleansUpSink() throws {
        let delegate = HardenedURLSessionDelegate()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let url = try #require(URL(string: "https://pds.example.com/segment/error"))
        let sinkURL = makeTempFileURL(prefix: "non2xx_diag")
        defer { try? FileManager.default.removeItem(at: sinkURL) }

        // Pre-create a stale file at sinkURL to confirm finish removes it on non-2xx.
        _ = FileManager.default.createFile(atPath: sinkURL.path, contents: Data("stale".utf8))
        #expect(FileManager.default.fileExists(atPath: sinkURL.path))

        let task = session.dataTask(with: url)
        let resultHolder = Mutex<Result<(Data, URLResponse), Error>?>(nil)
        delegate.contextManager.register(
            task,
            unsuccessfulBodyIsBestEffort: true,
            fileSinkURL: sinkURL,
            maxErrorBytes: 16
        ) { result in
            resultHolder.withLock { $0 = result }
        }
        try delegate.contextManager.setResponse(makeHTTPResponse(url: url, statusCode: 500), for: task)

        delegate.urlSession(session, dataTask: task, didReceive: Data("0123456789".utf8))
        delegate.urlSession(session, dataTask: task, didReceive: Data("abcdefghij".utf8))

        delegate.contextManager.finish(task, error: nil)
        let result = resultHolder.withLock { $0 }
        guard case let .success((data, response)) = result else {
            Issue.record("Expected non-2xx response to return truncated diagnostics, got: \(String(describing: result))")
            return
        }
        #expect((response as? HTTPURLResponse)?.statusCode == 500)
        #expect(data == Data("0123456789abcdef".utf8))
        #expect(!FileManager.default.fileExists(atPath: sinkURL.path))
    }

    @Test("Wire-byte limit exceeded during 2xx streaming cancels task and deletes partial sink file")
    func wireByteLimitExceededCancelsAndDeletesPartialFile() async throws {
        let delegate = HardenedURLSessionDelegate()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let url = try #require(URL(string: "https://pds.example.com/segment/oversized"))
        let sinkURL = makeTempFileURL(prefix: "limit_exceeded")
        defer { try? FileManager.default.removeItem(at: sinkURL) }

        let limits = NetworkResponseLimits(
            maximumWireBytes: 10,
            maximumDecodedBytes: 10,
            maximumExpansionRatio: 10,
            maximumDiagnosticBytes: 10
        )
        let task = session.dataTask(with: url)
        let completionBarrier = AsyncBarrier()
        let resultHolder = Mutex<Result<(Data, URLResponse), Error>?>(nil)
        delegate.contextManager.register(task, limits: limits, fileSinkURL: sinkURL) { result in
            resultHolder.withLock { $0 = result }
            completionBarrier.signal()
        }
        try delegate.contextManager.setResponse(makeHTTPResponse(url: url, statusCode: 200), for: task)

        // First chunk (6 bytes) fits within limit and is written to disk.
        delegate.urlSession(session, dataTask: task, didReceive: Data("123456".utf8))
        #expect(FileManager.default.fileExists(atPath: sinkURL.path))
        #expect(try Data(contentsOf: sinkURL) == Data("123456".utf8))

        // Second chunk (6 bytes -> total 12 > 10) exceeds wire-byte limit and cancels task.
        delegate.urlSession(session, dataTask: task, didReceive: Data("789012".utf8))
        #expect(delegate.contextManager.isLimitExceeded(for: task))
        try await completionBarrier.waitUntilSignaled()

        let result = resultHolder.withLock { $0 }
        guard case let .failure(error) = result,
              case .responseLimitExceeded = error as? NetworkError
        else {
            Issue.record("Expected NetworkError.responseLimitExceeded, got: \(String(describing: result))")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: sinkURL.path))
    }
}
