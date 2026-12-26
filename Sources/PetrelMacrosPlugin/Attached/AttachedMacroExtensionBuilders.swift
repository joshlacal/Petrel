import SwiftSyntax
import SwiftSyntaxBuilder

// Extension declarations shared by the attached macros. Each emitted fast-path hook is
// a single call into an outlined `PetrelJSON` / `PetrelDAGCBOR` helper.

/// `extension T: P, ... { ... }` with the JSON and DAG-CBOR fast-path hooks, for
/// `@ATProtoRecord`, `@ATProtoObject`, and `@ATProtoUnion`.
func buildFastCodableExtension(
    of type: some TypeSyntaxProtocol,
    inheritanceClause: String,
    access: String
) -> ExtensionDeclSyntax? {
    let ext: DeclSyntax = """
    extension \(type.trimmed)\(raw: inheritanceClause) {
        @_optimize(size)
        \(raw: access)static func _petrelFastDecodeJSON(from data: _PetrelMacroData) throws -> Self? {
            if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                return try PetrelJSON._fastDecodeHook(Self.self, from: data)
            }
            return nil
        }

        @_optimize(size)
        \(raw: access)func _petrelFastEncodeJSON() throws -> _PetrelMacroData? {
            if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                return try PetrelJSON._fastEncodeHook(self)
            }
            return nil
        }

        @_optimize(size)
        \(raw: access)static func _petrelFastDecodeDAGCBOR(from bytes: RawSpan) throws -> Self? {
            if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                return try PetrelDAGCBOR._fastDecodeHook(Self.self, from: bytes)
            }
            return nil
        }

        @_optimize(size)
        \(raw: access)func _petrelFastEncodeDAGCBOR() throws -> _PetrelMacroData? {
            if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                return try PetrelDAGCBOR._fastEncodeHook(self)
            }
            return nil
        }
    }
    """
    return ext.as(ExtensionDeclSyntax.self)
}

/// `extension T: P { ... }` with only the JSON fast-path hooks, for `@PetrelFastJSON`
/// and `@PetrelWireCodable`.
func buildFastJSONExtension(
    of type: some TypeSyntaxProtocol,
    conformance: String,
    access: String,
    decodableOnly: Bool
) -> ExtensionDeclSyntax? {
    if decodableOnly {
        let ext: DeclSyntax = """
        extension \(type.trimmed)\(raw: conformance) {
            @_optimize(size)
            \(raw: access)static func _petrelFastDecodeJSON(from data: _PetrelMacroData) throws -> Self? {
                if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                    return try PetrelJSON._fastDecodeHook(Self.self, from: data)
                }
                return nil
            }
        }
        """
        return ext.as(ExtensionDeclSyntax.self)
    }
    let ext: DeclSyntax = """
    extension \(type.trimmed)\(raw: conformance) {
        @_optimize(size)
        \(raw: access)static func _petrelFastDecodeJSON(from data: _PetrelMacroData) throws -> Self? {
            if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                return try PetrelJSON._fastDecodeHook(Self.self, from: data)
            }
            return nil
        }

        @_optimize(size)
        \(raw: access)func _petrelFastEncodeJSON() throws -> _PetrelMacroData? {
            if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                return try PetrelJSON._fastEncodeHook(self)
            }
            return nil
        }
    }
    """
    return ext.as(ExtensionDeclSyntax.self)
}

/// An empty OS 26-gated conformance: `@available(...) extension T: P {}`.
func buildAvailabilityGatedConformance(
    of type: some TypeSyntaxProtocol,
    to protocolName: String
) -> ExtensionDeclSyntax? {
    let ext: DeclSyntax = """
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    extension \(type.trimmed): \(raw: protocolName) {}
    """
    return ext.as(ExtensionDeclSyntax.self)
}
