// Parser for the Jinja subset that `generator/templates/` uses, following
// jinja2/lexer.py and jinja2/parser.py: the same whitespace control (`{%-`, `-%}`),
// the same operator precedence, and the default environment's options (no
// trim_blocks, no lstrip_blocks, the template's last newline dropped).

indirect enum Expr {
    case constant(TemplateValue)
    case name(String)
    case list([Expr])
    case tuple([Expr])
    case dict([(Expr, Expr)])
    case attribute(Expr, String)
    case item(Expr, Expr)
    case call(Expr, [Expr], [(String, Expr)])
    case filter(Expr, String, [Expr], [(String, Expr)])
    case test(Expr, String, [Expr], negated: Bool)
    case not(Expr)
    case negate(Expr)
    case and(Expr, Expr)
    case or(Expr, Expr)
    case binary(String, Expr, Expr)
    case concat([Expr])
    case compare(Expr, [(String, Expr)])
    case conditional(then: Expr, condition: Expr, otherwise: Expr?)
}

enum SetTarget {
    case name(String)
    case attribute(String, String)
}

indirect enum Node {
    case text(String)
    case output(Expr)
    case ifChain([(Expr, [Node])], otherwise: [Node]?)
    case forLoop(targets: [String], iterable: Expr, condition: Expr?, body: [Node], otherwise: [Node]?)
    case set(SetTarget, Expr)
    case macro(name: String, parameters: [(String, Expr?)], body: [Node])
    case fromImport(template: Expr, names: [(String, String)])
    case include(Expr)
}

// MARK: - Template source → text and tag pieces

struct Piece {
    enum Kind { case text, output, statement }
    var kind: Kind
    var content: String
    var line: Int
    var stripBefore = false
    var stripAfter = false
}

func splitTemplate(_ rawSource: String, name: String) throws -> [Piece] {
    var source = rawSource.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    if source.hasSuffix("\n") { source.removeLast() }
    let bytes = Array(source.utf8)
    var pieces: [Piece] = []
    var index = 0
    var textStart = 0
    var scanned = 0
    var scannedLine = 1

    func lineAt(_ position: Int) -> Int {
        while scanned < position {
            if bytes[scanned] == 0x0A { scannedLine += 1 }
            scanned += 1
        }
        return scannedLine
    }

    func flushText(upTo end: Int) {
        if end > textStart {
            pieces.append(Piece(kind: .text, content: String(decoding: bytes[textStart ..< end], as: UTF8.self), line: lineAt(textStart)))
        }
    }

    while index < bytes.count - 1 {
        guard bytes[index] == UInt8(ascii: "{") else { index += 1; continue }
        let next = bytes[index + 1]
        guard next == UInt8(ascii: "{") || next == UInt8(ascii: "%") || next == UInt8(ascii: "#") else { index += 1; continue }
        flushText(upTo: index)
        let line = lineAt(index)
        var cursor = index + 2
        if next == UInt8(ascii: "#") {
            while cursor < bytes.count - 1, !(bytes[cursor] == UInt8(ascii: "#") && bytes[cursor + 1] == UInt8(ascii: "}")) { cursor += 1 }
            guard cursor < bytes.count - 1 else { throw TemplateError.syntax("unterminated comment", template: name, line: line) }
            let stripBefore = bytes[index + 2] == UInt8(ascii: "-")
            let stripAfter = bytes[cursor - 1] == UInt8(ascii: "-")
            pieces.append(Piece(kind: .statement, content: "", line: line, stripBefore: stripBefore, stripAfter: stripAfter))
            index = cursor + 2
            textStart = index
            continue
        }
        let close = next == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "%")
        var stripBefore = false
        if cursor < bytes.count, bytes[cursor] == UInt8(ascii: "-") { stripBefore = true; cursor += 1 } else if cursor < bytes.count, bytes[cursor] == UInt8(ascii: "+") { cursor += 1 }
        let contentStart = cursor
        var quote: UInt8?
        var end = -1
        while cursor < bytes.count {
            let byte = bytes[cursor]
            if let q = quote {
                if byte == UInt8(ascii: "\\") { cursor += 2; continue }
                if byte == q { quote = nil }
                cursor += 1
                continue
            }
            if byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\"") { quote = byte; cursor += 1; continue }
            if byte == close, cursor + 1 < bytes.count, bytes[cursor + 1] == UInt8(ascii: "}") { end = cursor; break }
            cursor += 1
        }
        guard end >= 0 else { throw TemplateError.syntax("unterminated tag", template: name, line: line) }
        var contentEnd = end
        var stripAfter = false
        if contentEnd > contentStart, bytes[contentEnd - 1] == UInt8(ascii: "-") { stripAfter = true; contentEnd -= 1 } else if contentEnd > contentStart, bytes[contentEnd - 1] == UInt8(ascii: "+") { contentEnd -= 1 }
        let content = String(decoding: bytes[contentStart ..< contentEnd], as: UTF8.self)
        pieces.append(Piece(kind: close == UInt8(ascii: "}") ? .output : .statement, content: content, line: line, stripBefore: stripBefore, stripAfter: stripAfter))
        index = end + 2
        textStart = index
    }
    flushText(upTo: bytes.count)

    // Whitespace control: `{%-` strips the text before the tag, `-%}` the text after it.
    for i in pieces.indices where pieces[i].kind != .text {
        if pieces[i].stripBefore, i > 0, pieces[i - 1].kind == .text {
            while let last = pieces[i - 1].content.last, last.isWhitespace { pieces[i - 1].content.removeLast() }
        }
        if pieces[i].stripAfter, i + 1 < pieces.count, pieces[i + 1].kind == .text {
            pieces[i + 1].content = String(pieces[i + 1].content.drop(while: \.isWhitespace))
        }
    }
    // A comment is only whitespace control.
    return pieces.filter { !($0.kind == .statement && $0.content.isEmpty) && !($0.kind == .text && $0.content.isEmpty) }
}

// MARK: - Expression tokens

enum Token: Equatable {
    case name(String)
    case string(String)
    case integer(Int)
    case op(String)
    case end
}

func tokenize(_ text: String, template: String, line: Int) throws -> [Token] {
    let chars = Array(text.unicodeScalars)
    var tokens: [Token] = []
    var i = 0
    let twoOps: Set<String> = ["//", "**", "==", "!=", "<=", ">="]
    let oneOps: Set<Character> = ["(", ")", "[", "]", "{", "}", ".", ",", "|", "~", "+", "-", "*", "/", "%", "<", ">", "=", ":"]
    while i < chars.count {
        let c = chars[i]
        if c.properties.isWhitespace { i += 1; continue }
        if c == "'" || c == "\"" {
            var value = ""
            var j = i + 1
            var closed = false
            while j < chars.count {
                let d = chars[j]
                if d == "\\", j + 1 < chars.count {
                    let e = chars[j + 1]
                    switch e {
                    case "n": value += "\n"
                    case "t": value += "\t"
                    case "r": value += "\r"
                    case "0": value += "\0"
                    case "\\": value += "\\"
                    case "'": value += "'"
                    case "\"": value += "\""
                    default: value += "\\"; value.unicodeScalars.append(e)
                    }
                    j += 2
                    continue
                }
                if d == c { closed = true; break }
                value.unicodeScalars.append(d)
                j += 1
            }
            guard closed else { throw TemplateError.syntax("unterminated string", template: template, line: line) }
            tokens.append(.string(value))
            i = j + 1
            continue
        }
        if c.properties.isAlphabetic || c == "_" {
            var j = i
            while j < chars.count, chars[j].properties.isAlphabetic || chars[j] == "_" || ("0" ... "9").contains(chars[j]) { j += 1 }
            tokens.append(.name(String(String.UnicodeScalarView(chars[i ..< j]))))
            i = j
            continue
        }
        if ("0" ... "9").contains(c) {
            var j = i
            while j < chars.count, ("0" ... "9").contains(chars[j]) || chars[j] == "_" { j += 1 }
            let digits = String(String.UnicodeScalarView(chars[i ..< j])).replacingOccurrences(of: "_", with: "")
            guard let value = Int(digits) else { throw TemplateError.syntax("bad number \(digits)", template: template, line: line) }
            tokens.append(.integer(value))
            i = j
            continue
        }
        if i + 1 < chars.count {
            let pair = String(String.UnicodeScalarView([c, chars[i + 1]]))
            if twoOps.contains(pair) { tokens.append(.op(pair)); i += 2; continue }
        }
        if oneOps.contains(Character(c)) { tokens.append(.op(String(Character(c)))); i += 1; continue }
        throw TemplateError.syntax("unexpected character \(c)", template: template, line: line)
    }
    tokens.append(.end)
    return tokens
}

// MARK: - Expression parser (jinja2/parser.py)

struct ExpressionParser {
    var tokens: [Token]
    var position = 0
    let template: String
    let line: Int

    init(_ text: String, template: String, line: Int) throws {
        tokens = try tokenize(text, template: template, line: line)
        self.template = template
        self.line = line
    }

    var current: Token { tokens[position] }
    var peek: Token { position + 1 < tokens.count ? tokens[position + 1] : .end }

    mutating func advance() { if position < tokens.count - 1 { position += 1 } }

    func fail(_ message: String) -> TemplateError { .syntax(message, template: template, line: line) }

    mutating func skip(name: String) -> Bool {
        if current == .name(name) { advance(); return true }
        return false
    }

    mutating func skip(op: String) -> Bool {
        if current == .op(op) { advance(); return true }
        return false
    }

    mutating func expect(op: String) throws {
        guard skip(op: op) else { throw fail("expected '\(op)', found \(current)") }
    }

    mutating func expectName() throws -> String {
        guard case let .name(name) = current else { throw fail("expected a name, found \(current)") }
        advance()
        return name
    }

    var atEnd: Bool { current == .end }

    mutating func expectEnd() throws {
        guard atEnd else { throw fail("unexpected \(current)") }
    }

    mutating func parseExpression(withConditional: Bool = true) throws -> Expr {
        withConditional ? try parseConditional() : try parseOr()
    }

    mutating func parseConditional() throws -> Expr {
        var expr = try parseOr()
        while skip(name: "if") {
            let condition = try parseOr()
            let otherwise: Expr? = skip(name: "else") ? try parseConditional() : nil
            expr = .conditional(then: expr, condition: condition, otherwise: otherwise)
        }
        return expr
    }

    mutating func parseOr() throws -> Expr {
        var left = try parseAnd()
        while skip(name: "or") { left = .or(left, try parseAnd()) }
        return left
    }

    mutating func parseAnd() throws -> Expr {
        var left = try parseNot()
        while skip(name: "and") { left = .and(left, try parseNot()) }
        return left
    }

    mutating func parseNot() throws -> Expr {
        if skip(name: "not") { return .not(try parseNot()) }
        return try parseCompare()
    }

    mutating func parseCompare() throws -> Expr {
        let expr = try parseMath1()
        var operations: [(String, Expr)] = []
        while true {
            if case let .op(op) = current, ["==", "!=", "<", "<=", ">", ">="].contains(op) {
                advance()
                operations.append((op, try parseMath1()))
            } else if skip(name: "in") {
                operations.append(("in", try parseMath1()))
            } else if current == .name("not"), peek == .name("in") {
                advance(); advance()
                operations.append(("notin", try parseMath1()))
            } else {
                break
            }
        }
        return operations.isEmpty ? expr : .compare(expr, operations)
    }

    mutating func parseMath1() throws -> Expr {
        var left = try parseConcat()
        while case let .op(op) = current, op == "+" || op == "-" {
            advance()
            left = .binary(op, left, try parseConcat())
        }
        return left
    }

    mutating func parseConcat() throws -> Expr {
        var args = [try parseMath2()]
        while skip(op: "~") { args.append(try parseMath2()) }
        return args.count == 1 ? args[0] : .concat(args)
    }

    mutating func parseMath2() throws -> Expr {
        var left = try parsePow()
        while case let .op(op) = current, ["*", "/", "//", "%"].contains(op) {
            advance()
            left = .binary(op, left, try parsePow())
        }
        return left
    }

    mutating func parsePow() throws -> Expr {
        var left = try parseUnary()
        while skip(op: "**") { left = .binary("**", left, try parseUnary()) }
        return left
    }

    mutating func parseUnary(withFilter: Bool = true) throws -> Expr {
        var node: Expr
        if skip(op: "-") {
            node = .negate(try parseUnary(withFilter: false))
        } else if skip(op: "+") {
            node = try parseUnary(withFilter: false)
        } else {
            node = try parsePrimary()
        }
        node = try parsePostfix(node)
        if withFilter { node = try parseFilterExpression(node) }
        return node
    }

    mutating func parsePrimary() throws -> Expr {
        switch current {
        case let .name(name):
            advance()
            switch name {
            case "true", "True": return .constant(.bool(true))
            case "false", "False": return .constant(.bool(false))
            case "none", "None": return .constant(.none)
            default: return .name(name)
            }
        case let .string(value):
            advance()
            var text = value
            while case let .string(more) = current { text += more; advance() }
            return .constant(.string(text))
        case let .integer(value):
            advance()
            return .constant(.int(value))
        case .op("("):
            advance()
            let node = try parseTuple(explicitParentheses: true)
            try expect(op: ")")
            return node
        case .op("["):
            advance()
            var items: [Expr] = []
            while current != .op("]") {
                if !items.isEmpty { try expect(op: ",") }
                if current == .op("]") { break }
                items.append(try parseExpression())
            }
            try expect(op: "]")
            return .list(items)
        case .op("{"):
            advance()
            var items: [(Expr, Expr)] = []
            while current != .op("}") {
                if !items.isEmpty { try expect(op: ",") }
                if current == .op("}") { break }
                let key = try parseExpression()
                try expect(op: ":")
                items.append((key, try parseExpression()))
            }
            try expect(op: "}")
            return .dict(items)
        default:
            throw fail("unexpected \(current)")
        }
    }

    func isTupleEnd(_ extraEnd: Set<String>) -> Bool {
        switch current {
        case .end, .op(")"), .op("]"), .op("}"): return true
        case let .name(name): return extraEnd.contains(name)
        default: return false
        }
    }

    mutating func parseTuple(simplified: Bool = false, withConditional: Bool = true, extraEnd: Set<String> = [], explicitParentheses: Bool = false) throws -> Expr {
        var args: [Expr] = []
        var isTuple = false
        while true {
            if !args.isEmpty { try expect(op: ",") }
            if isTupleEnd(extraEnd) { break }
            args.append(simplified ? try parsePrimary() : try parseExpression(withConditional: withConditional))
            if current == .op(",") { isTuple = true } else { break }
        }
        if !isTuple {
            if let first = args.first { return first }
            guard explicitParentheses else { throw fail("expected an expression") }
        }
        return .tuple(args)
    }

    mutating func parsePostfix(_ start: Expr) throws -> Expr {
        var node = start
        while true {
            if skip(op: ".") {
                switch current {
                case let .name(name): advance(); node = .attribute(node, name)
                case let .integer(value): advance(); node = .item(node, .constant(.int(value)))
                default: throw fail("expected an attribute name")
                }
            } else if skip(op: "[") {
                let index = try parseExpression()
                try expect(op: "]")
                node = .item(node, index)
            } else if current == .op("(") {
                node = try parseCall(node)
            } else {
                return node
            }
        }
    }

    mutating func parseFilterExpression(_ start: Expr) throws -> Expr {
        var node = start
        while true {
            if current == .op("|") {
                node = try parseFilter(node)
            } else if current == .name("is") {
                node = try parseTest(node)
            } else if current == .op("(") {
                node = try parseCall(node)
            } else {
                return node
            }
        }
    }

    mutating func parseCallArguments() throws -> ([Expr], [(String, Expr)]) {
        try expect(op: "(")
        var args: [Expr] = []
        var kwargs: [(String, Expr)] = []
        var first = true
        while current != .op(")") {
            if !first { try expect(op: ",") }
            if current == .op(")") { break }
            first = false
            if case let .name(name) = current, peek == .op("=") {
                advance(); advance()
                kwargs.append((name, try parseExpression()))
            } else {
                args.append(try parseExpression())
            }
        }
        try expect(op: ")")
        return (args, kwargs)
    }

    mutating func parseCall(_ node: Expr) throws -> Expr {
        let (args, kwargs) = try parseCallArguments()
        return .call(node, args, kwargs)
    }

    mutating func parseFilter(_ start: Expr) throws -> Expr {
        var node = start
        while skip(op: "|") {
            var name = try expectName()
            while skip(op: ".") { name += "." + (try expectName()) }
            if current == .op("(") {
                let (args, kwargs) = try parseCallArguments()
                node = .filter(node, name, args, kwargs)
            } else {
                node = .filter(node, name, [], [])
            }
        }
        return node
    }

    mutating func parseTest(_ node: Expr) throws -> Expr {
        advance()
        let negated = skip(name: "not")
        var name = try expectName()
        while skip(op: ".") { name += "." + (try expectName()) }
        var args: [Expr] = []
        if current == .op("(") {
            let (callArgs, _) = try parseCallArguments()
            args = callArgs
        } else {
            switch current {
            case .string, .integer, .op("("), .op("["), .op("{"):
                args = [try parsePrimary()]
            case let .name(next) where !["else", "or", "and"].contains(next):
                if next == "is" { throw fail("You cannot chain multiple tests with is") }
                args = [try parsePostfix(try parsePrimary())]
            default:
                break
            }
        }
        return .test(node, name, args, negated: negated)
    }
}

// MARK: - Statement parser

struct StatementParser {
    let pieces: [Piece]
    var position = 0
    let template: String

    init(pieces: [Piece], template: String) {
        self.pieces = pieces
        self.template = template
    }

    static func keyword(_ piece: Piece) -> String {
        let trimmed = piece.content.drop(while: \.isWhitespace)
        return String(trimmed.prefix { $0.isLetter || $0 == "_" })
    }

    func fail(_ message: String, _ piece: Piece) -> TemplateError { .syntax(message, template: template, line: piece.line) }

    /// Parses nodes until a statement whose keyword is in `terminators`; returns the
    /// nodes and that statement's piece (nil at end of template).
    mutating func parseBody(until terminators: Set<String>) throws -> ([Node], Piece?) {
        var nodes: [Node] = []
        while position < pieces.count {
            let piece = pieces[position]
            switch piece.kind {
            case .text:
                nodes.append(.text(piece.content))
                position += 1
            case .output:
                var parser = try ExpressionParser(piece.content, template: template, line: piece.line)
                let expr = try parser.parseTuple()
                try parser.expectEnd()
                nodes.append(.output(expr))
                position += 1
            case .statement:
                let keyword = Self.keyword(piece)
                if terminators.contains(keyword) { return (nodes, piece) }
                position += 1
                nodes.append(try parseStatement(keyword, piece))
            }
        }
        if !terminators.isEmpty { throw TemplateError.syntax("unexpected end of template, expected \(terminators.sorted())", template: template, line: pieces.last?.line ?? 0) }
        return (nodes, nil)
    }

    mutating func parseStatement(_ keyword: String, _ piece: Piece) throws -> Node {
        var parser = try ExpressionParser(piece.content, template: template, line: piece.line)
        _ = parser.skip(name: keyword)
        switch keyword {
        case "if":
            var branches: [(Expr, [Node])] = []
            var condition = try parser.parseTuple(withConditional: false)
            try parser.expectEnd()
            var otherwise: [Node]?
            while true {
                let (body, end) = try parseBody(until: ["elif", "else", "endif"])
                branches.append((condition, body))
                guard let end else { throw fail("missing endif", piece) }
                position += 1
                let endKeyword = Self.keyword(end)
                if endKeyword == "elif" {
                    var elifParser = try ExpressionParser(end.content, template: template, line: end.line)
                    _ = elifParser.skip(name: "elif")
                    condition = try elifParser.parseTuple(withConditional: false)
                    try elifParser.expectEnd()
                    continue
                }
                if endKeyword == "else" {
                    let (elseBody, _) = try parseBody(until: ["endif"])
                    position += 1
                    otherwise = elseBody
                }
                break
            }
            return .ifChain(branches, otherwise: otherwise)
        case "for":
            var targets = [try parser.expectName()]
            while parser.skip(op: ",") {
                if parser.current == .name("in") { break }
                targets.append(try parser.expectName())
            }
            guard parser.skip(name: "in") else { throw fail("expected 'in'", piece) }
            let iterable = try parser.parseTuple(withConditional: false, extraEnd: ["recursive", "if"])
            let condition: Expr? = parser.skip(name: "if") ? try parser.parseExpression() : nil
            try parser.expectEnd()
            let (body, end) = try parseBody(until: ["else", "endfor"])
            position += 1
            var otherwise: [Node]?
            if let end, Self.keyword(end) == "else" {
                let (elseBody, _) = try parseBody(until: ["endfor"])
                position += 1
                otherwise = elseBody
            }
            return .forLoop(targets: targets, iterable: iterable, condition: condition, body: body, otherwise: otherwise)
        case "set":
            let name = try parser.expectName()
            let target: SetTarget = parser.skip(op: ".") ? .attribute(name, try parser.expectName()) : .name(name)
            try parser.expect(op: "=")
            let value = try parser.parseTuple()
            try parser.expectEnd()
            return .set(target, value)
        case "macro":
            let name = try parser.expectName()
            try parser.expect(op: "(")
            var parameters: [(String, Expr?)] = []
            while parser.current != .op(")") {
                if !parameters.isEmpty { try parser.expect(op: ",") }
                let parameter = try parser.expectName()
                let defaultValue: Expr? = parser.skip(op: "=") ? try parser.parseExpression() : nil
                parameters.append((parameter, defaultValue))
            }
            try parser.expect(op: ")")
            try parser.expectEnd()
            let (body, _) = try parseBody(until: ["endmacro"])
            position += 1
            return .macro(name: name, parameters: parameters, body: body)
        case "from":
            let templateName = try parser.parseUnary()
            guard parser.skip(name: "import") else { throw fail("expected 'import'", piece) }
            var names: [(String, String)] = []
            while true {
                if !names.isEmpty, !parser.skip(op: ",") { break }
                guard case let .name(imported) = parser.current, imported != "with", imported != "without" else { break }
                parser.advance()
                let alias = parser.skip(name: "as") ? try parser.expectName() : imported
                names.append((imported, alias))
            }
            if parser.skip(name: "with") || parser.skip(name: "without") { _ = parser.skip(name: "context") }
            try parser.expectEnd()
            return .fromImport(template: templateName, names: names)
        case "include":
            let templateName = try parser.parseExpression()
            if parser.skip(name: "ignore") { _ = parser.skip(name: "missing") }
            if parser.skip(name: "with") || parser.skip(name: "without") { _ = parser.skip(name: "context") }
            try parser.expectEnd()
            return .include(templateName)
        default:
            throw fail("unsupported statement '\(keyword)'", piece)
        }
    }
}
