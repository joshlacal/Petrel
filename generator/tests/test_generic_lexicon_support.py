"""Generator behaviour for lexicons Petrel does not ship.

The corpus bundled with Petrel is uniform: four-segment NSIDs, no hyphens, no inline
objects, no union bodies. Third-party lexicons are not, so shared schema validation,
identifier helpers, and manifest/fixture invariants are tested here. Swift codegen
regression coverage lives in SwiftGenerator/Tests/PetrelGenModelTests.
"""
import json
import os
import pathlib
import re
import sys
import unittest


GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
REPOSITORY_ROOT = GENERATOR_DIR.parent
sys.path.insert(0, str(GENERATOR_DIR))

from base_code_generator import validate_lexicon_schema
from main import (
    CORE_LEXICON_DIR,
    CORE_REFERENCE_TOKEN,
    build_namespace_hierarchy,
    lower_camel,
    namespace_segments,
    resolve_reference_dirs,
)
from utils import (
    convert_ref,
    convert_to_camel_case,
    namespace_type_name,
    namespace_type_path,
    normalize_ref,
    swift_member_name,
)


def lexicon(lexicon_id, defs):
    return {"lexicon": 1, "id": lexicon_id, "defs": defs}


def object_def(properties=None, **extra):
    return {"type": "object", "properties": properties or {}, **extra}


class NamespaceDepthTests(unittest.TestCase):
    """lex-6: the namespace tree and the method extensions agree at any NSID depth."""

    def test_namespace_is_every_segment_but_the_name(self):
        self.assertEqual(namespace_segments("com.example.getRoot"), ["com", "example"])
        self.assertEqual(namespace_segments("app.bsky.feed.getTimeline"), ["app", "bsky", "feed"])
        self.assertEqual(
            namespace_segments("fm.example.alpha.feed.getPlay"),
            ["fm", "example", "alpha", "feed"],
        )

    def test_hierarchy_has_one_node_per_namespace_segment_and_none_for_the_name(self):
        hierarchy = build_namespace_hierarchy([
            "com.example.getRoot",
            "com.example.widget.getThing",
            "fm.example.alpha.beta.gamma.getDeep",
        ])
        self.assertEqual(
            hierarchy,
            {
                "com": {"example": {"widget": {}}},
                "fm": {"example": {"alpha": {"beta": {"gamma": {}}}}},
            },
        )


class IdentifierTests(unittest.TestCase):
    """Hyphens and leading digits are legal in NSID authority segments."""

    def test_type_names(self):
        self.assertEqual(convert_to_camel_case("com.my-site.feed.getPost"), "ComMySiteFeedGetPost")
        self.assertEqual(convert_to_camel_case("io.4ever.thing"), "Io4everThing")
        self.assertEqual(convert_to_camel_case("4chan.lex.thing"), "_4chanLexThing")
        self.assertEqual(convert_to_camel_case("my-def"), "MyDef")
        # Unchanged for every name in the bundled corpus.
        self.assertEqual(convert_to_camel_case("app.bsky.feed.getTimeline"), "AppBskyFeedGetTimeline")
        self.assertEqual(convert_to_camel_case("viewerState"), "ViewerState")

    def test_member_names(self):
        self.assertEqual(swift_member_name("created-at"), "createdAt")
        self.assertEqual(swift_member_name("cid-link"), "cidLink")
        self.assertEqual(swift_member_name("4ever"), "_4ever")
        self.assertEqual(swift_member_name("createdAt"), "createdAt")
        self.assertEqual(swift_member_name("snake_case"), "snake_case")
        self.assertEqual(swift_member_name("URL"), "URL")

    def test_namespace_names_never_collide_with_their_accessor_or_a_reserved_type(self):
        self.assertEqual(namespace_type_name("my-site"), "MySite")
        self.assertEqual(lower_camel("my-site"), "mySite")
        # `_4ever` for both the struct and the property would be ambiguous.
        self.assertEqual(namespace_type_name("4ever"), "N4ever")
        self.assertEqual(lower_camel("4ever"), "_4ever")
        self.assertEqual(namespace_type_name("type"), "Type_")
        self.assertEqual(namespace_type_name("protocol"), "Protocol_")
        self.assertEqual(lower_camel("default"), "`default`")
        self.assertEqual(
            namespace_type_path("io.my-site.4ever.type.getThing"),
            "Io.MySite.N4ever.Type_",
        )

    def test_whole_nsid_and_ref_agree_on_the_container_name(self):
        nsid = "io.my-site.4ever.deep.submitThing"
        self.assertEqual(convert_ref(f"{nsid}#thing"), f"{convert_to_camel_case(nsid)}.Thing")
        self.assertEqual(convert_ref(nsid), convert_to_camel_case(nsid))

    def test_hyphenated_property_schema_is_valid(self):
        validate_lexicon_schema(lexicon("com.example.thing", {"main": object_def({"cid-link": {"type": "cid-link"}})}))

    def test_property_names_that_could_escape_a_literal_are_still_rejected(self):
        for name in ('a"b', "a b", "a\\(b)", "a\nb", ""):
            with self.subTest(name=name):
                with self.assertRaises(ValueError):
                    validate_lexicon_schema(lexicon("com.example.thing", {"main": object_def({name: {"type": "string"}})}))


class RefNormalizationTests(unittest.TestCase):
    """lex-19: `nsid#main` and `nsid` are the same ref; `$type` never carries `#main`."""

    def test_normalize_ref(self):
        self.assertEqual(normalize_ref("#post", "com.example.feed"), "com.example.feed#post")
        self.assertEqual(normalize_ref("#main", "com.example.feed"), "com.example.feed")
        self.assertEqual(normalize_ref("com.example.note#main", "com.example.feed"), "com.example.note")
        self.assertEqual(normalize_ref("com.example.note", "com.example.feed"), "com.example.note")
        self.assertEqual(normalize_ref("com.example.defs#view", "com.example.feed"), "com.example.defs#view")


class SchemaRuleTests(unittest.TestCase):
    """lex-27: documents the Lexicon specification calls invalid do not generate."""

    def test_only_language_version_one_is_read(self):
        for version in (2, "1", None):
            with self.subTest(version=version):
                document = {"lexicon": version, "id": "com.example.thing", "defs": {"main": object_def()}}
                if version is None:
                    del document["lexicon"]
                with self.assertRaisesRegex(ValueError, "Unsupported Lexicon language version"):
                    validate_lexicon_schema(document)

    def test_a_lexicon_needs_at_least_one_definition(self):
        with self.assertRaisesRegex(ValueError, "has no definitions"):
            validate_lexicon_schema({"lexicon": 1, "id": "com.example.thing", "defs": {}})

    def test_a_primary_type_must_be_named_main(self):
        for primary in ("record", "query", "procedure", "subscription", "permission-set"):
            with self.subTest(primary=primary):
                with self.assertRaisesRegex(ValueError, "only allowed as 'main'"):
                    validate_lexicon_schema(lexicon("com.example.thing", {"other": {"type": primary}}))
        validate_lexicon_schema(lexicon("com.example.thing", {"main": {"type": "query"}}))

    def test_definition_types_that_cannot_be_named_are_rejected(self):
        for kind in ({"type": "ref", "ref": "com.atproto.repo.strongRef"}, {"type": "unknown"}, {"type": "params"}):
            with self.subTest(kind=kind["type"]):
                with self.assertRaisesRegex(ValueError, "cannot be a named definition"):
                    validate_lexicon_schema(lexicon("com.example.thing", {"demo": kind}))

    def test_a_record_must_wrap_an_object_schema(self):
        with self.assertRaisesRegex(ValueError, "must declare a 'record' schema of type 'object'"):
            validate_lexicon_schema(lexicon("com.example.thing", {"main": {"type": "record", "key": "any", "record": {"properties": {}}}}))

    def test_every_official_invalid_schema_vector_is_rejected(self):
        # atproto-interop-tests/lexicon/lexicon-invalid.json, vendored for the runtime
        # model (Tests/PetrelLexiconTests), read here from the same file.
        vectors = REPOSITORY_ROOT / "Tests" / "PetrelLexiconTests" / "Vectors" / "lexicon" / "lexicon-invalid.json"
        if not vectors.exists():
            self.skipTest("lexicon vectors are not part of this checkout")
        rejected = []
        cases = json.loads(vectors.read_text())
        for case in cases:
            try:
                validate_lexicon_schema(case["lexicon"])
            except Exception:
                rejected.append(case["name"])
        self.assertEqual(len(cases), 7)
        self.assertEqual(rejected, [case["name"] for case in cases])


class OverlayManifestTests(unittest.TestCase):
    def test_petrel_core_token_resolves_to_the_bundled_lexicons_and_their_exclusions(self):
        directories, exclude = resolve_reference_dirs([CORE_REFERENCE_TOKEN, "other/dir"], ("com.example.private",))
        self.assertEqual(directories, [CORE_LEXICON_DIR, "other/dir"])
        self.assertTrue(os.path.isdir(CORE_LEXICON_DIR))
        self.assertIn("com.example.private", exclude)
        # What the core package itself does not generate cannot be referenced.
        core_manifest = json.loads((GENERATOR_DIR / "manifests" / "petrel-core.json").read_text())
        for namespace in core_manifest["lexicons"]["exclude_namespaces"]:
            self.assertIn(namespace, exclude)

    def test_reference_list_without_the_token_is_left_alone(self):
        self.assertEqual(resolve_reference_dirs(["a", "b"], ("x",)), (["a", "b"], ("x",)))


class LexiconDocumentBundleTests(unittest.TestCase):
    """The Lexicon documents emitted for the runtime validator (LexiconCatalog.bundled())."""

    @staticmethod
    def decode_literals(source):
        literals = re.findall(r'documents\.append\("((?:[^"\\]|\\.)*)"\)', source)
        return [json.loads(json.loads(f'"{literal}"')) for literal in literals]

    def test_core_manifest_bundles_its_documents_into_petrel_lexicon(self):
        manifest = json.loads((GENERATOR_DIR / "manifests" / "petrel-core.json").read_text())
        self.assertEqual(
            manifest["swift"]["lexicon_documents"],
            {"output": "Sources/PetrelLexicon/Generated", "type": "BundledLexiconDocuments"},
        )
        bundled = REPOSITORY_ROOT / "Sources" / "PetrelLexicon" / "Generated" / "BundledLexiconDocuments.swift"
        decoded = self.decode_literals(bundled.read_text())
        ids = [document["id"] for document in decoded]
        self.assertEqual(ids, sorted(ids))
        self.assertIn("app.bsky.feed.post", ids)
        excluded = manifest["lexicons"]["exclude_namespaces"]
        self.assertFalse([nsid for nsid in ids if any(nsid.startswith(ns + ".") for ns in excluded)])
        # Byte-for-byte the schemas the generator read.
        on_disk = {}
        for path in (GENERATOR_DIR / "lexicons").rglob("*.json"):
            document = json.loads(path.read_text())
            on_disk[document["id"]] = document
        for document in decoded:
            self.assertEqual(document, on_disk[document["id"]])


class FixtureManifestTests(unittest.TestCase):
    """The fixture module is generated from a manifest a third party could have written."""

    def test_fixture_manifest_is_an_overlay_on_the_bundled_lexicons(self):
        manifest = json.loads((REPOSITORY_ROOT / "Tests" / "LexiconFixture" / "lexgen.json").read_text())
        self.assertEqual(manifest["package"]["kind"], "overlay")
        self.assertEqual(manifest["lexicons"]["reference"], [CORE_REFERENCE_TOKEN])
        self.assertNotIn("kotlin", manifest)

    def test_fixture_includes_the_official_catalog_lexicons(self):
        catalog = REPOSITORY_ROOT / "Tests" / "LexiconFixture" / "lexicons" / "catalog"
        ids = sorted(json.loads(path.read_text())["id"] for path in catalog.glob("*.json"))
        self.assertEqual(
            ids,
            [
                "example.lexicon.permissionset",
                "example.lexicon.procedure",
                "example.lexicon.query",
                "example.lexicon.record",
                "example.lexicon.subscription",
            ],
        )


if __name__ == "__main__":
    unittest.main()
