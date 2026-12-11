import PetrelGenModel
import PetrelGenTemplate

extension TemplateValue {
    /// A template value from JSON, reading `{"__tuple__": [...]}` as a Python tuple (the form the
    /// render recordings use) and every number as an integer.
    public init(json: JSONValue) throws {
        switch json {
        case let .string(text): self = .string(text)
        case let .bool(flag): self = .bool(flag)
        case .null: self = .none
        case let .number(text):
            guard let value = Int(text) else { throw TemplateError.runtime("non-integer number \(text) in a template context") }
            self = .int(value)
        case let .array(items): self = .list(try items.map(TemplateValue.init(json:)))
        case let .object(object):
            if object.entries.count == 1, object.entries[0].key == "__tuple__", case let .array(items) = object.entries[0].value {
                self = .tuple(try items.map(TemplateValue.init(json:)))
                return
            }
            let dict = TemplateDict()
            for (key, value) in object.entries { dict[key] = try TemplateValue(json: value) }
            self = .dict(dict)
        }
    }
}
