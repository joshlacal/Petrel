import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
@testable import Petrel
import PetrelOzone
import XCTest

/// The `PetrelOzone` product: the `tools.ozone` lexicons, generated as an overlay on Petrel
/// with `generator/manifests/petrel-ozone.json`.
final class OzoneOverlayTests: XCTestCase {
    #if DEBUG
        override class func setUp() {
            super.setUp()
            NetworkService.setNetworkTestProtocolClasses([FixtureStubURLProtocol.self])
        }

        override class func tearDown() {
            FixtureStubURLProtocol.reset()
            NetworkService.setNetworkTestProtocolClasses(nil)
            super.tearDown()
        }

        override func tearDown() {
            FixtureStubURLProtocol.reset()
            super.tearDown()
        }

        private func ozone() -> ATProtoClient.Tools.Ozone {
            ATProtoClient.Tools(networkService: NetworkService(baseURL: URL(string: "https://example.com")!)).ozone
        }

        /// `tools.ozone.set.upsertSet` is the one endpoint in the standard namespaces whose input
        /// schema is a `ref`. Its body used to go out wrapped as `{"data": {...}}` (audit v-1).
        func testUpsertSetSendsTheSetItselfAsTheBody() async throws {
            FixtureStubURLProtocol.install(
                status: 200,
                body: #"{"name":"blocked-domains","setSize":0,"createdAt":"2026-07-15T12:00:00.000Z","updatedAt":"2026-07-15T12:00:00.000Z"}"#
            )

            let (status, view) = try await ozone().set.upsertSet(
                input: .init(name: "blocked-domains", description: "Domains to block")
            )

            XCTAssertEqual(status, 200)
            let unwrappedView = try XCTUnwrap(view)
            XCTAssertEqual(unwrappedView.name, "blocked-domains")
            XCTAssertNil(unwrappedView.description)
            XCTAssertEqual(unwrappedView.setSize, 0)
            XCTAssertEqual(unwrappedView.createdAt.iso8601String, "2026-07-15T12:00:00.000Z")
            XCTAssertEqual(unwrappedView.updatedAt.iso8601String, "2026-07-15T12:00:00.000Z")
            XCTAssertTrue(unwrappedView.extraFields.isEmpty)
            let request = try XCTUnwrap(FixtureStubURLProtocol.lastRequest)
            XCTAssertEqual(request.url?.path, "/xrpc/tools.ozone.set.upsertSet")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = try XCTUnwrap(FixtureStubURLProtocol.lastBody)
            XCTAssertEqual(
                try JSONSerialization.jsonObject(with: body) as? NSDictionary,
                ["name": "blocked-domains", "description": "Domains to block"]
            )
        }

        func testAnOzoneErrorIsThrownTyped() async throws {
            FixtureStubURLProtocol.install(status: 400, body: #"{"error":"SetNotFound","message":"no such set"}"#)

            do {
                _ = try await ozone().set.deleteSet(input: .init(name: "missing"))
                XCTFail("a 400 response must throw")
            } catch let error as ATProtoError<ToolsOzoneSetDeleteSet.Error> {
                XCTAssertEqual(error.error, .setNotFound)
                XCTAssertEqual(error.message, "no such set")
            }
        }
    #endif

    func testRegisteringTheModuleTypesOzoneValuesInsideUntypedData() throws {
        PetrelOzoneLexicons.register()

        let json = Data(#"{"$type":"tools.ozone.set.defs#set","name":"blocked-domains","description":"Domains","future":true}"#.utf8)
        let expectedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? NSDictionary)
        let expectedSet = ToolsOzoneSetDefs.Set(
            name: "blocked-domains",
            description: "Domains",
            extraFields: ["future": .bool(true)]
        )

        var containersByBackend: [(String, ATProtocolUnknown)] = []
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            XCTAssertTrue(PetrelJSON.isUsingNewCodable)
            try containersByBackend.append(("petrelJSONNewCodable", PetrelJSON.decode(ATProtocolUnknown.self, from: json)))
            try containersByBackend.append(("directNewCodable", PetrelJSON.decodeNewCodable(ATProtocolUnknown.self, from: json)))
        }
        try containersByBackend.append((
            "foundationFallback",
            _PetrelSerializationBackendControl.withFoundationFallback {
                XCTAssertFalse(PetrelJSON.isUsingNewCodable)
                return try PetrelJSON.decode(ATProtocolUnknown.self, from: json)
            }
        ))
        try containersByBackend.append(("foundationJSONDecoder", JSONDecoder().decode(ATProtocolUnknown.self, from: json)))

        let reference = try XCTUnwrap(containersByBackend.first?.1)
        for (label, container) in containersByBackend {
            let set = try XCTUnwrap(container.decoded(ToolsOzoneSetDefs.Set.self), label)
            XCTAssertEqual(set, expectedSet, label)
            XCTAssertEqual(set.name, "blocked-domains", label)
            XCTAssertEqual(set.description, "Domains", label)
            XCTAssertEqual(set.extraFields, ["future": .bool(true)], label)
            XCTAssertEqual(container, reference, label)

            let encodedNewCodable = try PetrelJSON.encode(container)
            let encodedFoundation = try JSONEncoder().encode(container)
            for (encLabel, data) in [("petrelJSON", encodedNewCodable), ("foundation", encodedFoundation)] {
                let raw = try XCTUnwrap(String(data: data, encoding: .utf8), "\(label)/\(encLabel)")
                XCTAssertFalse(raw.contains("$petrelUnknownField"), "\(label)/\(encLabel)")
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary, "\(label)/\(encLabel)")
                XCTAssertEqual(object, expectedJSON, "\(label)/\(encLabel)")
            }
        }
    }

    func testOzoneUnknownKeysRoundTripAcrossBackendsWithoutSentinelLeak() throws {
        let json = Data(
            #"{"name":"blocked-domains","description":"Domains","zzExtra":{"nested":[1,2],"flag":true},"aaExtra":"x","nullExtra":null,"countExtra":42}"#.utf8
        )
        let expectedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? NSDictionary)
        let expectedExtraFields: [String: ATProtoData] = [
            "aaExtra": .string("x"),
            "zzExtra": .object([
                "nested": .array([.integer(1), .integer(2)]),
                "flag": .bool(true),
            ]),
            "nullExtra": .null,
            "countExtra": .integer(42),
        ]
        let expected = ToolsOzoneSetDefs.Set(
            name: "blocked-domains",
            description: "Domains",
            extraFields: expectedExtraFields
        )

        var decodedByBackend: [(String, ToolsOzoneSetDefs.Set)] = []
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            XCTAssertTrue(PetrelJSON.isUsingNewCodable)
            try decodedByBackend.append(("petrelJSONNewCodable", PetrelJSON.decode(ToolsOzoneSetDefs.Set.self, from: json)))
            try decodedByBackend.append(("directNewCodable", PetrelJSON.decodeNewCodable(ToolsOzoneSetDefs.Set.self, from: json)))
        }
        try decodedByBackend.append((
            "foundationFallback",
            _PetrelSerializationBackendControl.withFoundationFallback {
                XCTAssertFalse(PetrelJSON.isUsingNewCodable)
                return try PetrelJSON.decode(ToolsOzoneSetDefs.Set.self, from: json)
            }
        ))
        try decodedByBackend.append(("foundationJSONDecoder", JSONDecoder().decode(ToolsOzoneSetDefs.Set.self, from: json)))

        let reference = try XCTUnwrap(decodedByBackend.first?.1)
        for (decodeLabel, value) in decodedByBackend {
            XCTAssertEqual(value, expected, decodeLabel)
            XCTAssertEqual(value, reference, decodeLabel)
            XCTAssertEqual(value.name, "blocked-domains", decodeLabel)
            XCTAssertEqual(value.description, "Domains", decodeLabel)
            XCTAssertEqual(value.extraFields, expectedExtraFields, decodeLabel)
            XCTAssertNil(value.extraFields["$petrelUnknownField"], decodeLabel)

            var encodedByBackend: [(String, Data)] = try [
                ("petrelJSON", PetrelJSON.encode(value)),
                ("foundationFallback", _PetrelSerializationBackendControl.withFoundationFallback {
                    try PetrelJSON.encode(value)
                }),
                ("foundationJSONEncoder", JSONEncoder().encode(value)),
            ]
            if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                try encodedByBackend.append(("directNewCodable", PetrelJSON.encodeNewCodable(value)))
            }

            for (encodeLabel, encoded) in encodedByBackend {
                let tag = "\(decodeLabel) -> \(encodeLabel)"
                let rawUTF8 = try XCTUnwrap(String(data: encoded, encoding: .utf8), tag)
                XCTAssertFalse(rawUTF8.contains("$petrelUnknownField"), tag)

                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? NSDictionary, tag)
                XCTAssertEqual(object, expectedJSON, tag)
                XCTAssertNil(object["$petrelUnknownField"], tag)

                let redecodedNC = try PetrelJSON.decode(ToolsOzoneSetDefs.Set.self, from: encoded)
                let redecodedFoundation = try JSONDecoder().decode(ToolsOzoneSetDefs.Set.self, from: encoded)
                XCTAssertEqual(redecodedNC, expected, "\(tag) -> redecodeNC")
                XCTAssertEqual(redecodedFoundation, expected, "\(tag) -> redecodeFoundation")
                XCTAssertEqual(redecodedNC, redecodedFoundation, "\(tag) -> redecodeParity")
            }
        }
    }

    func testOzoneOverlayTypeNSIDAndStaticQueryParameters() throws {
        XCTAssertEqual(ToolsOzoneModerationDefs.typeNSID.nsidString(), ToolsOzoneModerationDefs.typeIdentifier)
        XCTAssertEqual(ToolsOzoneModerationDefs.typeNSID.authority, "tools.ozone.moderation")
        XCTAssertEqual(ToolsOzoneModerationDefs.typeNSID.name, "defs")
        XCTAssertEqual(ToolsOzoneReportQueryReports.typeNSID, try NSID(nsidString: "tools.ozone.report.queryReports"))
        XCTAssertEqual(ToolsOzoneReportGetLatestReport.typeNSID, try NSID(nsidString: "tools.ozone.report.getLatestReport"))

        let date = try XCTUnwrap(ATProtocolDate(iso8601String: "2026-10-01T12:34:56.789Z"))
        let did = try DID(didString: "did:plc:asdf123")
        let params = ToolsOzoneReportQueryReports.Parameters(
            queueId: 7,
            reportTypes: ["com.atproto.moderation.defs#reasonSpam"],
            status: "open",
            subject: try URI(validating: "at://did:plc:asdf123/app.bsky.feed.post/3jzfcijpj2z2a"),
            did: did,
            subjectType: "record",
            collections: [AppBskyFeedPost.typeNSID, AppBskyFeedLike.typeNSID],
            reportedAfter: date,
            reportedBefore: nil,
            isMuted: true,
            assignedTo: did,
            sortField: .value_updatedAt,
            sortDirection: .unknown("custom"),
            limit: 25,
            cursor: nil
        )
        XCTAssertEqual(params.asQueryItems(), params._mirrorAsQueryItems())
        XCTAssertEqual(params.asQueryItems(), [
            URLQueryItem(name: "queueId", value: "7"),
            URLQueryItem(name: "reportTypes", value: "com.atproto.moderation.defs#reasonSpam"),
            URLQueryItem(name: "status", value: "open"),
            URLQueryItem(name: "subject", value: "at://did:plc:asdf123/app.bsky.feed.post/3jzfcijpj2z2a"),
            URLQueryItem(name: "did", value: "did:plc:asdf123"),
            URLQueryItem(name: "subjectType", value: "record"),
            URLQueryItem(name: "collections", value: "app.bsky.feed.post"),
            URLQueryItem(name: "collections", value: "app.bsky.feed.like"),
            URLQueryItem(name: "reportedAfter", value: "2026-10-01T12:34:56.789Z"),
            URLQueryItem(name: "isMuted", value: "true"),
            URLQueryItem(name: "assignedTo", value: "did:plc:asdf123"),
            URLQueryItem(name: "sortField", value: "updatedAt"),
            URLQueryItem(name: "sortDirection", value: "custom"),
            URLQueryItem(name: "limit", value: "25"),
        ])

        let emptyParams = ToolsOzoneReportGetLatestReport.Parameters()
        XCTAssertEqual(emptyParams.asQueryItems(), [])
        XCTAssertEqual(emptyParams.asQueryItems(), emptyParams._mirrorAsQueryItems())
    }
}
