@testable import PetrelGenModel
@testable import PetrelGenSwift
import Testing

/// Expected text is what the Python generator's `generate_swift_overlay_namespaces` and
/// `generate_overlay_registration` return for the same input.
struct OverlayEmitterTests {
    @Test func namespacesExtendTheCoreTree() {
        var emit = NamespaceTree()
        emit.insert(["blue"])
        emit.insert(["com", "example", "chat", "x"])
        emit.insert(["place", "stream"])
        var reference = NamespaceTree()
        reference.insert(["com", "atproto"])
        let text = OverlayEmitter.namespaces(emit: emit, reference: reference, coreNamespaceRoots: ["blue"])
        #expect(text == "public extension ATProtoClient.Com {\n    var example: Example { Example(networkService: networkService) }\n\n    struct Example: Sendable {\n        public let networkService: NetworkService\n        public init(networkService: NetworkService) {\n            self.networkService = networkService\n        }\n\n        public var chat: Chat { Chat(networkService: networkService) }\n\n        public struct Chat: Sendable {\n            public let networkService: NetworkService\n            public init(networkService: NetworkService) {\n                self.networkService = networkService\n            }\n\n            public var x: X { X(networkService: networkService) }\n\n            public struct X: Sendable {\n                public let networkService: NetworkService\n                public init(networkService: NetworkService) {\n                    self.networkService = networkService\n                }\n\n            }\n\n        }\n\n    }\n\n}\n\npublic extension ATProtoClient {\n    var place: Place { Place(networkService: networkService) }\n\n    struct Place: Sendable {\n        public let networkService: NetworkService\n        public init(networkService: NetworkService) {\n            self.networkService = networkService\n        }\n\n        public var stream: Stream { Stream(networkService: networkService) }\n\n        public struct Stream: Sendable {\n            public let networkService: NetworkService\n            public init(networkService: NetworkService) {\n                self.networkService = networkService\n            }\n\n        }\n\n    }\n\n}\n\n")
    }

    @Test func registrationListsEveryType() {
        let text = OverlayEmitter.renderRegistration(packageName: "PetrelX", registry: [
            (typeKey: "com.example.chat.x#a", swiftType: "ComExampleChatX.A"),
            (typeKey: "com.example.chat.x", swiftType: "ComExampleChatX"),
        ])
        #expect(text == "import Foundation\nimport Petrel\n\n/// Registers all PetrelX lexicon types with Petrel's ATProtocolUnknown\n/// decoder registry so they decode eagerly into typed boxes when embedded in core responses.\n/// Call once at app startup, before decoding any responses containing these types.\npublic enum PetrelXLexicons {\n    @_optimize(size)\n    public static func register() {\n        ATProtocolUnknown.registerDecoder(forType: \"com.example.chat.x#a\", as: ComExampleChatX.A.self)\n        ATProtocolUnknown.registerDecoder(forType: \"com.example.chat.x\", as: ComExampleChatX.self)\n    }\n}\n")
    }
}
