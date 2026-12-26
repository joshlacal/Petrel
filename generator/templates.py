import os
import re
import jinja2
from utils import swift_member_name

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
    """
    s = swift_member_name(s)
    if s in SWIFT_KEYWORDS:
        return f'`{s}`'
    return s


class TemplateManager:
    """Jinja template environment for App Intents and shared Kotlin client templates."""

    def __init__(self):
        script_dir = os.path.dirname(os.path.realpath(__file__))
        templates_dir = os.path.join(script_dir, 'templates')
        self.env = jinja2.Environment(loader=jinja2.FileSystemLoader(templates_dir))

        self.env.filters['enum_case'] = self.enum_case_filter
        self.env.filters['sanitizeKeyword'] = sanitize_swift_keyword
        self.env.filters['escapeComment'] = escape_swift_comment
        self.env.filters['escapeStringLiteral'] = escape_swift_string_literal

        # App Intents emit mode (generator/app_intents_generator.py)
        self.app_intent_template = self.env.get_template('app_intent.jinja')
        self.app_record_write_intent_template = self.env.get_template('app_record_write_intent.jinja')
        self.app_entity_template = self.env.get_template('app_entity.jinja')
        self.app_enum_template = self.env.get_template('app_enum.jinja')

    @staticmethod
    def enum_case_filter(value: str) -> str:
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
