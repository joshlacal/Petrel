import copy
import json_io
import lexicon_model
import sys
import os
import asyncio
import aiofiles
import fnmatch
import re
from collections.abc import Sequence
from dataclasses import dataclass
from base_code_generator import validate_lexicon_schema
from swift_code_generator import (
    SwiftCodeGenerator,
    compute_cbor_reachable_defs,
    compute_dag_cbor_hot_defs,
    compute_hot_json_spec_defs,
    HOT_JSON_SPEC_SEED_DEFS,
    convert_json_to_swift,
)
from kotlin_code_generator import KotlinCodeGenerator
from kotlin_type_converter import convert_to_pascal_case
from rust_type_converter import (
    compute_rust_boxed_fields,
    rust_module_file_segments,
    rust_module_segments,
)
from utils import convert_to_camel_case, normalize_ref, swift_member_name, namespace_type_name
from cycle_detector import CycleDetector
from generated_projection import write_swift_projection, write_kotlin_projection, write_rust_projection

def get_namespace_path(lexicon_id: str) -> str:
    """Convert lexicon ID to hierarchical path.
    e.g., 'app.bsky.feed.post' -> 'App/Bsky'
    """
    parts = lexicon_id.split('.')
    if len(parts) >= 2:
        # Capitalize first two parts for directory names
        return '/'.join(convert_to_camel_case(part.capitalize()) for part in parts[:2])
    return convert_to_camel_case(parts[0].capitalize())

DEFAULT_EXCLUDED_NAMESPACES = ('tools.ozone',)

# Default hot-namespace allowlist for `swift.inlinable_new_codable = "tiered"`.
# Keeps cross-module `NewJSONDecoder` / overlay specialization fast on timeline,
# profile, embed, notification, graph, richtext, labeler, label, and repo types
# while leaving cold namespaces module-local to save `.swiftmodule` size and
# clean Release build time (WMO still specializes `JSONCoders`/`ATProtoClient`
# for every namespace inside the defining module).
DEFAULT_INLINABLE_NEW_CODABLE_NAMESPACES: tuple[str, ...] = (
    'app.bsky.feed',
    'app.bsky.actor',
    'app.bsky.notification',
    'app.bsky.graph',
    'app.bsky.embed',
    'app.bsky.richtext',
    'app.bsky.labeler',
    'com.atproto.repo',
    'com.atproto.label',
)

_INLINABLE_GLOB_CHARS = frozenset('*?[')
_INLINABLE_PATTERN_RE = re.compile(r'^[A-Za-z0-9._*?\[\]-]+$')


def _normalize_namespace_patterns(
    value: Sequence[str],
    source: str = 'swift.inlinable_new_codable',
) -> tuple[str, ...]:
    if isinstance(value, (str, bytes, bytearray)) or not isinstance(value, Sequence):
        raise ValueError(f"{source} must be a list of namespace prefix/glob strings")
    patterns: list[str] = []
    seen: set[str] = set()
    for index, raw in enumerate(value):
        if not isinstance(raw, str) or not raw.strip():
            raise ValueError(f"{source}[{index}] must be a non-empty namespace pattern string")
        if raw != raw.strip():
            raise ValueError(
                f"{source}[{index}] must not contain leading or trailing whitespace: {raw!r}"
            )
        if not _INLINABLE_PATTERN_RE.fullmatch(raw) or raw.startswith('.') or raw.endswith('.') or '..' in raw:
            raise ValueError(
                f"{source}[{index}] is not a valid namespace prefix, NSID, or glob pattern: {raw!r}"
            )
        if raw not in seen:
            seen.add(raw)
            patterns.append(raw)
    return tuple(patterns)


def _matches_namespace_pattern(lexicon_id: str, pattern: str) -> bool:
    if any(ch in _INLINABLE_GLOB_CHARS for ch in pattern):
        return fnmatch.fnmatchcase(lexicon_id, pattern)
    return lexicon_id == pattern or lexicon_id.startswith(f"{pattern}.")


@dataclass(frozen=True)
class InlinableNewCodablePolicy:
    """Resolved policy deciding which generated Swift lexicons emit `@inlinable` NewCodable bodies."""

    mode: str
    include: tuple[str, ...] = ()
    exclude: tuple[str, ...] = ()

    def matches(self, lexicon_id: str) -> bool:
        if self.mode == 'all':
            included = True
        elif self.mode == 'tiered':
            included = any(
                _matches_namespace_pattern(lexicon_id, pattern)
                for pattern in DEFAULT_INLINABLE_NEW_CODABLE_NAMESPACES
            ) or any(
                _matches_namespace_pattern(lexicon_id, pattern)
                for pattern in self.include
            )
        else:
            included = any(
                _matches_namespace_pattern(lexicon_id, pattern)
                for pattern in self.include
            )
        if not included:
            return False
        return not any(
            _matches_namespace_pattern(lexicon_id, pattern)
            for pattern in self.exclude
        )


def normalize_inlinable_new_codable(
    value,
    source: str = 'swift.inlinable_new_codable',
) -> InlinableNewCodablePolicy:
    """Normalize `swift.inlinable_new_codable` from a manifest or Python caller.

    Accepted forms:
      - ``"all"`` or ``True``: emit ``@inlinable`` on every generated lexicon.
      - ``"none"`` or ``False`` or ``[]``: emit ``@inlinable`` on no generated lexicon.
      - ``"tiered"``: emit ``@inlinable`` on ``DEFAULT_INLINABLE_NEW_CODABLE_NAMESPACES``.
      - ``[pattern, ...]``: explicit allowlist of namespace prefixes, exact NSIDs, or globs.
      - ``{"mode": "all"|"tiered"|"none", "include": [...], "exclude": [...]}``:
        structured policy where ``exclude`` overrides ``mode`` and ``include``.
    """
    if isinstance(value, InlinableNewCodablePolicy):
        return value
    if isinstance(value, bool):
        return InlinableNewCodablePolicy(mode='all' if value else 'none')
    if isinstance(value, str):
        if value in ('all', 'tiered', 'none'):
            return InlinableNewCodablePolicy(mode=value)
        raise ValueError(
            f"{source} string must be 'all', 'tiered', or 'none', got {value!r}"
        )
    if isinstance(value, dict):
        allowed_keys = {'mode', 'include', 'exclude'}
        unknown_keys = sorted(set(value) - allowed_keys)
        if unknown_keys:
            raise ValueError(
                f"{source} contains unsupported keys {unknown_keys}; allowed keys are {sorted(allowed_keys)}"
            )
        mode = value.get('mode', 'tiered')
        if not isinstance(mode, str) or mode not in ('all', 'tiered', 'none'):
            raise ValueError(
                f"{source}.mode must be 'all', 'tiered', or 'none', got {mode!r}"
            )
        include = (
            _normalize_namespace_patterns(value['include'], source=f"{source}.include")
            if 'include' in value
            else ()
        )
        exclude = (
            _normalize_namespace_patterns(value['exclude'], source=f"{source}.exclude")
            if 'exclude' in value
            else ()
        )
        return InlinableNewCodablePolicy(mode=mode, include=include, exclude=exclude)
    if isinstance(value, Sequence) and not isinstance(value, (bytes, bytearray)):
        patterns = _normalize_namespace_patterns(value, source=source)
        if not patterns:
            return InlinableNewCodablePolicy(mode='none')
        return InlinableNewCodablePolicy(mode='list', include=patterns)
    raise ValueError(
        f"{source} must be 'all', 'tiered', 'none', a bool, a list of namespace patterns, "
        f"or an object with mode/include/exclude, got {type(value).__name__}"
    )


def normalize_concrete_new_codable_decode(
    value,
    source: str = 'swift.concrete_new_codable_decode',
) -> bool:
    """Validate `swift.concrete_new_codable_decode` from a manifest or Python caller.

    When enabled, generated `NewCodable` conformers also emit concrete
    `JSONParserDecoder` entry points (`_decodeNewCodable(from: inout JSONParserDecoder, hidingTypeTag:)`
    and `decode(from: inout JSONParserDecoder)`) so cross-module callers can dispatch directly
    to defining-module specializations without `@inlinable`.
    """
    if not isinstance(value, bool):
        raise ValueError(
            f"{source} must be a bool, got {type(value).__name__}"
        )
    return value

BUNDLED_CORE_LEXICONS_TOKEN = '@petrel/core-lexicons'
BUNDLED_LEXICONS_ALIASES = frozenset({
    BUNDLED_CORE_LEXICONS_TOKEN,
    'petrel:core-lexicons',
    '@bundled',
})


def get_bundled_core_lexicons_dir() -> str:
    """Return the core AT Protocol lexicons directory bundled inside generator/."""
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), 'lexicons')


def resolve_lexicon_dirs(dirs: Sequence[str]) -> list[str]:
    """Expand bundled core lexicon tokens while leaving ordinary filesystem paths untouched."""
    resolved = []
    for entry in dirs:
        if entry in BUNDLED_LEXICONS_ALIASES:
            bundled = get_bundled_core_lexicons_dir()
            if not os.path.isdir(bundled):
                raise ValueError(
                    f"Bundled Petrel core lexicons directory not found at {bundled}"
                )
            resolved.append(bundled)
        else:
            resolved.append(entry)
    return resolved

CORE_NAMESPACE_ROOT_PATTERN = re.compile(r'^[a-z][a-z0-9]{0,62}$')
SWIFT_RESERVED_IDENTIFIERS = frozenset({
    'actor', 'any', 'as', 'associatedtype', 'async', 'await', 'break',
    'case', 'catch', 'class', 'consume', 'consuming', 'continue',
    'convenience', 'copy', 'default', 'defer', 'deinit', 'distributed',
    'do', 'dynamic', 'else', 'enum', 'extension', 'fallthrough', 'false',
    'fileprivate', 'final', 'for', 'func', 'get', 'guard', 'if', 'import', 'in',
    'indirect', 'infix', 'init', 'inout', 'internal', 'is', 'isolated',
    'lazy', 'let', 'macro', 'mutating', 'nil', 'nonisolated',
    'nonmutating', 'open', 'operator', 'optional', 'override', 'package',
    'postfix', 'precedencegroup', 'prefix', 'private', 'protocol', 'public',
    'repeat', 'required', 'rethrows', 'return', 'self', 'some', 'static',
    'struct', 'subscript', 'super', 'switch', 'throw', 'throws', 'true',
    'try', 'typealias', 'unowned', 'var', 'weak', 'where', 'while', 'yield',
})
RESERVED_CORE_NAMESPACE_PROPERTIES = frozenset({'logout', 'storage'})
RESERVED_CORE_NAMESPACE_TYPES = frozenset({'NetworkService', 'Sendable', 'Type'})

def normalize_core_namespace_roots(
    value: Sequence[str],
    source: str = 'core_namespace_roots',
) -> tuple[str, ...]:
    """Validate, deduplicate, and deterministically order core-owned roots."""
    if isinstance(value, (str, bytes, bytearray)) or not isinstance(value, Sequence):
        raise ValueError(f"{source} must be a sequence of non-empty strings")

    roots = []
    root_set = set()
    property_owners = {}
    type_owners = {}
    for index, root in enumerate(value):
        if not isinstance(root, str) or not root.strip():
            raise ValueError(
                f"{source}[{index}] must be a non-empty namespace-root string"
            )
        if root != root.strip():
            raise ValueError(
                f"{source}[{index}] must not contain leading or trailing whitespace"
            )
        if not CORE_NAMESPACE_ROOT_PATTERN.fullmatch(root):
            raise ValueError(
                f"{source}[{index}] must be one canonical lowercase, "
                "Swift-safe namespace-root segment"
            )
        if root in SWIFT_RESERVED_IDENTIFIERS:
            raise ValueError(f"{source}[{index}] uses reserved Swift identifier '{root}'")
        if root in root_set:
            continue

        property_name = lower_camel(root)
        type_name = convert_to_camel_case(root)
        if property_name in RESERVED_CORE_NAMESPACE_PROPERTIES:
            raise ValueError(
                f"{source}[{index}] collides with ATProtoClient member '{property_name}'"
            )
        if type_name in RESERVED_CORE_NAMESPACE_TYPES:
            raise ValueError(
                f"{source}[{index}] collides with generated type '{type_name}'"
            )

        property_owner = property_owners.get(property_name)
        type_owner = type_owners.get(type_name)
        if property_owner is not None or type_owner is not None:
            collision = property_owner or type_owner
            raise ValueError(
                f"{source}[{index}] collides with namespace root '{collision}'"
            )

        root_set.add(root)
        roots.append(root)
        property_owners[property_name] = root
        type_owners[type_name] = root
    return tuple(sorted(roots))

def load_manifest(path):
    """Load a generation manifest (JSON). Paths inside are relative to CWD."""
    with open(path, 'rb') as f:
        return json_io.loads(f.read())

def resolve_owned_namespace_roots(graph_path):
    """Namespace roots the core package declares owned, read from a package graph.

    Robust by design: derives owned roots from the CORE manifest only (always
    present when generating from the Petrel repo root), never from scanning
    sibling overlay repos (which may be absent in partial checkouts). Returns ()
    and degrades to per-manifest core_namespace_roots on any missing/invalid
    input, so a broken graph can never fail generation.
    """
    if not graph_path or not os.path.exists(graph_path):
        return ()
    try:
        graph = load_manifest(graph_path)
        for pkg in graph.get('packages', []):
            if pkg.get('kind') == 'core':
                # Graph manifest paths are relative to the generator's CWD (the
                # Petrel repo root); os.path.join no-ops when already absolute.
                core_manifest_path = os.path.normpath(
                    os.path.join(os.getcwd(), pkg['manifest'])
                )
                if not os.path.exists(core_manifest_path):
                    # Run from another package (a third party generating its own
                    # lexicons): the graph still describes this Petrel checkout.
                    core_manifest_path = os.path.normpath(
                        os.path.join(os.path.dirname(GENERATOR_DIR), pkg['manifest'])
                    )
                core = load_manifest(core_manifest_path)
                return normalize_core_namespace_roots(
                    core.get('package', {}).get('core_namespace_roots', ()),
                    source=f"{pkg['manifest']}:package.core_namespace_roots",
                )
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
        # TypeError/AttributeError cover structurally-malformed JSON (e.g.
        # "packages" as a dict, entries as strings, manifest: null) — a broken
        # graph must degrade to per-manifest roots, never fail generation.
        print(f"warning: could not resolve owned roots from {graph_path}: {exc}")
    return ()

def is_excluded(lexicon_id, exclude_namespaces):
    return any(
        lexicon_id == ns or lexicon_id.startswith(ns + '.')
        for ns in exclude_namespaces
    )

# Reference token for the lexicons bundled with Petrel itself (com.atproto, app.bsky,
# chat.bsky, ...). A third-party manifest writes `"reference": ["petrel:core"]` and
# never needs to know where the Petrel checkout lives.
CORE_REFERENCE_TOKEN = 'petrel:core'
GENERATOR_DIR = os.path.dirname(os.path.realpath(__file__))
CORE_LEXICON_DIR = os.path.join(GENERATOR_DIR, 'lexicons')
CORE_MANIFEST_PATH = os.path.join(GENERATOR_DIR, 'manifests', 'petrel-core.json')


def resolve_reference_dirs(reference_dirs, exclude_namespaces):
    """Expand `petrel:core` in a manifest's reference list.

    Returns (directories, exclude_namespaces). When the bundled set is referenced,
    the namespaces the core package itself leaves out are excluded as well: types
    Petrel does not generate cannot be referenced from an overlay.
    """
    resolved = []
    exclude = list(exclude_namespaces)
    for entry in reference_dirs:
        if entry == CORE_REFERENCE_TOKEN or entry in BUNDLED_LEXICONS_ALIASES:
            resolved.append(CORE_LEXICON_DIR)
            core_exclude = load_manifest(CORE_MANIFEST_PATH).get('lexicons', {}).get('exclude_namespaces', [])
            exclude.extend(ns for ns in core_exclude if ns not in exclude)
        else:
            resolved.append(entry)
    return resolved, tuple(exclude)


async def load_lexicons(dirs, exclude_namespaces, cycle_detector, skip_ids=(), include_ids=()):
    """Load lexicon JSONs from `dirs`, registering all types with `cycle_detector`.

    Returns [(filepath, lexicon)]. `skip_ids` skips lexicons by id — used so an
    overlay's emit set shadows identically-named lexicons in the reference set
    (avoids double type registration). `include_ids` exempts specific lexicon
    ids from `exclude_namespaces`. Both emit and reference sets register
    types for cross-package type resolution.
    """
    loaded = []
    for folder_path in resolve_lexicon_dirs(dirs):
        async for filepath, lexicon in _read_lexicon_dir(folder_path):
            lexicon_id = lexicon.get('id', '')

            if is_excluded(lexicon_id, exclude_namespaces) and lexicon_id not in include_ids:
                continue
            if lexicon_id in skip_ids:
                continue

            # Register types with cycle detector
            defs = lexicon.get('defs', {})
            for def_name, def_schema in defs.items():
                cycle_detector.add_type(lexicon_id, def_name, def_schema)

            # Also register query/procedure output unions
            main_def = defs.get('main', {})
            if main_def.get('type') in ['query', 'procedure']:
                output = main_def.get('output')
                output_schema = output.get('schema') if isinstance(output, dict) else None
                if isinstance(output_schema, dict) and output_schema.get('type') == 'object':
                    cycle_detector.add_output_type(lexicon_id, output_schema)

            loaded.append((filepath, lexicon))
    return loaded


async def _read_lexicon_dir(folder_path):
    """Yields `(filepath, lexicon)` for every JSON file under `folder_path`.

    With PETREL_LEXICON_MODEL set, the documents come from the Swift generator's
    shared lexicon model (see lexicon_model.py) in the same order.
    """
    from_model = lexicon_model.documents_in(folder_path)
    if from_model is not None:
        for filepath, lexicon in from_model:
            yield filepath, copy.deepcopy(lexicon)
        return
    for root, dirnames, files in os.walk(folder_path):
        dirnames.sort()   # deterministic traversal so generated output is byte-stable
        files.sort()
        for filename in files:
            if not filename.endswith('.json'):
                continue
            filepath = os.path.join(root, filename)
            async with aiofiles.open(filepath, 'rb') as f:
                content = await f.read()
            yield filepath, json_io.loads(content)

def namespace_segments(lexicon_id):
    """Namespace path of a lexicon: every NSID segment except the final name.

    An NSID has an authority of two or more segments followed by one name, so
    `fm.example.alpha.feed.getPlay` lives in `fm.example.alpha.feed` and
    `com.example.getRoot` in `com.example`. The per-lexicon method extensions
    attach to exactly this path (SwiftCodeGenerator, KotlinCodeGenerator), so the
    tree must be built from the same segments at any depth.
    """
    return lexicon_id.split('.')[:-1]


def build_namespace_hierarchy(lexicon_ids):
    """Builds the namespace tree used for client namespace classes."""
    hierarchy = {}
    for lexicon_id in lexicon_ids:
        current = hierarchy
        for part in namespace_segments(lexicon_id):
            current = current.setdefault(part, {})
    return hierarchy

def collect_union_variant_defs(lexicons) -> frozenset[str]:
    """Return canonical def IDs (`nsid` or `nsid#frag`) named in any `refs: [...]` union list."""
    variants: set[str] = set()

    def walk(node, current_nsid: str) -> None:
        if isinstance(node, dict):
            refs = node.get('refs')
            if isinstance(refs, list):
                for ref in refs:
                    if isinstance(ref, str):
                        variants.add(normalize_ref(ref, current_nsid))
            for val in node.values():
                walk(val, current_nsid)
        elif isinstance(node, list):
            for item in node:
                walk(item, current_nsid)

    for lexicon in lexicons:
        walk(lexicon.get('defs', {}), lexicon.get('id', ''))
    return frozenset(variants)


def _prune_cross_module_non_cbor_overlay_defs(
    emit_lexicons,
    reference_lexicons,
    cbor_reachable_defs: frozenset[str],
    seed_ids=(),
) -> frozenset[str]:
    """Ensure no CBOR-enabled overlay def references a core reference def that was compiled
    without `PetrelCBORCodable` / `_LexiconObjectCBORCodable`."""
    if not reference_lexicons:
        return cbor_reachable_defs
    ref_cbor_defs = compute_cbor_reachable_defs(reference_lexicons, seed_ids=seed_ids)
    ref_schemas: dict[str, dict] = {}
    for lex in reference_lexicons:
        lid = lex.get('id', '')
        for dname, dschema in (lex.get('defs') or {}).items():
            if isinstance(dschema, dict):
                key = lid if dname == 'main' else f"{lid}#{dname}"
                ref_schemas[key] = dschema

    def _ref_requires_generated_cbor(ref_id: str) -> bool:
        schema = ref_schemas.get(ref_id)
        if not isinstance(schema, dict):
            return False
        stype = schema.get('type')
        if stype in ('object', 'record', 'union', 'subscription'):
            return True
        if stype == 'string' and ('enum' in schema or 'knownValues' in schema):
            return True
        if stype == 'array' and isinstance(schema.get('items'), dict) and 'refs' in schema['items']:
            return True
        return False

    emit_defs: dict[str, tuple[str, dict]] = {}
    for lex in emit_lexicons:
        lid = lex.get('id', '')
        for dname, dschema in (lex.get('defs') or {}).items():
            if isinstance(dschema, dict):
                key = lid if dname == 'main' else f"{lid}#{dname}"
                emit_defs[key] = (lid, dschema)

    def _direct_refs(node, current_nsid: str) -> set[str]:
        out: set[str] = set()
        if isinstance(node, dict):
            if node.get('type') == 'ref' and isinstance(node.get('ref'), str):
                out.add(normalize_ref(node['ref'], current_nsid))
            refs = node.get('refs')
            if isinstance(refs, list):
                for r in refs:
                    if isinstance(r, str):
                        out.add(normalize_ref(r, current_nsid))
            for k, v in node.items():
                if k in ('properties', 'items', 'record', 'message', 'schema') or isinstance(v, (dict, list)):
                    out.update(_direct_refs(v, current_nsid))
        elif isinstance(node, list):
            for item in node:
                out.update(_direct_refs(item, current_nsid))
        return out

    allowed = set(cbor_reachable_defs)
    changed = True
    while changed:
        changed = False
        for def_id in list(allowed):
            if def_id not in emit_defs:
                continue
            lid, schema = emit_defs[def_id]
            for target_id in _direct_refs(schema, lid):
                if target_id in ref_schemas:
                    if _ref_requires_generated_cbor(target_id) and target_id not in ref_cbor_defs:
                        allowed.remove(def_id)
                        changed = True
                        break
                elif target_id in emit_defs and target_id not in allowed:
                    allowed.remove(def_id)
                    changed = True
                    break
    return frozenset(allowed)


async def generate_swift_from_lexicons_recursive(
    folder_path,
    output_folder: str,
    exclude_namespaces=DEFAULT_EXCLUDED_NAMESPACES,
    reference_dirs=(),
    overlay=False,
    package_name='Petrel',
    core_namespace_roots: Sequence[str] = (),
    emit_server_contracts=False,
    emit_xrpc_error_parsing=False,
    property_type_overrides=None,
    lexicon_documents=None,
    inlinable_new_codable='tiered',
    concrete_new_codable_decode=True,
    hot_json_spec_seed_defs=(),
    include_ids=(),
    exclude_emit_ids=(),
    extra_imports=(),
):
    """
    hot_json_spec_seed_defs: extra def IDs (`nsid` or `nsid#frag`) from the manifest
    (`swift.hot_json_spec_seed_defs`) that seed hot JSON speculative decoding on top of
    the built-in AT Protocol seeds. Overlay packages use it for their own hot views, so
    the generic generator names no application lexicons.

    lexicon_documents: `{"output": <dir>, "type": <Swift enum name>, "access": "internal"|"public"}`
    from the manifest (`swift.lexicon_documents`). Writes one Swift file holding
    every emitted Lexicon document as JSON, so a runtime validator can check data
    against exactly the schemas the generated types were built from (lengths,
    ranges, enums and the other constraints the types themselves do not carry).

    property_type_overrides: `{nsid: {"<StructName>.<property>": "<SwiftType>"}}`
    from the manifest (`swift.property_type_overrides`). Replaces the generated
    Swift type of individual properties, for a package that ships a hand-written
    model of an `unknown` field (Petrel core types `didDoc` as `DIDDocument`).
    Every entry must match an emitted lexicon and property.
    """
    property_type_overrides = dict(property_type_overrides or {})
    inlinable_policy = normalize_inlinable_new_codable(inlinable_new_codable)
    concrete_decode = normalize_concrete_new_codable_decode(concrete_new_codable_decode)
    type_dict = {}
    namespace_hierarchy = {}
    expected_files = {}
    cycle_detector = CycleDetector()
    core_namespace_roots = normalize_core_namespace_roots(core_namespace_roots)

    for root in core_namespace_roots:
        namespace_hierarchy[root] = {}

    emit_dirs = folder_path if isinstance(folder_path, (list, tuple)) else [folder_path]

    # First pass: load the emit set, then the reference set (type resolution only).
    # The emit set shadows the reference set: a lexicon present in both (e.g. while
    # custom lexicons still live in the core tree during migration) is treated as
    # overlay-owned and excluded from the reference hierarchy.
    lexicons = await load_lexicons(
        emit_dirs,
        exclude_namespaces,
        cycle_detector,
        skip_ids=exclude_emit_ids,
        include_ids=include_ids,
    )
    emit_ids = {lex.get('id', '') for _, lex in lexicons}
    reference_dirs, reference_exclude = resolve_reference_dirs(reference_dirs, exclude_namespaces)
    reference_lexicons = await load_lexicons(
        reference_dirs,
        reference_exclude,
        cycle_detector,
        skip_ids=emit_ids,
        include_ids=include_ids,
    )
    reference_hierarchy = build_namespace_hierarchy(
        lex.get('id', '') for _, lex in reference_lexicons
    )

    # Detect circular dependencies
    cycle_detector.detect_cycles()
    emit_lexicon_dicts = [lex for _, lex in lexicons]
    ref_lexicon_dicts = [lex for _, lex in reference_lexicons]
    all_lexicon_dicts = emit_lexicon_dicts + ref_lexicon_dicts
    hot_dag_cbor_defs = compute_dag_cbor_hot_defs(
        all_lexicon_dicts,
        seed_ids=HOT_CORE_UNKNOWN_TYPES,
    )
    cbor_reachable_defs = compute_cbor_reachable_defs(
        all_lexicon_dicts,
        seed_ids=HOT_CORE_UNKNOWN_TYPES,
    )
    if overlay and ref_lexicon_dicts:
        cbor_reachable_defs = _prune_cross_module_non_cbor_overlay_defs(
            emit_lexicon_dicts,
            ref_lexicon_dicts,
            cbor_reachable_defs,
            seed_ids=HOT_CORE_UNKNOWN_TYPES,
        )
    hot_json_spec_defs = compute_hot_json_spec_defs(
        all_lexicon_dicts,
        seed_ids=tuple(HOT_JSON_SPEC_SEED_DEFS) + tuple(hot_json_spec_seed_defs or ()),
    )
    union_variant_defs = collect_union_variant_defs(all_lexicon_dicts)

    # Debug output
    print(f"Loaded {len(cycle_detector.type_properties)} types, {len(cycle_detector.union_variants)} unions")

    # Debug: show some union examples
    union_list = list(cycle_detector.union_variants.keys())
    if union_list:
        print(f"Sample unions: {union_list[:3]}")

    if cycle_detector.circular_properties:
        print(f"Detected {len(cycle_detector.circular_properties)} circular properties:")
        for type_name, prop_name in sorted(cycle_detector.circular_properties):
            print(f"  - {type_name}.{prop_name}")
    if cycle_detector.indirect_enums:
        print(f"Detected {len(cycle_detector.indirect_enums)} indirect enums:")
        for enum_name in sorted(cycle_detector.indirect_enums):
            print(f"  - {enum_name}")
    else:
        print("No indirect enums detected")

    def add_expected_file(relative_path, content):
        if relative_path in expected_files:
            raise ValueError(f"duplicate generated Swift target: {relative_path}")
        expected_files[relative_path] = content

    def process_lexicon(filepath, lexicon):
        lexicon_id = lexicon.get('id', '')
        defs = lexicon.get('defs', {})

        namespace_parts = namespace_segments(lexicon_id)
        current_level = namespace_hierarchy
        for part in namespace_parts:
            if part not in current_level:
                current_level[part] = {}
            current_level = current_level[part]

        main_type = defs.get('main', {}).get('type', '') if isinstance(defs.get('main'), dict) else ''
        for type_name, type_info in defs.items():
            type_kind = type_info.get('type', '')
            swift_lex_id = convert_to_camel_case(lexicon_id)
            swift_type_name = "." + convert_to_camel_case(type_name) if type_name != 'main' else ""
            # Only `$type`-polymorphic objects and records belong in `ATProtocolUnknownRegistry`
            # and `*Lexicons.register()`: exclude local non-union `#helper` objects defined inside
            # `query` / `procedure` endpoints while keeping every `record`, standalone `main`
            # `object`, `subscription` object, union variant, and `*.defs` / non-endpoint object.
            if type_kind in ['object', 'record']:
                type_key = f"{lexicon_id}#{type_name}" if type_name != 'main' else lexicon_id
                if (
                    type_kind == 'record'
                    or type_key in union_variant_defs
                    or main_type not in ('query', 'procedure')
                ):
                    type_dict[type_key] = f"{swift_lex_id}{swift_type_name}"

        should_emit_server_contracts = False
        if isinstance(emit_server_contracts, bool):
            should_emit_server_contracts = emit_server_contracts
        elif isinstance(emit_server_contracts, (list, tuple, set)):
            should_emit_server_contracts = any(
                lexicon_id == ns or lexicon_id.startswith(f"{ns}.")
                for ns in emit_server_contracts
            )

        should_emit_xrpc_error_parsing = False
        if isinstance(emit_xrpc_error_parsing, bool):
            should_emit_xrpc_error_parsing = emit_xrpc_error_parsing
        elif isinstance(emit_xrpc_error_parsing, (list, tuple, set)):
            should_emit_xrpc_error_parsing = any(
                lexicon_id == ns or lexicon_id.startswith(f"{ns}.")
                for ns in emit_xrpc_error_parsing
            )

        swift_code = SwiftCodeGenerator(
            lexicon,
            cycle_detector,
            emit_server_contracts=should_emit_server_contracts,
            emit_xrpc_error_parsing=should_emit_xrpc_error_parsing,
            property_type_overrides=property_type_overrides.pop(lexicon_id, None),
            inlinable_new_codable=inlinable_policy.matches(lexicon_id),
            concrete_new_codable_decode=concrete_decode,
            hot_dag_cbor_defs=hot_dag_cbor_defs,
            cbor_reachable_defs=cbor_reachable_defs,
            hot_json_spec_defs=hot_json_spec_defs,
        ).convert()
        if overlay:
            # Overlay files compile in a separate module and need the core import
            # (plus any parent overlay modules declared via `swift.extra_imports`).
            overlay_imports = "\n".join(["import Foundation", "import Petrel", *(f"import {m}" for m in extra_imports)])
            swift_code = swift_code.replace('import Foundation', overlay_imports, 1)

        # Create hierarchical output path based on lexicon namespace
        # e.g., "app.bsky.feed.post" -> "Lexicons/App/Bsky/"
        namespace_path = get_namespace_path(lexicon_id)
        output_filename = f"{convert_to_camel_case(lexicon_id)}.swift"
        output_file_path = f"Lexicons/{namespace_path}/{output_filename}"
        add_expected_file(output_file_path, swift_code)

    # Second pass: Generate code with cycle information
    for filepath, lexicon in lexicons:
        process_lexicon(filepath, lexicon)

    if property_type_overrides:
        raise ValueError(
            "swift.property_type_overrides names lexicons this manifest does not emit: "
            f"{sorted(property_type_overrides)}"
        )

    if overlay:
        # Overlay: extend the core client's namespace tree instead of regenerating it,
        # and register this package's types with the core decoder registry.
        overlay_namespaces = generate_swift_overlay_namespaces(
            namespace_hierarchy,
            reference_hierarchy,
            core_namespace_roots=core_namespace_roots,
        )
        overlay_imports = "\n".join(["import Foundation", "import Petrel", *(f"import {m}" for m in extra_imports)])
        overlay_client = (
            f"{overlay_imports}\n\n"
            f"// Generated namespace extensions for the {package_name} overlay package.\n\n"
            + overlay_namespaces
        )
        overlay_client_path = f'Client/ATProtoClient+{package_name}.swift'
        add_expected_file(overlay_client_path, overlay_client)

        registration_code = generate_overlay_registration(type_dict, package_name, extra_imports=extra_imports)
        registration_path = f'Client/{package_name}Lexicons.swift'
        add_expected_file(registration_path, registration_code)
    else:
        inlinable_registry = any(
            inlinable_policy.matches(type_key.split('#', 1)[0])
            for type_key in HOT_CORE_UNKNOWN_TYPES
            if type_key in type_dict
        )
        type_factory_code = generate_ATProtocolUnknownRegistry(
            type_dict,
            inlinable_registry=inlinable_registry,
            concrete_registry=concrete_decode,
            cbor_reachable_defs=cbor_reachable_defs,
        )
        swift_namespace_classes = generate_swift_namespace_classes(namespace_hierarchy)
        atproto_client = render_atproto_client(swift_namespace_classes)

        # Output ATProtocolUnknownRegistry to Core/Types within output folder
        type_factory_file_path = 'Core/Types/ATProtocolUnknownRegistry.swift'
        add_expected_file(type_factory_file_path, type_factory_code)

        # Output main client file to Client directory within output folder
        class_factory_file_path = 'Client/ATProtoClient+Generated.swift'
        add_expected_file(class_factory_file_path, atproto_client)

        # Compatibility shims are generator-owned so a closed regeneration
        # cannot silently discard the legacy source surface they preserve.
        compatibility_file_path = 'Compatibility/Petrel020Compatibility.swift'
        add_expected_file(compatibility_file_path, render_petrel_020_compatibility())

    await write_swift_projection(output_folder, expected_files)

    if lexicon_documents:
        type_name = lexicon_documents.get('type', 'BundledLexiconDocuments')
        await write_swift_projection(
            lexicon_documents['output'],
            {
                f'{type_name}.swift': render_lexicon_documents(
                    [lexicon for _, lexicon in lexicons],
                    type_name=type_name,
                    access=lexicon_documents.get('access', 'internal'),
                )
            },
        )


LEXICON_DOCUMENT_CHUNK = 20


def render_lexicon_documents(lexicons, type_name='BundledLexiconDocuments', access='internal'):
    """Swift source holding Lexicon documents as minified JSON string literals.

    Documents are ordered by NSID and appended in chunks, each in its own
    function: one array literal with hundreds of long strings is slow to type-check.
    """
    if access not in ('internal', 'public'):
        raise ValueError(f"lexicon_documents.access must be 'internal' or 'public', not {access!r}")
    if not re.fullmatch(r'[A-Z][A-Za-z0-9_]*', type_name):
        raise ValueError(f"lexicon_documents.type must be a Swift type name, not {type_name!r}")
    from templates import escape_swift_string_literal
    modifier = 'public ' if access == 'public' else ''
    ordered = sorted(lexicons, key=lambda lexicon: lexicon.get('id', ''))
    literals = [
        escape_swift_string_literal(json_io.dumps_compact(lexicon))
        for lexicon in ordered
    ]
    chunks = [literals[i:i + LEXICON_DOCUMENT_CHUNK] for i in range(0, len(literals), LEXICON_DOCUMENT_CHUNK)]
    lines = [
        'import Foundation',
        '',
        '/// The Lexicon documents the generated types of this package were built from, as JSON.',
        '///',
        '/// A runtime validator loads them to check data against the same schemas: the',
        '/// generated types enforce shape, the schemas also carry lengths, ranges and enums.',
        f'{modifier}enum {type_name} {{',
        '    /// The number of documents.',
        f'    {modifier}static let count = {len(literals)}',
        '',
        '    /// Every document as minified JSON, ordered by NSID.',
        f'    {modifier}static var all: [String] {{',
        '        var documents: [String] = []',
        '        documents.reserveCapacity(count)',
    ]
    lines += [f'        appendChunk{index}(to: &documents)' for index in range(len(chunks))]
    lines += ['        return documents', '    }']
    for index, chunk in enumerate(chunks):
        lines += ['', f'    private static func appendChunk{index}(to documents: inout [String]) {{']
        lines += [f'        documents.append("{literal}")' for literal in chunk]
        lines += ['    }']
    lines += ['}', '']
    return '\n'.join(lines)


def render_atproto_client(generated_classes):
    from templates import TemplateManager
    template_manager = TemplateManager()
    template = template_manager.env.get_template('ATProtoClientGeneratedMain.jinja')
    rendered_code = template.render(generated_classes=generated_classes)
    return rendered_code

def render_petrel_020_compatibility():
    from templates import TemplateManager
    template_manager = TemplateManager()
    template = template_manager.env.get_template('Petrel020Compatibility.jinja')
    return template.render()

def _core_dispatch_prefix(type_key: str) -> str:
    head = type_key.split('#', 1)[0]
    parts = head.split('.')
    return '.'.join(parts[:3])

HOT_CORE_UNKNOWN_TYPES = (
    "app.bsky.feed.post",
    "app.bsky.feed.threadgate",
    "app.bsky.actor.status",
    "app.bsky.actor.profile",
    "app.bsky.feed.like",
    "app.bsky.feed.repost",
    "app.bsky.feed.generator",
    "app.bsky.graph.list",
    "app.bsky.graph.starterpack",
)

def generate_ATProtocolUnknownRegistry(
    type_dict,
    inlinable_registry: bool = True,
    concrete_registry: bool = True,
    cbor_reachable_defs=None,
):
    from templates import TemplateManager
    template_manager = TemplateManager()
    template = template_manager.env.get_template('ATProtocolUnknownRegistry.jinja')
    grouped = {}
    cbor_grouped = {}
    all_cases = []
    cbor_all_cases = []
    cases_by_type = {}
    for idx, (type_key, swift_type) in enumerate(type_dict.items()):
        cbor_ok = True if cbor_reachable_defs is None else (type_key in cbor_reachable_defs)
        entry = {
            'id_case': f't{idx}',
            'type_name': type_key,
            'swift_type': swift_type,
            'cbor_enabled': cbor_ok,
        }
        all_cases.append(entry)
        cases_by_type[type_key] = entry
        prefix = _core_dispatch_prefix(type_key)
        grouped.setdefault(prefix, []).append(entry)
        if cbor_ok:
            cbor_all_cases.append(entry)
            cbor_grouped.setdefault(prefix, []).append(entry)
    dispatch_groups = [
        {'index': idx, 'prefix': prefix, 'cases': cases}
        for idx, (prefix, cases) in enumerate(grouped.items())
    ]
    cbor_dispatch_groups = [
        {'index': idx, 'prefix': prefix, 'cases': cases}
        for idx, (prefix, cases) in enumerate(cbor_grouped.items())
    ]
    hot_cases = [
        cases_by_type[type_key]
        for type_key in HOT_CORE_UNKNOWN_TYPES
        if type_key in cases_by_type
    ]

    return template.render(
        dispatch_groups=dispatch_groups,
        cbor_dispatch_groups=cbor_dispatch_groups,
        all_cases=all_cases,
        cbor_all_cases=cbor_all_cases,
        hot_cases=hot_cases,
        inlinable_registry=bool(inlinable_registry),
        concrete_registry=bool(concrete_registry),
    )

def generate_swift_overlay_namespaces(
    emit_hierarchy,
    reference_hierarchy,
    core_namespace_roots: Sequence[str] = (),
):
    """Namespace tree for an overlay package, as extensions on the core client.

    Nodes that already exist in the core (reference) hierarchy are extended;
    new nodes become nested values declared inside an extension, so e.g.
    ATProtoClient.Com.Example.Chat resolves exactly like a core namespace
    and the per-lexicon method extensions attach unchanged.
    """
    sections = []
    owned_reference_hierarchy = dict(reference_hierarchy)
    for root in normalize_core_namespace_roots(core_namespace_roots):
        owned_reference_hierarchy.setdefault(root, {})

    def class_path(parts):
        return 'ATProtoClient' + ''.join('.' + namespace_type_name(p) for p in parts)

    def render_new_value_tree(name, sub, depth):
        indent = '    ' * depth
        class_name = namespace_type_name(name)
        # A direct member inherits the public extension's visibility. Nested values do not.
        visibility = "" if depth == 1 else "public "
        code = f"{indent}{visibility}struct {class_name}: Sendable {{\n"
        code += f"{indent}    public let networkService: NetworkService\n"
        code += f"{indent}    public init(networkService: NetworkService) {{\n"
        code += f"{indent}        self.networkService = networkService\n"
        code += f"{indent}    }}\n\n"
        for child_name, child_sub in sub.items():
            child_class = namespace_type_name(child_name)
            code += (
                f"{indent}    public var {lower_camel(child_name)}: {child_class} "
                f"{{ {child_class}(networkService: networkService) }}\n\n"
            )
            code += render_new_value_tree(child_name, child_sub, depth + 1)
        code += f"{indent}}}\n\n"
        return code

    def render_extension(parent_parts, name, sub):
        target = class_path(parent_parts)
        class_name = namespace_type_name(name)
        prop = lower_camel(name)
        code = f"public extension {target} {{\n"
        # Computed access preserves immutable value semantics. On the actor this is
        # actor-isolated, matching the core root accessor (`await client.blue`).
        code += f"    var {prop}: {class_name} {{ {class_name}(networkService: networkService) }}\n\n"
        code += render_new_value_tree(name, sub, 1)
        code += "}\n\n"
        return code

    def walk(emit_node, ref_node, parts):
        for name, sub in emit_node.items():
            if ref_node is not None and name in ref_node:
                walk(sub, ref_node[name], parts + [name])
            else:
                sections.append(render_extension(parts, name, sub))

    walk(emit_hierarchy, owned_reference_hierarchy, [])
    return ''.join(sections)


def generate_overlay_registration(type_dict, package_name, extra_imports=()):
    """Startup registration of overlay types with the core decoder registry."""
    lines = [
        'import Foundation',
        'import Petrel',
        *(f'import {m}' for m in extra_imports),
        '',
        f'/// Registers all {package_name} lexicon types with Petrel\'s ATProtocolUnknown',
        '/// decoder registry so they decode eagerly into typed boxes when embedded in core responses.',
        '/// Call once at app startup, before decoding any responses containing these types.',
        f'public enum {package_name}Lexicons {{',
        '    @_optimize(size)',
        '    public static func register() {',
    ]
    for type_key, swift_type in type_dict.items():
        lines.append(
            f'        ATProtocolUnknown.registerDecoder(forType: "{type_key}", as: {swift_type}.self)'
        )
    lines += [
        '    }',
        '}',
        '',
    ]
    return '\n'.join(lines)


def lower_camel(segment):
    """Lexicon namespace segment -> lowerCamelCase Swift/Kotlin property name.

    Segments are already camelCase in lexicon ids (e.g. authManageLabelerService);
    only the first character needs lowering. Authority segments may also contain
    hyphens or start with a digit (`my-site`, `4chan`), neither of which is legal
    in an identifier: hyphens start a new word and a leading digit gets `_`.
    Reserved words are backtick-escaped (`client.com.example.default`)."""
    name = swift_member_name(segment)
    name = name[0].lower() + name[1:] if name else name
    return f'`{name}`' if name in SWIFT_RESERVED_IDENTIFIERS else name

def legacy_lowercase_alias(namespace, prop_name):
    """All-lowercase spelling earlier releases used for a namespace property, or None.

    Emitted as a deprecated alias so existing call sites keep compiling. There is
    none when the lowercase form is the current name, is not an identifier
    (hyphenated or digit-led segments never had one) or is a reserved word.
    """
    alias = namespace.lower()
    if alias == prop_name.strip('`'):
        return None
    if not re.fullmatch(r'[a-z_][a-z0-9_]*', alias) or alias in SWIFT_RESERVED_IDENTIFIERS:
        return None
    return alias


def generate_swift_namespace_classes(namespace_hierarchy, network_manager="NetworkService", depth=0):
    swift_code = ""
    indent = "    " * depth if depth else ""

    for namespace, sub_namespaces in namespace_hierarchy.items():
        class_name = namespace_type_name(namespace)
        prop_name = lower_camel(namespace)
        swift_code += (
            f"{indent}public var {prop_name}: {class_name} "
            f"{{ {class_name}(networkService: networkService) }}\n\n"
        )
        alias = legacy_lowercase_alias(namespace, prop_name)
        if alias is not None:
            swift_code += f"{indent}@available(*, deprecated, renamed: \"{prop_name}\")\n"
            swift_code += f"{indent}public var {alias}: {class_name} {{ {prop_name} }}\n\n"
        swift_code += f"{indent}public struct {class_name}: Sendable {{\n"
        swift_code += f"{indent}    public let networkService: NetworkService\n"
        swift_code += f"{indent}    public init(networkService: NetworkService) {{\n"
        swift_code += f"{indent}        self.networkService = networkService\n{indent}    }}\n\n"
        if sub_namespaces:
            swift_code += generate_swift_namespace_classes(sub_namespaces, network_manager, depth + 1)
        swift_code += f"{indent}}}\n\n"

    return swift_code

async def generate_kotlin_from_lexicons_recursive(
    folder_path,
    output_folder: str,
    exclude_namespaces=DEFAULT_EXCLUDED_NAMESPACES,
    reference_dirs=(),
    overlay=False,
    package_name='Petrel',
    include_ids=(),
    exclude_emit_ids=(),
):
    """Generate Kotlin code from lexicons."""
    namespace_hierarchy = {}
    expected_files = {}
    cycle_detector = CycleDetector()

    print("Generating Kotlin code...")

    emit_dirs = folder_path if isinstance(folder_path, (list, tuple)) else [folder_path]

    # First pass: load the emit set, then the reference set (type resolution only).
    # Emit shadows reference (see Swift counterpart).
    lexicons = await load_lexicons(
        emit_dirs,
        exclude_namespaces,
        cycle_detector,
        skip_ids=exclude_emit_ids,
        include_ids=include_ids,
    )
    emit_ids = {lex.get('id', '') for _, lex in lexicons}
    reference_dirs, reference_exclude = resolve_reference_dirs(reference_dirs, exclude_namespaces)
    reference_lexicons = await load_lexicons(
        reference_dirs,
        reference_exclude,
        cycle_detector,
        skip_ids=emit_ids,
        include_ids=include_ids,
    )
    reference_hierarchy = build_namespace_hierarchy(
        lex.get('id', '') for _, lex in reference_lexicons
    )

    # Detect circular dependencies (less critical for Kotlin but still useful)
    cycle_detector.detect_cycles()

    print(f"Loaded {len(lexicons)} lexicons for Kotlin generation")

    def add_expected_file(relative_path, content):
        if relative_path in expected_files:
            raise ValueError(f"duplicate generated Kotlin target: {relative_path}")
        expected_files[relative_path] = content

    for filepath, lexicon in lexicons:
        lexicon_id = lexicon.get('id', '')
        defs = lexicon.get('defs', {})

        # Build namespace hierarchy
        namespace_parts = namespace_segments(lexicon_id)
        current_level = namespace_hierarchy
        for part in namespace_parts:
            if part not in current_level:
                current_level[part] = {}
            current_level = current_level[part]

        # Generate Kotlin code
        kotlin_code = KotlinCodeGenerator(lexicon, cycle_detector, overlay=overlay).convert()

        # Create hierarchical output path based on lexicon namespace
        # e.g., "app.bsky.feed.post" -> "lexicons/app/bsky/"
        namespace_path = get_namespace_path(lexicon_id).lower()
        output_filename = f"{convert_to_pascal_case(lexicon_id)}.kt"
        output_file_path = f"lexicons/{namespace_path}/{output_filename}"
        add_expected_file(output_file_path, kotlin_code)

    # Generate namespace classes for Kotlin (inner content only, like Swift)
    if overlay:
        overlay_namespaces = generate_kotlin_overlay_namespaces(namespace_hierarchy, reference_hierarchy)
        overlay_path = f'client/{package_name}Namespaces.kt'
        add_expected_file(overlay_path, overlay_namespaces)
    else:
        kotlin_namespace_classes = generate_kotlin_namespace_classes(namespace_hierarchy)
        kotlin_client = render_kotlin_atproto_client(kotlin_namespace_classes)
        client_main_file_path = 'client/ATProtoClientGenerated.kt'
        add_expected_file(client_main_file_path, kotlin_client)

    await write_kotlin_projection(output_folder, expected_files)
    print(f"Kotlin generation complete: {len(lexicons)} files generated")


def render_kotlin_atproto_client(generated_classes):
    """Render the Kotlin ATProtoClient using the Jinja template."""
    from templates import TemplateManager
    template_manager = TemplateManager()
    template = template_manager.env.get_template('kotlin/KotlinClientMain.jinja')
    rendered_code = template.render(generated_classes=generated_classes)
    return rendered_code


def generate_kotlin_namespace_classes(namespace_hierarchy, depth=0):
    """Generate Kotlin namespace inner class hierarchy (content only, no class wrapper)."""
    kotlin_code = ""
    indent = "    " * depth

    if depth == 0:
        # Generate only the inner namespace content (injected into template)
        for namespace, sub_hierarchy in namespace_hierarchy.items():
            namespace_class = convert_to_pascal_case(namespace)
            prop_name = lower_camel(namespace)
            kotlin_code += f"    val {prop_name}: {namespace_class} = {namespace_class}()\n\n"
            alias = legacy_lowercase_alias(namespace, prop_name)
            if alias is not None:
                kotlin_code += f"    @Deprecated(\"Renamed\", ReplaceWith(\"{prop_name}\"))\n"
                kotlin_code += f"    val {alias}: {namespace_class} get() = {prop_name}\n\n"
            kotlin_code += f"    inner class {namespace_class} {{\n"
            kotlin_code += f"        val client: ATProtoClient get() = this@ATProtoClient\n"
            kotlin_code += generate_kotlin_namespace_classes(sub_hierarchy, depth + 2)
            kotlin_code += "    }\n\n"
    else:
        for namespace, sub_namespaces in namespace_hierarchy.items():
            class_name = convert_to_pascal_case(namespace)
            prop_name = lower_camel(namespace)
            kotlin_code += f"{indent}val {prop_name}: {class_name} = {class_name}()\n\n"
            alias = legacy_lowercase_alias(namespace, prop_name)
            if alias is not None:
                kotlin_code += f"{indent}@Deprecated(\"Renamed\", ReplaceWith(\"{prop_name}\"))\n"
                kotlin_code += f"{indent}val {alias}: {class_name} get() = {prop_name}\n\n"
            kotlin_code += f"{indent}inner class {class_name} {{\n"
            kotlin_code += f"{indent}    val client: ATProtoClient get() = this@ATProtoClient\n"
            if sub_namespaces:
                kotlin_code += generate_kotlin_namespace_classes(sub_namespaces, depth + 1)
            kotlin_code += f"{indent}}}\n\n"

    return kotlin_code


def generate_kotlin_overlay_namespaces(emit_hierarchy, reference_hierarchy):
    """Namespace tree for a Kotlin overlay module.

    Kotlin cannot add nested classes to another module's type, so new namespace
    nodes become standalone classes (ComExampleChatNamespace) reached via
    extension vals on the core client (or on an existing core inner class)."""
    extensions = []
    classes = []

    def pascal_concat(parts):
        return ''.join(convert_to_pascal_case(p) for p in parts)

    def declare_tree(parts, name, sub):
        cls = pascal_concat(parts + [name]) + 'Namespace'
        lines = [f"class {cls}(val client: ATProtoClient) {{"]
        for child, child_sub in sub.items():
            child_cls = pascal_concat(parts + [name, child]) + 'Namespace'
            lines.append(f"    val {lower_camel(child)}: {child_cls} get() = {child_cls}(client)")
        lines.append("}")
        classes.append('\n'.join(lines))
        for child, child_sub in sub.items():
            declare_tree(parts + [name], child, child_sub)

    def emit_new(parent_parts, name, sub):
        cls = pascal_concat(parent_parts + [name]) + 'Namespace'
        prop = lower_camel(name)
        if not parent_parts:
            extensions.append(f"val ATProtoClient.{prop}: {cls} get() = {cls}(this)")
        else:
            parent_target = 'ATProtoClient.' + '.'.join(convert_to_pascal_case(p) for p in parent_parts)
            extensions.append(f"val {parent_target}.{prop}: {cls} get() = {cls}(client)")
        declare_tree(parent_parts, name, sub)

    def walk(emit_node, ref_node, parts):
        for name, sub in emit_node.items():
            if ref_node is not None and name in ref_node:
                walk(sub, ref_node[name], parts + [name])
            else:
                emit_new(parts, name, sub)

    walk(emit_hierarchy, reference_hierarchy, [])

    header = (
        "// Generated namespace extensions for an overlay package.\n\n"
        "package blue.catbird.petrel.generated\n\n"
        "import blue.catbird.petrel.client.*\n\n"
    )
    return header + '\n'.join(extensions) + '\n\n' + '\n\n'.join(classes) + '\n'


def compute_rust_namespace_features(lexicons, schemas_by_ref=None):
    """Compute top-level 2-segment Cargo features and cross-namespace implication edges."""
    emit_ids = {lex.get('id', '') for _, lex in lexicons}
    feature_deps = {}

    def feature_for_nsid(nsid: str) -> str:
        parts = rust_module_file_segments(nsid)
        return "_".join(parts[:2]) if len(parts) >= 2 else parts[0]

    for _fp, lex in lexicons:
        lid = lex.get('id', '')
        src_feat = feature_for_nsid(lid)
        feature_deps.setdefault(src_feat, set())

        def walk(node):
            if isinstance(node, dict):
                ref_val = node.get('ref')
                if isinstance(ref_val, str) and not ref_val.startswith('#'):
                    _add_ref(ref_val)
                refs_val = node.get('refs')
                if isinstance(refs_val, list):
                    for r in refs_val:
                        if isinstance(r, str) and not r.startswith('#'):
                            _add_ref(r)
                for v in node.values():
                    walk(v)
            elif isinstance(node, list):
                for item in node:
                    walk(item)

        def _add_ref(ref_str: str):
            target_nsid, sep, frag = ref_str.partition('#')
            if target_nsid not in emit_ids:
                return
            if schemas_by_ref is not None:
                key = target_nsid if (not sep or frag == 'main') else f"{target_nsid}#{frag}"
                target_schema = schemas_by_ref.get(key)
                if isinstance(target_schema, dict) and target_schema.get('type') in (
                    'bytes', 'blob', 'cid-link'
                ):
                    return
            dst_feat = feature_for_nsid(target_nsid)
            if dst_feat != src_feat:
                feature_deps[src_feat].add(dst_feat)

        walk(lex)

    return {feat: sorted(deps) for feat, deps in sorted(feature_deps.items())}


async def generate_rust_from_lexicons_recursive(
    folder_path,
    output_folder: str,
    exclude_namespaces=DEFAULT_EXCLUDED_NAMESPACES,
    reference_dirs=(),
    overlay=False,
    package_name='Petrel',
    crate_path='crate',
    reference_crate='petrel_api',
    property_type_overrides=None,
    features=False,
    lexicon_documents=None,
    include_ids=(),
    exclude_emit_ids=(),
    feature_gates=None,
):
    """Generate Rust module tree from AT Protocol lexicons."""
    from rust_type_converter import (
        validate_rust_path,
        validate_rust_property_type_overrides,
    )

    crate_path = validate_rust_path(crate_path, field_name='rust.crate_path')
    reference_crate = validate_rust_path(reference_crate, field_name='rust.reference_crate')
    property_type_overrides = validate_rust_property_type_overrides(
        property_type_overrides, lexicon_scoped=True
    )
    expected_files = {}
    cycle_detector = CycleDetector()

    emit_dirs = folder_path if isinstance(folder_path, (list, tuple)) else [folder_path]

    lexicons = await load_lexicons(
        emit_dirs,
        exclude_namespaces,
        cycle_detector,
        skip_ids=exclude_emit_ids,
        include_ids=include_ids,
    )
    emit_ids = {lex.get('id', '') for _, lex in lexicons}
    reference_dirs, reference_exclude = resolve_reference_dirs(reference_dirs, exclude_namespaces)
    await load_lexicons(
        reference_dirs,
        reference_exclude,
        cycle_detector,
        skip_ids=emit_ids,
        include_ids=include_ids,
    )
    cycle_detector.detect_cycles()
    boxed_fields = compute_rust_boxed_fields(cycle_detector.schemas_by_ref)

    # No fallback: a generator that cannot be imported must fail the run. A
    # stub written through the closed projection would replace every module.
    from rust_code_generator import RustCodeGenerator

    def add_expected_file(relative_path, content):
        if relative_path in expected_files:
            raise ValueError(f"duplicate generated Rust target: {relative_path}")
        expected_files[relative_path] = content

    # Track directory -> sorted (file_stem, mod_ident) pairs so every directory gets a `mod.rs`.
    dir_children = {(): set()}
    lexicon_entries = []
    for _filepath, lexicon in lexicons:
        lexicon_id = lexicon.get('id', '')
        file_parts = tuple(rust_module_file_segments(lexicon_id))
        mod_idents = tuple(rust_module_segments(lexicon_id))
        for depth in range(len(file_parts)):
            parent = file_parts[:depth]
            child_stem = file_parts[depth]
            child_ident = mod_idents[depth]
            dir_children.setdefault(parent, set()).add((child_stem, child_ident))
            if depth + 1 < len(file_parts):
                dir_children.setdefault(file_parts[: depth + 1], set())
        lexicon_entries.append((lexicon, file_parts))

    prefix_module_bodies = {}
    for lexicon, file_parts in lexicon_entries:
        lexicon_id = lexicon.get('id', '')
        overrides = property_type_overrides.pop(lexicon_id, None)
        rust_code = RustCodeGenerator(
            lexicon,
            cycle_detector,
            emit_ids=emit_ids,
            crate_path=crate_path,
            reference_crate=reference_crate,
            overlay=overlay,
            property_type_overrides=overrides,
            boxed_fields=boxed_fields,
        ).convert()

        if file_parts in dir_children:
            if file_parts in prefix_module_bodies:
                raise ValueError(
                    f"duplicate generated Rust target: {'/'.join(file_parts)}/mod.rs"
                )
            prefix_module_bodies[file_parts] = rust_code
        else:
            rel_path = "/".join(file_parts) + ".rs"
            add_expected_file(rel_path, rust_code)

    if property_type_overrides:
        raise ValueError(
            "rust.property_type_overrides names lexicons this manifest does not emit: "
            f"{sorted(property_type_overrides)}"
        )

    for dir_parts in sorted(dir_children):
        children = sorted(dir_children[dir_parts], key=lambda item: item[0])
        dir_key = "/".join(dir_parts)
        gate = (feature_gates or {}).get(dir_key)
        gate_excluded = set(gate.get("exclude", ())) if gate else set()
        mod_lines = []
        for child_stem, child_ident in children:
            if features and len(dir_parts) == 1:
                feat_name = f"{dir_parts[0]}_{child_stem}"
                mod_lines.append(f'#[cfg(feature = "{feat_name}")]')
            elif gate and child_stem not in gate_excluded:
                mod_lines.append(f'#[cfg(feature = "{gate["feature"]}")]')
            if child_stem == "mod" and (*dir_parts, child_stem) in dir_children:
                # Avoid E0761: inside `<dir>/mod.rs`, `pub mod r#mod;` resolves
                # both `<dir>/mod.rs` and `<dir>/mod/mod.rs` unless disambiguated.
                mod_lines.append('#[path = "mod/mod.rs"]')
            mod_lines.append(f"pub mod {child_ident};")
        body = prefix_module_bodies.get(dir_parts)
        if body:
            preamble, rest = _split_rust_module_preamble(body)
            sections = []
            if preamble:
                sections.append(preamble)
            if mod_lines:
                sections.append("\n".join(mod_lines))
            if rest:
                sections.append(rest.rstrip("\n"))
            mod_content = "\n\n".join(sections) + "\n"
        else:
            mod_content = "\n".join(mod_lines) + ("\n" if mod_lines else "")
        mod_rel_path = "/".join((*dir_parts, "mod.rs")) if dir_parts else "mod.rs"
        add_expected_file(mod_rel_path, mod_content)

    if lexicon_documents:
        from pathlib import Path
        out_abs = Path(output_folder).resolve()
        docs_abs = Path(lexicon_documents['output']).resolve()
        if (
            docs_abs == out_abs
            or out_abs.is_relative_to(docs_abs)
            or docs_abs.is_relative_to(out_abs)
        ):
            raise ValueError(
                "rust.lexicon_documents.output must not overlap with rust.output"
            )
        module_name = lexicon_documents.get('module', 'bundled_lexicon_documents')
        access = lexicon_documents.get('access', 'internal')
        doc_source = render_rust_lexicon_documents(
            [lexicon for _, lexicon in lexicons],
            module_name=module_name,
            access=access,
        )
        vis = 'pub ' if access == 'public' else 'pub(crate) '

    await write_rust_projection(output_folder, expected_files)

    if lexicon_documents:
        await write_rust_projection(
            lexicon_documents['output'],
            {
                'mod.rs': f'{vis}mod {module_name};\n',
                f'{module_name}.rs': doc_source,
            },
        )


def render_rust_lexicon_documents(
    lexicons,
    module_name='bundled_lexicon_documents',
    access='internal',
):
    """Rust source holding Lexicon documents as minified JSON `&str` literals."""
    if access not in ('internal', 'public'):
        raise ValueError(
            f"rust.lexicon_documents.access must be 'internal' or 'public', not {access!r}"
        )
    if not isinstance(module_name, str) or not re.fullmatch(r'\A[a-z_][a-z0-9_]*\Z', module_name):
        raise ValueError(
            f"rust.lexicon_documents.module must be a snake_case Rust module name, not {module_name!r}"
        )
    from rust_enum_generator import rust_string_literal

    vis = 'pub ' if access == 'public' else 'pub(crate) '
    ordered = sorted(lexicons, key=lambda lexicon: lexicon.get('id', ''))
    literals = [
        rust_string_literal(json_io.dumps_compact(lexicon))
        for lexicon in ordered
    ]
    lines = [
        '//! Bundled AT Protocol lexicon documents as minified JSON strings.',
        '',
        '/// The number of bundled lexicon documents.',
        f'{vis}const COUNT: usize = {len(literals)};',
        '',
        '/// Every bundled lexicon document as minified JSON, ordered by NSID.',
    ]
    if literals:
        lines.append(f'{vis}const ALL: &[&str] = &[')
        lines.extend(f'    {literal},' for literal in literals)
        lines.append('];')
    else:
        lines.append(f'{vis}const ALL: &[&str] = &[];')
    lines.append('')
    return '\n'.join(lines)


def _split_rust_module_preamble(body: str) -> tuple[str, str]:
    """Separate leading `// Lexicon:` / `//!` lines so inner doc comments precede `pub mod` items."""
    lines = body.splitlines()
    idx = 0
    if idx < len(lines) and lines[idx].startswith("// Lexicon:"):
        idx += 1
    while idx < len(lines) and lines[idx].startswith("//!"):
        idx += 1
    if idx == 0:
        return "", body
    preamble = "\n".join(lines[:idx])
    while idx < len(lines) and lines[idx] == "":
        idx += 1
    rest = "\n".join(lines[idx:])
    return preamble, rest


def _resolve_kotlin_output():
    """Resolve the petrel-kotlin generated source root.

    run.py is always invoked from the Petrel/ repo root (e.g.
    ``python run.py Generator/lexicons Sources/Petrel/Generated --language both``),
    so we anchor the Kotlin output at CWD + petrel-kotlin/src/main/kotlin/com/atproto/generated
    rather than deriving it from output_dir (which used to produce stray
    Sources/Petrel/petrel-kotlin/ trees when dirname() didn't walk up far enough).
    """
    return os.path.join(
        os.getcwd(),
        'petrel-kotlin', 'src', 'main', 'kotlin', 'com', 'atproto', 'generated',
    )


async def run_manifest(
    manifest_path,
    language='all',
    graph_path=None,
    default_core_namespace_roots: Sequence[str] = (),
):
    """Generate from a manifest file (see Generator/manifests/*.json).

    When ``graph_path`` is given, an overlay inherits the core package's owned
    namespace roots from the graph, so overlays extend shared roots even if their
    own manifest omits ``core_namespace_roots``. The default is discovered by the
    CLI (run.py), not here, so unit tests calling run_manifest stay hermetic.
    """
    manifest = load_manifest(manifest_path)
    kind = manifest.get('package', {}).get('kind', 'core')

    if kind == 'app-intents':
        # App Intents manifests are Swift-only and use a bespoke curation-driven
        # generator (generator/app_intents_generator.py) rather than the
        # per-lexicon SwiftCodeGenerator pipeline below — see that module's
        # docstring for why. Deferred import to avoid import-time coupling with
        # the core/overlay path for manifest kinds that never touch it.
        if language == 'kotlin':
            raise ValueError(f"app-intents manifest {manifest_path} does not support --language kotlin")
        if language == 'rust':
            raise ValueError(f"app-intents manifest {manifest_path} does not support --language rust")
        if manifest.get('kotlin'):
            raise ValueError(f"app-intents manifest {manifest_path} must not declare a 'kotlin' output")
        if manifest.get('rust'):
            raise ValueError(f"app-intents manifest {manifest_path} must not declare a 'rust' output")
        from app_intents_generator import AppIntentsGenerator
        await AppIntentsGenerator(manifest, manifest_path).generate()
        return

    lex = manifest.get('lexicons', {})
    emit_dirs = lex.get('emit', [])
    reference_dirs = lex.get('reference', [])
    exclude = tuple(lex.get('exclude_namespaces', []))
    include_ids = frozenset(lex.get('include_ids', ()))
    exclude_emit_ids = frozenset(lex.get('exclude_emit_ids', ()))
    package = manifest.get('package', {})
    kind = package.get('kind', 'core')
    package_name = package.get('name', 'Petrel')
    # Validate the manifest's own declared roots first (normalize rejects a bare
    # string/dict/None), then union with roots inherited from the graph's core
    # package; both operands are already-normalized tuples of valid roots.
    declared_roots = normalize_core_namespace_roots(
        package.get('core_namespace_roots', ()),
        source='package.core_namespace_roots',
    )
    inherited_roots = resolve_owned_namespace_roots(graph_path) if kind == 'overlay' else ()
    fallback_roots = (
        normalize_core_namespace_roots(
            default_core_namespace_roots,
            source='default_core_namespace_roots',
        )
        if kind == 'overlay'
        else ()
    )
    core_namespace_roots = normalize_core_namespace_roots(
        declared_roots + inherited_roots + fallback_roots,
        source='package.core_namespace_roots',
    )
    if kind not in ('core', 'overlay'):
        raise ValueError(f"Unknown package.kind '{kind}' in {manifest_path}")
    overlay = kind == 'overlay'
    if overlay and not reference_dirs:
        raise ValueError(f"overlay manifest {manifest_path} must declare lexicons.reference dirs")

    tasks = []
    swift_cfg = manifest.get('swift')
    if swift_cfg and language in ('swift', 'both', 'all'):
        swift_inlinable = (
            swift_cfg['inlinable_new_codable']
            if 'inlinable_new_codable' in swift_cfg
            else 'tiered'
        )
        swift_concrete_decode = (
            swift_cfg['concrete_new_codable_decode']
            if 'concrete_new_codable_decode' in swift_cfg
            else True
        )
        tasks.append(generate_swift_from_lexicons_recursive(
            emit_dirs, swift_cfg['output'],
            exclude_namespaces=exclude, reference_dirs=reference_dirs,
            overlay=overlay, package_name=package_name,
            core_namespace_roots=core_namespace_roots,
            emit_server_contracts=swift_cfg.get('emit_server_contracts', False),
            emit_xrpc_error_parsing=swift_cfg.get('emit_xrpc_error_parsing', False),
            property_type_overrides=swift_cfg.get('property_type_overrides'),
            lexicon_documents=swift_cfg.get('lexicon_documents'),
            inlinable_new_codable=swift_inlinable,
            concrete_new_codable_decode=swift_concrete_decode,
            hot_json_spec_seed_defs=swift_cfg.get('hot_json_spec_seed_defs', ()),
            include_ids=include_ids,
            exclude_emit_ids=exclude_emit_ids,
            extra_imports=tuple(swift_cfg.get('extra_imports', ())),
        ))
    kotlin_cfg = manifest.get('kotlin')
    if kotlin_cfg and language in ('kotlin', 'both', 'all'):
        tasks.append(generate_kotlin_from_lexicons_recursive(
            emit_dirs, kotlin_cfg['output'],
            exclude_namespaces=exclude, reference_dirs=reference_dirs,
            overlay=overlay, package_name=package_name,
            include_ids=include_ids,
            exclude_emit_ids=exclude_emit_ids,
        ))
    rust_cfg = manifest.get('rust')
    if rust_cfg and language in ('rust', 'all'):
        from rust_type_converter import (
            validate_rust_path,
            validate_rust_property_type_overrides,
        )

        validated_crate_path = validate_rust_path(
            rust_cfg.get('crate_path', 'crate'), field_name='rust.crate_path'
        )
        validated_reference_crate = validate_rust_path(
            rust_cfg.get('reference_crate', 'petrel_api'), field_name='rust.reference_crate'
        )
        validated_overrides = validate_rust_property_type_overrides(
            rust_cfg.get('property_type_overrides'), lexicon_scoped=True
        )
        rust_exclude = (
            tuple(rust_cfg['exclude_namespaces'])
            if 'exclude_namespaces' in rust_cfg
            else exclude
        )
        rust_include_ids = (
            frozenset(rust_cfg['include_ids'])
            if 'include_ids' in rust_cfg
            else include_ids
        )
        rust_exclude_emit_ids = (
            frozenset(rust_cfg['exclude_emit_ids'])
            if 'exclude_emit_ids' in rust_cfg
            else exclude_emit_ids
        )
        tasks.append(generate_rust_from_lexicons_recursive(
            emit_dirs, rust_cfg['output'],
            exclude_namespaces=rust_exclude, reference_dirs=reference_dirs,
            overlay=overlay, package_name=package_name,
            crate_path=validated_crate_path,
            reference_crate=validated_reference_crate,
            property_type_overrides=validated_overrides,
            features=bool(rust_cfg.get('features', False)),
            lexicon_documents=rust_cfg.get('lexicon_documents'),
            include_ids=rust_include_ids,
            exclude_emit_ids=rust_exclude_emit_ids,
            feature_gates=rust_cfg.get('feature_gates'),
        ))
    await asyncio.gather(*tasks)


async def main(input_dir, output_dir, language='swift'):
    """Main entry point supporting multiple languages (legacy positional CLI)."""
    if language == 'rust':
        raise ValueError(
            "Rust code generation requires --manifest (legacy positional CLI does not support --language rust)"
        )
    if language == 'swift':
        await generate_swift_from_lexicons_recursive(input_dir, output_dir)
    elif language == 'kotlin':
        kotlin_output = _resolve_kotlin_output()
        await generate_kotlin_from_lexicons_recursive(input_dir, kotlin_output)
    elif language == 'both':
        # Swift goes directly to output_dir (same as --language swift)
        # Kotlin goes to petrel-kotlin/ package directory
        kotlin_output = _resolve_kotlin_output()

        await asyncio.gather(
            generate_swift_from_lexicons_recursive(input_dir, output_dir),
            generate_kotlin_from_lexicons_recursive(input_dir, kotlin_output)
        )
    else:
        raise ValueError(f"Unsupported legacy positional language: {language!r}")


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == '--manifest':
        language = sys.argv[3] if len(sys.argv) > 3 else 'all'
        asyncio.run(run_manifest(sys.argv[2], language))
        sys.exit(0)

    if len(sys.argv) < 3:
        print("Usage: python main.py <input_dir> <output_dir> [language]")
        print("       python main.py --manifest <manifest.json> [language]")
        sys.exit(1)

    input_dir = sys.argv[1]
    output_dir = sys.argv[2]
    language = sys.argv[3] if len(sys.argv) > 3 else 'swift'

    asyncio.run(main(input_dir, output_dir, language))
