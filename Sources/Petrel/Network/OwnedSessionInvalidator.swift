//
//  OwnedSessionInvalidator.swift
//  Petrel
//

import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Invalidates a session its owner created, once the owner is released.
/// URLSession keeps a strong reference to its delegate until it is
/// invalidated, so an owner that only drops its session leaks the session
/// and the delegate. Noncopyable unique ownership ensures invalidation runs
/// exactly once without an extra heap allocation.
struct OwnedSessionInvalidator: ~Copyable, Sendable {
    private let session: URLSession

    init(_ session: URLSession) {
        self.session = session
    }

    deinit {
        // Lets a request still running finish; with the owner gone, no new
        // request can start on this session.
        session.finishTasksAndInvalidate()
    }
}
