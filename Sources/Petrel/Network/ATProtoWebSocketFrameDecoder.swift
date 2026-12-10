import Foundation
import PetrelCore
import SIMDSerialization

/// An error frame (`op: -1`) received on an AT Protocol event stream.
///
/// The event-stream specification defines the payload as `{error, message?}` and requires the
/// stream to be closed right after the frame. Well-known error names get their own case so
/// callers can match on them directly:
///
/// ```swift
/// do {
///     for try await event in subscription.events() { … }
/// } catch EventStreamError.futureCursor {
///     // The stored cursor is ahead of the server's sequence; an operator has to decide.
/// }
/// ```
public enum EventStreamError: Error, Sendable, Equatable {
    /// `FutureCursor`: the requested cursor is higher than the server's current sequence.
    case futureCursor(message: String?)
    /// `ConsumerTooSlow`: the client did not keep up with the stream and was disconnected.
    case consumerTooSlow(message: String?)
    /// Any other error name.
    case other(name: String, message: String?)

    /// Classifies an error frame payload by its `error` name.
    public init(name: String, message: String?) {
        switch name {
        case "FutureCursor": self = .futureCursor(message: message)
        case "ConsumerTooSlow": self = .consumerTooSlow(message: message)
        default: self = .other(name: name, message: message)
        }
    }

    /// The wire `error` name, without namespace or `#` prefix.
    public var name: String {
        switch self {
        case .futureCursor: "FutureCursor"
        case .consumerTooSlow: "ConsumerTooSlow"
        case let .other(name, _): name
        }
    }

    /// The optional human-readable `message` of the error frame.
    public var message: String? {
        switch self {
        case let .futureCursor(message), let .consumerTooSlow(message), let .other(_, message): message
        }
    }
}

public enum ATProtoWebSocketFrameDecoder {
    /// Hard upper bound for one event-stream WebSocket frame (sync specification: 5 MB).
    ///
    /// Transports must be configured to accept messages of at least this size;
    /// `URLSessionWebSocketTask.maximumMessageSize` defaults to 1 MiB.
    public static let maximumFrameBytes = 5_000_000

    public struct DecodedFrame: Sendable {
        public let messageType: String
        public let jsonData: Data
        /// The payload's `seq` field when it is present and an integer; `nil` for unsequenced
        /// messages such as `#info`.
        public let sequence: Int64?

        public init(messageType: String, jsonData: Data) {
            self.init(messageType: messageType, jsonData: jsonData, sequence: nil)
        }

        /// Creates a decoded frame that also carries the payload sequence number.
        public init(messageType: String, jsonData: Data, sequence: Int64?) {
            self.messageType = messageType
            self.jsonData = jsonData
            self.sequence = sequence
        }
    }

    /// What one binary event-stream frame contains.
    public enum Frame: Sendable {
        /// A regular message (`op: 1`). The payload is re-encoded as lexicon JSON with `$type` set.
        case message(DecodedFrame)
        /// An error frame (`op: -1`). The stream must be closed after it.
        case error(EventStreamError)
        /// A frame whose header carries an `op` this decoder does not know. The specification says
        /// clients should ignore such frames instead of failing.
        case unknownOperation(Int64)
    }

    /// Decodes a subscription WebSocket frame: two concatenated DAG-CBOR objects, header then payload.
    ///
    /// Unknown header fields are ignored. Invalid framing or CBOR throws, and the caller should
    /// drop the connection. Unknown `op` values are returned as ``Frame/unknownOperation(_:)``
    /// so the caller can skip the frame.
    public static func decode(_ data: Data, defaultLexicon: String? = nil) throws -> Frame {
        try data.withUnsafeBytes { raw in
            try decode(RawSpan(_unsafeBytes: raw), defaultLexicon: defaultLexicon)
        }
    }

    /// Zero-copy `RawSpan` overload of ``decode(_:defaultLexicon:)``.
    public static func decode(_ bytes: RawSpan, defaultLexicon: String? = nil) throws -> Frame {
        let count = bytes.byteCount
        guard count > 0 else {
            throw NetworkError.invalidResponse(description: "Empty WebSocket frame")
        }
        guard count <= maximumFrameBytes else {
            throw NetworkError.invalidResponse(description: "WebSocket frame exceeds the 5 MB event stream limit")
        }

        return try bytes.withUnsafeBytes { raw in
            let span = Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self))
            var reader = CanonicalWSFrameCBORReader()
            let header = try reader.readHeader(span)

            switch header.operation {
            case -1:
                guard !reader.isAtEnd(in: span) else {
                    throw NetworkError.invalidResponse(description: "Missing payload in WebSocket frame")
                }
                let err = try reader.readErrorPayload(span)
                guard reader.isAtEnd(in: span) else {
                    throw NetworkError.invalidResponse(description: "Trailing bytes after CBOR error payload")
                }
                return .error(err)

            case 1:
                guard let messageTypeName = header.messageType else {
                    throw NetworkError.invalidResponse(description: "Missing message type in header")
                }
                guard !reader.isAtEnd(in: span) else {
                    throw NetworkError.invalidResponse(description: "Missing payload in WebSocket frame")
                }

                var resolvedType = messageTypeName
                if resolvedType.hasPrefix("#"), let defaultLexicon {
                    resolvedType = defaultLexicon + resolvedType
                }

                var jsonBytes: [UInt8] = []
                jsonBytes.reserveCapacity(Swift.max(64, (count - reader.offset) * 2))
                let sequence = try reader.readMessagePayloadAsJSON(
                    span,
                    resolvedType: resolvedType,
                    into: &jsonBytes
                )
                guard reader.isAtEnd(in: span) else {
                    throw NetworkError.invalidResponse(description: "Trailing bytes after CBOR payload")
                }
                return .message(DecodedFrame(
                    messageType: resolvedType,
                    jsonData: Data(jsonBytes),
                    sequence: sequence
                ))

            default:
                return .unknownOperation(header.operation)
            }
        }
    }

    /// Decode a subscription WebSocket frame containing two DAG-CBOR objects.
    ///
    /// Error frames (`op: -1`) throw ``EventStreamError``. A frame with an unknown `op` throws
    /// `NetworkError.invalidResponse` because this method cannot express "skip"; consumers that
    /// follow the specification's ignore rule call ``decode(_:defaultLexicon:)-(Data,_)`` instead.
    public static func decodeFrame(_ data: Data, defaultLexicon: String? = nil) throws -> DecodedFrame {
        switch try decode(data, defaultLexicon: defaultLexicon) {
        case let .message(frame):
            return frame
        case let .error(error):
            throw error
        case let .unknownOperation(operation):
            throw NetworkError.invalidResponse(description: "Unknown operation code: \(operation)")
        }
    }

    // MARK: - Direct Binary Event Stream Frame Decoding

    /// Direct binary result for event-stream frame decoding (bypassing JSON re-encoding on OS 26+).
    public enum _PetrelDirectEventStreamFrame<Message: Sendable>: Sendable {
        case message(Message, messageType: String, sequence: Int64?)
        case error(EventStreamError)
        case unknownOperation(Int64)
        case unknownMessageType(String, sequence: Int64?)
        case undecodablePayload(messageType: String, sequence: Int64?, error: any Error)
    }

    /// Decodes a binary event-stream WebSocket frame directly into `Message` on OS 26+/Linux when
    /// `Message` adopts `_PetrelCBOREventStreamMessage`, falling back to the JSON bridge otherwise.
    public static func _petrelDecodeEventStreamFrame<Message: Decodable & Sendable>(
        _ data: Data,
        as messageType: Message.Type,
        defaultLexicon: String? = nil,
        includeSequence: Bool = false
    ) throws -> _PetrelDirectEventStreamFrame<Message> {
        try data.withUnsafeBytes { raw in
            try _petrelDecodeEventStreamFrame(
                RawSpan(_unsafeBytes: raw),
                as: messageType,
                defaultLexicon: defaultLexicon,
                includeSequence: includeSequence
            )
        }
    }

    /// Zero-copy `RawSpan` overload of `_petrelDecodeEventStreamFrame`.
    public static func _petrelDecodeEventStreamFrame<Message: Decodable & Sendable>(
        _ bytes: RawSpan,
        as messageType: Message.Type,
        defaultLexicon: String? = nil,
        includeSequence: Bool = false
    ) throws -> _PetrelDirectEventStreamFrame<Message> {
        let count = bytes.byteCount
        guard count > 0 else {
            throw NetworkError.invalidResponse(description: "Empty WebSocket frame")
        }
        guard count <= maximumFrameBytes else {
            throw NetworkError.invalidResponse(description: "WebSocket frame exceeds the 5 MB event stream limit")
        }

        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           let cborMsgType = Message.self as? any _PetrelCBOREventStreamMessage.Type
        {
            return try _decodeDirectEventStreamFrameCBOR(
                bytes,
                as: cborMsgType,
                resultType: Message.self,
                defaultLexicon: defaultLexicon,
                includeSequence: includeSequence
            )
        }

        switch try decode(bytes, defaultLexicon: defaultLexicon) {
        case let .error(error):
            return .error(error)
        case let .unknownOperation(op):
            return .unknownOperation(op)
        case let .message(frame):
            if let declared = (Message.self as? any XRPCSubscriptionMessage.Type)?.knownMessageTypes,
               !declared.contains(frame.messageType)
            {
                return .unknownMessageType(frame.messageType, sequence: frame.sequence)
            }
            do {
                let decoded = try PetrelJSON.decode(Message.self, from: frame.jsonData)
                return .message(decoded, messageType: frame.messageType, sequence: frame.sequence)
            } catch {
                return .undecodablePayload(messageType: frame.messageType, sequence: frame.sequence, error: error)
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private enum _EventStreamHeaderFields: CBOROptimizedDecodingField, _CBORRawKeyDecodingField {
        case op
        case t
        case unknown

        var staticString: StaticString {
            switch self {
            case .op: "op"
            case .t: "t"
            case .unknown: fatalError()
            }
        }

        static func _fieldRawBytes(_ _base: UnsafePointer<UInt8>, count _count: Int) throws(CodingError.Decoding) -> Self {
            if _count == 2, _base[0] == 0x6F, _base[1] == 0x70 { return .op } // "op"
            if _count == 1, _base[0] == 0x74 { return .t } // "t"
            return .unknown
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct _EventStreamHeader: CBORDecodable {
        let op: Int64
        let t: String?

        static func decode<D: CBORDecoderProtocol & ~Escapable>(
            from decoder: inout D
        ) throws(CodingError.Decoding) -> Self {
            try decoder.decodeStruct { s throws(CodingError.Decoding) in
                var opVal: Int64?
                var tVal: String?
                var field: _EventStreamHeaderFields = .unknown
                try s.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                    field = try fieldDecoder.decode(_EventStreamHeaderFields.self)
                } andValue: { valueDecoder throws(CodingError.Decoding) in
                    switch field {
                    case .op:
                        if opVal == nil {
                            opVal = try valueDecoder.decode(Int64.self)
                        }
                    case .t:
                        if tVal == nil,
                           case let .success(str) = valueDecoder.tryDecode({ d throws(CodingError.Decoding) in try d.decode(String.self) })
                        {
                            tVal = str
                        }
                    case .unknown:
                        break
                    }
                }
                guard let opVal else {
                    throw CodingError.dataCorrupted(at: s.codingPath, debugDescription: "Missing or invalid 'op' in header")
                }
                return Self(op: opVal, t: tVal)
            }
        }

        static func decode(from decoder: inout CBORParserDecoder) throws(CodingError.Decoding) -> Self {
            try decoder._decodeStructFast { d, c throws(CodingError.Decoding) in
                var opVal: Int64?
                var tVal: String?
                while c.hasMore {
                    switch try d._readFieldKey(_EventStreamHeaderFields.self, cursor: &c) {
                    case .op:
                        if opVal == nil {
                            opVal = try d.decode(Int64.self)
                        } else {
                            try d._skipUnknownValue(&c)
                        }
                    case .t:
                        if tVal == nil {
                            if case let .success(str) = d.tryDecode({ inner throws(CodingError.Decoding) in
                                try inner.decode(String.self)
                            }) {
                                tVal = str
                            } else {
                                try d._skipUnknownValue(&c)
                            }
                        } else {
                            try d._skipUnknownValue(&c)
                        }
                    case .unknown:
                        try d._skipUnknownValue(&c)
                    }
                    c.hasMore = try d._advanceObjectField(&c)
                }
                guard let opVal else {
                    throw CodingError.dataCorrupted(at: d.codingPath, debugDescription: "Missing or invalid 'op' in header")
                }
                return Self(op: opVal, t: tVal)
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private enum _EventStreamErrorPayloadFields: CBOROptimizedDecodingField, _CBORRawKeyDecodingField {
        case error
        case message
        case unknown

        var staticString: StaticString {
            switch self {
            case .error: "error"
            case .message: "message"
            case .unknown: fatalError()
            }
        }

        static func _fieldRawBytes(_ _base: UnsafePointer<UInt8>, count _count: Int) throws(CodingError.Decoding) -> Self {
            if _count == 5,
               _base[0] == 0x65, _base[1] == 0x72, _base[2] == 0x72, _base[3] == 0x6F, _base[4] == 0x72
            {
                return .error
            }
            if _count == 7,
               _base[0] == 0x6D, _base[1] == 0x65, _base[2] == 0x73, _base[3] == 0x73,
               _base[4] == 0x61, _base[5] == 0x67, _base[6] == 0x65
            {
                return .message
            }
            return .unknown
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct _EventStreamErrorPayload: CBORDecodable {
        let error: String
        let message: String?

        static func decode<D: CBORDecoderProtocol & ~Escapable>(
            from decoder: inout D
        ) throws(CodingError.Decoding) -> Self {
            try decoder.decodeStruct { s throws(CodingError.Decoding) in
                var errVal: String?
                var msgVal: String?
                var field: _EventStreamErrorPayloadFields = .unknown
                try s.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                    field = try fieldDecoder.decode(_EventStreamErrorPayloadFields.self)
                } andValue: { valueDecoder throws(CodingError.Decoding) in
                    switch field {
                    case .error:
                        if errVal == nil,
                           case let .success(str) = valueDecoder.tryDecode({ d throws(CodingError.Decoding) in try d.decode(String.self) })
                        {
                            errVal = str
                        }
                    case .message:
                        if msgVal == nil,
                           case let .success(str) = valueDecoder.tryDecode({ d throws(CodingError.Decoding) in try d.decode(String.self) })
                        {
                            msgVal = str
                        }
                    case .unknown:
                        break
                    }
                }
                guard let errVal else {
                    throw CodingError.dataCorrupted(at: s.codingPath, debugDescription: "Error frame without an error name")
                }
                return Self(error: errVal, message: msgVal)
            }
        }

        static func decode(from decoder: inout CBORParserDecoder) throws(CodingError.Decoding) -> Self {
            try decoder._decodeStructFast { d, c throws(CodingError.Decoding) in
                var errVal: String?
                var msgVal: String?
                while c.hasMore {
                    switch try d._readFieldKey(_EventStreamErrorPayloadFields.self, cursor: &c) {
                    case .error:
                        if errVal == nil {
                            if case let .success(str) = d.tryDecode({ inner throws(CodingError.Decoding) in
                                try inner.decode(String.self)
                            }) {
                                errVal = str
                            } else {
                                try d._skipUnknownValue(&c)
                            }
                        } else {
                            try d._skipUnknownValue(&c)
                        }
                    case .message:
                        if msgVal == nil {
                            if case let .success(str) = d.tryDecode({ inner throws(CodingError.Decoding) in
                                try inner.decode(String.self)
                            }) {
                                msgVal = str
                            } else {
                                try d._skipUnknownValue(&c)
                            }
                        } else {
                            try d._skipUnknownValue(&c)
                        }
                    case .unknown:
                        try d._skipUnknownValue(&c)
                    }
                    c.hasMore = try d._advanceObjectField(&c)
                }
                guard let errVal else {
                    throw CodingError.dataCorrupted(at: d.codingPath, debugDescription: "Error frame without an error name")
                }
                return Self(error: errVal, message: msgVal)
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct _EventStreamSeqPeek: CBORDecodable {
        let seq: Int64?

        static func decode<D: CBORDecoderProtocol & ~Escapable>(
            from decoder: inout D
        ) throws(CodingError.Decoding) -> Self {
            try decoder.decodeStruct { s throws(CodingError.Decoding) in
                let seqVal = try? s.peekField(key: "seq") { val throws(CodingError.Decoding) in
                    try val.decode(Int64.self)
                }
                return Self(seq: seqVal)
            }
        }

        static func decode(from decoder: inout CBORParserDecoder) throws(CodingError.Decoding) -> Self {
            try decoder.decodeStruct { s throws(CodingError.Decoding) in
                let seqVal = try? s.peekField(key: "seq") { val throws(CodingError.Decoding) in
                    try val.decode(Int64.self)
                }
                return Self(seq: seqVal)
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private static func _openDecodePayload<M: _PetrelCBOREventStreamMessage, R>(
        _ type: M.Type,
        typeTag: UTF8Span,
        from decoder: inout CBORParserDecoder,
        as _: R.Type
    ) throws(CodingError.Decoding) -> R {
        try type.decodeEventStreamPayload(typeTag: typeTag, from: &decoder) as! R
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private static func _decodeDirectEventStreamFrameCBOR<R>(
        _ bytes: RawSpan,
        as cborType: any _PetrelCBOREventStreamMessage.Type,
        resultType: R.Type,
        defaultLexicon: String?,
        includeSequence: Bool
    ) throws -> _PetrelDirectEventStreamFrame<R> {
        let header: _EventStreamHeader
        let bodyOffset: Int
        do {
            (header, bodyOffset) = try NewCBORDecoder(options: .dagCBORStreamFrame).decodePrefix(
                _EventStreamHeader.self,
                from: bytes
            )
        } catch {
            throw NetworkError.invalidResponse(description: error.userDebugDescription ?? "\(error)")
        }

        switch header.op {
        case -1:
            guard bodyOffset < bytes.byteCount else {
                throw NetworkError.invalidResponse(description: "Missing payload in WebSocket frame")
            }
            let payloadSpan = bytes.extracting(bodyOffset ..< bytes.byteCount)
            let errPayload: _EventStreamErrorPayload
            do {
                errPayload = try NewCBORDecoder(options: .dagCBOR).decode(_EventStreamErrorPayload.self, from: payloadSpan)
            } catch {
                throw NetworkError.invalidResponse(description: error.userDebugDescription ?? "\(error)")
            }
            return .error(EventStreamError(name: errPayload.error, message: errPayload.message))

        case 1:
            guard let rawType = header.t else {
                throw NetworkError.invalidResponse(description: "Missing message type in header")
            }
            guard bodyOffset < bytes.byteCount else {
                throw NetworkError.invalidResponse(description: "Missing payload in WebSocket frame")
            }
            let resolvedType: String
            if rawType.hasPrefix("#"), let defaultLexicon {
                resolvedType = defaultLexicon + rawType
            } else {
                resolvedType = rawType
            }
            let payloadSpan = bytes.extracting(bodyOffset ..< bytes.byteCount)

            let sequence: Int64?
            if includeSequence {
                do {
                    sequence = try NewCBORDecoder(options: .dagCBOR).decode(_EventStreamSeqPeek.self, from: payloadSpan).seq
                } catch {
                    throw NetworkError.invalidResponse(description: error.userDebugDescription ?? "\(error)")
                }
            } else {
                sequence = nil
            }

            if !cborType.knownMessageTypes.contains(resolvedType) {
                if !includeSequence {
                    do {
                        _ = try NewCBORDecoder.validateDAGCBOR(payloadSpan, options: .dagCBOR)
                    } catch {
                        throw NetworkError.invalidResponse(description: error.userDebugDescription ?? "\(error)")
                    }
                }
                return .unknownMessageType(resolvedType, sequence: sequence)
            }

            do {
                let decoded = try NewCBORDecoder(options: .dagCBOR).withDecoder(from: payloadSpan) { d throws(CodingError.Decoding) in
                    let utf8 = resolvedType.utf8Span
                    return try _openDecodePayload(cborType, typeTag: utf8, from: &d, as: resultType)
                }
                return .message(decoded, messageType: resolvedType, sequence: sequence)
            } catch let decodeError {
                // Distinguish corrupt DAG-CBOR framing from Lexicon payload schema failure.
                do {
                    _ = try NewCBORDecoder.validateDAGCBOR(payloadSpan, options: .dagCBOR)
                } catch {
                    throw NetworkError.invalidResponse(description: error.userDebugDescription ?? "\(error)")
                }
                return .undecodablePayload(messageType: resolvedType, sequence: sequence, error: decodeError)
            }

        default:
            return .unknownOperation(header.op)
        }
    }
}

// MARK: - Single-Pass Canonical DAG-CBOR Reader & JSON Emitter

/// Single-pass noncopyable reader that validates canonical DAG-CBOR framing directly over
/// a `Span<UInt8>` and emits payload JSON without intermediate `[UInt8]` copies, SwiftCBOR ASTs,
/// Objective-C `[String: Any]` dictionaries, or `JSONSerialization`.
private struct CanonicalWSFrameCBORReader: ~Copyable, ~Sendable {
    static let maxDepth = 64
    private static let base64Table: StaticString = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    private static let hexLower: StaticString = "0123456789abcdef"

    struct Header {
        let operation: Int64
        let messageType: String?
    }

    var offset = 0

    @inline(__always)
    func isAtEnd(in bytes: Span<UInt8>) -> Bool {
        offset >= bytes.count
    }

    mutating func readHeader(_ bytes: Span<UInt8>) throws -> Header {
        let (major, arg) = try readHead(bytes)
        guard major == 5 else {
            throw NetworkError.invalidResponse(description: "Invalid header format")
        }
        let pairCount = try checkedCount(arg)

        var operation: Int64?
        var messageType: String?
        var prevKeyRange: Range<Int>?

        for _ in 0 ..< pairCount {
            let keyRange = try readMapKeyRange(bytes, previousKeyRange: &prevKeyRange)
            if equalsLiteral(bytes, keyRange, "op") {
                operation = try readSignedInt64(bytes)
            } else if equalsLiteral(bytes, keyRange, "t") {
                let (valMajor, valArg) = try readHead(bytes)
                if valMajor == 3 {
                    let textRange = try readValidatedUTF8Range(bytes, length: valArg)
                    messageType = decodeString(bytes, textRange)
                } else {
                    try validateAfterHead(bytes, major: valMajor, arg: valArg, depth: 1)
                }
            } else {
                try skipCanonicalItem(bytes, depth: 1)
            }
        }

        guard let operation else {
            throw NetworkError.invalidResponse(description: "Missing or invalid 'op' in header")
        }
        return Header(operation: operation, messageType: messageType)
    }

    mutating func readErrorPayload(_ bytes: Span<UInt8>) throws -> EventStreamError {
        let (major, arg) = try readHead(bytes)
        guard major == 5 else {
            throw NetworkError.invalidResponse(description: "Error frame without an error name")
        }
        let pairCount = try checkedCount(arg)

        var errorName: String?
        var message: String?
        var prevKeyRange: Range<Int>?

        for _ in 0 ..< pairCount {
            let keyRange = try readMapKeyRange(bytes, previousKeyRange: &prevKeyRange)
            if equalsLiteral(bytes, keyRange, "error") {
                let (valMajor, valArg) = try readHead(bytes)
                if valMajor == 3 {
                    let textRange = try readValidatedUTF8Range(bytes, length: valArg)
                    errorName = decodeString(bytes, textRange)
                } else {
                    try validateAfterHead(bytes, major: valMajor, arg: valArg, depth: 1)
                }
            } else if equalsLiteral(bytes, keyRange, "message") {
                let (valMajor, valArg) = try readHead(bytes)
                if valMajor == 3 {
                    let textRange = try readValidatedUTF8Range(bytes, length: valArg)
                    message = decodeString(bytes, textRange)
                } else {
                    try validateAfterHead(bytes, major: valMajor, arg: valArg, depth: 1)
                }
            } else {
                try skipCanonicalItem(bytes, depth: 1)
            }
        }

        guard let errorName else {
            throw NetworkError.invalidResponse(description: "Error frame without an error name")
        }
        return EventStreamError(name: errorName, message: message)
    }

    mutating func readMessagePayloadAsJSON(
        _ bytes: Span<UInt8>,
        resolvedType: String,
        into out: inout [UInt8]
    ) throws -> Int64? {
        let (major, arg) = try readHead(bytes)
        guard major == 5 else {
            throw NetworkError.invalidResponse(description: "Payload is not a JSON object")
        }
        let pairCount = try checkedCount(arg)

        out.append(0x7B) // '{'
        appendJSONString(literal: "$type", to: &out)
        out.append(0x3A) // ':'
        appendJSONString(resolvedType, to: &out)

        var sequence: Int64?
        var prevKeyRange: Range<Int>?

        for _ in 0 ..< pairCount {
            let keyRange = try readMapKeyRange(bytes, previousKeyRange: &prevKeyRange)
            if equalsLiteral(bytes, keyRange, "$type") {
                // Top-level "$type" is overridden by the header's resolved type; still validate CBOR.
                try skipCanonicalItem(bytes, depth: 1)
                continue
            }

            out.append(0x2C) // ','
            appendJSONString(bytes, keyRange, to: &out)
            out.append(0x3A) // ':'

            if equalsLiteral(bytes, keyRange, "seq") {
                let (valMajor, valArg) = try readHead(bytes)
                if valMajor == 0 {
                    guard valArg <= UInt64(Int.max) else {
                        throw NetworkError.invalidResponse(
                            description: "CBOR unsigned integer \(valArg) exceeds Int.max"
                        )
                    }
                    let val = Int64(valArg)
                    sequence = val
                    appendDecimalInt64(val, to: &out)
                } else if valMajor == 1 {
                    guard valArg <= UInt64(Int64.max) else {
                        throw NetworkError.invalidResponse(
                            description: "CBOR negative integer argument \(valArg) exceeds Int64 boundary"
                        )
                    }
                    let val = -Int64(valArg) - 1
                    guard val >= Int64(Int.min), val <= Int64(Int.max) else {
                        throw NetworkError.invalidResponse(
                            description: "CBOR negative integer \(val) underflows Int.min"
                        )
                    }
                    sequence = val
                    appendDecimalInt64(val, to: &out)
                } else {
                    try emitJSONAfterHead(bytes, major: valMajor, arg: valArg, depth: 1, into: &out)
                }
            } else {
                try emitJSONItem(bytes, depth: 1, into: &out)
            }
        }

        out.append(0x7D) // '}'
        return sequence
    }

    // MARK: - Low-Level Canonical DAG-CBOR Primitives

    @inline(__always)
    private mutating func readHead(_ bytes: Span<UInt8>) throws -> (major: UInt8, arg: UInt64) {
        guard offset < bytes.count else {
            throw NetworkError.invalidResponse(description: "CBOR preflight failed: unexpected end of data")
        }
        let initial = bytes[offset]
        offset += 1
        let major = initial >> 5
        let addInfo = initial & 0x1F

        if addInfo < 24 {
            return (major, UInt64(addInfo))
        }
        switch addInfo {
        case 24:
            guard offset + 1 <= bytes.count else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: truncated 1-byte argument")
            }
            let v = UInt64(bytes[offset])
            offset += 1
            if major != 7, v < 24 {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: non-canonical 1-byte integer")
            }
            return (major, v)
        case 25:
            guard offset + 2 <= bytes.count else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: truncated 2-byte argument")
            }
            if major == 7 {
                throw NetworkError.invalidResponse(description: "Floating point not allowed in DAG-CBOR")
            }
            let v = (UInt64(bytes[offset]) << 8) | UInt64(bytes[offset + 1])
            offset += 2
            guard v >= 256 else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: non-canonical 2-byte integer")
            }
            return (major, v)
        case 26:
            guard offset + 4 <= bytes.count else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: truncated 4-byte argument")
            }
            if major == 7 {
                throw NetworkError.invalidResponse(description: "Floating point not allowed in DAG-CBOR")
            }
            let v = (UInt64(bytes[offset]) << 24)
                | (UInt64(bytes[offset + 1]) << 16)
                | (UInt64(bytes[offset + 2]) << 8)
                | UInt64(bytes[offset + 3])
            offset += 4
            guard v >= 65536 else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: non-canonical 4-byte integer")
            }
            return (major, v)
        case 27:
            guard offset + 8 <= bytes.count else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: truncated 8-byte argument")
            }
            if major == 7 {
                throw NetworkError.invalidResponse(description: "Floating point not allowed in DAG-CBOR")
            }
            let v = (UInt64(bytes[offset]) << 56)
                | (UInt64(bytes[offset + 1]) << 48)
                | (UInt64(bytes[offset + 2]) << 40)
                | (UInt64(bytes[offset + 3]) << 32)
                | (UInt64(bytes[offset + 4]) << 24)
                | (UInt64(bytes[offset + 5]) << 16)
                | (UInt64(bytes[offset + 6]) << 8)
                | UInt64(bytes[offset + 7])
            offset += 8
            guard v >= 4_294_967_296 else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: non-canonical 8-byte integer")
            }
            return (major, v)
        default:
            throw NetworkError.invalidResponse(description: "CBOR preflight failed: indefinite length or reserved additional info")
        }
    }

    @inline(__always)
    private func checkedCount(_ arg: UInt64) throws -> Int {
        guard arg <= UInt64(Int.max) else {
            throw NetworkError.invalidResponse(description: "CBOR container length overflow")
        }
        return Int(arg)
    }

    private mutating func readSignedInt64(_ bytes: Span<UInt8>) throws -> Int64 {
        let (major, arg) = try readHead(bytes)
        switch major {
        case 0:
            guard arg <= UInt64(Int64.max) else {
                throw NetworkError.invalidResponse(description: "Missing or invalid 'op' in header")
            }
            return Int64(arg)
        case 1:
            guard arg <= UInt64(Int64.max) else {
                throw NetworkError.invalidResponse(description: "Missing or invalid 'op' in header")
            }
            return -1 - Int64(arg)
        default:
            throw NetworkError.invalidResponse(description: "Missing or invalid 'op' in header")
        }
    }

    private mutating func readValidatedUTF8Range(_ bytes: Span<UInt8>, length arg: UInt64) throws -> Range<Int> {
        let count = try checkedCount(arg)
        guard count <= bytes.count - offset else {
            throw NetworkError.invalidResponse(description: "CBOR preflight failed: truncated UTF-8 string")
        }
        let range = offset ..< (offset + count)
        offset += count
        guard isValidUTF8(bytes, range) else {
            throw NetworkError.invalidResponse(description: "CBOR preflight failed: invalid UTF-8 string")
        }
        return range
    }

    private mutating func readMapKeyRange(
        _ bytes: Span<UInt8>,
        previousKeyRange: inout Range<Int>?
    ) throws -> Range<Int> {
        let (keyMajor, keyArg) = try readHead(bytes)
        guard keyMajor == 3 else {
            throw NetworkError.invalidResponse(description: "Non-string map key in CBOR")
        }
        let range = try readValidatedUTF8Range(bytes, length: keyArg)
        if let prev = previousKeyRange {
            guard isCanonicalKeyOrder(bytes, prev, range) else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: non-canonical or duplicate map keys")
            }
        }
        previousKeyRange = range
        return range
    }

    private mutating func skipCanonicalItem(_ bytes: Span<UInt8>, depth: Int) throws {
        guard depth <= Self.maxDepth else {
            throw NetworkError.invalidResponse(description: "CBOR preflight failed: maximum nesting depth exceeded")
        }
        let (major, arg) = try readHead(bytes)
        try validateAfterHead(bytes, major: major, arg: arg, depth: depth)
    }

    private mutating func validateAfterHead(
        _ bytes: Span<UInt8>,
        major: UInt8,
        arg: UInt64,
        depth: Int
    ) throws {
        switch major {
        case 0, 1:
            return
        case 2:
            let count = try checkedCount(arg)
            guard count <= bytes.count - offset else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: truncated byte string")
            }
            offset += count
        case 3:
            _ = try readValidatedUTF8Range(bytes, length: arg)
        case 4:
            guard depth < Self.maxDepth else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: maximum nesting depth exceeded")
            }
            let count = try checkedCount(arg)
            for _ in 0 ..< count {
                try skipCanonicalItem(bytes, depth: depth + 1)
            }
        case 5:
            guard depth < Self.maxDepth else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: maximum nesting depth exceeded")
            }
            let count = try checkedCount(arg)
            var prev: Range<Int>?
            for _ in 0 ..< count {
                _ = try readMapKeyRange(bytes, previousKeyRange: &prev)
                try skipCanonicalItem(bytes, depth: depth + 1)
            }
        case 6:
            guard arg == 42 else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: unsupported CBOR tag \(arg)")
            }
            _ = try readTag42CID(bytes)
        case 7:
            switch arg {
            case 20, 21, 22:
                return
            default:
                throw NetworkError.invalidResponse(description: "Unsupported CBOR simple value: \(arg)")
            }
        default:
            throw NetworkError.invalidResponse(description: "Invalid CBOR major type")
        }
    }

    private mutating func emitJSONItem(
        _ bytes: Span<UInt8>,
        depth: Int,
        into out: inout [UInt8]
    ) throws {
        guard depth <= Self.maxDepth else {
            throw NetworkError.invalidResponse(description: "CBOR preflight failed: maximum nesting depth exceeded")
        }
        let (major, arg) = try readHead(bytes)
        try emitJSONAfterHead(bytes, major: major, arg: arg, depth: depth, into: &out)
    }

    private mutating func emitJSONAfterHead(
        _ bytes: Span<UInt8>,
        major: UInt8,
        arg: UInt64,
        depth: Int,
        into out: inout [UInt8]
    ) throws {
        switch major {
        case 0:
            guard arg <= UInt64(Int.max) else {
                throw NetworkError.invalidResponse(
                    description: "CBOR unsigned integer \(arg) exceeds Int.max"
                )
            }
            appendDecimalInt64(Int64(arg), to: &out)

        case 1:
            guard arg <= UInt64(Int64.max) else {
                throw NetworkError.invalidResponse(
                    description: "CBOR negative integer argument \(arg) exceeds Int64 boundary"
                )
            }
            let int64Val = -Int64(arg) - 1
            guard int64Val >= Int64(Int.min), int64Val <= Int64(Int.max) else {
                throw NetworkError.invalidResponse(
                    description: "CBOR negative integer \(int64Val) underflows Int.min"
                )
            }
            appendDecimalInt64(int64Val, to: &out)

        case 2:
            let count = try checkedCount(arg)
            guard count <= bytes.count - offset else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: truncated byte string")
            }
            let range = offset ..< (offset + count)
            offset += count
            out.append(contentsOf: [0x7B, 0x22, 0x24, 0x62, 0x79, 0x74, 0x65, 0x73, 0x22, 0x3A, 0x22]) // {"$bytes":"
            appendBase64(bytes, range, to: &out)
            out.append(contentsOf: [0x22, 0x7D]) // "}

        case 3:
            let range = try readValidatedUTF8Range(bytes, length: arg)
            appendJSONString(bytes, range, to: &out)

        case 4:
            guard depth < Self.maxDepth else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: maximum nesting depth exceeded")
            }
            let count = try checkedCount(arg)
            out.append(0x5B) // '['
            for i in 0 ..< count {
                if i > 0 { out.append(0x2C) }
                try emitJSONItem(bytes, depth: depth + 1, into: &out)
            }
            out.append(0x5D) // ']'

        case 5:
            guard depth < Self.maxDepth else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: maximum nesting depth exceeded")
            }
            let count = try checkedCount(arg)
            out.append(0x7B) // '{'
            var prev: Range<Int>?
            for i in 0 ..< count {
                if i > 0 { out.append(0x2C) }
                let keyRange = try readMapKeyRange(bytes, previousKeyRange: &prev)
                appendJSONString(bytes, keyRange, to: &out)
                out.append(0x3A) // ':'
                try emitJSONItem(bytes, depth: depth + 1, into: &out)
            }
            out.append(0x7D) // '}'

        case 6:
            guard arg == 42 else {
                throw NetworkError.invalidResponse(description: "CBOR preflight failed: unsupported CBOR tag \(arg)")
            }
            let cid = try readTag42CID(bytes)
            out.append(contentsOf: [0x7B, 0x22, 0x24, 0x6C, 0x69, 0x6E, 0x6B, 0x22, 0x3A, 0x22]) // {"$link":"
            out.append(contentsOf: cid.string.utf8)
            out.append(contentsOf: [0x22, 0x7D]) // "}

        case 7:
            switch arg {
            case 20:
                out.append(contentsOf: [0x66, 0x61, 0x6C, 0x73, 0x65]) // false
            case 21:
                out.append(contentsOf: [0x74, 0x72, 0x75, 0x65]) // true
            case 22:
                out.append(contentsOf: [0x6E, 0x75, 0x6C, 0x6C]) // null
            default:
                throw NetworkError.invalidResponse(description: "Unsupported CBOR simple value: \(arg)")
            }

        default:
            throw NetworkError.invalidResponse(description: "Invalid CBOR major type")
        }
    }

    private mutating func readTag42CID(_ bytes: Span<UInt8>) throws -> CID {
        let (major, arg) = try readHead(bytes)
        guard major == 2 else {
            throw NetworkError.invalidResponse(description: "Invalid CID encoding")
        }
        let count = try checkedCount(arg)
        guard count > 1, count <= bytes.count - offset, bytes[offset] == 0x00 else {
            throw NetworkError.invalidResponse(description: "Invalid CID encoding")
        }
        let cidRange = (offset + 1) ..< (offset + count)
        offset += count
        return try bytes.extracting(cidRange).withUnsafeBytes { raw in
            try CID(bytes: RawSpan(_unsafeBytes: raw))
        }
    }

    // MARK: - Zero-Copy Byte Helpers & JSON Formatting

    @inline(__always)
    private func equalsLiteral(_ bytes: Span<UInt8>, _ range: Range<Int>, _ literal: StaticString) -> Bool {
        let len = range.count
        guard len == literal.utf8CodeUnitCount else { return false }
        let ptr = literal.utf8Start
        var i = 0
        while i < len {
            if bytes[range.lowerBound + i] != ptr[i] { return false }
            i += 1
        }
        return true
    }

    @inline(__always)
    private func isCanonicalKeyOrder(_ bytes: Span<UInt8>, _ lhs: Range<Int>, _ rhs: Range<Int>) -> Bool {
        if lhs.count != rhs.count {
            return lhs.count < rhs.count
        }
        var i = 0
        let count = lhs.count
        while i < count {
            let a = bytes[lhs.lowerBound + i]
            let b = bytes[rhs.lowerBound + i]
            if a != b { return a < b }
            i += 1
        }
        return false
    }

    private func isValidUTF8(_ bytes: Span<UInt8>, _ range: Range<Int>) -> Bool {
        var i = range.lowerBound
        let end = range.upperBound
        while i < end {
            let b0 = bytes[i]
            if b0 < 0x80 {
                i += 1
                continue
            }
            if b0 >= 0xC2 && b0 <= 0xDF {
                guard i + 1 < end, (bytes[i + 1] & 0xC0) == 0x80 else { return false }
                i += 2
            } else if b0 >= 0xE0 && b0 <= 0xEF {
                guard i + 2 < end else { return false }
                let b1 = bytes[i + 1]
                let b2 = bytes[i + 2]
                guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return false }
                if b0 == 0xE0 && b1 < 0xA0 { return false }
                if b0 == 0xED && b1 >= 0xA0 { return false }
                i += 3
            } else if b0 >= 0xF0 && b0 <= 0xF4 {
                guard i + 3 < end else { return false }
                let b1 = bytes[i + 1]
                let b2 = bytes[i + 2]
                let b3 = bytes[i + 3]
                guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return false }
                if b0 == 0xF0 && b1 < 0x90 { return false }
                if b0 == 0xF4 && b1 >= 0x90 { return false }
                i += 4
            } else {
                return false
            }
        }
        return true
    }

    private func decodeString(_ bytes: Span<UInt8>, _ range: Range<Int>) -> String {
        bytes.extracting(range).withUnsafeBufferPointer { buf in
            String(decoding: buf, as: UTF8.self)
        }
    }

    private func appendJSONString(literal: StaticString, to out: inout [UInt8]) {
        out.append(0x22)
        let ptr = literal.utf8Start
        for i in 0 ..< literal.utf8CodeUnitCount {
            out.append(ptr[i])
        }
        out.append(0x22)
    }

    private func appendJSONString(_ string: String, to out: inout [UInt8]) {
        withSyntaxSpan(string) { span in
            appendJSONString(span, 0 ..< span.count, to: &out)
        }
    }

    private func appendJSONString(_ bytes: Span<UInt8>, _ range: Range<Int>, to out: inout [UInt8]) {
        out.append(0x22) // '"'
        let hexPtr = Self.hexLower.utf8Start
        var runStart = range.lowerBound
        var i = range.lowerBound
        let end = range.upperBound

        while i < end {
            let b = bytes[i]
            if b == 0x22 || b == 0x5C || b < 0x20 {
                if runStart < i {
                    bytes.extracting(runStart ..< i).withUnsafeBufferPointer { out.append(contentsOf: $0) }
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
                    out.append(contentsOf: [
                        0x5C, 0x75, 0x30, 0x30,
                        hexPtr[Int(b >> 4)],
                        hexPtr[Int(b & 0x0F)],
                    ])
                }
                i += 1
                runStart = i
            } else {
                i += 1
            }
        }
        if runStart < end {
            bytes.extracting(runStart ..< end).withUnsafeBufferPointer { out.append(contentsOf: $0) }
        }
        out.append(0x22) // '"'
    }

    private func appendDecimalInt64(_ value: Int64, to out: inout [UInt8]) {
        if value == 0 {
            out.append(0x30)
            return
        }
        var magnitude: UInt64
        if value < 0 {
            out.append(0x2D) // '-'
            magnitude = value == Int64.min ? (UInt64(Int64.max) &+ 1) : UInt64(-value)
        } else {
            magnitude = UInt64(value)
        }
        withTemporaryAllocation(of: UInt8.self, capacity: 20) { buf in
            while magnitude > 0 {
                buf.append(UInt8(0x30 + (magnitude % 10)))
                magnitude /= 10
            }
            let digits = buf.span
            var j = digits.count - 1
            while j >= 0 {
                out.append(digits[j])
                j -= 1
            }
        }
    }

    private func appendBase64(_ bytes: Span<UInt8>, _ range: Range<Int>, to out: inout [UInt8]) {
        let count = range.count
        guard count > 0 else { return }
        let table = Self.base64Table.utf8Start
        out.reserveCapacity(out.count + ((count + 2) / 3) * 4)

        var i = range.lowerBound
        let end = range.upperBound
        let fullEnd = end - (count % 3)

        while i < fullEnd {
            let b0 = UInt32(bytes[i])
            let b1 = UInt32(bytes[i + 1])
            let b2 = UInt32(bytes[i + 2])
            let triple = (b0 << 16) | (b1 << 8) | b2
            out.append(table[Int((triple >> 18) & 0x3F)])
            out.append(table[Int((triple >> 12) & 0x3F)])
            out.append(table[Int((triple >> 6) & 0x3F)])
            out.append(table[Int(triple & 0x3F)])
            i += 3
        }

        let rem = end - i
        if rem == 1 {
            let b0 = UInt32(bytes[i])
            out.append(table[Int(b0 >> 2)])
            out.append(table[Int((b0 & 0x03) << 4)])
            out.append(0x3D) // '='
            out.append(0x3D) // '='
        } else if rem == 2 {
            let b0 = UInt32(bytes[i])
            let b1 = UInt32(bytes[i + 1])
            let pair = (b0 << 8) | b1
            out.append(table[Int((pair >> 10) & 0x3F)])
            out.append(table[Int((pair >> 4) & 0x3F)])
            out.append(table[Int((pair & 0x0F) << 2)])
            out.append(0x3D) // '='
        }
    }
}
