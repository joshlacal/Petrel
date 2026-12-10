import Foundation
import SIMDSerialization
import Petrel

// MARK: - Fixture Loading & Controlled Shape Mutators

enum BenchFixtures {
    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SerializationBench
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // SwiftSerialization
            .deletingLastPathComponent() // Benchmarks
            .deletingLastPathComponent() // Petrel repo root
    }

    static func fixture(_ name: String) -> Data {
        guard let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"),
              let data = try? Data(contentsOf: url)
        else {
            fatalError("Missing benchmark fixture \(name).json in Bundle.module")
        }
        return data
    }

    static func realRepoVector(_ filename: String) -> Data? {
        let url = repoRoot
            .appendingPathComponent("Tests/PetrelRepoTests/Vectors/real-repo")
            .appendingPathComponent(filename)
        return try? Data(contentsOf: url)
    }

    // MARK: - Deterministic JSON Shape Mutators (via ordered JSONPrimitive)

    /// Re-encodes `data` cleanly with every object's `"$type"` key moved to index 0.
    static func withTypeFirst(_ data: Data) throws -> Data {
        let root = try NewJSONDecoder().decode(JSONPrimitive.self, fromData: data)
        func transform(_ node: JSONPrimitive) -> JSONPrimitive {
            switch node {
            case let .dictionary(pairs):
                var typePairs: [(key: String, value: JSONPrimitive)] = []
                var rest: [(key: String, value: JSONPrimitive)] = []
                rest.reserveCapacity(pairs.count)
                for (k, v) in pairs {
                    let tv = transform(v)
                    if k == "$type" {
                        typePairs.append((k, tv))
                    } else {
                        rest.append((k, tv))
                    }
                }
                return .dictionary(typePairs + rest)
            case let .array(items):
                return .array(items.map(transform))
            default:
                return node
            }
        }
        return try NewJSONEncoder().encodeToData(transform(root))
    }

    /// Re-encodes `data` cleanly with every object's `"$type"` key moved to the last key.
    static func withTypeLast(_ data: Data) throws -> Data {
        let root = try NewJSONDecoder().decode(JSONPrimitive.self, fromData: data)
        func transform(_ node: JSONPrimitive) -> JSONPrimitive {
            switch node {
            case let .dictionary(pairs):
                var typePairs: [(key: String, value: JSONPrimitive)] = []
                var rest: [(key: String, value: JSONPrimitive)] = []
                rest.reserveCapacity(pairs.count)
                for (k, v) in pairs {
                    let tv = transform(v)
                    if k == "$type" {
                        typePairs.append((k, tv))
                    } else {
                        rest.append((k, tv))
                    }
                }
                return .dictionary(rest + typePairs)
            case let .array(items):
                return .array(items.map(transform))
            default:
                return node
            }
        }
        return try NewJSONEncoder().encodeToData(transform(root))
    }

    /// Deterministically reverses key order in every JSON object (adversarial wire key order).
    static func withReorderedKeys(_ data: Data) throws -> Data {
        let root = try NewJSONDecoder().decode(JSONPrimitive.self, fromData: data)
        func transform(_ node: JSONPrimitive) -> JSONPrimitive {
            switch node {
            case let .dictionary(pairs):
                let reversed = pairs.reversed().map { (key: $0.key, value: transform($0.value)) }
                return .dictionary(reversed)
            case let .array(items):
                return .array(items.map(transform))
            default:
                return node
            }
        }
        return try NewJSONEncoder().encodeToData(transform(root))
    }

    /// Returns true if `pairs` is an ATProto record payload (inside a `"record"` or `"value"` slot
    /// whose `"$type"` is a record NSID without `#fragment`).
    private static func isRecordObject(_ pairs: [(key: String, value: JSONPrimitive)], parentKey: String?) -> Bool {
        guard parentKey == "record" || parentKey == "value" else { return false }
        for (k, v) in pairs where k == "$type" {
            if case let .string(typeID) = v, !typeID.contains("#") {
                return true
            }
        }
        return false
    }

    /// Injects `extraKey: "probe"` into every ATProto record object (`ATProtocolUnknown` slots).
    /// Exercises `ATProtocolUnknown+NewCodable.swift` impure-scope rewind & `ATProtoData` fallback.
    static func withExtraFieldOnEveryRecord(
        _ data: Data,
        extraKey: String = "_benchExtra"
    ) throws -> (data: Data, injectedCount: Int) {
        let root = try NewJSONDecoder().decode(JSONPrimitive.self, fromData: data)
        var injected = 0
        func transform(_ node: JSONPrimitive, parentKey: String?) -> JSONPrimitive {
            switch node {
            case let .dictionary(pairs):
                var out = pairs.map { (key: $0.key, value: transform($0.value, parentKey: $0.key)) }
                if isRecordObject(pairs, parentKey: parentKey) {
                    out.append((key: extraKey, value: .string("probe")))
                    injected += 1
                }
                return .dictionary(out)
            case let .array(items):
                return .array(items.map { transform($0, parentKey: nil) })
            default:
                return node
            }
        }
        let encoded = try NewJSONEncoder().encodeToData(transform(root, parentKey: nil))
        return (encoded, injected)
    }

    /// Rewrites every record `"$type"` to an unregistered NSID (`"com.example.bench.unknownRecord"`).
    /// Exercises unknown `$type` record handling (`ATProtoData` fallback storage).
    static func withUnknownRecordTypes(
        _ data: Data,
        unknownType: String = "com.example.bench.unknownRecord"
    ) throws -> (data: Data, rewrittenCount: Int) {
        let root = try NewJSONDecoder().decode(JSONPrimitive.self, fromData: data)
        var rewritten = 0
        func transform(_ node: JSONPrimitive, parentKey: String?) -> JSONPrimitive {
            switch node {
            case let .dictionary(pairs):
                let isRec = isRecordObject(pairs, parentKey: parentKey)
                if isRec { rewritten += 1 }
                let out = pairs.map { (k, v) -> (key: String, value: JSONPrimitive) in
                    if isRec && k == "$type" {
                        return (k, .string(unknownType))
                    }
                    return (k, transform(v, parentKey: k))
                }
                return .dictionary(out)
            case let .array(items):
                return .array(items.map { transform($0, parentKey: nil) })
            default:
                return node
            }
        }
        let encoded = try NewJSONEncoder().encodeToData(transform(root, parentKey: nil))
        return (encoded, rewritten)
    }
}
