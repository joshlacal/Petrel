// Renders the parsed templates with Jinja's scoping: a `for` body and a macro call
// get their own scope, `if` does not, and a macro sees the top-level names of the
// template that defines it (imported without context, as `{% from %}` does).

public typealias TemplateFilter = (TemplateValue, [TemplateValue], [(String, TemplateValue)]) throws -> TemplateValue

final class Frame {
    var variables: [String: TemplateValue] = [:]
    let parent: Frame?

    init(parent: Frame?) { self.parent = parent }

    func lookup(_ name: String) -> TemplateValue? {
        var frame: Frame? = self
        while let current = frame {
            if let value = current.variables[name] { return value }
            frame = current.parent
        }
        return nil
    }
}

public final class Template {
    let name: String
    let body: [Node]

    init(name: String, source: String) throws {
        self.name = name
        var parser = StatementParser(pieces: try splitTemplate(source, name: name), template: name)
        body = try parser.parseBody(until: []).0
    }
}

public final class TemplateEnvironment {
    public var filters: [String: TemplateFilter] = [:]
    public var globals: [String: TemplateValue] = [:]
    let loader: (String) throws -> String
    var templates: [String: Template] = [:]
    var modules: [String: Frame] = [:]

    /// `loader` returns a template's source by name (a path under the templates directory).
    public init(loader: @escaping (String) throws -> String) {
        self.loader = loader
        installBuiltins()
    }

    public func template(named name: String) throws -> Template {
        if let cached = templates[name] { return cached }
        let template = try Template(name: name, source: try loader(name))
        templates[name] = template
        return template
    }

    public func render(_ name: String, context: TemplateDict) throws -> String {
        let root = Frame(parent: nil)
        for key in context.keys { root.variables[key] = context.storage[key] }
        var output = ""
        try execute(try template(named: name).body, frame: root, output: &output)
        return output
    }

    /// Top-level names of a template run without context, for `{% from ... import %}`.
    func module(_ name: String) throws -> Frame {
        if let cached = modules[name] { return cached }
        let frame = Frame(parent: nil)
        var discarded = ""
        try execute(try template(named: name).body, frame: frame, output: &discarded)
        modules[name] = frame
        return frame
    }

    // MARK: Statements

    func execute(_ nodes: [Node], frame: Frame, output: inout String) throws {
        for node in nodes {
            switch node {
            case let .text(text):
                output += text
            case let .output(expr):
                output += try evaluate(expr, frame).pythonString
            case let .ifChain(branches, otherwise):
                var matched = false
                for (condition, body) in branches where try evaluate(condition, frame).truthy {
                    try execute(body, frame: frame, output: &output)
                    matched = true
                    break
                }
                if !matched, let otherwise { try execute(otherwise, frame: frame, output: &output) }
            case let .forLoop(targets, iterable, condition, body, otherwise):
                try executeFor(targets: targets, iterable: iterable, condition: condition, body: body, otherwise: otherwise, frame: frame, output: &output)
            case let .set(target, expr):
                let value = try evaluate(expr, frame)
                switch target {
                case let .name(name):
                    frame.variables[name] = value
                case let .attribute(name, attribute):
                    guard case let .namespace(namespace) = frame.lookup(name) ?? globals[name] ?? .undefined(name) else {
                        throw TemplateError.runtime("cannot assign attribute on non-namespace object '\(name)'")
                    }
                    namespace.attributes[attribute] = value
                }
            case let .macro(name, parameters, body):
                frame.variables[name] = makeMacro(name: name, parameters: parameters, body: body, closure: frame)
            case let .fromImport(templateExpr, names):
                guard case let .string(templateName) = try evaluate(templateExpr, frame) else { throw TemplateError.runtime("import needs a template name") }
                let module = try module(templateName)
                for (imported, alias) in names {
                    guard let value = module.variables[imported] else { throw TemplateError.runtime("'\(templateName)' has no '\(imported)'") }
                    frame.variables[alias] = value
                }
            case let .include(templateExpr):
                guard case let .string(templateName) = try evaluate(templateExpr, frame) else { throw TemplateError.runtime("include needs a template name") }
                try execute(try template(named: templateName).body, frame: Frame(parent: frame), output: &output)
            }
        }
    }

    func executeFor(targets: [String], iterable: Expr, condition: Expr?, body: [Node], otherwise: [Node]?, frame: Frame, output: inout String) throws {
        var items = try evaluate(iterable, frame).iterated()
        func bind(_ item: TemplateValue, into scope: Frame) throws {
            if targets.count == 1 {
                scope.variables[targets[0]] = item
            } else {
                let parts = try item.iterated()
                guard parts.count == targets.count else { throw TemplateError.runtime("cannot unpack \(parts.count) values into \(targets.count) names") }
                for (target, part) in zip(targets, parts) { scope.variables[target] = part }
            }
        }
        if let condition {
            items = try items.filter { item in
                let scope = Frame(parent: frame)
                try bind(item, into: scope)
                return try evaluate(condition, scope).truthy
            }
        }
        if items.isEmpty {
            if let otherwise { try execute(otherwise, frame: frame, output: &output) }
            return
        }
        for (index, item) in items.enumerated() {
            let scope = Frame(parent: frame)
            try bind(item, into: scope)
            let loop = TemplateDict()
            loop["index0"] = .int(index)
            loop["index"] = .int(index + 1)
            loop["revindex0"] = .int(items.count - index - 1)
            loop["revindex"] = .int(items.count - index)
            loop["first"] = .bool(index == 0)
            loop["last"] = .bool(index == items.count - 1)
            loop["length"] = .int(items.count)
            loop["previtem"] = index > 0 ? items[index - 1] : .undefined("previtem")
            loop["nextitem"] = index + 1 < items.count ? items[index + 1] : .undefined("nextitem")
            scope.variables["loop"] = .dict(loop)
            try execute(body, frame: scope, output: &output)
        }
    }

    func makeMacro(name: String, parameters: [(String, Expr?)], body: [Node], closure: Frame) -> TemplateValue {
        .callable(TemplateCallable(name: name) { [unowned self] args, kwargs in
            guard args.count <= parameters.count else { throw TemplateError.runtime("macro '\(name)' takes \(parameters.count) arguments, got \(args.count)") }
            let scope = Frame(parent: closure)
            for (index, (parameter, _)) in parameters.enumerated() where index < args.count {
                scope.variables[parameter] = args[index]
            }
            for (key, value) in kwargs {
                guard parameters.contains(where: { $0.0 == key }) else { throw TemplateError.runtime("macro '\(name)' has no parameter '\(key)'") }
                scope.variables[key] = value
            }
            for (parameter, defaultValue) in parameters where scope.variables[parameter] == nil {
                scope.variables[parameter] = try defaultValue.map { try self.evaluate($0, scope) } ?? .undefined(parameter)
            }
            var output = ""
            try self.execute(body, frame: scope, output: &output)
            return .string(output)
        })
    }

    // MARK: Expressions

    func evaluate(_ expr: Expr, _ frame: Frame) throws -> TemplateValue {
        switch expr {
        case let .constant(value):
            return value
        case let .name(name):
            return frame.lookup(name) ?? globals[name] ?? .undefined(name)
        case let .list(items):
            return .list(try items.map { try evaluate($0, frame) })
        case let .tuple(items):
            return .tuple(try items.map { try evaluate($0, frame) })
        case let .dict(pairs):
            let dict = TemplateDict()
            for (key, value) in pairs {
                guard case let .string(name) = try evaluate(key, frame) else { throw TemplateError.runtime("dict keys must be strings") }
                dict[name] = try evaluate(value, frame)
            }
            return .dict(dict)
        case let .attribute(base, name):
            return try attribute(try evaluate(base, frame), name)
        case let .item(base, index):
            return try item(try evaluate(base, frame), try evaluate(index, frame))
        case let .call(callee, args, kwargs):
            let arguments = try args.map { try evaluate($0, frame) }
            let keywords = try kwargs.map { ($0.0, try evaluate($0.1, frame)) }
            if case let .attribute(base, method) = callee {
                let receiver = try evaluate(base, frame)
                if let result = try callMethod(receiver, method, arguments, keywords) { return result }
            }
            guard case let .callable(function) = try evaluate(callee, frame) else { throw TemplateError.runtime("\(callee) is not callable") }
            return try function.call(arguments, keywords)
        case let .filter(base, name, args, kwargs):
            guard let filter = filters[name] else { throw TemplateError.runtime("no filter named '\(name)'") }
            return try filter(try evaluate(base, frame), try args.map { try evaluate($0, frame) }, try kwargs.map { ($0.0, try evaluate($0.1, frame)) })
        case let .test(base, name, args, negated):
            let result = try test(try evaluate(base, frame), name, try args.map { try evaluate($0, frame) })
            return .bool(result != negated)
        case let .not(operand):
            return .bool(!(try evaluate(operand, frame).truthy))
        case let .negate(operand):
            guard let value = try evaluate(operand, frame).intValue else { throw TemplateError.runtime("bad operand for unary -") }
            return .int(-value)
        case let .and(left, right):
            let value = try evaluate(left, frame)
            return value.truthy ? try evaluate(right, frame) : value
        case let .or(left, right):
            let value = try evaluate(left, frame)
            return value.truthy ? value : try evaluate(right, frame)
        case let .binary(op, left, right):
            return try binary(op, try evaluate(left, frame), try evaluate(right, frame))
        case let .concat(parts):
            return .string(try parts.map { try evaluate($0, frame).pythonString }.joined())
        case let .compare(first, operations):
            var left = try evaluate(first, frame)
            for (op, rightExpr) in operations {
                let right = try evaluate(rightExpr, frame)
                guard try compare(op, left, right) else { return .bool(false) }
                left = right
            }
            return .bool(true)
        case let .conditional(then, condition, otherwise):
            if try evaluate(condition, frame).truthy { return try evaluate(then, frame) }
            return try otherwise.map { try evaluate($0, frame) } ?? .undefined("conditional")
        }
    }

    func attribute(_ value: TemplateValue, _ name: String) throws -> TemplateValue {
        switch value {
        case let .undefined(missing):
            throw TemplateError.runtime("'\(missing)' is undefined (reading .\(name))")
        case let .dict(dict):
            return dict[name] ?? .undefined(name)
        case let .namespace(namespace):
            return namespace.attributes[name] ?? .undefined(name)
        default:
            return .undefined(name)
        }
    }

    func item(_ value: TemplateValue, _ index: TemplateValue) throws -> TemplateValue {
        switch (value, index) {
        case let (.undefined(missing), _):
            throw TemplateError.runtime("'\(missing)' is undefined (subscript)")
        case let (.dict(dict), .string(key)):
            return dict[key] ?? .undefined(key)
        case let (.list(list), .int(i)):
            let position = i < 0 ? list.items.count + i : i
            return list.items.indices.contains(position) ? list.items[position] : .undefined("[\(i)]")
        case let (.tuple(items), .int(i)):
            let position = i < 0 ? items.count + i : i
            return items.indices.contains(position) ? items[position] : .undefined("[\(i)]")
        case let (.string(text), .int(i)):
            let chars = Array(text)
            let position = i < 0 ? chars.count + i : i
            return chars.indices.contains(position) ? .string(String(chars[position])) : .undefined("[\(i)]")
        case let (_, .string(key)):
            return try attribute(value, key)
        default:
            return .undefined("item")
        }
    }

    func callMethod(_ receiver: TemplateValue, _ method: String, _ args: [TemplateValue], _ kwargs: [(String, TemplateValue)]) throws -> TemplateValue? {
        switch receiver {
        case let .list(list):
            switch method {
            case "append":
                list.items.append(args[0])
                return TemplateValue.none
            default:
                return nil
            }
        case let .dict(dict):
            switch method {
            case "items": return .list(dict.keys.map { .tuple([.string($0), dict.storage[$0]!]) })
            case "keys": return .list(dict.keys.map { .string($0) })
            case "values": return .list(dict.keys.map { dict.storage[$0]! })
            case "get":
                guard case let .string(key) = args[0] else { return args.count > 1 ? args[1] : TemplateValue.none }
                return dict[key] ?? (args.count > 1 ? args[1] : TemplateValue.none)
            default: return nil
            }
        case let .string(text):
            switch method {
            case "lower": return .string(text.lowercased())
            case "upper": return .string(text.uppercased())
            case "strip": return .string(String(text.drop(while: \.isWhitespace).reversed().drop(while: \.isWhitespace).reversed()))
            case "startswith": return .bool(text.hasPrefix(args[0].pythonString))
            case "endswith": return .bool(text.hasSuffix(args[0].pythonString))
            case "replace": return .string(text.replacingOccurrences(of: args[0].pythonString, with: args[1].pythonString))
            default: return nil
            }
        default:
            return nil
        }
    }

    func binary(_ op: String, _ left: TemplateValue, _ right: TemplateValue) throws -> TemplateValue {
        switch (op, left, right) {
        case let ("+", .string(a), .string(b)): return .string(a + b)
        case let ("+", .list(a), .list(b)): return .list(a.items + b.items)
        case let ("*", .string(a), .int(b)): return .string(String(repeating: a, count: max(b, 0)))
        default: break
        }
        guard let a = left.intValue, let b = right.intValue else {
            throw TemplateError.runtime("unsupported operands for \(op): \(left.typeName) and \(right.typeName)")
        }
        switch op {
        case "+": return .int(a + b)
        case "-": return .int(a - b)
        case "*": return .int(a * b)
        case "**": return .int(Int(pow(Double(a), Double(b))))
        case "//":
            guard b != 0 else { throw TemplateError.runtime("integer division by zero") }
            let quotient = a / b
            return .int((a % b != 0 && (a < 0) != (b < 0)) ? quotient - 1 : quotient)
        case "%":
            guard b != 0 else { throw TemplateError.runtime("modulo by zero") }
            let remainder = a % b
            return .int(remainder != 0 && (remainder < 0) != (b < 0) ? remainder + b : remainder)
        default:
            throw TemplateError.runtime("unsupported operator \(op)")
        }
    }

    func compare(_ op: String, _ left: TemplateValue, _ right: TemplateValue) throws -> Bool {
        switch op {
        case "==": return left.pythonEquals(right)
        case "!=": return !left.pythonEquals(right)
        case "in", "notin":
            let contained: Bool
            switch right {
            case let .string(text): contained = text.contains(left.pythonString)
            case let .dict(dict): contained = left.stringValue.map { dict[$0] != nil } ?? false
            case .undefined: contained = false
            default: contained = try right.iterated().contains { $0.pythonEquals(left) }
            }
            return op == "in" ? contained : !contained
        default:
            let ordering: Int
            if let a = left.intValue, let b = right.intValue {
                ordering = a < b ? -1 : (a > b ? 1 : 0)
            } else if case let .string(a) = left, case let .string(b) = right {
                let x = Array(a.unicodeScalars).map(\.value), y = Array(b.unicodeScalars).map(\.value)
                ordering = x.lexicographicallyPrecedes(y) ? -1 : (x == y ? 0 : 1)
            } else {
                throw TemplateError.runtime("cannot order \(left.typeName) and \(right.typeName)")
            }
            switch op {
            case "<": return ordering < 0
            case "<=": return ordering <= 0
            case ">": return ordering > 0
            default: return ordering >= 0
            }
        }
    }

    func test(_ value: TemplateValue, _ name: String, _ args: [TemplateValue]) throws -> Bool {
        switch name {
        case "none": return value.isNone
        case "defined": return !value.isUndefined
        case "undefined": return value.isUndefined
        case "string": if case .string = value { return true } else { return false }
        case "number": return value.intValue != nil && !{ if case .bool = value { return true } else { return false } }()
        case "mapping": if case .dict = value { return true } else { return false }
        case "true": if case .bool(true) = value { return true } else { return false }
        case "false": if case .bool(false) = value { return true } else { return false }
        case "sameas": return value.pythonEquals(args[0])
        case "equalto", "eq": return value.pythonEquals(args[0])
        case "in": return try compare("in", value, args[0])
        default: throw TemplateError.runtime("no test named '\(name)'")
        }
    }

    // MARK: Builtins

    func installBuiltins() {
        filters["length"] = { value, _, _ in
            switch value {
            case let .string(text): .int(text.count)
            case let .dict(dict): .int(dict.count)
            case .undefined: .int(0)
            default: .int(try value.iterated().count)
            }
        }
        filters["count"] = filters["length"]
        filters["list"] = { value, _, _ in .list(try value.iterated()) }
        filters["selectattr"] = { [unowned self] value, args, _ in
            guard case let .string(attribute) = args.first else { throw TemplateError.runtime("selectattr needs an attribute name") }
            let testName = args.count > 1 ? args[1].pythonString : nil
            return .list(try value.iterated().filter { item in
                let field = try self.attribute(item, attribute)
                guard let testName else { return field.truthy }
                return try self.test(field, testName, Array(args.dropFirst(2)))
            })
        }
        filters["rejectattr"] = { [unowned self] value, args, _ in
            guard case let .string(attribute) = args.first else { throw TemplateError.runtime("rejectattr needs an attribute name") }
            return .list(try value.iterated().filter { !(try self.attribute($0, attribute).truthy) })
        }
        filters["join"] = { value, args, _ in
            .string(try value.iterated().map(\.pythonString).joined(separator: args.first?.pythonString ?? ""))
        }
        filters["lower"] = { value, _, _ in .string(value.pythonString.lowercased()) }
        filters["upper"] = { value, _, _ in .string(value.pythonString.uppercased()) }
        filters["string"] = { value, _, _ in .string(value.pythonString) }
        filters["default"] = { value, args, _ in value.isUndefined ? (args.first ?? .string("")) : value }
        filters["first"] = { value, _, _ in try value.iterated().first ?? .undefined("first") }
        filters["last"] = { value, _, _ in try value.iterated().last ?? .undefined("last") }

        globals["range"] = .callable(TemplateCallable(name: "range") { args, _ in
            let bounds = args.compactMap(\.intValue)
            switch bounds.count {
            case 1: return .list((0 ..< max(bounds[0], 0)).map { .int($0) })
            case 2: return .list((bounds[0] ..< max(bounds[1], bounds[0])).map { .int($0) })
            default: throw TemplateError.runtime("range takes one or two integers")
            }
        })
        globals["namespace"] = .callable(TemplateCallable(name: "namespace") { _, kwargs in
            .namespace(TemplateNamespace(Dictionary(kwargs, uniquingKeysWith: { _, last in last })))
        })
        globals["dict"] = .callable(TemplateCallable(name: "dict") { _, kwargs in
            let dict = TemplateDict()
            for (key, value) in kwargs { dict[key] = value }
            return .dict(dict)
        })
    }
}

import Foundation
