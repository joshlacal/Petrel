import Foundation
import Synchronization

/// Noncopyable RAII lease for `AsyncSerialGate`, guaranteeing release on scope exit.
struct SerialGateLease: ~Copyable, Sendable {
    private let gate: AsyncSerialGate

    init(gate: AsyncSerialGate) {
        self.gate = gate
    }

    /// Borrows the lease in a `defer` block so `deinit` runs deterministically at scope exit
    /// rather than earlier via lexical lifetime shortening.
    func keepAlive() {}

    deinit {
        gate.release()
    }
}

final class AsyncSerialGate: Sendable {
    private struct State {
        var waiters: [CheckedContinuation<Void, Never>] = []
        var isLocked = false
    }

    private let state = Mutex(State())

    #if DEBUG
        var waitingCountForTesting: Int {
            state.withLock { $0.waiters.count }
        }
    #endif

    func acquire() async {
        await withCheckedContinuation { continuation in
            let acquiredImmediately = state.withLock { s -> Bool in
                if !s.isLocked {
                    s.isLocked = true
                    return true
                }
                s.waiters.append(continuation)
                return false
            }
            if acquiredImmediately {
                continuation.resume()
            }
        }
    }

    func acquireLease() async -> SerialGateLease {
        await acquire()
        return SerialGateLease(gate: self)
    }

    func release() {
        let next = state.withLock { s -> CheckedContinuation<Void, Never>? in
            if !s.waiters.isEmpty {
                return s.waiters.removeFirst()
            }
            s.isLocked = false
            return nil
        }
        next?.resume()
    }
}

final class GatewaySessionMutationCoordinator: Sendable {
    private let gates = Mutex<[String: AsyncSerialGate]>([:])

    func gate(for scopeKey: String) -> AsyncSerialGate {
        gates.withLock { gates in
            if let existing = gates[scopeKey] {
                return existing
            }
            let newGate = AsyncSerialGate()
            gates[scopeKey] = newGate
            return newGate
        }
    }
}
