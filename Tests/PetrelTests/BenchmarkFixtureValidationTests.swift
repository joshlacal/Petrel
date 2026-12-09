import Crypto
import Foundation
import Petrel
import PetrelCore
import Testing

@Suite("Benchmark Fixture Manifest & Strict CID Validation")
struct BenchmarkFixtureValidationTests {
    private struct FixtureManifest: Decodable {
        struct Entry: Decodable {
            let path: String
            let role: String
            let bytes: Int
            let sha256: String
            let cidCount: Int?
            let validBinaryCIDs: Bool?
            let notes: String
        }

        let schemaVersion: Int
        let generator: String
        let fixtures: [Entry]
    }

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PetrelTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func collectCIDStrings(from json: Any) -> [String] {
        var out: [String] = []
        func walk(_ node: Any) {
            if let dict = node as? [String: Any] {
                for (key, value) in dict {
                    if (key == "cid" || key == "$link"), let str = value as? String {
                        out.append(str)
                    } else {
                        walk(value)
                    }
                }
            } else if let array = node as? [Any] {
                for item in array {
                    walk(item)
                }
            }
        }
        walk(json)
        return out
    }

    private func loadManifest() throws -> FixtureManifest {
        let url = Self.repoRoot.appendingPathComponent(
            "Benchmarks/SwiftSerialization/Sources/SerializationBench/Fixtures/MANIFEST.json"
        )
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(FixtureManifest.self, from: data)
    }

    @Test("MANIFEST.json byte sizes and SHA-256 hashes match every fixture on disk")
    func manifestDigestsMatchOnDisk() throws {
        let manifest = try loadManifest()
        #expect(manifest.schemaVersion == 1)
        #expect(manifest.fixtures.count == 8)

        for entry in manifest.fixtures {
            let fileURL = Self.repoRoot.appendingPathComponent(entry.path)
            let data = try Data(contentsOf: fileURL)
            #expect(data.count == entry.bytes, "Byte count mismatch for \(entry.path)")
            #expect(Self.sha256Hex(data) == entry.sha256, "SHA-256 mismatch for \(entry.path)")
        }
    }

    @Test("Every CID in canonical and real fixtures passes Petrel strict binary CID.parse")
    func canonicalAndRealFixturesHaveValidBinaryCIDs() throws {
        let manifest = try loadManifest()

        for entry in manifest.fixtures where entry.path.hasSuffix(".json") {
            let fileURL = Self.repoRoot.appendingPathComponent(entry.path)
            let data = try Data(contentsOf: fileURL)
            let obj = try JSONSerialization.jsonObject(with: data)
            let cids = Self.collectCIDStrings(from: obj)

            if let expectedCount = entry.cidCount {
                #expect(cids.count == expectedCount, "CID count mismatch in \(entry.path)")
            }

            if entry.validBinaryCIDs == true {
                for rawCID in cids {
                    let parsed = try CID.parse(rawCID)
                    #expect(parsed.isBlessed, "Non-blessed CID \(rawCID) in \(entry.path)")
                }
            } else if entry.role == "placeholder-only" {
                var rejected = 0
                for rawCID in cids {
                    if (try? CID.parse(rawCID)) == nil {
                        rejected += 1
                    }
                }
                #expect(rejected == 99, "Expected all 99 placeholder CIDs in \(entry.path) to fail strict CID.parse")
            }
        }
    }

    @Test("Canonical timeline-valid-50 pretty and minified fixtures decode identically under NewCodable and Foundation")
    func canonicalValid50RoundTripParity() throws {
        let prettyURL = Self.repoRoot.appendingPathComponent(
            "Benchmarks/SwiftSerialization/Sources/SerializationBench/Fixtures/timeline-valid-50.json"
        )
        let minURL = Self.repoRoot.appendingPathComponent(
            "Benchmarks/SwiftSerialization/Sources/SerializationBench/Fixtures/timeline-valid-50.min.json"
        )
        let prettyData = try Data(contentsOf: prettyURL)
        let minData = try Data(contentsOf: minURL)

        let prettyNC = try PetrelJSON.decode(AppBskyFeedGetTimeline.Output.self, from: prettyData)
        let minNC = try PetrelJSON.decode(AppBskyFeedGetTimeline.Output.self, from: minData)
        let prettyFD = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(AppBskyFeedGetTimeline.Output.self, from: prettyData)
        }
        let minFD = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(AppBskyFeedGetTimeline.Output.self, from: minData)
        }

        #expect(prettyNC.feed.count == 50)
        #expect(prettyNC.cursor == minNC.cursor)
        #expect(prettyNC.cursor == prettyFD.cursor)
        #expect(prettyNC.feed == minNC.feed)
        #expect(prettyNC.feed == prettyFD.feed)
        #expect(minNC.feed == minFD.feed)

        // Verify canonical DAG-CBOR round-trip equivalence across NewCodable and Foundation decodes.
        let cborPrettyNC = try DAGCBOR.encodeValue(prettyNC.toCBORValue())
        let cborMinNC = try DAGCBOR.encodeValue(minNC.toCBORValue())
        let cborPrettyFD = try DAGCBOR.encodeValue(prettyFD.toCBORValue())
        #expect(cborPrettyNC == cborMinNC)
        #expect(cborPrettyNC == cborPrettyFD)
    }

    @Test("Legacy synthetic fixture remains untouched and identical to Kotlin resource copy")
    func legacyPlaceholderFixtureUntouched() throws {
        let swiftCopy = try Data(contentsOf: Self.repoRoot.appendingPathComponent(
            "Benchmarks/SwiftSerialization/Sources/SerializationBench/Fixtures/timeline-synthetic-50.json"
        ))
        let kotlinCopy = try Data(contentsOf: Self.repoRoot.appendingPathComponent(
            "kotlin/src/benchmark/resources/sample_timeline_50_posts.json"
        ))
        #expect(swiftCopy == kotlinCopy)
    }
}
