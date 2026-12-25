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
        self.env.filters['isJSONSafeKey'] = self.is_json_safe_key
        self.env.filters['allKeysJSONSafe'] = self.all_keys_json_safe
        self.env.filters['isTrySpecPrimitive'] = self.is_try_spec_primitive
        self.env.filters['isPreformattedScalarType'] = self.is_preformatted_scalar_type
        self.env.filters['packedFieldRawBytes'] = self.packed_field_raw_bytes
        self.env.filters['packedRawByteVisitor'] = self.packed_raw_byte_visitor
        self.env.filters['estimateCompactCapacity'] = self.estimate_compact_capacity
        self.env.filters['requiredMaskInfo'] = self.required_mask_info
        self.env.filters['cborSortedFields'] = self.cbor_sorted_fields
        self.env.filters['cborPreframedKeyLiteral'] = self.cbor_preframed_key_literal
        self.env.filters['cborPreframedKeyAndValueLiteral'] = self.cbor_preframed_key_and_value_literal
        self.env.filters['isCBORTrySpecPrimitive'] = self.is_cbor_try_spec_primitive
        self.env.filters['estimateCBORCompactCapacity'] = self.estimate_cbor_compact_capacity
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

    @staticmethod
    def is_json_safe_key(value: str) -> bool:
        """True iff every UTF-8 byte is printable ASCII excluding `"`, `\\`, and `/`."""
        return all(
            0x20 <= b <= 0x7E and b not in (0x22, 0x5C, 0x2F)
            for b in str(value).encode('utf-8')
        )

    @staticmethod
    def all_keys_json_safe(properties) -> bool:
        for prop in properties:
            name = prop['name'] if isinstance(prop, dict) else prop.name
            if not TemplateManager.is_json_safe_key(name):
                return False
        return True

    @staticmethod
    def is_try_spec_primitive(swift_type: str) -> bool:
        return swift_type in (
            'String', 'Swift.String',
            'Int', 'Swift.Int',
            'Int64', 'Swift.Int64',
            'Int32', 'Swift.Int32',
            'UInt64', 'Swift.UInt64',
            'UInt32', 'Swift.UInt32',
            'Bool', 'Swift.Bool',
            'Double', 'Swift.Double',
        )

    @staticmethod
    def is_preformatted_scalar_type(swift_type: str) -> bool:
        """True iff `JSONDirectEncoder.DictionaryEncoder._encodePreformatted` has an
        `@inline(__always)` zero-closure overload for `swift_type`."""
        unqualified = swift_type[len('Petrel.'):] if swift_type.startswith('Petrel.') else swift_type
        return unqualified in (
            'String', 'Swift.String',
            'Bool', 'Swift.Bool',
            'Int', 'Swift.Int', 'Int8', 'Int16', 'Int32', 'Int64',
            'UInt', 'Swift.UInt', 'UInt8', 'UInt16', 'UInt32', 'UInt64',
            'Double', 'Swift.Double', 'Float', 'Swift.Float',
            'Data',
            'DID', 'Handle', 'ATProtocolURI', 'CIDString', 'NSID',
            'RecordKey', 'TID', 'ATIdentifier', 'SpaceRef', 'URI',
            'LanguageCodeContainer',
            '[String]', '[Int]', '[Int64]', '[Int32]', '[UInt64]', '[UInt32]',
            '[UInt8]', '[Double]', '[Float]', '[String: String]',
        )

    @staticmethod
    def estimate_compact_capacity(properties, encodes_type: bool = False, keeps_tag: bool = False) -> int:
        total = 4
        if encodes_type or keeps_tag:
            total += 40
        for prop in properties:
            name = prop['name'] if isinstance(prop, dict) else prop.name
            total += len(str(name).encode('utf-8')) + 16
        return min(total, 1024)

    @staticmethod
    def required_mask_info(properties, seen_bit_count: int):
        """Return `{mask_hex, nul_table}` for single-instruction bitmask required-field check, or None."""
        if seen_bit_count <= 0 or seen_bit_count > 64:
            return None
        required_indices = []
        for idx, prop in enumerate(properties):
            is_req = (not prop['optional']) or prop['required_nullable']
            if is_req:
                if '\0' in prop['name']:
                    return None
                required_indices.append(idx)
        if len(required_indices) < 2:
            return None
        mask = 0
        for idx in required_indices:
            mask |= 1 << idx
        max_idx = required_indices[-1]
        slots = []
        req_set = set(required_indices)
        for i in range(max_idx + 1):
            if i in req_set:
                slots.append(escape_swift_string_literal(properties[i]['name']))
            else:
                slots.append('')
        return {
            'mask_hex': f'0x{mask:X}',
            'nul_table': '\\0'.join(slots),
        }

    @staticmethod
    def _best_distinguishing_offset(items, length: int):
        if len(items) < 2 or length <= 0:
            return None
        byte_arrays = [name.encode('utf-8') for name, _ in items]
        best_offset = -1
        best_unique = 1
        for offset in range(length):
            unique = len({arr[offset] for arr in byte_arrays})
            if unique > best_unique:
                best_unique = unique
                best_offset = offset
                if best_unique == len(items):
                    break
        return best_offset if best_offset >= 0 else None

    @staticmethod
    def _render_packed_dispatch_body(entries, return_case_fn, on_miss: str) -> str:
        if not entries:
            return on_miss
        buckets = {}
        for wire_name, case_name in entries:
            length = len(wire_name.encode('utf-8'))
            buckets.setdefault(length, []).append((wire_name, case_name))
        sorted_lengths = sorted(buckets.keys())
        lines = []
        if 0 in buckets:
            lines.append(f"if _count == 0 {{ {return_case_fn(buckets[0][0][1])} }}")
        non_empty = [l for l in sorted_lengths if l > 0]
        if not non_empty:
            lines.append(on_miss)
            return "\n".join(lines)

        def pack_le(b: bytes) -> int:
            return int.from_bytes(b, 'little')

        def pack_5to7(b: bytes) -> int:
            return pack_le(b[:4]) | (pack_le(b[-4:]) << 32)

        lines.append("switch _count {")
        for length in non_empty:
            items = buckets[length]
            lines.append(f"case {length}:")
            if length == 1:
                if len(items) == 1:
                    b0 = items[0][0].encode('utf-8')[0]
                    lines.append(f"    if _base[0] == 0x{b0:02X} {{ {return_case_fn(items[0][1])} }}")
                else:
                    lines.append("    switch _base[0] {")
                    for w, c in items:
                        b0 = w.encode('utf-8')[0]
                        lines.append(f"    case 0x{b0:02X}: {return_case_fn(c)}")
                    lines.append("    default: break")
                    lines.append("    }")
            elif length == 2:
                if len(items) == 1:
                    k = pack_le(items[0][0].encode('utf-8'))
                    lines.append(f"    if _NewCodableMacroSupport.loadU16(_base) == 0x{k:04X} {{ {return_case_fn(items[0][1])} }}")
                else:
                    lines.append("    switch _NewCodableMacroSupport.loadU16(_base) {")
                    for w, c in items:
                        k = pack_le(w.encode('utf-8'))
                        lines.append(f"    case 0x{k:04X}: {return_case_fn(c)}")
                    lines.append("    default: break")
                    lines.append("    }")
            elif length == 3:
                if len(items) == 1:
                    k = pack_le(items[0][0].encode('utf-8'))
                    lines.append(f"    if _NewCodableMacroSupport.loadU24(_base) == 0x{k:06X} {{ {return_case_fn(items[0][1])} }}")
                else:
                    lines.append("    switch _NewCodableMacroSupport.loadU24(_base) {")
                    for w, c in items:
                        k = pack_le(w.encode('utf-8'))
                        lines.append(f"    case 0x{k:06X}: {return_case_fn(c)}")
                    lines.append("    default: break")
                    lines.append("    }")
            elif length == 4:
                if len(items) == 1:
                    k = pack_le(items[0][0].encode('utf-8'))
                    lines.append(f"    if _NewCodableMacroSupport.loadU32(_base) == 0x{k:08X} {{ {return_case_fn(items[0][1])} }}")
                else:
                    lines.append("    switch _NewCodableMacroSupport.loadU32(_base) {")
                    for w, c in items:
                        k = pack_le(w.encode('utf-8'))
                        lines.append(f"    case 0x{k:08X}: {return_case_fn(c)}")
                    lines.append("    default: break")
                    lines.append("    }")
            elif 5 <= length <= 7:
                if len(items) == 1:
                    k = pack_5to7(items[0][0].encode('utf-8'))
                    lines.append(f"    if _NewCodableMacroSupport.loadPacked5to7(_base, count: {length}) == 0x{k:016X} {{ {return_case_fn(items[0][1])} }}")
                else:
                    lines.append(f"    switch _NewCodableMacroSupport.loadPacked5to7(_base, count: {length}) {{")
                    for w, c in items:
                        k = pack_5to7(w.encode('utf-8'))
                        lines.append(f"    case 0x{k:016X}: {return_case_fn(c)}")
                    lines.append("    default: break")
                    lines.append("    }")
            elif length == 8:
                if len(items) == 1:
                    k = pack_le(items[0][0].encode('utf-8'))
                    lines.append(f"    if _NewCodableMacroSupport.loadU64(_base) == 0x{k:016X} {{ {return_case_fn(items[0][1])} }}")
                else:
                    lines.append("    switch _NewCodableMacroSupport.loadU64(_base) {")
                    for w, c in items:
                        k = pack_le(w.encode('utf-8'))
                        lines.append(f"    case 0x{k:016X}: {return_case_fn(c)}")
                    lines.append("    default: break")
                    lines.append("    }")
            elif 9 <= length <= 16:
                tail_offset = length - 8
                if len(items) == 1:
                    b = items[0][0].encode('utf-8')
                    k0 = pack_le(b[:8])
                    k1 = pack_le(b[tail_offset:length])
                    lines.append(
                        f"    if ((_NewCodableMacroSupport.loadU64(_base) ^ 0x{k0:016X}) | "
                        f"(_NewCodableMacroSupport.loadU64(_base, offset: {tail_offset}) ^ 0x{k1:016X})) == 0 "
                        f"{{ {return_case_fn(items[0][1])} }}"
                    )
                else:
                    by_w0 = {}
                    for w, c in items:
                        b = w.encode('utf-8')
                        k0 = pack_le(b[:8])
                        k1 = pack_le(b[tail_offset:length])
                        by_w0.setdefault(k0, []).append((k1, c))
                    lines.append("    switch _NewCodableMacroSupport.loadU64(_base) {")
                    for k0, group in by_w0.items():
                        lines.append(f"    case 0x{k0:016X}:")
                        if len(group) == 1:
                            lines.append(
                                f"        if _NewCodableMacroSupport.loadU64(_base, offset: {tail_offset}) == 0x{group[0][0]:016X} "
                                f"{{ {return_case_fn(group[0][1])} }}"
                            )
                        else:
                            lines.append(f"        switch _NewCodableMacroSupport.loadU64(_base, offset: {tail_offset}) {{")
                            for k1, c in group:
                                lines.append(f"        case 0x{k1:016X}: {return_case_fn(c)}")
                            lines.append("        default: break")
                            lines.append("        }")
                    lines.append("    default: break")
                    lines.append("    }")
            else:
                diff_offset = TemplateManager._best_distinguishing_offset(items, length)
                if diff_offset is not None:
                    by_byte = {}
                    for w, c in items:
                        b = w.encode('utf-8')[diff_offset]
                        by_byte.setdefault(b, []).append((w, c))
                    lines.append(f"    switch _base[{diff_offset}] {{")
                    for b, group in by_byte.items():
                        lines.append(f"    case 0x{b:02X}:")
                        for w, c in group:
                            esc = escape_swift_string_literal(w)
                            lines.append(
                                f'        if _NewCodableMacroSupport.rawBytesEqual(_base, "{esc}", count: {length}) '
                                f'{{ {return_case_fn(c)} }}'
                            )
                    lines.append("    default: break")
                    lines.append("    }")
                else:
                    for w, c in items:
                        esc = escape_swift_string_literal(w)
                        lines.append(
                            f'    if _NewCodableMacroSupport.rawBytesEqual(_base, "{esc}", count: {length}) '
                            f'{{ {return_case_fn(c)} }}'
                        )
        lines.append("default: break")
        lines.append("}")
        lines.append(on_miss)
        return "\n".join(lines)

    @staticmethod
    def _render_raw_bytes_fallback_body(entries, return_case_fn, on_miss: str) -> str:
        if not entries:
            return on_miss
        buckets = {}
        for wire_name, case_name in entries:
            length = len(wire_name.encode('utf-8'))
            buckets.setdefault(length, []).append((wire_name, case_name))
        lines = []
        if 0 in buckets:
            lines.append(f"if _count == 0 {{ {return_case_fn(buckets[0][0][1])} }}")
        non_empty = sorted(l for l in buckets.keys() if l > 0)
        if non_empty:
            lines.append("switch _count {")
            for length in non_empty:
                lines.append(f"case {length}:")
                for w, c in buckets[length]:
                    esc = escape_swift_string_literal(w)
                    lines.append(
                        f'    if _NewCodableMacroSupport.rawBytesEqual(_base, "{esc}", count: {length}) '
                        f'{{ {return_case_fn(c)} }}'
                    )
            lines.append("default: break")
            lines.append("}")
        lines.append(on_miss)
        return "\n".join(lines)

    @staticmethod
    def packed_field_raw_bytes(
        properties,
        field_type_name: str = '_NewCodableFields',
        unknown_case: str = '_petrelUnknown',
        include_dollar_type: bool = True,
        usable_from_inline: bool = False,
    ) -> str:
        entries = [
            (prop['name'] if isinstance(prop, dict) else prop.name,
             prop['key'] if isinstance(prop, dict) else prop.key)
            for prop in properties
        ]
        if include_dollar_type and not any(name == '$type' for name, _ in entries):
            entries.append(('$type', '_petrelDollarType'))
        ret_fn = lambda c: f"return Self.{c}"
        on_miss = f"return Self.{unknown_case}"
        packed = TemplateManager._render_packed_dispatch_body(entries, ret_fn, on_miss)
        fallback = TemplateManager._render_raw_bytes_fallback_body(entries, ret_fn, on_miss)
        ufi = "@usableFromInline\n            " if usable_from_inline else ""
        return (
            f"@inline(never)\n"
            f"            {ufi}static func _fieldRawBytes(_ _base: UnsafePointer<UInt8>, count _count: Int) throws(CodingError.Decoding) -> {field_type_name} {{\n"
            f"                #if _endian(little)\n"
            f"                {packed}\n"
            f"                #else\n"
            f"                {fallback}\n"
            f"                #endif\n"
            f"            }}"
        )

    @staticmethod
    def packed_raw_byte_visitor(entries, return_type: str, on_miss_expr: str, buffer_name: str = 'buffer') -> str:
        """Render a `span.withUnsafeBufferPointer` packed-UInt64 dispatch block over `(wire_name, case_name)` pairs."""
        pairs = list(entries)
        if not pairs:
            return f"return {on_miss_expr}"
        case_type = return_type[:-1] if return_type.endswith('?') else return_type
        ret_fn = lambda c: f"return {case_type}.{c}"
        on_miss = f"return {on_miss_expr}"
        packed = TemplateManager._render_packed_dispatch_body(pairs, ret_fn, on_miss)
        fallback = TemplateManager._render_raw_bytes_fallback_body(pairs, ret_fn, on_miss)
        return (
            f"return {buffer_name}.span.withUnsafeBufferPointer {{ _buf -> {return_type} in\n"
            f"                let _count = _buf.count\n"
            f"                let _base = _buf.baseAddress ?? _NewCodableMacroSupport._emptyPtr\n"
            f"                #if _endian(little)\n"
            f"                {packed}\n"
            f"                #else\n"
            f"                {fallback}\n"
            f"                #endif\n"
            f"            }}"
        )

    @staticmethod
    def cbor_canonical_key_sort_key(wire_name: str) -> tuple[int, bytes]:
        """IPLD DAG-CBOR canonical map key order: `(utf8_byte_length, utf8_bytes)`."""
        raw = str(wire_name).encode('utf-8')
        return (len(raw), raw)

    @staticmethod
    def cbor_text_header_bytes(length: int) -> bytes:
        """Canonical CBOR major-3 text string header bytes for `length` UTF-8 bytes."""
        if length < 0:
            raise ValueError(f"CBOR text length must be non-negative, got {length}")
        if length <= 23:
            return bytes([0x60 | length])
        if length <= 0xFF:
            return bytes([0x78, length])
        if length <= 0xFFFF:
            return bytes([0x79, (length >> 8) & 0xFF, length & 0xFF])
        return bytes([0x7A, (length >> 24) & 0xFF, (length >> 16) & 0xFF, (length >> 8) & 0xFF, length & 0xFF])

    @staticmethod
    def cbor_preframed_key_literal(wire_name: str):
        """Swift StaticString literal containing canonical CBOR major-3 header + UTF-8 key bytes.

        Returns None if `wire_name` is empty (1-scalar StaticString has no pointer representation)
        or > 127 UTF-8 bytes (length byte >= 0x80 cannot be encoded in a UTF-8 Swift string literal).
        """
        s = str(wire_name)
        raw = s.encode('utf-8')
        if len(raw) == 0 or len(raw) > 127:
            return None
        hdr = TemplateManager.cbor_text_header_bytes(len(raw))
        hdr_esc = ''.join(f'\\u{{{b:02x}}}' for b in hdr)
        return f'"{hdr_esc}{escape_swift_string_literal(s)}"'

    @staticmethod
    def cbor_preframed_key_and_value_literal(wire_name: str, value: str):
        """Swift StaticString literal containing canonical CBOR major-3 key + major-3 value."""
        ks = str(wire_name)
        vs = str(value)
        k_raw = ks.encode('utf-8')
        v_raw = vs.encode('utf-8')
        if len(k_raw) > 127 or len(v_raw) > 127:
            return None
        k_hdr = ''.join(f'\\u{{{b:02x}}}' for b in TemplateManager.cbor_text_header_bytes(len(k_raw)))
        v_hdr = ''.join(f'\\u{{{b:02x}}}' for b in TemplateManager.cbor_text_header_bytes(len(v_raw)))
        return (
            f'"{k_hdr}{escape_swift_string_literal(ks)}'
            f'{v_hdr}{escape_swift_string_literal(vs)}"'
        )

    @staticmethod
    def cbor_sorted_fields(properties, include_dollar_type: bool = True):
        """Return struct properties (plus `$type` when `include_dollar_type`) sorted in
        canonical IPLD DAG-CBOR `(len(utf8), utf8)` order, preserving original schema index."""
        entries = []
        for idx, prop in enumerate(properties):
            wire_name = prop['name'] if isinstance(prop, dict) else prop.name
            entries.append({
                'kind': 'prop',
                'wire_name': wire_name,
                'prop': prop,
                'orig_index': idx,
                'preframed_key_literal': TemplateManager.cbor_preframed_key_literal(wire_name),
            })
        if include_dollar_type and not any(e['wire_name'] == '$type' for e in entries):
            entries.append({
                'kind': 'dollar_type',
                'wire_name': '$type',
                'prop': None,
                'orig_index': len(properties),
                'preframed_key_literal': TemplateManager.cbor_preframed_key_literal('$type'),
            })
        entries.sort(key=lambda e: TemplateManager.cbor_canonical_key_sort_key(e['wire_name']))
        return entries

    @staticmethod
    def is_cbor_try_spec_primitive(swift_type: str) -> bool:
        return swift_type in (
            'String', 'Swift.String',
            'Int', 'Swift.Int',
            'Int64', 'Swift.Int64',
            'Int32', 'Swift.Int32',
            'UInt64', 'Swift.UInt64',
            'UInt32', 'Swift.UInt32',
            'Bool', 'Swift.Bool',
            'Double', 'Swift.Double',
        )

    @staticmethod
    def estimate_cbor_compact_capacity(properties, encodes_type: bool = False, keeps_tag: bool = False) -> int:
        total = 4
        if encodes_type or keeps_tag:
            total += 36
        for prop in properties:
            name = prop['name'] if isinstance(prop, dict) else prop.name
            total += len(str(name).encode('utf-8')) + 12
        return min(total, 1024)
