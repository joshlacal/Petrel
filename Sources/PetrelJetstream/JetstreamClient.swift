//
// JetstreamClient.swift
// Petrel
//
// Hand-written Jetstream v2 orchestrating client.
// Note: Lexicon codegen is not used for Jetstream v2 because ATProto generator templates
// assume authenticated PDS-bound firehose framing rather than unauthenticated proposal-0015
// JSON framing on independent Jetstream relays.
//

import Foundation
import Petrel
import PetrelFirehose
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// MARK: - Mode

/// Operating mode for the Jetstream client.
public enum JetstreamMode: Sendable, Equatable {
    /// Stream live events directly from WebSocket, skipping archive backfill.
    case live(cursor: Int64? = nil)
    /// Backfill matching archive segments/blocks up to the sealed tip, then cut over to live.
    case snapshotThenLive(afterSeq: Int64 = 0)
    /// Backfill archive segments/blocks within the sequence window, then finish.
    case snapshotOnly(afterSeq: Int64 = 0, beforeSeq: Int64? = nil)
}

// MARK: - Batch

/// A batch of decoded Jetstream events delivered to the consumer.
public struct JetstreamBatch: Sendable {
    /// Decoded events in ascending sequence order.
    public let events: [JetstreamEvent]
    /// Highest sequence number in the batch (or the active cursor if the batch contains only info events).
    public let lastCursor: Int64

    public init(events: [JetstreamEvent], lastCursor: Int64) {
        self.events = events
        self.lastCursor = lastCursor
    }
}

// MARK: - Configuration

/// Configuration for the Jetstream v2 orchestrating client.
public struct JetstreamClientConfiguration: Sendable {
    /// Base host URL for the Jetstream service (e.g. `https://jetstream.example.com`).
    public var host: URL
    /// Client execution mode.
    public var mode: JetstreamMode
    /// Event filter predicates.
    public var filter: JetstreamFilter
    /// Maximum events per batch during archive backfill.
    public var batchSize: Int
    /// Maximum concurrent HTTP segment/block downloads.
    public var downloadConcurrency: Int
    /// Whether to use zstd dictionary compression on the live WebSocket stream.
    public var compression: Bool
    /// Raw API key for Bluesky-hosted metered replay HTTP endpoints
    /// (`Authorization: Bearer <key>`); the live websocket needs no key.
    public var apiKey: String?
    /// Persistent cursor storage for saving and resuming progress.
    public var cursorStorage: any FirehoseCursorStorage?
    /// HTTP transport used for XRPC requests and downloads.
    public var transport: any JetstreamHTTPTransport
    /// Factory for creating WebSocket connections.
    public var sessionFactory: any FirehoseWebSocketSessionFactory
    /// Reconnection and retry backoff configuration.
    public var backoff: FirehoseBackoffConfiguration

    public init(
        host: URL,
        mode: JetstreamMode = .snapshotThenLive(),
        filter: JetstreamFilter = .init(),
        batchSize: Int = 64,
        downloadConcurrency: Int = 4,
        compression: Bool = false,
        apiKey: String? = nil,
        cursorStorage: any FirehoseCursorStorage? = nil,
        transport: (any JetstreamHTTPTransport)? = nil,
        sessionFactory: (any FirehoseWebSocketSessionFactory)? = nil,
        backoff: FirehoseBackoffConfiguration = .init(),
        allowsLoopback: Bool = NetworkService.defaultAllowsLoopback
    ) {
        self.host = host
        self.mode = mode
        self.apiKey = apiKey
        self.filter = filter
        self.batchSize = batchSize
        self.downloadConcurrency = downloadConcurrency
        self.compression = compression
        self.cursorStorage = cursorStorage
        self.transport = transport ?? URLSessionJetstreamHTTPTransport(allowsLoopback: allowsLoopback)
        self.sessionFactory = sessionFactory ?? URLSessionFirehoseWebSocketFactory(
            options: .jetstream,
            allowsLoopback: allowsLoopback
        )
        self.backoff = backoff
    }
}

// MARK: - JetstreamClient

/// High-level Jetstream v2 client orchestrating snapshot backfill, columnar block decoding,
/// and live WebSocket streaming with seamless cutover.
public final class JetstreamClient: Sendable {
    public let configuration: JetstreamClientConfiguration

    public init(configuration: JetstreamClientConfiguration) {
        self.configuration = configuration
    }

    /// Returns an async throwing stream yielding batches of Jetstream events.
    ///
    /// At most a few batches are buffered ahead of the consumer; backfill downloads and the
    /// live socket pause while the consumer is busy. With `cursorStorage` set, the cursor of a
    /// batch is saved when the consumer asks for the next one.
    public func events() -> AsyncThrowingStream<JetstreamBatch, Error> {
        let channel = JetstreamBatchChannel(capacity: 4, cursorStorage: configuration.cursorStorage)
        let runner = JetstreamClientRunner(configuration: configuration)
        let task = Task {
            await runner.run(continuation: channel)
        }
        let lifetime = JetstreamProducerLifetime(task: task, channel: channel)
        return AsyncThrowingStream(unfolding: {
            try await withTaskCancellationHandler {
                try await lifetime.next()
            } onCancel: {
                lifetime.cancel()
            }
        })
    }
}

// MARK: - Internal Runner

private enum WorkUnit: Sendable {
    case segment(name: String, checksum: String)
    case blockRange(segment: String, first: Int, last: Int)
}

/// RAII lease over a temporary downloaded `.jss` segment file. Ensures the temp file is
/// deterministically unlinked on `deinit` even if `withThrowingTaskGroup` cancels or throws
/// while completed units are still buffered in `downloadedBuffer`.
private final class TempSegmentFile: Sendable {
    let url: URL

    init(url: URL) {
        self.url = url
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

private enum DownloadedUnit: Sendable {
    case segmentFile(TempSegmentFile, expectedChecksum: String)
    case blockFrames([Data])
}

private struct CompactedSegmentError: Error {}

/// Mutable backfill progress, uniquely owned on the stack inside `runSnapshotBackfill`
/// and passed `inout` (eliminates heap allocation).
private struct BackfillState: ~Copyable, ~Sendable {
    var lastProcessed: Int64
    var currentBatch: [JetstreamEvent] = []

    init(lastProcessed: Int64) {
        self.lastProcessed = lastProcessed
    }
}

private actor JetstreamClientRunner {
    private let configuration: JetstreamClientConfiguration
    private let xrpcClient: JetstreamXRPCClient

    init(configuration: JetstreamClientConfiguration) {
        self.configuration = configuration
        xrpcClient = JetstreamXRPCClient(
            host: configuration.host,
            transport: configuration.transport,
            apiKey: configuration.apiKey
        )
    }

    func run(continuation: JetstreamBatchChannel) async {
        do {
            switch configuration.mode {
            case let .live(cursor):
                try await runLiveOnly(initialCursor: cursor, continuation: continuation)

            case let .snapshotOnly(afterSeq, beforeSeq):
                _ = try await runSnapshotBackfill(
                    initialAfterSeq: afterSeq,
                    targetBeforeSeq: beforeSeq,
                    isSnapshotOnly: true,
                    continuation: continuation
                )
                await continuation.finish()

            case let .snapshotThenLive(afterSeq):
                var currentAfterSeq = afterSeq
                var consecutiveZeroProgressCount = 0

                while !Task.isCancelled {
                    let (sealedTip, lastProcessed) = try await runSnapshotBackfill(
                        initialAfterSeq: currentAfterSeq,
                        targetBeforeSeq: nil,
                        isSnapshotOnly: false,
                        continuation: continuation
                    )

                    let cutoverCursor = max(sealedTip, lastProcessed)

                    do {
                        try await runLiveTail(
                            cursor: cutoverCursor,
                            continuation: continuation
                        )
                        // Live tail completed normally or was cancelled
                        break
                    } catch let failure as LiveTailFailure {
                        guard case let .connectionRejected(status, errName, _) = failure.underlying,
                              errName == "CursorTooOld" || (status == 400 && errName == nil)
                        else {
                            throw failure.underlying
                        }
                        // Re-plan from the furthest position actually delivered.
                        let resumeSeq = max(failure.lastCursor, lastProcessed)
                        // Guard against infinite zero-progress re-planning loops.
                        if resumeSeq == currentAfterSeq {
                            consecutiveZeroProgressCount += 1
                        } else {
                            consecutiveZeroProgressCount = 0
                        }
                        if consecutiveZeroProgressCount >= 2 {
                            throw failure.underlying
                        }
                        currentAfterSeq = resumeSeq
                        continue
                    }
                }
                await continuation.finish()
            }
        } catch {
            if !Task.isCancelled {
                await continuation.finish(throwing: error)
            } else {
                await continuation.finish()
            }
        }
    }

    // MARK: - Live Only Mode

    private func runLiveOnly(
        initialCursor: Int64?,
        continuation: JetstreamBatchChannel
    ) async throws {
        // The channel saves the cursor once the consumer has processed a batch, so the inner
        // subscription gets no storage of its own; the stored cursor is only read here.
        var initialCursor = initialCursor
        if initialCursor == nil, let storage = configuration.cursorStorage {
            initialCursor = try? await storage.loadCursor()
        }
        let subConfig = JetstreamSubscriptionConfiguration(
            url: configuration.host,
            filter: configuration.filter,
            cursor: initialCursor,
            compression: configuration.compression,
            cursorStorage: nil,
            backoff: configuration.backoff,
            sessionFactory: configuration.sessionFactory,
            httpTransport: configuration.transport
        )

        let subscription = JetstreamSubscription(configuration: subConfig)
        var lastCursor = initialCursor ?? 0

        for try await event in subscription.events() {
            if Task.isCancelled {
                break
            }
            switch event {
            case let .event(jetstreamEvent):
                if let seq = jetstreamEvent.seq {
                    lastCursor = seq
                }
                // ponytail: per-event live batches; coalesce if throughput demands
                await continuation.yield(JetstreamBatch(events: [jetstreamEvent], lastCursor: lastCursor))
            case .streamError:
                // The subscription ends by throwing the matching EventStreamError right after.
                break
            case .ignoredFrame:
                // Batches carry events only; consume JetstreamSubscription directly to see skipped frames.
                break
            }
        }
        await continuation.finish()
    }

    // MARK: - Live Tail Cutover

    /// Wraps a subscription failure during the live tail, carrying the last
    /// cursor position actually delivered so re-planning resumes from progress.
    private struct LiveTailFailure: Error {
        let lastCursor: Int64
        let underlying: JetstreamSubscriptionError
    }

    private func runLiveTail(
        cursor: Int64,
        continuation: JetstreamBatchChannel
    ) async throws {
        let subConfig = JetstreamSubscriptionConfiguration(
            url: configuration.host,
            filter: configuration.filter,
            cursor: cursor,
            compression: configuration.compression,
            cursorStorage: nil,
            backoff: configuration.backoff,
            sessionFactory: configuration.sessionFactory,
            httpTransport: configuration.transport
        )

        let subscription = JetstreamSubscription(configuration: subConfig)
        var lastCursor = cursor

        do {
            for try await event in subscription.events() {
                if Task.isCancelled {
                    break
                }
                switch event {
                case let .event(jetstreamEvent):
                    if let seq = jetstreamEvent.seq {
                        if seq <= cursor {
                            // Drop boundary seq already processed during backfill
                            continue
                        }
                        lastCursor = seq
                        // ponytail: per-event live batches; coalesce if throughput demands
                        await continuation.yield(JetstreamBatch(events: [jetstreamEvent], lastCursor: lastCursor))
                    } else {
                        await continuation.yield(JetstreamBatch(events: [jetstreamEvent], lastCursor: lastCursor))
                    }
                case .streamError:
                    break
                case .ignoredFrame:
                    break
                }
            }
        } catch let error as JetstreamSubscriptionError {
            throw LiveTailFailure(lastCursor: lastCursor, underlying: error)
        }
    }

    // MARK: - Snapshot Backfill

    /// Runs archive snapshot backfill. Returns (sealedTipSeq, lastProcessed).
    private func runSnapshotBackfill(
        initialAfterSeq: Int64,
        targetBeforeSeq: Int64?,
        isSnapshotOnly: Bool,
        continuation: JetstreamBatchChannel
    ) async throws -> (sealedTip: Int64, lastProcessed: Int64) {
        var currentAfterSeq = initialAfterSeq
        var pinnedS: Int64?
        var state = BackfillState(lastProcessed: initialAfterSeq)

        var replanAttempts = 0
        while !Task.isCancelled {
            let request = SnapshotPlanRequest(
                filter: configuration.filter,
                afterSeq: currentAfterSeq > 0 ? currentAfterSeq : nil,
                beforeSeq: pinnedS ?? targetBeforeSeq
            )

            let plan: SnapshotPlan
            do {
                plan = try await xrpcClient.planSnapshot(request)
            } catch {
                throw error
            }

            if pinnedS == nil {
                if let targetBeforeSeq {
                    pinnedS = min(plan.sealedTipSeq, targetBeforeSeq)
                } else {
                    pinnedS = plan.sealedTipSeq
                }
            }

            guard let effectiveLimit = pinnedS else {
                break
            }

            // If window is already covered or empty
            if currentAfterSeq >= effectiveLimit {
                break
            }

            let workUnits = try Self.buildValidatedWorkUnits(
                from: plan,
                currentAfterSeq: currentAfterSeq
            )

            // Download and process work units in strict order with bounded concurrency
            do {
                try await processWorkUnits(
                    workUnits,
                    initialAfterSeq: initialAfterSeq,
                    effectiveLimit: effectiveLimit,
                    state: &state,
                    continuation: continuation
                )
            } catch is CompactedSegmentError {
                // Segment was compacted away mid-plan -> re-plan once from lastProcessed
                replanAttempts += 1
                if replanAttempts > 1, currentAfterSeq == state.lastProcessed {
                    throw JetstreamXRPCError(
                        status: 404,
                        error: "SegmentNotFound",
                        message: "Segment compacted away and re-planning made no progress"
                    )
                }
                currentAfterSeq = state.lastProcessed
                continue
            }

            currentAfterSeq = plan.plannedThroughSeq
            if plan.plannedThroughSeq >= effectiveLimit {
                break
            }
        }

        await flushBatch(&state, continuation: continuation)
        return (pinnedS ?? initialAfterSeq, state.lastProcessed)
    }

    private func flushBatch(
        _ state: inout BackfillState,
        continuation: JetstreamBatchChannel
    ) async {
        guard !state.currentBatch.isEmpty else { return }
        await continuation.yield(JetstreamBatch(events: state.currentBatch, lastCursor: state.lastProcessed))
        state.currentBatch.removeAll(keepingCapacity: true)
    }

    // MARK: - Work Unit Processing

    private func processWorkUnits(
        _ units: [WorkUnit],
        initialAfterSeq: Int64,
        effectiveLimit: Int64,
        state: inout BackfillState,
        continuation: JetstreamBatchChannel
    ) async throws {
        guard !units.isEmpty else { return }

        let totalUnits = units.count
        let concurrency = max(1, configuration.downloadConcurrency)

        try await withThrowingTaskGroup(of: (Int, DownloadedUnit).self) { group in
            var nextSubmitIndex = 0
            var nextProcessIndex = 0
            var downloadedBuffer: [Int: DownloadedUnit] = [:]

            // Initial window fill
            while nextSubmitIndex < min(concurrency, totalUnits) {
                let index = nextSubmitIndex
                let unit = units[index]
                group.addTask {
                    let downloaded = try await self.downloadWorkUnitWithRetry(unit)
                    return (index, downloaded)
                }
                nextSubmitIndex += 1
            }

            while let (completedIndex, downloadedUnit) = try await group.next() {
                downloadedBuffer[completedIndex] = downloadedUnit

                // Submit next task if available
                if nextSubmitIndex < totalUnits {
                    let index = nextSubmitIndex
                    let unit = units[index]
                    group.addTask {
                        let downloaded = try await self.downloadWorkUnitWithRetry(unit)
                        return (index, downloaded)
                    }
                    nextSubmitIndex += 1
                }

                // Process completed units in strict sequence
                while let nextUnit = downloadedBuffer.removeValue(forKey: nextProcessIndex) {
                    try await processDownloadedUnit(
                        nextUnit,
                        initialAfterSeq: initialAfterSeq,
                        effectiveLimit: effectiveLimit,
                        state: &state,
                        continuation: continuation
                    )
                    // Flush partial batch at each work unit boundary
                    await flushBatch(&state, continuation: continuation)
                    nextProcessIndex += 1
                }
            }
        }
    }

    private func processDownloadedUnit(
        _ unit: DownloadedUnit,
        initialAfterSeq: Int64,
        effectiveLimit: Int64,
        state: inout BackfillState,
        continuation: JetstreamBatchChannel
    ) async throws {
        switch unit {
        case let .segmentFile(tempFile, expectedChecksum):
            var reader = try SegmentFileReader(fileURL: tempFile.url, expectedChecksum: expectedChecksum)
            while let blockView = try reader.nextBlockView() {
                try await processBlockView(
                    blockView,
                    initialAfterSeq: initialAfterSeq,
                    effectiveLimit: effectiveLimit,
                    state: &state,
                    continuation: continuation
                )
            }

        case let .blockFrames(frames):
            var zstdContext = try ZstdDecompressionContext()
            for frame in frames {
                let uncompressed = try zstdContext.decompress(
                    frame,
                    maxDecompressedSize: JetstreamZstd.maxSegmentBlockDecompressedBytes
                )
                let blockView = try SegmentBlockView(uncompressed: uncompressed)
                try await processBlockView(
                    blockView,
                    initialAfterSeq: initialAfterSeq,
                    effectiveLimit: effectiveLimit,
                    state: &state,
                    continuation: continuation
                )
            }
        }
    }

    private func processBlockView(
        _ view: SegmentBlockView,
        initialAfterSeq: Int64,
        effectiveLimit: Int64,
        state: inout BackfillState,
        continuation: JetstreamBatchChannel
    ) async throws {
        let filter = configuration.filter
        let minAllowedSeq = max(initialAfterSeq, state.lastProcessed)
        let rows = view.filterAndMaterialize { seq, kind, didSpan, collSpan in
            guard seq > minAllowedSeq, seq <= effectiveLimit else { return false }
            return filter.matchesColumnarSpan(rawKind: kind, did: didSpan, collection: collSpan)
        }
        for (seq, maybeEvent) in rows {
            if seq > initialAfterSeq, seq <= effectiveLimit, seq > state.lastProcessed {
                guard let event = maybeEvent else {
                    state.lastProcessed = seq
                    continue
                }
                guard let jetstreamEvent = try event.toJetstreamEventDecoded() else {
                    continue
                }
                if filter.matches(jetstreamEvent) {
                    state.currentBatch.append(jetstreamEvent)
                    state.lastProcessed = seq
                    if state.currentBatch.count >= configuration.batchSize {
                        await flushBatch(&state, continuation: continuation)
                    }
                } else {
                    state.lastProcessed = seq
                }
            }
        }
    }

    private static let maxPlanSegmentsPerPage = 4096
    private static let maxBlockRangesPerSegment = 4096
    private static let maxBlocksPerRange = 4096
    private static let maxPlanRequestsPerPage = 16384

    private static func buildValidatedWorkUnits(
        from plan: SnapshotPlan,
        currentAfterSeq: Int64
    ) throws -> [WorkUnit] {
        guard plan.sealedTipSeq >= 0, plan.plannedThroughSeq >= 0 else {
            throw SegmentBlockError.invalidHeader("snapshot plan contains negative sequence bounds")
        }
        guard plan.plannedThroughSeq > currentAfterSeq else {
            throw SegmentBlockError.invalidHeader(
                "snapshot plan plannedThroughSeq \(plan.plannedThroughSeq) did not advance past \(currentAfterSeq)"
            )
        }
        guard plan.segments.count <= maxPlanSegmentsPerPage else {
            throw SegmentBlockError.invalidHeader(
                "snapshot plan segment count \(plan.segments.count) exceeds \(maxPlanSegmentsPerPage)"
            )
        }

        var workUnits: [WorkUnit] = []
        var totalRequests = 0
        var previousMinSeq: Int64?

        for segment in plan.segments {
            try JetstreamXRPCClient.validateSegmentName(segment.name)
            guard segment.index >= 0, segment.minSeq >= 0, segment.maxSeq >= segment.minSeq else {
                throw SegmentBlockError.invalidHeader("invalid sequence or index bounds in segment \(segment.name)")
            }
            if let prev = previousMinSeq, segment.minSeq < prev {
                throw SegmentBlockError.invalidHeader("non-monotonic segment minSeq in snapshot plan")
            }
            previousMinSeq = segment.minSeq

            switch segment.mode {
            case "segment":
                guard SegmentFileReader.isValidChecksumFormat(segment.checksum) else {
                    throw SegmentBlockError.invalidHeader("invalid segment checksum format for \(segment.name)")
                }
                totalRequests += 1
                guard totalRequests <= maxPlanRequestsPerPage else {
                    throw SegmentBlockError.invalidHeader("snapshot plan exceeded request budget \(maxPlanRequestsPerPage)")
                }
                workUnits.append(.segment(name: segment.name, checksum: segment.checksum))

            case "blocks":
                guard !segment.checksum.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      segment.checksum.utf8.count <= 256,
                      let blocks = segment.blocks,
                      !blocks.isEmpty,
                      blocks.count <= maxBlockRangesPerSegment
                else {
                    throw SegmentBlockError.invalidHeader("invalid block ranges in segment \(segment.name)")
                }
                var previousLast: Int?
                for range in blocks {
                    guard range.first >= 0, range.last >= range.first else {
                        throw SegmentBlockError.invalidHeader(
                            "invalid block range \(range.first)...\(range.last) in segment \(segment.name)"
                        )
                    }
                    let (spanMinusOne, subOverflow) = range.last.subtractingReportingOverflow(range.first)
                    let (span, addOverflow) = spanMinusOne.addingReportingOverflow(1)
                    guard !subOverflow, !addOverflow, span <= maxBlocksPerRange else {
                        throw SegmentBlockError.invalidHeader("block range span exceeds \(maxBlocksPerRange)")
                    }
                    if let prevLast = previousLast, range.first <= prevLast {
                        throw SegmentBlockError.invalidHeader("overlapping or unordered block ranges in \(segment.name)")
                    }
                    previousLast = range.last
                    let (nextTotal, totalOverflow) = totalRequests.addingReportingOverflow(span)
                    guard !totalOverflow, nextTotal <= maxPlanRequestsPerPage else {
                        throw SegmentBlockError.invalidHeader("snapshot plan exceeded request budget \(maxPlanRequestsPerPage)")
                    }
                    totalRequests = nextTotal
                    workUnits.append(.blockRange(segment: segment.name, first: range.first, last: range.last))
                }

            default:
                throw SegmentBlockError.invalidHeader("unknown snapshot segment mode: \(segment.mode)")
            }
        }
        return workUnits
    }

    // MARK: - Unit Download with Retry

    private func downloadWorkUnitWithRetry(_ unit: WorkUnit) async throws -> DownloadedUnit {
        var attempts = 0
        var currentDelay: TimeInterval?

        while true {
            attempts += 1
            do {
                switch unit {
                case let .segment(name, checksum):
                    let tempURL = try await xrpcClient.getSegment(name: name)
                    return .segmentFile(TempSegmentFile(url: tempURL), expectedChecksum: checksum)

                case let .blockRange(segment, first, last):
                    var frames: [Data] = []
                    for blockIndex in first ... last {
                        let frame = try await xrpcClient.getBlock(segment: segment, blockIndex: blockIndex)
                        frames.append(frame)
                    }
                    return .blockFrames(frames)
                }
            } catch let error as JetstreamXRPCError where error.error == "SegmentNotFound" {
                throw CompactedSegmentError()
            } catch {
                if attempts >= 3 {
                    throw error
                }
                let delay = configuration.backoff.nextDelay(after: currentDelay)
                currentDelay = delay
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }
}
