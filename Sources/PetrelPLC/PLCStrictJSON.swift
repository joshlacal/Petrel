import Foundation
import PetrelCrypto

/// Structural JSON validation applied before `JSONSerialization`: rejects
/// duplicate object keys, trailing data and hostile nesting depth.
enum StrictJSON {
    static func validate(_ data: Data) throws {
        do {
            try PetrelCrypto.StrictJSON.validate(data)
        } catch let error as PetrelCryptoError {
            throw mapError(error)
        } catch {
            throw PetrelPLCError.malformed("PLC JSON is malformed")
        }
    }

    private static func mapError(_ error: PetrelCryptoError) -> PetrelPLCError {
        guard case let .malformed(reason) = error else {
            return .malformed("PLC JSON is malformed")
        }
        switch reason {
        case "JSON exceeds maximum nesting depth":
            return .malformed("PLC JSON exceeds maximum nesting depth")
        case "duplicate JSON member":
            return .malformed("PLC JSON contains a duplicate map key")
        default:
            return .malformed("PLC JSON is malformed")
        }
    }
}
