import Foundation
@testable import PetrelGenModel
@testable import PetrelGenSwift
import Testing

/// Regression tests covering the core Swift lexicon code generation invariants:
/// closed string enums, direct canonical DAG-CBOR, Codable decoding, optional local refs,
/// endpoint errors, warning-free output, manifest defaults, and stale-file pruning.
struct SwiftCodegenRegressionTests {
    private func parseLexicon(_ jsonText: String) throws -> JSONObject {
        try #require(JSONValue.parse(Array(jsonText.utf8)).objectValue)
    }

    private func generateSwift(
        _ lexiconJSON: String,
        extraLexicons: [String] = [],
        hotDagCborDefs: Set<String> = [],
        cborReachableDefs: Set<String>? = nil,
        hotJsonSpecDefs: Set<String> = [],
        configure: (inout LexiconFileGenerator.Options) -> Void = { _ in }
    ) throws -> String {
        let primary = try parseLexicon(lexiconJSON)
        let extras = try extraLexicons.map { try parseLexicon($0) }
        let all = [primary] + extras

        let cycles = CycleDetector()
        for doc in all {
            let id = try #require(doc.string("id"))
            let defs = doc.object("defs") ?? JSONObject()
            for (name, schema) in defs.entries {
                try cycles.addType(id, name, schema)
            }
            let main = defs.object("main") ?? JSONObject()
            if let kind = main.type, kind == "query" || kind == "procedure",
               let schema = main.object("output")?.object("schema"), schema.type == "object" {
                cycles.addOutputType(id, schema)
            }
        }
        cycles.detectCycles()

        let resolvedCborReachable = cborReachableDefs ?? computeCborReachableDefs(all, seeds: Array(hotDagCborDefs))
        var options = LexiconFileGenerator.Options()
        configure(&options)

        let generator = LexiconFileGenerator(
            lexicon: primary,
            templates: SwiftTemplates(),
            cycles: cycles,
            hotDagCborDefs: hotDagCborDefs,
            cborReachableDefs: resolvedCborReachable,
            hotJsonSpecDefs: hotJsonSpecDefs,
            options: options
        )
        let body = try generator.convert()
        let fullSource = SwiftSource.withHeader(body)
        try SwiftSource.parse(fullSource, path: "\(primary.string("id") ?? "test").swift")
        return fullSource
    }

    // MARK: - 1. Closed String Enums & Known Values

    @Test func closedStringEnumEmitsSanitizedCasesAndCodable() throws {
        let lexicon = """
        {
          "lexicon": 1,
          "id": "com.example.auth.createToken",
          "defs": {
            "main": {
              "type": "procedure",
              "input": {
                "encoding": "application/json",
                "schema": {
                  "type": "object",
                  "required": ["mode"],
                  "properties": {
                    "mode": {
                      "type": "string",
                      "enum": ["app-password", "oauth", "service-jwt"]
                    }
                  }
                }
              }
            }
          }
        }
        """
        let swift = try generateSwift(lexicon)
        #expect(swift.contains("case value_app_u2d_password"))
        #expect(swift.contains("case value_oauth"))
        #expect(swift.contains("case value_service_u2d_jwt"))
        #expect(swift.contains("case .value_app_u2d_password: return \"app-password\""))
        #expect(swift.contains("public var rawValue: String"))
        #expect(swift.contains("case unknown(String)"))
    }

    @Test func knownValuesStructEmitsStaticConstantsAndRawValueInit() throws {
        let lexicon = """
        {
          "lexicon": 1,
          "id": "com.example.feed.defs",
          "defs": {
            "reasonType": {
              "type": "string",
              "knownValues": ["spam", "violation"]
            }
          }
        }
        """
        let swift = try generateSwift(lexicon)
        #expect(swift.contains("public static let spam ="))
        #expect(swift.contains("public static let violation ="))
        #expect(swift.contains("public init(rawValue: String)"))
    }

    // MARK: - 2. Direct Canonical DAG-CBOR Generation

    @Test func hotRecordEmitsDirectDagCborWhileColdQueryOmitsIt() throws {
        let recordLexicon = """
        {
          "lexicon": 1,
          "id": "app.bsky.feed.post",
          "defs": {
            "main": {
              "type": "record",
              "key": "tid",
              "record": {
                "type": "object",
                "required": ["text", "createdAt"],
                "properties": {
                  "text": { "type": "string", "maxLength": 3000 },
                  "createdAt": { "type": "string", "format": "datetime" }
                }
              }
            }
          }
        }
        """
        let hotRecordSwift = try generateSwift(
            recordLexicon,
            hotDagCborDefs: ["app.bsky.feed.post"],
            cborReachableDefs: ["app.bsky.feed.post"]
        )
        #expect(hotRecordSwift.contains("public func toCBORValue()"))
        #expect(hotRecordSwift.contains("DAGCBOR"))

        let queryLexicon = """
        {
          "lexicon": 1,
          "id": "com.example.http.getStatus",
          "defs": {
            "main": {
              "type": "query",
              "output": {
                "encoding": "application/json",
                "schema": {
                  "type": "object",
                  "required": ["ok"],
                  "properties": {
                    "ok": { "type": "boolean" }
                  }
                }
              }
            }
          }
        }
        """
        let coldQuerySwift = try generateSwift(
            queryLexicon,
            hotDagCborDefs: [],
            cborReachableDefs: []
        )
        #expect(!coldQuerySwift.contains("decodeDAGCBOR"))
        #expect(coldQuerySwift.contains("public struct Output:"))
    }

    // MARK: - 3. Codable Decoding, Inlinable Policy, Strict Refs, Required Nullable

    @Test func concreteNewCodableDecodeAndInlinablePolicy() throws {
        let lexicon = """
        {
          "lexicon": 1,
          "id": "com.example.model.item",
          "defs": {
            "main": {
              "type": "object",
              "required": ["id", "note"],
              "nullable": ["note"],
              "properties": {
                "id": { "type": "string" },
                "note": { "type": "string" },
                "optionalTag": { "type": "string" }
              }
            }
          }
        }
        """
        let nonInlinable = try generateSwift(lexicon) { options in
            options.inlinableNewCodable = false
            options.concreteNewCodableDecode = true
        }
        #expect(nonInlinable.contains("JSONParserDecoder"))
        #expect(!nonInlinable.contains("@inlinable\n    public init(from"))
        // Required nullable property is represented as Optional in Swift.
        #expect(nonInlinable.contains("public let note: String?"))
        #expect(nonInlinable.contains("public let id: String"))

        let inlinable = try generateSwift(lexicon) { options in
            options.inlinableNewCodable = true
            options.concreteNewCodableDecode = true
        }
        #expect(inlinable.contains("@inlinable"))
    }

    @Test func strictRefEmitsAllowedKeysContract() throws {
        let lexicon = """
        {
          "lexicon": 1,
          "id": "com.example.strict.envelope",
          "defs": {
            "payload": {
              "type": "object",
              "required": ["seq", "digest"],
              "properties": {
                "seq": { "type": "integer" },
                "digest": { "type": "string" }
              }
            },
            "main": {
              "type": "object",
              "required": ["signed"],
              "properties": {
                "signed": {
                  "type": "ref",
                  "ref": "#payload",
                  "x-security-strict-decode": true
                }
              }
            }
          }
        }
        """
        let swift = try generateSwift(lexicon)
        #expect(swift.contains("\"digest\", \"seq\""))
        #expect(swift.contains("com.example.strict.envelope#payload"))
    }

    // MARK: - 4. Optional Local Ref in Output Schema

    @Test func optionalLocalRefInOutputSchemaCompilesCleanly() throws {
        let lexicon = """
        {
          "lexicon": 1,
          "id": "com.example.chat.getReceipt",
          "defs": {
            "receipt": {
              "type": "object",
              "required": ["epoch"],
              "properties": {
                "epoch": { "type": "integer" }
              }
            },
            "main": {
              "type": "query",
              "output": {
                "encoding": "application/json",
                "schema": {
                  "type": "object",
                  "properties": {
                    "latest": {
                      "type": "ref",
                      "ref": "#receipt"
                    }
                  }
                }
              }
            }
          }
        }
        """
        let swift = try generateSwift(lexicon)
        #expect(swift.contains("public struct Receipt:"))
        #expect(swift.contains("public let latest: Receipt?"))
    }

    // MARK: - 5. Endpoint Errors

    @Test func endpointErrorsGenerateTypedErrorEnum() throws {
        let lexicon = """
        {
          "lexicon": 1,
          "id": "com.example.repo.deleteItem",
          "defs": {
            "main": {
              "type": "procedure",
              "input": {
                "encoding": "application/json",
                "schema": {
                  "type": "object",
                  "required": ["id"],
                  "properties": {
                    "id": { "type": "string" }
                  }
                }
              },
              "errors": [
                { "name": "ItemNotFound", "description": "The item does not exist." },
                { "name": "Unauthorized" }
              ]
            }
          }
        }
        """
        let swift = try generateSwift(lexicon) { options in
            options.emitXRPCErrorParsing = true
        }
        #expect(swift.contains("public enum Error:"))
        #expect(swift.contains("case itemNotFound"))
        #expect(swift.contains("case unauthorized"))
    }

    // MARK: - 6. Manifest Defaults & ProjectionWriter Stale-File Pruning

    @Test func projectionWriterPrunesOnlyStaleGeneratedFilesAndEmptyDirs() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("petrel-projection-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let staleDir = tempRoot.appendingPathComponent("Lexicons/Old", isDirectory: true)
        try fm.createDirectory(at: staleDir, withIntermediateDirectories: true)
        let staleGenerated = staleDir.appendingPathComponent("Stale.swift")
        try Data((SwiftSource.header + "public struct Stale {}\n").utf8).write(to: staleGenerated)

        let handWritten = tempRoot.appendingPathComponent("HandWritten.swift")
        try Data("// Hand-written file\npublic struct Keep {}\n".utf8).write(to: handWritten)

        let result = try ProjectionWriter.write(
            files: [("Lexicons/New/Fresh.swift", SwiftSource.withHeader("public struct Fresh {}\n"))],
            to: tempRoot.path
        )

        #expect(result.written == 1)
        #expect(result.pruned == 1)
        #expect(!fm.fileExists(atPath: staleGenerated.path))
        #expect(!fm.fileExists(atPath: staleDir.path))
        #expect(fm.fileExists(atPath: handWritten.path))
        #expect(fm.fileExists(atPath: tempRoot.appendingPathComponent("Lexicons/New/Fresh.swift").path))
    }

    @Test func manifestProvidesDefaultSwiftOutputDirectory() throws {
        let manifestJSON = try JSONValue.parse(Array("""
        {
          "package": { "kind": "core", "name": "Petrel" },
          "lexicons": { "emit": ["generator/lexicons"] },
          "swift": {
            "output": "Sources/Petrel/Generated",
            "inlinable_new_codable": "none",
            "lexicon_documents": {
              "output": "Sources/PetrelLexicon/Generated",
              "type": "BundledLexiconDocuments"
            }
          }
        }
        """.utf8))
        let manifest = try Manifest(json: manifestJSON)
        let set = LexiconSet(manifest: manifest, coreNamespaceRoots: [], directories: [], emit: [], reference: [])
        let generator = SwiftGenerator(lexicons: set)
        #expect(generator.swiftOutputDirectory == "Sources/Petrel/Generated")
        let maybeDocs = try generator.lexiconDocumentsFile()
        let docs = try #require(maybeDocs)
        #expect(docs.directory == "Sources/PetrelLexicon/Generated")
        #expect(docs.path == "BundledLexiconDocuments.swift")
    }
}
