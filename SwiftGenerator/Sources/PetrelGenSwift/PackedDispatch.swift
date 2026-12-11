/// Port of the packed raw-byte dispatch renderers in `templates.py`
/// (`_render_packed_dispatch_body`, `_render_raw_bytes_fallback_body`, `packed_raw_byte_visitor`):
/// a string switch compiled to loads of 1 to 16 little-endian bytes.
public enum PackedDispatch {
    public typealias Entry = (wireName: String, caseName: String)

    static func packLittleEndian<C: Collection>(_ bytes: C) -> UInt64 where C.Element == UInt8 {
        var value: UInt64 = 0
        for (shift, byte) in bytes.enumerated() { value |= UInt64(byte) << (8 * UInt64(shift)) }
        return value
    }

    static func hex(_ value: UInt64, digits: Int) -> String {
        let text = String(value, radix: 16, uppercase: true)
        return String(repeating: "0", count: max(0, digits - text.count)) + text
    }

    /// Groups entries by UTF-8 length, keeping first-seen order inside each group.
    static func buckets(_ entries: [Entry]) -> [Int: [Entry]] {
        var result: [Int: [Entry]] = [:]
        for entry in entries { result[entry.wireName.utf8.count, default: []].append(entry) }
        return result
    }

    static func bestDistinguishingOffset(_ items: [Entry], length: Int) -> Int? {
        guard items.count >= 2, length > 0 else { return nil }
        let arrays = items.map { Array($0.wireName.utf8) }
        var bestOffset = -1
        var bestUnique = 1
        for offset in 0..<length {
            let unique = Set(arrays.map { $0[offset] }).count
            if unique > bestUnique {
                bestUnique = unique
                bestOffset = offset
                if bestUnique == items.count { break }
            }
        }
        return bestOffset >= 0 ? bestOffset : nil
    }

    /// Ordered grouping by key, as a Python dict built with `setdefault(...).append`.
    static func grouped<Key: Hashable, Value>(_ items: [(Key, Value)]) -> [(Key, [Value])] {
        var order: [Key] = []
        var groups: [Key: [Value]] = [:]
        for (key, value) in items {
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(value)
        }
        return order.map { ($0, groups[$0]!) }
    }

    static func rawEqual(_ wire: String, _ length: Int, _ action: String, indent: String) -> String {
        "\(indent)if _NewCodableMacroSupport.rawBytesEqual(_base, \"\(SwiftSource.escapeStringLiteral(wire))\", count: \(length)) { \(action) }"
    }

    public static func packedBody(_ entries: [Entry], returnCase: (String) -> String, onMiss: String) -> String {
        if entries.isEmpty { return onMiss }
        let buckets = buckets(entries)
        var lines: [String] = []
        if let empty = buckets[0] { lines.append("if _count == 0 { \(returnCase(empty[0].caseName)) }") }
        let lengths = buckets.keys.filter { $0 > 0 }.sorted()
        if lengths.isEmpty {
            lines.append(onMiss)
            return lines.joined(separator: "\n")
        }
        lines.append("switch _count {")
        for length in lengths {
            let items = buckets[length]!
            lines.append("case \(length):")
            func scalarSwitch(load: String, digits: Int, key: ([UInt8]) -> UInt64) {
                if items.count == 1 {
                    let k = key(Array(items[0].wireName.utf8))
                    lines.append("    if \(load) == 0x\(hex(k, digits: digits)) { \(returnCase(items[0].caseName)) }")
                } else {
                    lines.append("    switch \(load) {")
                    for item in items {
                        lines.append("    case 0x\(hex(key(Array(item.wireName.utf8)), digits: digits)): \(returnCase(item.caseName))")
                    }
                    lines.append("    default: break")
                    lines.append("    }")
                }
            }
            switch length {
            case 1:
                scalarSwitch(load: "_base[0]", digits: 2) { UInt64($0[0]) }
            case 2:
                scalarSwitch(load: "_NewCodableMacroSupport.loadU16(_base)", digits: 4, key: packLittleEndian)
            case 3:
                scalarSwitch(load: "_NewCodableMacroSupport.loadU24(_base)", digits: 6, key: packLittleEndian)
            case 4:
                scalarSwitch(load: "_NewCodableMacroSupport.loadU32(_base)", digits: 8, key: packLittleEndian)
            case 5...7:
                scalarSwitch(load: "_NewCodableMacroSupport.loadPacked5to7(_base, count: \(length))", digits: 16) {
                    packLittleEndian($0.prefix(4)) | (packLittleEndian($0.suffix(4)) << 32)
                }
            case 8:
                scalarSwitch(load: "_NewCodableMacroSupport.loadU64(_base)", digits: 16, key: packLittleEndian)
            case 9...16:
                let tail = length - 8
                func words(_ wire: String) -> (UInt64, UInt64) {
                    let bytes = Array(wire.utf8)
                    return (packLittleEndian(bytes.prefix(8)), packLittleEndian(bytes[tail..<length]))
                }
                if items.count == 1 {
                    let (k0, k1) = words(items[0].wireName)
                    lines.append(
                        "    if ((_NewCodableMacroSupport.loadU64(_base) ^ 0x\(hex(k0, digits: 16))) | "
                            + "(_NewCodableMacroSupport.loadU64(_base, offset: \(tail)) ^ 0x\(hex(k1, digits: 16)))) == 0 "
                            + "{ \(returnCase(items[0].caseName)) }"
                    )
                } else {
                    let groups = grouped(items.map { item -> (UInt64, (UInt64, String)) in
                        let (k0, k1) = words(item.wireName)
                        return (k0, (k1, item.caseName))
                    })
                    lines.append("    switch _NewCodableMacroSupport.loadU64(_base) {")
                    for (k0, group) in groups {
                        lines.append("    case 0x\(hex(k0, digits: 16)):")
                        if group.count == 1 {
                            lines.append(
                                "        if _NewCodableMacroSupport.loadU64(_base, offset: \(tail)) == 0x\(hex(group[0].0, digits: 16)) "
                                    + "{ \(returnCase(group[0].1)) }"
                            )
                        } else {
                            lines.append("        switch _NewCodableMacroSupport.loadU64(_base, offset: \(tail)) {")
                            for (k1, caseName) in group {
                                lines.append("        case 0x\(hex(k1, digits: 16)): \(returnCase(caseName))")
                            }
                            lines.append("        default: break")
                            lines.append("        }")
                        }
                    }
                    lines.append("    default: break")
                    lines.append("    }")
                }
            default:
                if let offset = bestDistinguishingOffset(items, length: length) {
                    let groups = grouped(items.map { (Array($0.wireName.utf8)[offset], $0) })
                    lines.append("    switch _base[\(offset)] {")
                    for (byte, group) in groups {
                        lines.append("    case 0x\(hex(UInt64(byte), digits: 2)):")
                        for item in group {
                            lines.append(rawEqual(item.wireName, length, returnCase(item.caseName), indent: "        "))
                        }
                    }
                    lines.append("    default: break")
                    lines.append("    }")
                } else {
                    for item in items {
                        lines.append(rawEqual(item.wireName, length, returnCase(item.caseName), indent: "    "))
                    }
                }
            }
        }
        lines.append("default: break")
        lines.append("}")
        lines.append(onMiss)
        return lines.joined(separator: "\n")
    }

    public static func fallbackBody(_ entries: [Entry], returnCase: (String) -> String, onMiss: String) -> String {
        if entries.isEmpty { return onMiss }
        let buckets = buckets(entries)
        var lines: [String] = []
        if let empty = buckets[0] { lines.append("if _count == 0 { \(returnCase(empty[0].caseName)) }") }
        let lengths = buckets.keys.filter { $0 > 0 }.sorted()
        if !lengths.isEmpty {
            lines.append("switch _count {")
            for length in lengths {
                lines.append("case \(length):")
                for item in buckets[length]! {
                    lines.append(rawEqual(item.wireName, length, returnCase(item.caseName), indent: "    "))
                }
            }
            lines.append("default: break")
            lines.append("}")
        }
        lines.append(onMiss)
        return lines.joined(separator: "\n")
    }

    /// `packed_raw_byte_visitor`: a `withUnsafeBufferPointer` block over `buffer`.
    public static func rawByteVisitor(_ entries: [Entry], returnType: String, onMissExpression: String, buffer: String = "buffer") -> String {
        if entries.isEmpty { return "return \(onMissExpression)" }
        let caseType = returnType.hasSuffix("?") ? String(returnType.dropLast()) : returnType
        let returnCase = { (name: String) in "return \(caseType).\(name)" }
        let onMiss = "return \(onMissExpression)"
        let packed = packedBody(entries, returnCase: returnCase, onMiss: onMiss)
        let fallback = fallbackBody(entries, returnCase: returnCase, onMiss: onMiss)
        return """
        return \(buffer).span.withUnsafeBufferPointer { _buf -> \(returnType) in
                        let _count = _buf.count
                        let _base = _buf.baseAddress ?? _NewCodableMacroSupport._emptyPtr
                        #if _endian(little)
                        \(packed)
                        #else
                        \(fallback)
                        #endif
                    }
        """
    }
}
