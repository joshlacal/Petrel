/// Why a Lexicon set, a manifest or a generation request was refused.
public enum LexiconModelError: Error, Equatable, CustomStringConvertible {
    case duplicateKey(String)
    case invalidDocument(path: String, reason: String)
    case invalidLexicon(String)
    case invalidManifest(String)
    case duplicateTarget(String)

    public var description: String {
        switch self {
        case let .duplicateKey(key): "duplicate JSON key \(key.debugDescription)"
        case let .invalidDocument(path, reason): "\(path): \(reason)"
        case let .invalidLexicon(reason): reason
        case let .invalidManifest(reason): "manifest: \(reason)"
        case let .duplicateTarget(path): "duplicate generated target: \(path)"
        }
    }
}
