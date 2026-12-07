import Foundation

package enum DAGCBORJSONBridge {
    package enum UnsignedIntegerPolicy {
        case exactJSONNumber
        case stringifyAboveIntMax
    }

    package static func jsonCompatibleValue(
        from value: Any,
        unsignedIntegerPolicy: UnsignedIntegerPolicy = .exactJSONNumber
    ) throws -> Any {
        // Fast concrete-type switch avoids allocating a `Mirror` on every node.
        switch value {
        case is NSNull:
            return NSNull()
        case let string as String:
            return string
        case let bool as Bool:
            return bool
        case let int as Int:
            return NSNumber(value: int)
        case let int64 as Int64:
            return NSNumber(value: int64)
        case let dictionary as [String: Any]:
            var result: [String: Any] = [:]
            result.reserveCapacity(dictionary.count)
            for (key, nestedValue) in dictionary {
                result[key] = try jsonCompatibleValue(
                    from: nestedValue,
                    unsignedIntegerPolicy: unsignedIntegerPolicy
                )
            }
            return result
        case let array as [Any]:
            return try array.map {
                try jsonCompatibleValue(
                    from: $0,
                    unsignedIntegerPolicy: unsignedIntegerPolicy
                )
            }
        case let cid as CID:
            return ["$link": cid.string]
        case let data as Data:
            var encoded = data.base64EncodedString()
            while encoded.utf8.last == 0x3D {
                encoded.removeLast()
            }
            return ["$bytes": encoded]
        case let int8 as Int8:
            return NSNumber(value: int8)
        case let int16 as Int16:
            return NSNumber(value: int16)
        case let int32 as Int32:
            return NSNumber(value: int32)
        case let uint as UInt:
            return compatibleUnsignedInteger(UInt64(uint), policy: unsignedIntegerPolicy)
        case let uint8 as UInt8:
            return compatibleUnsignedInteger(UInt64(uint8), policy: unsignedIntegerPolicy)
        case let uint16 as UInt16:
            return compatibleUnsignedInteger(UInt64(uint16), policy: unsignedIntegerPolicy)
        case let uint32 as UInt32:
            return compatibleUnsignedInteger(UInt64(uint32), policy: unsignedIntegerPolicy)
        case let uint64 as UInt64:
            return compatibleUnsignedInteger(uint64, policy: unsignedIntegerPolicy)
        default:
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .optional {
                guard let wrapped = mirror.children.first?.value else {
                    return NSNull()
                }
                return try jsonCompatibleValue(
                    from: wrapped,
                    unsignedIntegerPolicy: unsignedIntegerPolicy
                )
            }
            throw DAGCBORError.decodingFailed(
                "Unsupported DAG-CBOR JSON bridge value: \(String(describing: type(of: value)))"
            )
        }
    }

    package static func jsonData(
        from value: Any,
        unsignedIntegerPolicy: UnsignedIntegerPolicy = .exactJSONNumber
    ) throws -> Data {
        var out: [UInt8] = []
        out.reserveCapacity(256)
        try appendJSON(value, unsignedIntegerPolicy: unsignedIntegerPolicy, to: &out)
        return Data(out)
    }

    private static let hexUpper: StaticString = "0123456789ABCDEF"
    private static let base64Alphabet: StaticString = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

    private static func appendJSON(
        _ value: Any,
        unsignedIntegerPolicy: UnsignedIntegerPolicy,
        to out: inout [UInt8]
    ) throws {
        switch value {
        case is NSNull:
            out.append(contentsOf: [0x6E, 0x75, 0x6C, 0x6C]) // null
        case let string as String:
            appendJSONString(string, to: &out)
        case let bool as Bool:
            if bool {
                out.append(contentsOf: [0x74, 0x72, 0x75, 0x65]) // true
            } else {
                out.append(contentsOf: [0x66, 0x61, 0x6C, 0x73, 0x65]) // false
            }
        case let int as Int:
            appendSignedInt(Int64(int), to: &out)
        case let int64 as Int64:
            appendSignedInt(int64, to: &out)
        case let dictionary as [String: Any]:
            out.append(0x7B) // '{'
            var first = true
            for (key, nestedValue) in dictionary {
                if !first { out.append(0x2C) } // ','
                first = false
                appendJSONString(key, to: &out)
                out.append(0x3A) // ':'
                try appendJSON(nestedValue, unsignedIntegerPolicy: unsignedIntegerPolicy, to: &out)
            }
            out.append(0x7D) // '}'
        case let array as [Any]:
            out.append(0x5B) // '['
            for i in 0 ..< array.count {
                if i > 0 { out.append(0x2C) }
                try appendJSON(array[i], unsignedIntegerPolicy: unsignedIntegerPolicy, to: &out)
            }
            out.append(0x5D) // ']'
        case let cid as CID:
            out.append(contentsOf: [0x7B, 0x22, 0x24, 0x6C, 0x69, 0x6E, 0x6B, 0x22, 0x3A, 0x22]) // {"$link":"
            cid.appendUTF8String(to: &out)
            out.append(contentsOf: [0x22, 0x7D]) // "}
        case let data as Data:
            out.append(contentsOf: [0x7B, 0x22, 0x24, 0x62, 0x79, 0x74, 0x65, 0x73, 0x22, 0x3A, 0x22]) // {"$bytes":"
            appendUnpaddedBase64(data, to: &out)
            out.append(contentsOf: [0x22, 0x7D]) // "}
        case let int8 as Int8:
            appendSignedInt(Int64(int8), to: &out)
        case let int16 as Int16:
            appendSignedInt(Int64(int16), to: &out)
        case let int32 as Int32:
            appendSignedInt(Int64(int32), to: &out)
        case let uint as UInt:
            appendUnsignedInt(UInt64(uint), policy: unsignedIntegerPolicy, to: &out)
        case let uint8 as UInt8:
            appendUnsignedInt(UInt64(uint8), policy: unsignedIntegerPolicy, to: &out)
        case let uint16 as UInt16:
            appendUnsignedInt(UInt64(uint16), policy: unsignedIntegerPolicy, to: &out)
        case let uint32 as UInt32:
            appendUnsignedInt(UInt64(uint32), policy: unsignedIntegerPolicy, to: &out)
        case let uint64 as UInt64:
            appendUnsignedInt(uint64, policy: unsignedIntegerPolicy, to: &out)
        default:
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .optional {
                guard let wrapped = mirror.children.first?.value else {
                    out.append(contentsOf: [0x6E, 0x75, 0x6C, 0x6C]) // null
                    return
                }
                try appendJSON(wrapped, unsignedIntegerPolicy: unsignedIntegerPolicy, to: &out)
                return
            }
            throw DAGCBORError.decodingFailed(
                "Unsupported DAG-CBOR JSON bridge value: \(String(describing: type(of: value)))"
            )
        }
    }

    @inline(__always)
    private static func appendUnsignedInt(
        _ value: UInt64,
        policy: UnsignedIntegerPolicy,
        to out: inout [UInt8]
    ) {
        let quote = (policy == .stringifyAboveIntMax && value > UInt64(Int.max))
        if quote { out.append(0x22) }
        appendUInt64Decimal(value, to: &out)
        if quote { out.append(0x22) }
    }

    @inline(__always)
    private static func appendSignedInt(_ value: Int64, to out: inout [UInt8]) {
        if value < 0 {
            out.append(0x2D) // '-'
            appendUInt64Decimal(UInt64(bitPattern: 0 &- value), to: &out)
        } else {
            appendUInt64Decimal(UInt64(bitPattern: value), to: &out)
        }
    }

    @inline(__always)
    private static func appendUInt64Decimal(_ value: UInt64, to out: inout [UInt8]) {
        if value < 10 {
            out.append(UInt8(truncatingIfNeeded: value) &+ 0x30)
            return
        }
        var digits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                     UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
            (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var v = value
        var count = 0
        withUnsafeMutableBytes(of: &digits) { raw in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            while v > 0 {
                ptr[count] = UInt8(truncatingIfNeeded: v % 10) &+ 0x30
                v /= 10
                count += 1
            }
            while count > 0 {
                count -= 1
                out.append(ptr[count])
            }
        }
    }

    @inline(__always)
    private static func appendJSONString(_ string: borrowing String, to out: inout [UInt8]) {
        out.append(0x22) // '"'
        if string.utf8.withContiguousStorageIfAvailable({ buf -> Bool in
            appendEscapedUTF8(buf, to: &out)
            return true
        }) == nil {
            var owned = copy string
            owned.withUTF8 { appendEscapedUTF8($0, to: &out) }
        }
        out.append(0x22) // '"'
    }

    private static func appendEscapedUTF8(_ buf: UnsafeBufferPointer<UInt8>, to out: inout [UInt8]) {
        let count = buf.count
        guard count > 0, let base = buf.baseAddress else { return }
        let hex = hexUpper.utf8Start
        var chunkStart = 0
        var i = 0
        while i < count {
            let b = base[i]
            if b >= 0x20 && b != 0x22 && b != 0x5C {
                i &+= 1
                continue
            }
            if i > chunkStart {
                out.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: chunkStart), count: i - chunkStart))
            }
            switch b {
            case 0x22: out.append(contentsOf: [0x5C, 0x22]) // \"
            case 0x5C: out.append(contentsOf: [0x5C, 0x5C]) // \\
            case 0x08: out.append(contentsOf: [0x5C, 0x62]) // \b
            case 0x0C: out.append(contentsOf: [0x5C, 0x66]) // \f
            case 0x0A: out.append(contentsOf: [0x5C, 0x6E]) // \n
            case 0x0D: out.append(contentsOf: [0x5C, 0x72]) // \r
            case 0x09: out.append(contentsOf: [0x5C, 0x74]) // \t
            default:
                out.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, hex[Int(b >> 4)], hex[Int(b & 0x0F)]])
            }
            i &+= 1
            chunkStart = i
        }
        if count > chunkStart {
            out.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: chunkStart), count: count - chunkStart))
        }
    }

    private static func appendUnpaddedBase64(_ data: borrowing Data, to out: inout [UInt8]) {
        let n = data.count
        guard n > 0 else { return }
        let table = base64Alphabet.utf8Start
        let outLen = (n * 4 + 2) / 3
        let oldCount = out.count
        out.append(contentsOf: repeatElement(0, count: outLen))
        out.withUnsafeMutableBufferPointer { dstBuf in
            let dst = dstBuf.baseAddress!.advanced(by: oldCount)
            data.withUnsafeBytes { raw in
                let src = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                var i = 0
                var o = 0
                let fullEnd = n - (n % 3)
                while i < fullEnd {
                    let b0 = UInt32(src[i])
                    let b1 = UInt32(src[i &+ 1])
                    let b2 = UInt32(src[i &+ 2])
                    let v = (b0 << 16) | (b1 << 8) | b2
                    dst[o] = table[Int((v >> 18) & 0x3F)]
                    dst[o &+ 1] = table[Int((v >> 12) & 0x3F)]
                    dst[o &+ 2] = table[Int((v >> 6) & 0x3F)]
                    dst[o &+ 3] = table[Int(v & 0x3F)]
                    i &+= 3
                    o &+= 4
                }
                let rem = n - fullEnd
                if rem == 1 {
                    let b0 = UInt32(src[i])
                    dst[o] = table[Int(b0 >> 2)]
                    dst[o &+ 1] = table[Int((b0 & 0x03) << 4)]
                } else if rem == 2 {
                    let b0 = UInt32(src[i])
                    let b1 = UInt32(src[i &+ 1])
                    let v = (b0 << 8) | b1
                    dst[o] = table[Int((v >> 10) & 0x3F)]
                    dst[o &+ 1] = table[Int((v >> 4) & 0x3F)]
                    dst[o &+ 2] = table[Int((v & 0x0F) << 2)]
                }
            }
        }
    }

    private static func compatibleUnsignedInteger(
        _ value: UInt64,
        policy: UnsignedIntegerPolicy
    ) -> Any {
        switch policy {
        case .exactJSONNumber:
            return NSNumber(value: value)
        case .stringifyAboveIntMax:
            if value > UInt64(Int.max) {
                return String(value)
            }
            return NSNumber(value: value)
        }
    }
}
