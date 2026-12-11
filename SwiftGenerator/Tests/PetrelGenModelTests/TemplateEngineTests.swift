import PetrelGenSwift
import PetrelGenTemplate
import Testing

@Suite struct TemplateEngineTests {
    func render(_ templates: [String: String], _ name: String, _ context: TemplateDict = TemplateDict()) throws -> String {
        let environment = TemplateEnvironment { name in
            guard let source = templates[name] else { throw TemplateError.notFound(name) }
            return source
        }
        SwiftTemplateFilters.install(into: environment)
        return try environment.render(name, context: context)
    }

    @Test func whitespaceControlAndTrailingNewline() throws {
        let output = try render(["t": "a  {%- if x %} b {% endif -%}  c\n"], "t", TemplateDict(["x": .bool(true)]))
        #expect(output == "a b c")
    }

    @Test func loopsNamespacesAndPythonArithmetic() throws {
        let source = """
        {%- set ns = namespace(items=[]) -%}
        {%- for i in range(5) if i % 2 == 0 -%}{% set ns.items = ns.items + [i // 2] %}{{ loop.index }}{% endfor -%}
        |{{ ns.items | length }}|{{ -7 // 2 }}|{{ -7 % 3 }}|{{ 'x' ~ 3 }}
        """
        #expect(try render(["t": source], "t") == "123|3|-4|2|x3")
    }

    @Test func macrosImportedWithoutContext() throws {
        let templates = [
            "macros": "{% macro greet(name, punctuation='!') %}hi {{ name }}{{ punctuation }}{% endmacro %}",
            "t": "{%- from 'macros' import greet -%}{{ greet('a') }} {{ greet('b', punctuation='?') }}",
        ]
        #expect(try render(templates, "t") == "hi a! hi b?")
    }

    @Test func pythonFilterSpellings() {
        #expect(SwiftTemplateFilters.lowerCamelCase("App.bsky_feed2x_post") == "appbskyFeed2XPost")
        #expect(SwiftTemplateFilters.knownValueCase("!no-unauthenticated") == "exclamationnodashunauthenticated")
        #expect(SwiftTemplateFilters.knownValueCase("app.bsky.graph.defs#modlist") == "appbskygraphdefsmodlist")
        #expect(SwiftTemplateFilters.escapeComment("a */ b\n\n  c \\(d)  ") == "a * / b\n/// c \\ (d)")
    }
}
