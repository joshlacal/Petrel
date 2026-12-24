import Foundation
import PetrelCore

/// Default fallback DAG-CBOR intermediate value synthesis for HTTP-only `ATProtocolCodable` /
/// `ATProtocolValue` structs that omit a generated `toCBORValue()` implementation.
public extension ATProtocolCodable {
    @inline(never)
    @_optimize(size)
    func toCBORValue() throws -> Any {
        let jsonData = try PetrelJSON.encode(self)
        let rawData = try _PetrelPureDecodeScope.$current.withValue(nil) {
            try _PetrelNewCodableStrictScope.withoutStrict {
                try PetrelJSON.decode(ATProtoData.self, from: jsonData)
            }
        }
        return try rawData.toCBORValue()
    }
}
