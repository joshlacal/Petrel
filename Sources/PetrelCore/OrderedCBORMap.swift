import Foundation
import Synchronization

/// Ordered map structure for DAG-CBOR encoding
public struct OrderedCBORMap: DAGCBOREncodable {
    public private(set) var entries: [(key: String, value: Any)]

    /// Internal borrowed/mutable view over the backing entry storage without CoW copies.
    internal var entryStorage: [(key: String, value: Any)] {
        borrow { entries }
        mutate { &entries }
    }

    public init() {
        entries = []
    }

    public init(minimumCapacity: Int) {
        entries = []
        entries.reserveCapacity(minimumCapacity)
    }

    public init(entries: consuming [(key: String, value: Any)]) {
        self.entries = entries
    }

    public mutating func append(key: consuming String, value: consuming Any) {
        entries.append((key: key, value: value))
    }

    public mutating func reserveCapacity(_ minimumCapacity: Int) {
        entries.reserveCapacity(minimumCapacity)
    }

    public consuming func adding(key: consuming String, value: consuming Any) -> OrderedCBORMap {
        entries.append((key: key, value: value))
        return self
    }

    /// Builds the DAG-CBOR map for one variant of a generated union.
    ///
    /// The result is `$type` first, followed by the payload's entries in their
    /// original order with any payload `$type` entry dropped. A payload that is
    /// neither an `OrderedCBORMap` nor a `[String: Any]` contributes no entries.
    public static func unionVariant(typeIdentifier: consuming String, payload: consuming Any) -> OrderedCBORMap {
        switch payload {
        case let orderedMap as OrderedCBORMap:
            var map = OrderedCBORMap(minimumCapacity: orderedMap.entries.count + 1)
            map.append(key: "$type", value: typeIdentifier)
            for (key, value) in orderedMap.entries where key != "$type" {
                map.append(key: key, value: value)
            }
            return map
        case let dictionary as [String: Any]:
            var map = OrderedCBORMap(minimumCapacity: dictionary.count + 1)
            map.append(key: "$type", value: typeIdentifier)
            for (key, value) in dictionary where key != "$type" {
                map.append(key: key, value: value)
            }
            return map
        default:
            var map = OrderedCBORMap(minimumCapacity: 1)
            map.append(key: "$type", value: typeIdentifier)
            return map
        }
    }

    /// Implementation of DAGCBOREncodable protocol
    public func toCBORValue() throws -> Any {
        // Return self to ensure the OrderedCBORMap is processed as an ordered map
        // in the DAGCBOR.convertToCBORItem method
        return self
    }

    /// Useful for debugging
    public var description: String {
        let contents = entries.map { "\"\($0.key)\": \($0.value)" }.joined(separator: ", ")
        return "OrderedCBORMap({\(contents)})"
    }
}

// `Iterable` and `BorrowingIteratorAdapter` require Swift 6.4 stdlib OS 27 availability; keep at 27.
@available(macOS 27, iOS 27, tvOS 27, *)
extension OrderedCBORMap: Sequence, Iterable {
    public typealias Element = (key: String, value: Any)
    public typealias Iterator = IndexingIterator<[(key: String, value: Any)]>
    public typealias BorrowingIterator = BorrowingIteratorAdapter<Iterator>

    public func makeIterator() -> Iterator {
        entries.makeIterator()
    }
}

/// Task-local witness tracking whether a synchronous Lexicon `init(from:)` pass decoded
/// every field losslessly from exact wire primitives with zero undeclared fields, zero
/// degraded optionals, and zero special-object sibling keys. When `pure` remains `true`
/// for a verified core `_LexiconObjectCodable` record, `ATProtocolValueContainer` can
/// accept the decoded record directly without constructing an intermediate `OrderedCBORMap`
/// or re-walking the JSON container.
public enum _PetrelPureDecodeScope {
    public final class Box: Sendable {
        private let pure = Atomic<Bool>(true)

        public var isPure: Bool {
            get { pure.load(ordering: .relaxed) }
            set { pure.store(newValue, ordering: .relaxed) }
        }
        @inlinable
        public init() {}
    }

    @TaskLocal public static var current: Box?

    @inlinable
    @inline(__always)
    public static var isTracking: Bool {
        current != nil
    }

    @inlinable
    @inline(__always)
    public static func markImpure() {
        current?.isPure = false
    }
}
