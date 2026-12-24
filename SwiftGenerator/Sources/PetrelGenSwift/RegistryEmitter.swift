import PetrelGenModel

/// Port of `generate_ATProtocolUnknownRegistry` and `ATProtocolUnknownRegistry.jinja`: the
/// core `$type` dispatch table at `Core/Types/ATProtocolUnknownRegistry.swift`.
public enum RegistryEmitter {
    /// `HOT_CORE_UNKNOWN_TYPES`: record types decoded through a dedicated fast path.
    public static let hotCoreUnknownTypes = [
        "app.bsky.feed.post",
        "app.bsky.feed.threadgate",
        "app.bsky.actor.status",
        "app.bsky.actor.profile",
        "app.bsky.feed.like",
        "app.bsky.feed.repost",
        "app.bsky.feed.generator",
        "app.bsky.graph.list",
        "app.bsky.graph.starterpack",
    ]

    struct Case {
        let idCase: String
        let typeName: String
        let swiftType: String
    }

    struct Group {
        let index: Int
        let prefix: String
        let cases: [Case]
    }

    static func dispatchPrefix(_ typeKey: String) -> String {
        let head = typeKey.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
        return head.split(separator: ".", omittingEmptySubsequences: false).prefix(3).joined(separator: ".")
    }

    public static func render(
        registry: [(typeKey: String, swiftType: String)],
        inlinable: Bool,
        concrete: Bool,
        cborReachableDefs: Set<String>? = nil
    ) -> String {
        let all = registry.enumerated().map { Case(idCase: "t\($0.offset)", typeName: $0.element.typeKey, swiftType: $0.element.swiftType) }
        let groups = PackedDispatch.grouped(all.map { (dispatchPrefix($0.typeName), $0) })
            .enumerated()
            .map { Group(index: $0.offset, prefix: $0.element.0, cases: $0.element.1) }
        let activeCborGroups: [Group]
        let cborFiltered: Bool
        if let cborReachableDefs {
            let cborAll = all.filter { cborReachableDefs.contains($0.typeName) }
            activeCborGroups = PackedDispatch.grouped(cborAll.map { (dispatchPrefix($0.typeName), $0) })
                .enumerated()
                .map { Group(index: $0.offset, prefix: $0.element.0, cases: $0.element.1) }
            cborFiltered = cborAll.count < all.count
        } else {
            activeCborGroups = groups
            cborFiltered = false
        }
        let byType = Dictionary(all.map { ($0.typeName, $0) }, uniquingKeysWith: { _, last in last })
        let hot = hotCoreUnknownTypes.compactMap { byType[$0] }

        let available = "    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)"
        let inlinableOrUFI = inlinable ? "    @inlinable" : "    @usableFromInline"
        let internalPrefix = inlinable ? "    @usableFromInline\n    internal" : "    internal"
        var out = ""
        func line(_ text: String) { out += "\n" + text }

        out += """
        import Foundation
        import SIMDSerialization
        import PetrelCore

        // Generated lock-free core Lexicon dispatch table for `ATProtocolUnknown.Registry`.
        // Groups all core `$type` identifiers by their 3-segment NSID prefix so lookup is a
        // zero-lock, zero-allocation static two-level switch, and exposes a compact `CoreTypeID`
        // fast path so `NewCodable` decodes hot core records (e.g. `app.bsky.feed.post`) without
        // allocating a `$type` String or running unspecialized generic dispatch.
        extension ATProtocolUnknown.Registry {
            @usableFromInline
            enum CoreTypeID: UInt16, Sendable, Equatable {
        """
        if all.isEmpty { line("        case _empty") }
        for item in all { line("        case \(item.idCase)") }
        line("    }")
        line("")
        line("    @_optimize(size)")
        line("    static func coreTypeMetadata(for type: String) -> CoreMetadata? {")
        line("        switch coreDispatchPrefix(type) {")
        for group in groups {
            line("        case \"\(group.prefix)\":")
            line("            return coreTypeMetadata_group\(group.index)(type)")
        }
        line("        default:")
        line("            return nil")
        line("        }")
        line("    }")
        for group in groups {
            line("    @_optimize(size)")
            line("    private static func coreTypeMetadata_group\(group.index)(_ type: String) -> CoreMetadata? {")
            line("        switch type {")
            for item in group.cases {
                line("        case \"\(item.typeName)\":")
                line("            let verified = \(item.swiftType).typeIdentifier == \"\(item.typeName)\"")
                line("            return CoreMetadata(")
                line("                typeIdentifierVerified: verified,")
                line("                isPureEligibleCoreType: verified && isGeneratedObject(\(item.swiftType).self)")
                line("            )")
            }
            line("        default:")
            line("            return nil")
            line("        }")
            line("    }")
        }
        line("")
        line("    @_optimize(size)")
        line("    static func decodeCoreTyped(_ type: String, from decoder: Decoder) -> _ATProtocolUnknownBox? {")
        line("        switch coreDispatchPrefix(type) {")
        for group in groups {
            line("        case \"\(group.prefix)\":")
            line("            return decodeCoreTyped_group\(group.index)(type, from: decoder)")
        }
        line("        default:")
        line("            return nil")
        line("        }")
        line("    }")
        for group in groups {
            line("    @_optimize(size)")
            line("    private static func decodeCoreTyped_group\(group.index)(_ type: String, from decoder: Decoder) -> _ATProtocolUnknownBox? {")
            line("        switch type {")
            for item in group.cases {
                line("        case \"\(item.typeName)\":")
                line("            return decodeCoreFoundation(\(item.swiftType).self, label: \"\(item.typeName)\", from: decoder)")
            }
            line("        default:")
            line("            return nil")
            line("        }")
            line("    }")
        }
        line("")
        line(available)
        line(inlinableOrUFI)
        line("    static func matchCoreTypeID(_ span: UTF8Span) -> CoreTypeID? {")
        if hot.isEmpty {
            line("        return _matchCoreTypeIDSlow(span)")
        } else {
            line("        " + PackedDispatch.rawByteVisitor(
                hot.map { (wireName: $0.typeName, caseName: $0.idCase) },
                returnType: "CoreTypeID?",
                onMissExpression: "_matchCoreTypeIDSlow(span)",
                buffer: "span"
            ))
        }
        line("    }")
        line("")
        line(available)
        line("    @usableFromInline")
        line("    static func matchCoreTypeID(_ type: String) -> CoreTypeID? {")
        line("        matchCoreTypeID(type.utf8Span)")
        line("    }")
        line("")
        line(available)
        line("    @_optimize(size)")
        line("\(internalPrefix) static func _matchCoreTypeIDSlow(_ span: UTF8Span) -> CoreTypeID? {")
        line("        guard let range = coreDispatchPrefixRange(span.span) else {")
        line("            return nil")
        line("        }")
        line("        let prefixBytes = span.span.extracting(unchecked: range)")
        line("        let prefixUTF8 = UTF8Span(unchecked: prefixBytes, isKnownASCII: true)")
        line("        switch DecodingFieldUTF8SpanRawByteEquivalanceComparator(prefixUTF8) {")
        for group in groups {
            line("        case \"\(group.prefix)\":")
            line("            return matchCoreTypeID_group\(group.index)(span)")
        }
        line("        default:")
        line("            return nil")
        line("        }")
        line("    }")
        for group in groups {
            line(available)
            line("    @_optimize(size)")
            line("    private static func matchCoreTypeID_group\(group.index)(_ span: UTF8Span) -> CoreTypeID? {")
            line("        switch DecodingFieldUTF8SpanRawByteEquivalanceComparator(span) {")
            for item in group.cases {
                line("        case \"\(item.typeName)\":")
                line("            return .\(item.idCase)")
            }
            line("        default:")
            line("            return nil")
            line("        }")
            line("    }")
        }
        line("")
        line(available)
        line(inlinableOrUFI)
        line("    static func isPureEligibleCoreType(_ id: CoreTypeID) -> Bool {")
        if hot.isEmpty {
            line("        return _isPureEligibleCoreTypeSlow(id)")
        } else {
            line("        switch id {")
            for item in hot {
                line("        case .\(item.idCase):")
                line("            return \(item.swiftType).typeIdentifier == \"\(item.typeName)\" && isGeneratedObject(\(item.swiftType).self)")
            }
            line("        default:")
            line("            return _isPureEligibleCoreTypeSlow(id)")
            line("        }")
        }
        line("    }")
        line("")
        line(available)
        line("    @_optimize(size)")
        line("\(internalPrefix) static func _isPureEligibleCoreTypeSlow(_ id: CoreTypeID) -> Bool {")
        line("        switch id {")
        for item in all {
            line("        case .\(item.idCase):")
            line("            return \(item.swiftType).typeIdentifier == \"\(item.typeName)\" && isGeneratedObject(\(item.swiftType).self)")
        }
        if all.isEmpty {
            line("        case ._empty:")
            line("            return false")
        }
        line("        }")
        line("    }")

        func hotFastPath(_ function: String, slow: String) {
            if let first = hot.first {
                line("        if id == .\(first.idCase) {")
                line("            return try \(function)(\(first.swiftType).self, from: &decoder)")
                line("        }")
            }
            line("        return try \(slow)(id, from: &decoder)")
        }

        func slowSwitch(_ name: String, generic: String, perGroup: String, switchGroups: [Group], filtered: Bool, guardEmptyGroups: Bool, leadingBlankLine: Bool = true) {
            if leadingBlankLine { line("") }
            line(available)
            line("    @inline(never)")
            line("    @_optimize(size)")
            line("\(internalPrefix) static func \(name)<D: \(generic) & ~Escapable>(")
            line("        _ id: CoreTypeID,")
            line("        from decoder: inout D")
            line("    ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox? {")
            if guardEmptyGroups && switchGroups.isEmpty {
                line("        return nil")
            } else {
                line("        switch id {")
                for group in switchGroups where !group.cases.isEmpty {
                    line("        case " + group.cases.map { ".\($0.idCase)" }.joined(separator: ", ") + ":")
                    line("            return try \(perGroup)\(group.index)(id, from: &decoder)")
                }
                if filtered {
                    line("        default:")
                    line("            return nil")
                }
                if all.isEmpty {
                    line("        case ._empty:")
                    line("            return nil")
                }
                line("        }")
            }
            line("    }")
        }

        func typeEntry(_ name: String, generic: String, optimizeSize: Bool = false) {
            line("")
            line(available)
            if optimizeSize { line("    @_optimize(size)") }
            line("    static func \(name)<D: \(generic) & ~Escapable>(")
            line("        _ type: String,")
            line("        from decoder: inout D")
            line("    ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox? {")
            line("        guard let id = matchCoreTypeID(type) else {")
            line("            return nil")
            line("        }")
            line("        return try \(name)(id, from: &decoder)")
            line("    }")
        }

        func groupFunctions(_ prefix: String, generic: String, decode: String, targetGroups: [Group]) {
            for group in targetGroups {
                line(available)
                line("    @_optimize(size)")
                line("    private static func \(prefix)\(group.index)<D: \(generic) & ~Escapable>(")
                line("        _ id: CoreTypeID,")
                line("        from decoder: inout D")
                line("    ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox? {")
                line("        switch id {")
                for item in group.cases {
                    line("        case .\(item.idCase):")
                    line("            return try \(decode)(\(item.swiftType).self, from: &decoder)")
                }
                line("        default:")
                line("            return nil")
                line("        }")
                line("    }")
            }
        }

        line("")
        line(available)
        line(inlinableOrUFI)
        line("    static func decodeCoreNewCodable<D: JSONDecoderProtocol & ~Escapable>(")
        line("        _ id: CoreTypeID,")
        line("        from decoder: inout D")
        line("    ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox? {")
        hotFastPath("decodeCoreNC", slow: "_decodeCoreNewCodableSlow")
        line("    }")
        if concrete {
            line("")
            line(available)
            line("    @usableFromInline")
            line("    static func decodeCoreNewCodable(")
            line("        _ id: CoreTypeID,")
            line("        from decoder: inout JSONParserDecoder")
            line("    ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox? {")
            hotFastPath("decodeCoreNC", slow: "_decodeCoreNewCodableSlow")
            line("    }")
        }
        slowSwitch("_decodeCoreNewCodableSlow", generic: "JSONDecoderProtocol", perGroup: "decodeCoreNewCodable_group", switchGroups: groups, filtered: false, guardEmptyGroups: false)
        typeEntry("decodeCoreNewCodable", generic: "JSONDecoderProtocol")
        groupFunctions("decodeCoreNewCodable_group", generic: "JSONDecoderProtocol", decode: "decodeCoreNC", targetGroups: groups)

        line("")
        line(available)
        line(inlinableOrUFI)
        line("    static func decodeCoreDAGCBOR<D: CBORDecoderProtocol & ~Escapable>(")
        line("        _ id: CoreTypeID,")
        line("        from decoder: inout D")
        line("    ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox? {")
        hotFastPath("decodeCoreCBOR", slow: "_decodeCoreDAGCBORSlow")
        line("    }")
        line("")
        line(available)
        line("    @usableFromInline")
        line("    static func decodeCoreDAGCBOR(")
        line("        _ id: CoreTypeID,")
        line("        from decoder: inout CBORParserDecoder")
        line("    ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox? {")
        hotFastPath("decodeCoreCBOR", slow: "_decodeCoreDAGCBORSlow")
        line("    }")
        slowSwitch("_decodeCoreDAGCBORSlow", generic: "CBORDecoderProtocol", perGroup: "decodeCoreDAGCBOR_group", switchGroups: activeCborGroups, filtered: cborFiltered, guardEmptyGroups: true, leadingBlankLine: false)
        typeEntry("decodeCoreDAGCBOR", generic: "CBORDecoderProtocol", optimizeSize: true)
        groupFunctions("decodeCoreDAGCBOR_group", generic: "CBORDecoderProtocol", decode: "decodeCoreCBOR", targetGroups: activeCborGroups)
        line("}")
        return out
    }
}
