import Foundation
import Petrel
import PetrelCrypto
@testable import PetrelFirehose
@testable import PetrelRepo
import PetrelStreamingTestSupport
import Testing

@Suite("Firehose repository re-synchronization (draft-04 §8.6)")
struct RepositoryResynchronizerTests {
  private let did = "did:plc:ewvi7nxzyoun6zhxrhs64oiz"
  private let posts = "app.bsky.feed.post"
  private let signedAt = Date(timeIntervalSince1970: 1_893_456_000)

  private func path(_ key: String) throws -> PublicRepositoryPath {
    try PublicRepositoryPath(collection: posts, recordKey: key)
  }

  private func record(_ text: String) -> PublicRecord {
    ["$type": .string(posts), "text": .string(text)]
  }

  private func wireOps(_ operations: [RepositoryCommitOperation]) -> [PublicFirehoseRepoOp] {
    operations.map { operation in
      switch operation {
      case let .create(path, cid):
        PublicFirehoseRepoOp(action: .create, path: path.mstKey, cid: cid.string, prev: nil)
      case let .update(path, cid, previous):
        PublicFirehoseRepoOp(action: .update, path: path.mstKey, cid: cid.string, prev: previous.string)
      case let .delete(path, previous):
        PublicFirehoseRepoOp(action: .delete, path: path.mstKey, cid: nil, prev: previous.string)
      }
    }
  }

  private func commitFrame(seq: Int64, _ result: RepositoryCommitResult) async throws -> Data {
    let material = PublicFirehoseCommitMaterial(
      did: did,
      rev: result.repository.commit.revision.value,
      since: result.since.value,
      commitCID: result.repository.commit.cid.string,
      prevDataCID: result.previousDataCID.string,
      ops: wireOps(result.operations),
      time: "2030-01-01T00:00:00.000Z"
    )
    return try FirehoseFrameEncoder.commitFrame(
      seq: seq,
      material: material,
      diffCAR: try await result.diffCAR()
    )
  }

  private func decodedCommit(seq: Int64, _ result: RepositoryCommitResult) async throws -> RelayCommitEvent {
    let frame = try await commitFrame(seq: seq, result)
    guard case let .commit(event) = try RelayFrameDecoder.decode(frame) else {
      Issue.record("expected #commit")
      throw CancellationError()
    }
    return event
  }

  private func syncFrame(seq: Int64, _ repo: Repository) async throws -> Data {
    let commit = repo.commit
    let car = try await PublicFirehoseDiffCAR.commitOnly(
      commitCID: commit.cid,
      commitBytes: commit.bytes
    )
    let material = PublicFirehoseSyncMaterial(
      did: did,
      rev: commit.revision.value,
      commitCID: commit.cid.string,
      time: "2030-01-01T00:00:00.000Z"
    )
    return try FirehoseFrameEncoder.syncFrame(seq: seq, material: material, commitCAR: car)
  }

  private func decodedSync(seq: Int64, _ repo: Repository) async throws -> RelaySyncEvent {
    let frame = try await syncFrame(seq: seq, repo)
    guard case let .sync(event) = try RelayFrameDecoder.decode(frame) else {
      Issue.record("expected #sync")
      throw CancellationError()
    }
    return event
  }

  private func buildCommitChain(signer: K256Keypair) async throws -> [RepositoryCommitResult] {
    var repo = try await Repository.create(
      did: did,
      signer: signer,
      revision: try PublicRepositoryTID.next(after: nil, now: signedAt - 300)
    )
    let c1 = try await repo.commit(
      [.create(path: try path("1"), record: record("one"))],
      signer: signer,
      revision: try PublicRepositoryTID.next(after: repo.commit.revision, now: signedAt - 240)
    )
    repo = c1.repository
    let c2 = try await repo.commit(
      [.create(path: try path("2"), record: record("two"))],
      signer: signer,
      revision: try PublicRepositoryTID.next(after: repo.commit.revision, now: signedAt - 180)
    )
    repo = c2.repository
    let c3 = try await repo.commit(
      [.create(path: try path("3"), record: record("three"))],
      signer: signer,
      revision: try PublicRepositoryTID.next(after: repo.commit.revision, now: signedAt - 120)
    )
    repo = c3.repository
    let c4 = try await repo.commit(
      [
        .update(path: try path("2"), record: record("two edited"), expectedRecordCID: nil),
        .delete(path: try path("1"), expectedRecordCID: nil),
      ],
      signer: signer,
      revision: try PublicRepositoryTID.next(after: repo.commit.revision, now: signedAt - 60)
    )
    repo = c4.repository
    let c5 = try await repo.commit(
      [.create(path: try path("4"), record: record("four"))],
      signer: signer,
      revision: try PublicRepositoryTID.next(after: repo.commit.revision, now: signedAt)
    )
    return [c1, c2, c3, c4, c5]
  }

  @Test("prevData mismatch triggers getRepo fetch preferring direct upstream and rebuilds path map")
  func prevDataMismatchTriggersFetch() async throws {
    let signer = K256Keypair.generate()
    let chain = try await buildCommitChain(signer: signer)
    let c1 = chain[0]
    let c3 = chain[2]

    let upstreamURL = try HTTPRepositoryResyncFetcher.getRepoURL(
      base: URL(string: "https://relay.example")!,
      did: did
    )
    let transport = FakeHTTPTransport(routes: [
      upstreamURL.absoluteString: .ok(try await c3.repository.exportCAR()),
    ])
    let canonical = StaticCanonicalHostResolver(url: URL(string: "https://pds.example")!)
    let fetcher = HTTPRepositoryResyncFetcher(
      transport: transport,
      canonicalHostResolver: canonical
    )
    let resync = RepositoryResynchronizer(
      upstream: URL(string: "wss://relay.example/xrpc/com.atproto.sync.subscribeRepos")!,
      fetcher: fetcher,
      keyResolver: FixedRepositorySigningKey(signer.publicKey),
      now: { signedAt }
    )

    let o1 = try await resync.handle(commit: try await decodedCommit(seq: 1, c1))
    guard case let .applied(r1) = o1 else {
      Issue.record("expected .applied, got \(o1)")
      return
    }
    #expect(r1.records.count == 1)
    #expect(await transport.recordedRequests().isEmpty)

    // Skip c2 -> prevData mismatch triggers full repo fetch from direct upstream.
    let o3 = try await resync.handle(commit: try await decodedCommit(seq: 3, c3))
    guard case let .resynchronized(repository: r3, replayedCommits: replayed) = o3 else {
      Issue.record("expected .resynchronized, got \(o3)")
      return
    }
    #expect(replayed == 0)
    #expect(r3.rev == c3.repository.commit.revision.value)
    #expect(r3.dataCID == c3.repository.commit.dataCID)
    #expect(r3.records.count == 3)
    #expect(r3.records["app.bsky.feed.post/1"] != nil)
    #expect(r3.records["app.bsky.feed.post/2"] != nil)
    #expect(r3.records["app.bsky.feed.post/3"] != nil)
    #expect(await transport.recordedRequests() == [upstreamURL.absoluteString])
    #expect(await canonical.callCount() == 0)
  }

  @Test("commits arriving during an in-flight fetch are buffered and replayed in order")
  func commitsBufferedAndReplayedDuringFetch() async throws {
    let signer = K256Keypair.generate()
    let chain = try await buildCommitChain(signer: signer)
    let c1 = chain[0]
    let c3 = chain[2]
    let c4 = chain[3]
    let c5 = chain[4]

    let upstreamURL = try HTTPRepositoryResyncFetcher.getRepoURL(
      base: URL(string: "https://relay.example")!,
      did: did
    )
    let gate = FetchGate()
    let transport = FakeHTTPTransport(
      routes: [upstreamURL.absoluteString: .ok(try await c3.repository.exportCAR())],
      gate: gate
    )
    let fetcher = HTTPRepositoryResyncFetcher(transport: transport)
    let resync = RepositoryResynchronizer(
      upstream: URL(string: "https://relay.example")!,
      fetcher: fetcher,
      keyResolver: FixedRepositorySigningKey(signer.publicKey),
      now: { signedAt }
    )

    _ = try await resync.handle(commit: try await decodedCommit(seq: 1, c1))

    let ev3 = try await decodedCommit(seq: 3, c3)
    let ev4 = try await decodedCommit(seq: 4, c4)
    let ev5 = try await decodedCommit(seq: 5, c5)

    let fetchTask = Task { try await resync.handle(commit: ev3) }
    await gate.waitUntilStarted()

    let b4 = try await resync.handle(commit: ev4)
    let b5 = try await resync.handle(commit: ev5)
    #expect(b4 == .buffered)
    #expect(b5 == .buffered)

    await gate.release()
    let outcome = try await fetchTask.value
    guard case let .resynchronized(repository: finalRepo, replayedCommits: replayed) = outcome else {
      Issue.record("expected .resynchronized, got \(outcome)")
      return
    }
    #expect(replayed == 2)
    #expect(finalRepo.rev == c5.repository.commit.revision.value)
    #expect(finalRepo.dataCID == c5.repository.commit.dataCID)
    #expect(finalRepo.records.count == 3)
    #expect(finalRepo.records["app.bsky.feed.post/1"] == nil)
    #expect(finalRepo.records["app.bsky.feed.post/2"] != nil)
    #expect(finalRepo.records["app.bsky.feed.post/3"] != nil)
    #expect(finalRepo.records["app.bsky.feed.post/4"] != nil)
  }

  @Test("follows valid HTTPS redirect and refuses redirects to private or loopback addresses")
  func redirectValidationAndSSRFRefusal() async throws {
    let signer = K256Keypair.generate()
    let chain = try await buildCommitChain(signer: signer)
    let c1 = chain[0]
    let c3 = chain[2]
    let c3Car = try await c3.repository.exportCAR()

    let upstreamURL = try HTTPRepositoryResyncFetcher.getRepoURL(
      base: URL(string: "https://relay.example")!,
      did: did
    )
    let cdnURL = try HTTPRepositoryResyncFetcher.getRepoURL(
      base: URL(string: "https://cdn.example")!,
      did: did
    )

    // 1. Valid redirect to another public HTTPS host succeeds.
    let okTransport = FakeHTTPTransport(routes: [
      upstreamURL.absoluteString: .redirect(307, cdnURL.absoluteString),
      cdnURL.absoluteString: .ok(c3Car),
    ])
    let okResync = RepositoryResynchronizer(
      upstream: URL(string: "https://relay.example")!,
      fetcher: HTTPRepositoryResyncFetcher(transport: okTransport),
      keyResolver: FixedRepositorySigningKey(signer.publicKey),
      now: { signedAt }
    )
    _ = try await okResync.handle(commit: try await decodedCommit(seq: 1, c1))
    let okOutcome = try await okResync.handle(commit: try await decodedCommit(seq: 3, c3))
    guard case .resynchronized = okOutcome else {
      Issue.record("expected .resynchronized after valid redirect")
      return
    }
    #expect(await okTransport.recordedRequests() == [upstreamURL.absoluteString, cdnURL.absoluteString])

    // 2. Redirects to private, link-local, loopback, or cleartext hosts are all refused.
    let badTargets = [
      "https://10.0.0.1/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
      "https://192.168.1.10/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
      "https://169.254.169.254/latest/meta-data/",
      "https://127.0.0.1/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
      "http://127.0.0.1:8080/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
      "https://[::1]/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
      "https://[fe80::1]/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
      "http://cdn.example/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
    ]
    for badTarget in badTargets {
      let badTransport = FakeHTTPTransport(routes: [
        upstreamURL.absoluteString: .redirect(302, badTarget),
      ])
      let canonical = StaticCanonicalHostResolver(url: URL(string: "https://pds.example")!)
      let badResync = RepositoryResynchronizer(
        upstream: URL(string: "https://relay.example")!,
        fetcher: HTTPRepositoryResyncFetcher(
          transport: badTransport,
          allowLoopback: true,
          canonicalHostResolver: canonical
        ),
        keyResolver: FixedRepositorySigningKey(signer.publicKey),
        now: { signedAt }
      )
      _ = try await badResync.handle(commit: try await decodedCommit(seq: 1, c1))
      do {
        _ = try await badResync.handle(commit: try await decodedCommit(seq: 3, c3))
        Issue.record("redirect to \(badTarget) should have failed")
      } catch let error as RepositoryResyncError {
        guard case .securityViolation = error else {
          Issue.record("expected .securityViolation for \(badTarget), got \(error)")
          return
        }
      }
      #expect(await badTransport.recordedRequests() == [upstreamURL.absoluteString])
      #expect(await canonical.callCount() == 0)
    }
  }

  @Test("rollback #sync is ignored and newer #sync triggers resync")
  func rollbackSyncIgnoredAndNewerSyncResyncs() async throws {
    let signer = K256Keypair.generate()
    let chain = try await buildCommitChain(signer: signer)
    let c1 = chain[0]
    let c2 = chain[1]
    let c3 = chain[2]

    let upstreamURL = try HTTPRepositoryResyncFetcher.getRepoURL(
      base: URL(string: "https://relay.example")!,
      did: did
    )
    let transport = FakeHTTPTransport(routes: [
      upstreamURL.absoluteString: .ok(try await c3.repository.exportCAR()),
    ])
    let resync = RepositoryResynchronizer(
      upstream: URL(string: "https://relay.example")!,
      fetcher: HTTPRepositoryResyncFetcher(transport: transport),
      keyResolver: FixedRepositorySigningKey(signer.publicKey),
      now: { signedAt }
    )

    _ = try await resync.handle(commit: try await decodedCommit(seq: 1, c1))
    _ = try await resync.handle(commit: try await decodedCommit(seq: 2, c2))

    let older = try await resync.handle(sync: try await decodedSync(seq: 3, c1.repository))
    let equal = try await resync.handle(sync: try await decodedSync(seq: 4, c2.repository))
    #expect(older == .ignored)
    #expect(equal == .ignored)
    #expect(await transport.recordedRequests().isEmpty)
    #expect(await resync.repository(for: did)?.rev == c2.repository.commit.revision.value)

    let newer = try await resync.handle(sync: try await decodedSync(seq: 5, c3.repository))
    guard case let .resynchronized(repository: r3, replayedCommits: 0) = newer else {
      Issue.record("expected .resynchronized for newer #sync, got \(newer)")
      return
    }
    #expect(r3.rev == c3.repository.commit.revision.value)
    #expect(r3.records.count == 3)
    #expect(await transport.recordedRequests() == [upstreamURL.absoluteString])
  }

  @Test("FirehoseSubscription opt-in events(resynchronizer:) derives upstream and handles desync and rollback")
  func firehoseSubscriptionOptInIntegration() async throws {
    let signer = K256Keypair.generate()
    let chain = try await buildCommitChain(signer: signer)
    let c1 = chain[0]
    let c3 = chain[2]

    let upstreamURL = try HTTPRepositoryResyncFetcher.getRepoURL(
      base: URL(string: "https://relay.example")!,
      did: did
    )
    let transport = FakeHTTPTransport(routes: [
      upstreamURL.absoluteString: .ok(try await c3.repository.exportCAR()),
    ])
    let resync = RepositoryResynchronizer(
      fetcher: HTTPRepositoryResyncFetcher(transport: transport),
      keyResolver: FixedRepositorySigningKey(signer.publicKey),
      now: { signedAt }
    )

    let session = ScriptedWebSocketSession(messages: [
      try await commitFrame(seq: 1, c1),
      try await commitFrame(seq: 3, c3),
      try await syncFrame(seq: 4, c1.repository),
    ])
    let subscription = FirehoseSubscription(
      url: URL(string: "wss://relay.example/xrpc/com.atproto.sync.subscribeRepos")!,
      backoff: .init(initialDelay: 0.01, maxDelay: 0.02, multiplier: 1.5),
      sessionFactory: ScriptedWebSocketFactory(sessions: [session])
    )

    var collected: [ResynchronizedFirehoseEvent] = []
    for try await item in subscription.events(resynchronizer: resync) {
      collected.append(item)
      if collected.count == 4 { break }
    }

    #expect(collected.count == 4)
    guard case .applied = collected[0].resync else {
      Issue.record("expected .applied for seq 1")
      return
    }
    #expect(collected[1].resync == nil) // sequenceGap 2-3
    guard case let .resynchronized(repository: r3, replayedCommits: 0) = collected[2].resync else {
      Issue.record("expected .resynchronized for seq 3")
      return
    }
    #expect(r3.records.count == 3)
    #expect(collected[3].resync == .ignored)
    #expect(await transport.recordedRequests() == [upstreamURL.absoluteString])
  }

  @Test("events(resynchronizer:) preserves pull-based autoAcknowledge semantics")
  func autoAcknowledgeWaitsForDownstreamPull() async throws {
    let signer = K256Keypair.generate()
    let chain = try await buildCommitChain(signer: signer)
    let c1 = chain[0]
    let c2 = chain[1]
    let c3 = chain[2]

    let resync = RepositoryResynchronizer(
      fetcher: HTTPRepositoryResyncFetcher(transport: FakeHTTPTransport(routes: [:])),
      keyResolver: FixedRepositorySigningKey(signer.publicKey),
      now: { signedAt }
    )
    let session = ScriptedWebSocketSession(messages: [
      try await commitFrame(seq: 10, c1),
      try await commitFrame(seq: 11, c2),
      try await commitFrame(seq: 12, c3),
    ])
    let cursorStorage = InMemoryFirehoseCursorStorage()
    let subscription = FirehoseSubscription(
      url: URL(string: "wss://relay.example/xrpc/com.atproto.sync.subscribeRepos")!,
      cursorStorage: cursorStorage,
      backoff: .init(initialDelay: 0.01, maxDelay: 0.02, multiplier: 1.5),
      sessionFactory: ScriptedWebSocketFactory(sessions: [session]),
      autoAcknowledge: true
    )

    var iterator = subscription.events(resynchronizer: resync).makeAsyncIterator()
    let first = try await iterator.next()
    #expect(first != nil)
    // Event 10 has been delivered to the caller, not yet acknowledged until the next pull.
    #expect(await subscription.currentCursor() == nil)

    let second = try await iterator.next()
    #expect(second != nil)
    // Pulling event 11 acknowledges event 10, but never advances past event 11.
    #expect(await subscription.currentCursor() == 10)
  }
}

private enum FakeRoute: Sendable {
  case ok(Data)
  case redirect(Int, String)
  case status(Int)
}

private actor FetchGate {
  private var started = false
  private var released = false
  private var startWaiters: [CheckedContinuation<Void, Never>] = []
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

  func enterAndWait() async {
    started = true
    for waiter in startWaiters {
      waiter.resume()
    }
    startWaiters.removeAll()
    if !released {
      await withCheckedContinuation { continuation in
        releaseWaiters.append(continuation)
      }
    }
  }

  func waitUntilStarted() async {
    if started { return }
    await withCheckedContinuation { continuation in
      startWaiters.append(continuation)
    }
  }

  func release() {
    released = true
    for waiter in releaseWaiters {
      waiter.resume()
    }
    releaseWaiters.removeAll()
  }
}

private actor FakeHTTPTransport: RepositoryResyncHTTPTransport {
  private let routes: [String: FakeRoute]
  private let gate: FetchGate?
  private var requests: [String] = []

  init(routes: [String: FakeRoute], gate: FetchGate? = nil) {
    self.routes = routes
    self.gate = gate
  }

  func recordedRequests() -> [String] {
    requests
  }

  func send(
    url: URL,
    headers _: [String: String],
    timeout _: TimeInterval,
    maximumResponseBytes _: Int
  ) async throws -> RepositoryResyncHTTPResponse {
    requests.append(url.absoluteString)
    if let gate {
      await gate.enterAndWait()
    }
    switch routes[url.absoluteString] {
    case let .ok(data):
      return RepositoryResyncHTTPResponse(statusCode: 200, body: data)
    case let .redirect(code, location):
      return RepositoryResyncHTTPResponse(statusCode: code, headers: ["Location": location])
    case let .status(code):
      return RepositoryResyncHTTPResponse(statusCode: code)
    case nil:
      return RepositoryResyncHTTPResponse(statusCode: 404)
    }
  }
}

private actor StaticCanonicalHostResolver: CanonicalHostResolver {
  private let url: URL
  private var calls = 0

  init(url: URL) {
    self.url = url
  }

  func callCount() -> Int {
    calls
  }

  func resolveCanonicalHost(for _: String) async throws -> URL? {
    calls += 1
    return url
  }
}
