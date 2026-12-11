// A value inside a template: the subset of Python objects that Jinja templates in
// `generator/templates/` read, with Python's truthiness, equality and `str()`.

public final class TemplateList: @unchecked Sendable {
    public var items: [TemplateValue]
    public init(_ items: [TemplateValue] = []) { self.items = items }
}

/// Insertion-ordered string-keyed mapping (a Python `dict` with `str` keys).
public final class TemplateDict: @unchecked Sendable {
    public private(set) var keys: [String] = []
    public private(set) var storage: [String: TemplateValue] = [:]

    public init() {}

    public init(_ pairs: KeyValuePairs<String, TemplateValue>) {
        for (key, value) in pairs { self[key] = value }
    }

    public subscript(key: String) -> TemplateValue? {
        get { storage[key] }
        set {
            if let newValue {
                if storage.updateValue(newValue, forKey: key) == nil { keys.append(key) }
            } else if storage.removeValue(forKey: key) != nil {
                keys.removeAll { $0 == key }
            }
        }
    }

    public var count: Int { keys.count }
}

/// Jinja's `namespace(...)`: attributes that a `{% set ns.x = ... %}` can change from
/// inside a loop.
public final class TemplateNamespace: @unchecked Sendable {
    public var attributes: [String: TemplateValue]
    public init(_ attributes: [String: TemplateValue]) { self.attributes = attributes }
}

public struct TemplateCallable: @unchecked Sendable {
    public let name: String
    public let call: ([TemplateValue], [(String, TemplateValue)]) throws -> TemplateValue
    public init(name: String, call: @escaping ([TemplateValue], [(String, TemplateValue)]) throws -> TemplateValue) {
        self.name = name
        self.call = call
    }
}

public enum TemplateValue: @unchecked Sendable {
    case undefined(String)
    case none
    case bool(Bool)
    case int(Int)
    case string(String)
    case list(TemplateList)
    case tuple([TemplateValue])
    case dict(TemplateDict)
    case namespace(TemplateNamespace)
    case callable(TemplateCallable)

    public static func list(_ items: [TemplateValue]) -> TemplateValue { .list(TemplateList(items)) }

    public var isUndefined: Bool {
        if case .undefined = self { return true }
        return false
    }

    public var isNone: Bool {
        if case .none = self { return true }
        return false
    }

    /// Python truthiness.
    public var truthy: Bool {
        switch self {
        case .undefined, .none: false
        case let .bool(value): value
        case let .int(value): value != 0
        case let .string(value): !value.isEmpty
        case let .list(list): !list.items.isEmpty
        case let .tuple(items): !items.isEmpty
        case let .dict(dict): dict.count > 0
        case .namespace, .callable: true
        }
    }

    /// Elements when iterated (`for x in value`, `| list`).
    public func iterated() throws -> [TemplateValue] {
        switch self {
        case .undefined: return []
        case let .list(list): return list.items
        case let .tuple(items): return items
        case let .dict(dict): return dict.keys.map { .string($0) }
        case let .string(text): return text.map { .string(String($0)) }
        default: throw TemplateError.runtime("\(typeName) is not iterable")
        }
    }

    public var typeName: String {
        switch self {
        case .undefined: "Undefined"
        case .none: "NoneType"
        case .bool: "bool"
        case .int: "int"
        case .string: "str"
        case .list: "list"
        case .tuple: "tuple"
        case .dict: "dict"
        case .namespace: "Namespace"
        case .callable: "function"
        }
    }

    /// Python `str()`.
    public var pythonString: String {
        switch self {
        case .undefined: ""
        case .none: "None"
        case let .bool(value): value ? "True" : "False"
        case let .int(value): String(value)
        case let .string(value): value
        default: pythonRepr
        }
    }

    /// Python `repr()`, for the containers a template might print.
    public var pythonRepr: String {
        switch self {
        case let .string(value):
            let quote: Character = value.contains("'") && !value.contains("\"") ? "\"" : "'"
            var out = String(quote)
            for scalar in value.unicodeScalars {
                switch scalar {
                case "\\": out += "\\\\"
                case "\n": out += "\\n"
                case "\r": out += "\\r"
                case "\t": out += "\\t"
                default:
                    if Character(scalar) == quote { out += "\\" + String(quote) } else { out.unicodeScalars.append(scalar) }
                }
            }
            out.append(quote)
            return out
        case let .list(list): return "[" + list.items.map(\.pythonRepr).joined(separator: ", ") + "]"
        case let .tuple(items):
            return items.count == 1 ? "(" + items[0].pythonRepr + ",)" : "(" + items.map(\.pythonRepr).joined(separator: ", ") + ")"
        case let .dict(dict):
            return "{" + dict.keys.map { TemplateValue.string($0).pythonRepr + ": " + dict.storage[$0]!.pythonRepr }.joined(separator: ", ") + "}"
        case .namespace: return "<Namespace>"
        case let .callable(callable): return "<function \(callable.name)>"
        default: return pythonString
        }
    }

    /// Python `==`.
    public func pythonEquals(_ other: TemplateValue) -> Bool {
        switch (self, other) {
        case (.undefined, .undefined), (.none, .none): return true
        case let (.string(a), .string(b)): return a == b
        case let (.bool(a), .bool(b)): return a == b
        case let (.int(a), .int(b)): return a == b
        case let (.bool(a), .int(b)), let (.int(b), .bool(a)): return (a ? 1 : 0) == b
        case let (.list(a), .list(b)): return a.items.count == b.items.count && zip(a.items, b.items).allSatisfy { $0.pythonEquals($1) }
        case let (.tuple(a), .tuple(b)): return a.count == b.count && zip(a, b).allSatisfy { $0.pythonEquals($1) }
        case let (.dict(a), .dict(b)):
            return a.count == b.count && a.keys.allSatisfy { key in b.storage[key].map { a.storage[key]!.pythonEquals($0) } ?? false }
        case let (.namespace(a), .namespace(b)): return a === b
        default: return false
        }
    }

    public var intValue: Int? {
        switch self {
        case let .int(value): value
        case let .bool(value): value ? 1 : 0
        default: nil
        }
    }

    public var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    /// Item or attribute of a mapping-like value, Undefined when missing.
    public subscript(key: String) -> TemplateValue {
        switch self {
        case let .dict(dict): dict[key] ?? .undefined(key)
        case let .namespace(namespace): namespace.attributes[key] ?? .undefined(key)
        default: .undefined(key)
        }
    }
}

public enum TemplateError: Error, CustomStringConvertible {
    case syntax(String, template: String, line: Int)
    case runtime(String)
    case notFound(String)

    public var description: String {
        switch self {
        case let .syntax(message, template, line): "\(template):\(line): \(message)"
        case let .runtime(message): message
        case let .notFound(name): "template not found: \(name)"
        }
    }
}
