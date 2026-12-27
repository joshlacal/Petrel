import copy
import json_io
import lexicon_model
import sys
import os
import asyncio
import aiofiles
import re
from collections.abc import Sequence
from kotlin_code_generator import KotlinCodeGenerator
from kotlin_type_converter import convert_to_pascal_case
from rust_type_converter import (
    compute_rust_boxed_fields,
    rust_module_file_segments,
    rust_module_segments,
)
from utils import convert_to_camel_case, swift_member_name
from cycle_detector import CycleDetector
from generated_projection import write_kotlin_projection, write_rust_projection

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

SWIFT_BACKEND_RETIRED_MESSAGE = (
    "Swift lexicon generation has moved to petrel-gen-swift (SwiftGenerator/). "
    "For overlay packages, run `swift package --allow-writing-to-package-directory "
    "--allow-network-connections all:443 petrel-lexgen --manifest <manifest>` "
    "(or from a Petrel checkout, `swift run --package-path SwiftGenerator "
    "petrel-gen-swift --manifest <manifest>`). "
    "Use `--language kotlin` or `--language rust` with the Python generator."
)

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

    if language in ('swift', 'both') or (language == 'all' and manifest.get('swift')):
        raise ValueError(SWIFT_BACKEND_RETIRED_MESSAGE)

    tasks = []
    kotlin_cfg = manifest.get('kotlin')
    if kotlin_cfg and language in ('kotlin', 'all'):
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


async def main(input_dir, output_dir, language='kotlin'):
    """Main entry point supporting Kotlin generation (legacy positional CLI)."""
    if language == 'rust':
        raise ValueError(
            "Rust code generation requires --manifest (legacy positional CLI does not support --language rust)"
        )
    if language in ('swift', 'both'):
        raise ValueError(SWIFT_BACKEND_RETIRED_MESSAGE)
    if language == 'kotlin':
        kotlin_output = _resolve_kotlin_output()
        await generate_kotlin_from_lexicons_recursive(input_dir, kotlin_output)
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
