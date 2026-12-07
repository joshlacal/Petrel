import os
import jinja2
from utils import convert_to_camel_case, convert_ref, swift_member_name

# Swift reserved keywords that cannot be used as bare identifiers.
# Mirror of sanitize_kotlin_keyword in kotlin_templates.py. Case-sensitive:
# only Any/Self are reserved capitalized; `Protocol`, `Type` etc. are fine.
SWIFT_KEYWORDS = {
    # Declaration keywords
    'associatedtype', 'class', 'deinit', 'enum', 'extension', 'fileprivate',
    'func', 'import', 'init', 'inout', 'internal', 'let', 'open', 'operator',
    'private', 'precedencegroup', 'protocol', 'public', 'rethrows', 'static',
    'struct', 'subscript', 'typealias', 'var',
    # Statement keywords
    'break', 'case', 'catch', 'continue', 'default', 'defer', 'do', 'else',
    'fallthrough', 'for', 'guard', 'if', 'in', 'repeat', 'return', 'switch',
    'where', 'while', 'throw',
    # Expression/type keywords
    'Any', 'as', 'false', 'is', 'nil', 'self', 'Self', 'super', 'true',
    'throws', 'try',
}


def escape_swift_comment(s: str) -> str:
    """Escape arbitrary text for use in Swift comments (single-line /// or //)."""
    if not s:
        return ""
    s = s.replace("*/", "* /").replace("/*", "/ *")
    s = s.replace("\\(", "\\ (")
    lines = s.splitlines()
    return "\n/// ".join(line.strip() for line in lines if line.strip())
def escape_swift_string_literal(s: str) -> str:
    """Escape arbitrary text for use in Swift double-quoted string literals."""
    if not s:
        return ""
    escapes = {
        '\\': '\\\\',
        '"': '\\"',
        '\n': '\\n',
        '\r': '\\r',
        '\t': '\\t',
        '\0': '\\0',
    }
    encoded = []
    for char in s:
        if char in escapes:
            encoded.append(escapes[char])
        elif ord(char) < 0x20 or ord(char) == 0x7f or char in ('\u2028', '\u2029'):
            encoded.append(f"\\u{{{ord(char):x}}}")
        else:
            encoded.append(char)
    return "".join(encoded)


def sanitize_swift_keyword(s: str) -> str:
    """Escape Swift reserved keywords by wrapping in backticks.

    Wire names that are not valid identifiers (`foo-bar`) are camel-cased first.

    Applied only at identifier positions in templates (declarations, member
    access, CodingKeys cases) — never inside string literals, where the raw
    wire name must be preserved. A backticked enum case still gets the
    unescaped implicit raw value, so CodingKeys stay wire-correct.
    """
    s = swift_member_name(s)
    if s in SWIFT_KEYWORDS:
        return f'`{s}`'
    return s

class TemplateManager:
    def __init__(self):
        script_dir = os.path.dirname(os.path.realpath(__file__))
        templates_dir = os.path.join(script_dir, 'templates')
        self.env = jinja2.Environment(loader=jinja2.FileSystemLoader(templates_dir))

        self.env.filters['lowerCamelCase'] = self.lowerCamelCase
        self.env.filters['convertRefToSwift'] = self.convert_ref_to_swift
        self.env.filters['enum_case'] = self.enum_case_filter
        self.env.filters['knownValueCase'] = self.known_value_case
        self.env.filters['sanitizeKeyword'] = sanitize_swift_keyword
        self.env.filters['escapeComment'] = escape_swift_comment
        self.env.filters['escapeStringLiteral'] = escape_swift_string_literal
        self.env.filters['groupByUTF8Length'] = self.group_by_utf8_length
        self.env.filters['newCodableFieldBuckets'] = self.new_codable_field_buckets
        self.main_template = self.env.get_template('mainTemplate.jinja')
        self.properties_template = self.env.get_template('properties.jinja')
        self.query_parameters_template = self.env.get_template('parameters.jinja')
        self.input_struct_template = self.env.get_template('input.jinja')
        self.output_struct_template = self.env.get_template('output.jinja')
        self.errors_enum_template = self.env.get_template('errorsEnum.jinja')
        self.lex_definitions_template = self.env.get_template('lexiconDefinitions.jinja')
        self.record_template = self.env.get_template('record.jinja')
        self.query_template = self.env.get_template('query.jinja')
        self.procedure_template = self.env.get_template('procedure.jinja')
        self.subscription_template = self.env.get_template('subscription.jinja')
        self.message_union_template = self.env.get_template('messageUnion.jinja')

        # App Intents emit mode (generator/app_intents_generator.py)
        self.app_intent_template = self.env.get_template('app_intent.jinja')
        self.app_record_write_intent_template = self.env.get_template('app_record_write_intent.jinja')
        self.app_entity_template = self.env.get_template('app_entity.jinja')
        self.app_enum_template = self.env.get_template('app_enum.jinja')

    @staticmethod
    def lowerCamelCase(s):
        parts = s.split('.')
        camel_cased_parts = []
        for part in parts:
            sub_parts = part.split('_')
            camel_cased = sub_parts[0] + ''.join(sub.title() for sub in sub_parts[1:])
            camel_cased_parts.append(camel_cased)
        final_string = ''.join(camel_cased_parts)
        return final_string[0].lower() + final_string[1:] if final_string else final_string

    @staticmethod
    def convert_ref_to_swift(ref: str) -> str:
        return convert_ref(ref)

    @staticmethod
    def group_by_utf8_length(items, key_attr=None):
        """Group items into sorted `(utf8_byte_length, [items...])` buckets."""
        buckets = {}
        for item in items:
            if key_attr:
                s = item[key_attr] if isinstance(item, dict) else getattr(item, key_attr)
            else:
                s = item
            length = len(str(s).encode('utf-8'))
            buckets.setdefault(length, []).append(item)
        return sorted(buckets.items(), key=lambda kv: kv[0])

    @staticmethod
    def new_codable_field_buckets(properties):
        """Return sorted `(utf8_byte_length, [(wire_name, swift_case), ...])` for `_NewCodableFields`."""
        entries = [
            (prop['name'] if isinstance(prop, dict) else prop.name,
             prop['key'] if isinstance(prop, dict) else prop.key)
            for prop in properties
        ]
        if not any(name == '$type' for name, _ in entries):
            entries.append(('$type', '_petrelDollarType'))
        buckets = {}
        for name, case_name in entries:
            length = len(name.encode('utf-8'))
            buckets.setdefault(length, []).append((name, case_name))
        return sorted(buckets.items(), key=lambda kv: kv[0])

    @staticmethod
    def known_value_case(value: str) -> str:
        """Constant name for one `knownValues` entry.

        These names are public API (`LabelValue.exclamationhide`,
        `LabelValue.graphicdashmedia`, `ListPurpose.appbskygraphdefsmodlist`), so the
        spelling rules are frozen: only `.` and `#` separate words here, `!` and `-`
        are spelled out by `enum_case_filter`, and the result is lowercased. The
        identifier rules used everywhere else (utils.convert_to_camel_case) would
        rename them.
        """
        def join_words(name: str) -> str:
            return ''.join(part[0].upper() + part[1:] for part in name.split('.') if part)

        nsid, separator, fragment = value.partition('#')
        if not separator:
            swift_name = join_words(value)
        elif not nsid:
            swift_name = join_words(fragment)
        else:
            swift_name = join_words(nsid) + '.' + join_words(fragment)
        return TemplateManager.enum_case_filter(TemplateManager.lowerCamelCase(swift_name))

    @staticmethod
    def enum_case_filter(value: str) -> str:
        import re
        value = re.sub(r'[!]', 'exclamation', value)
        value = re.sub(r'[\-]', 'Dash', value)
        value = re.sub(r'[^a-zA-Z0-9_]', '', value)
        if value[0].isdigit():
            value = 'Number' + value
        return TemplateManager.to_lower_camel_case(value)

    @staticmethod
    def to_lower_camel_case(value: str) -> str:
        parts = value.split('_')
        return parts[0].lower() + ''.join(word.capitalize() for word in parts[1:])
