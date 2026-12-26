import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

GENERATOR_DIR = pathlib.Path(__file__).resolve().parent.parent
if str(GENERATOR_DIR) not in sys.path:
    sys.path.insert(0, str(GENERATOR_DIR))
TESTS_DIR = pathlib.Path(__file__).resolve().parent
if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))

from main import generate_ATProtocolUnknownRegistry  # noqa: E402
from swift_code_generator import (  # noqa: E402
    SwiftCodeGenerator,
    compute_cbor_reachable_defs,
    compute_dag_cbor_hot_defs,
)
from swift_test_stubs import CONTAINER_STUB  # noqa: E402
from templates import TemplateManager  # noqa: E402


def _canonical_post_record_lexicon() -> dict:
    return {
        "lexicon": 1,
        "id": "app.bsky.feed.post",
        "defs": {
            "main": {
                "type": "record",
                "key": "tid",
                "record": {
                    "type": "object",
                    "required": ["text", "createdAt"],
                    "properties": {
                        "createdAt": {"type": "string", "format": "datetime"},
                        "embed": {
                            "type": "union",
                            "refs": ["#replyRef", "com.example.other#card"],
                        },
                        "text": {"type": "string"},
                    },
                },
            },
            "replyRef": {
                "type": "object",
                "required": ["cid"],
                "properties": {
                    "cid": {"type": "string"},
                },
            },
        },
    }


def _data_and_bytes_lexicon() -> dict:
    return {
        "lexicon": 1,
        "id": "com.example.sync.subscribeRepos",
        "defs": {
            "main": {
                "type": "subscription",
                "message": {
                    "schema": {
                        "type": "union",
                        "refs": ["#commit"],
                    }
                },
            },
            "commit": {
                "type": "object",
                "required": ["seq", "blocks"],
                "properties": {
                    "seq": {"type": "integer"},
                    "blocks": {"type": "bytes"},
                    "tooBig": {"type": "boolean"},
                },
            },
        },
    }


def _http_query_wrapper_lexicon() -> dict:
    return {
        "lexicon": 1,
        "id": "com.example.api.getStatus",
        "defs": {
            "main": {
                "type": "query",
                "output": {
                    "encoding": "application/json",
                    "schema": {
                        "type": "object",
                        "required": ["ok"],
                        "properties": {
                            "ok": {"type": "boolean"},
                            "cursor": {"type": "string"},
                        },
                    },
                },
            }
        },
    }


class DagCborDirectGenerationTests(unittest.TestCase):
    def test_canonical_key_order_and_preframed_literals_in_encode_and_spec_decode(self):
        lex = _canonical_post_record_lexicon()
        generated = SwiftCodeGenerator(lex, hot_dag_cbor_defs={"app.bsky.feed.post"}).convert()

        # Verify canonical order: "text" (4) < "$type" (5, '$'=0x24) < "embed" (5, 'e'=0x65) < "createdAt" (9)
        encode_start = generated.index("public func _encodeDAGCBOR(")
        encode_end = generated.index("public func hash(", encode_start)
        encode_body = generated[encode_start:encode_end]

        idx_text = encode_body.index('_appendPreformattedCBOR("\\u{64}text")')
        idx_type = encode_body.index('_appendPreformattedCBOR("\\u{65}$type\\u{72}app.bsky.feed.post")')
        idx_embed = encode_body.index('_appendPreformattedCBOR("\\u{65}embed")')
        idx_created = encode_body.index('_appendPreformattedCBOR("\\u{69}createdAt")')
        self.assertLess(idx_text, idx_type)
        self.assertLess(idx_type, idx_embed)
        self.assertLess(idx_embed, idx_created)
        self.assertIn("encoder._beginCanonicalMap(", encode_body)
        self.assertIn("encoder._beginDynamicCanonicalMap(", encode_body)
        self.assertIn("encoder._encodeDynamicMapEntry(", encode_body)
        self.assertIn("encoder._endDynamicCanonicalMap(", encode_body)
        self.assertIn("encoder._endCanonicalMap()", encode_body)
        self.assertNotIn("_encodeDAGCBORWithExtraFields", generated)

        # Verify spec decode checks keys in the same canonical order
        decode_start = generated.index("from decoder: inout CBORParserDecoder,")
        decode_end = generated.index("while _c.hasMore {", decode_start)
        spec_body = generated[decode_start:decode_end]
        self.assertIn("spec: do {", spec_body)
        d_text = spec_body.index('_trySpecField("\\u{64}text"')
        d_type = spec_body.index('_tryMatchCanonicalCBORKey("\\u{65}$type"')
        d_embed = spec_body.index('_tryMatchCanonicalCBORKey("\\u{65}embed"')
        d_created = spec_body.index('_tryMatchCanonicalCBORKey("\\u{69}createdAt"')
        self.assertLess(d_text, d_type)
        self.assertLess(d_type, d_embed)
        self.assertLess(d_embed, d_created)

    def test_cbor_sorted_fields_and_preframed_filter_edge_cases(self):
        self.assertIsNone(TemplateManager.cbor_preframed_key_literal(""))
        self.assertIsNone(TemplateManager.cbor_preframed_key_literal("x" * 128))
        lit_1 = TemplateManager.cbor_preframed_key_literal("a")
        self.assertEqual(lit_1, '"\\u{61}a"')
        lit_24 = TemplateManager.cbor_preframed_key_literal("a" * 24)
        self.assertEqual(lit_24, f'"\\u{{78}}\\u{{18}}{"a" * 24}"')

        fields = [
            {"name": "createdAt"},
            {"name": "embed"},
            {"name": "text"},
        ]
        ordered = [e["wire_name"] for e in TemplateManager.cbor_sorted_fields(fields)]
        self.assertEqual(ordered, ["text", "$type", "embed", "createdAt"])

    def test_subscription_message_union_and_commit_blocks_direct_cbor(self):
        lex = _data_and_bytes_lexicon()
        generated = SwiftCodeGenerator(
            lex,
            hot_dag_cbor_defs={"com.example.sync.subscribeRepos", "com.example.sync.subscribeRepos#commit"},
        ).convert()

        # Subscription Message union implements _PetrelCBOREventStreamMessage and direct dispatch
        self.assertIn("_PetrelCBOREventStreamMessage", generated)
        self.assertIn("try Commit._decodeDAGCBOR(from: &decoder, hidingTypeTag: true)", generated)
        self.assertIn('payload.wireTypeTag = "com.example.sync.subscribeRepos#commit"', generated)
        self.assertIn("public static func decodeEventStreamPayload(", generated)
        self.assertIn("typeTag: UTF8Span,", generated)
        self.assertIn("from decoder: inout CBORParserDecoder", generated)
        self.assertNotIn("JSONDecoder", generated.split("decodeEventStreamPayload")[1].split("public func encode(")[0])
        self.assertIn("_LexiconUnionCBORCoding.decodeFromGeneric(Self.self, from: &decoder)", generated)
        self.assertIn("return .commit(try d.decode(Commit.self))", generated)

        # Commit.blocks is Bytes -> decodes/encodes directly without base64
        commit_cbor_decode = generated.split("public static func _decodeDAGCBOR(")[1].split("public func _encodeDAGCBOR(")[0]
        self.assertNotIn("base64", commit_cbor_decode.lower())
        commit_cbor_encode = generated.split("public func _encodeDAGCBOR(")[1].split("public func hash(")[0]
        self.assertNotIn("base64", commit_cbor_encode.lower())
        self.assertIn("_appendPreformattedCBOR(\"\\u{66}blocks\")", commit_cbor_encode)

    def test_external_subscription_payload_uses_header_injecting_bridge(self):
        lex = _data_and_bytes_lexicon()
        lex["defs"]["main"]["message"]["schema"]["refs"].append("com.example.external#event")
        generated = SwiftCodeGenerator(lex).convert()
        self.assertNotIn("_PetrelCBOREventStreamMessage", generated)
        self.assertNotIn("func decodeEventStreamPayload", generated)
        self.assertNotIn("Message: _PetrelFastDAGCBORCodable", generated)
        self.assertIn("public enum Message: Codable, Sendable, XRPCSubscriptionMessage", generated)

    def test_prop_type_data_uses_major2_bstr_helpers_never_base64(self):
        # Exercise a property with explicit Swift type `Data` through objectMembers.jinja directly
        tm = TemplateManager()
        prop = {
            "name": "raw",
            "type": "Data",
            "ident": "raw",
            "ident_bare": "raw",
            "key": "raw",
            "var": "raw",
            "optional": False,
            "wire_optional": False,
            "required_nullable": False,
            "nullable": False,
            "tri_state": False,
            "boxed": False,
            "strict_decode": False,
            "description": None,
            "default": None,
        }
        opt_prop = {
            "name": "optRaw",
            "type": "Data",
            "ident": "optRaw",
            "ident_bare": "optRaw",
            "key": "optRaw",
            "var": "optRaw",
            "optional": True,
            "wire_optional": True,
            "required_nullable": False,
            "nullable": False,
            "tri_state": False,
            "boxed": False,
            "strict_decode": False,
            "description": None,
            "default": None,
        }
        ctx = {
            "encodes_type": True,
            "keeps_tag": False,
            "value_semantics": True,
            "lenient": True,
            "uses_strict_flag": True,
            "server_input": False,
            "extra_fields": True,
            "extra_name": "extraFields",
            "keeps_malformed": True,
            "record_key_expr": None,
            "inlinable_new_codable": False,
            "hot_dag_cbor": True,
            "cbor_type_kv_literal": tm.cbor_preframed_key_and_value_literal("$type", "com.example.blob"),
            "cbor_capacity": 64,
        }
        tmpl = tm.env.from_string(
            "{%- from 'objectMembers.jinja' import object_members -%}"
            "{{ object_members(properties, ctx) }}"
        )
        rendered = tmpl.render(
            properties=[prop, opt_prop],
            ctx=ctx,
        )
        cbor_part = rendered[rendered.index("_decodeDAGCBOR"):rendered.index("public func hash(")]
        self.assertNotIn("_decodeDAGCBOR<D", cbor_part)
        self.assertIn("_LexiconCBORHelpers.decodeRequiredDataFast(name: \"raw\"", cbor_part)
        self.assertIn("_LexiconCBORHelpers.decodeOptionalDataFast(name: \"optRaw\"", cbor_part)
        self.assertIn("_LexiconCBORHelpers.encodeData(", cbor_part)
        self.assertNotIn("base64", cbor_part.lower())

    def test_reachability_tiering_separates_records_subscriptions_from_http_queries(self):
        post = _canonical_post_record_lexicon()
        sub = _data_and_bytes_lexicon()
        query = _http_query_wrapper_lexicon()
        other = {
            "lexicon": 1,
            "id": "com.example.other",
            "defs": {
                "card": {
                    "type": "object",
                    "required": ["label"],
                    "properties": {"label": {"type": "string"}},
                }
            },
        }
        lexicons = {l["id"]: l for l in (post, sub, query, other)}
        hot_defs = compute_dag_cbor_hot_defs([post, sub, query, other])

        self.assertIn("app.bsky.feed.post", hot_defs)
        self.assertIn("app.bsky.feed.post#replyRef", hot_defs)
        self.assertIn("com.example.other#card", hot_defs)
        self.assertIn("com.example.sync.subscribeRepos#commit", hot_defs)
        self.assertNotIn("com.example.api.getStatus", hot_defs)

        # Hot tier gets spec decode and no @_optimize(size) on concrete _decodeDAGCBOR/_encodeDAGCBOR
        hot_swift = SwiftCodeGenerator(post, hot_dag_cbor_defs=hot_defs).convert()
        hot_concrete_sig = hot_swift.split("public static func _decodeDAGCBOR(\n            from decoder: inout CBORParserDecoder")[0].splitlines()[-2:]
        self.assertNotIn("@_optimize(size)", "\n".join(hot_concrete_sig))
        self.assertIn("spec: do {", hot_swift.split("from decoder: inout CBORParserDecoder")[1].split("while _c.hasMore {")[0])

        # Cold HTTP query Output omits DAG-CBOR & per-struct toCBORValue() altogether,
        # while a cold IPLD-reachable object (`other#card` with empty hot_defs) keeps
        # `@_optimize(size)` loop-only `_decodeDAGCBOR` without speculative fast path.
        cbor_reachable = compute_cbor_reachable_defs([post, sub, query, other])
        self.assertIn("com.example.other#card", cbor_reachable)
        self.assertNotIn("com.example.api.getStatus", cbor_reachable)

        query_swift = SwiftCodeGenerator(
            query, hot_dag_cbor_defs=hot_defs, cbor_reachable_defs=cbor_reachable
        ).convert()
        self.assertNotIn("_decodeDAGCBOR", query_swift)
        self.assertNotIn("_encodeDAGCBOR", query_swift)
        self.assertNotIn("_LexiconObjectCBORCodable", query_swift)
        self.assertNotIn("_PetrelFastDAGCBORCodable", query_swift)
        self.assertNotIn("func toCBORValue()", query_swift)

        cold_cbor_swift = SwiftCodeGenerator(
            other, hot_dag_cbor_defs=set(), cbor_reachable_defs=cbor_reachable
        ).convert()
        cold_cbor_section = cold_cbor_swift[cold_cbor_swift.index("public static func _decodeDAGCBOR(\n            from decoder: inout CBORParserDecoder") - 120:]
        self.assertIn("@_optimize(size)", cold_cbor_section[:140])
        self.assertNotIn("_tryMatchCanonicalCBORKey", cold_cbor_section)
        self.assertIn("switch try _d._readFieldKey(_NewCodableFields.self, cursor: &_c)", cold_cbor_section)

    def test_registry_emits_decodeCoreDAGCBOR_generic_and_concrete(self):
        reg = generate_ATProtocolUnknownRegistry(
            {"app.bsky.feed.post": "AppBskyFeedPost"},
            inlinable_registry=False,
        )
        self.assertIn("static func decodeCoreDAGCBOR<D: CBORDecoderProtocol & ~Escapable>(", reg)
        self.assertIn("static func decodeCoreDAGCBOR(\n        _ id: CoreTypeID,\n        from decoder: inout CBORParserDecoder", reg)
        self.assertIn("try decodeCoreCBOR(AppBskyFeedPost.self, from: &decoder)", reg)

    def test_generated_post_subscription_and_query_typecheck_with_swiftc(self):
        post = SwiftCodeGenerator(_canonical_post_record_lexicon(), hot_dag_cbor_defs={"app.bsky.feed.post"}).convert()
        sub = SwiftCodeGenerator(
            _data_and_bytes_lexicon(),
            hot_dag_cbor_defs={"com.example.sync.subscribeRepos", "com.example.sync.subscribeRepos#commit"},
        ).convert()
        query = SwiftCodeGenerator(_http_query_wrapper_lexicon(), hot_dag_cbor_defs=set()).convert()

        common_stubs = f"""
import Foundation
public protocol ATProtocolCodable: Codable {{}}
public protocol ATProtocolValue: Codable, Equatable, Hashable {{
    func isEqual(to other: any ATProtocolValue) -> Bool
    func toCBORValue() throws -> Any
}}
public protocol XRPCSubscriptionMessage {{}}
public struct LexiconRecordKeyType: Sendable, Equatable {{
    public init(lexiconValue _: String) {{}}
    public static let tid = LexiconRecordKeyType(lexiconValue: "tid")
    public static func literal(_ _: String) -> LexiconRecordKeyType {{ LexiconRecordKeyType(lexiconValue: "literal") }}
}}
public struct ATProtocolDate: Codable, Equatable, Hashable, Sendable {{
    public let date: Date
    public init(date: Date = Date()) {{ self.date = date }}
    public func toCBORValue() throws -> Any {{ "" }}
}}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtocolDate: PetrelJSONCodable, PetrelCBORCodable {{}}
public struct OrderedCBORMap {{
    public init() {{}}
    public func adding(key: String, value: Any) -> Self {{ self }}
}}
public enum LogManager {{
    public static func logError(_ message: String) {{}}
    public static func logWarning(_ message: String) {{}}
    public static func logDebug(_ message: String) {{}}
}}
public struct Bytes: Codable, Equatable, Hashable, Sendable {{
    public let data: Data
    public init(data: Data) {{ self.data = data }}
    public func toCBORValue() throws -> Any {{ data }}
}}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Bytes: PetrelJSONCodable, PetrelCBORCodable {{}}
public struct ATProtoClient {{
    public struct App {{ public struct Bsky {{ public struct Feed {{}} }} }}
    public struct Com {{ public struct Example {{ public struct Sync {{}}; public struct Api {{}} }} }}
}}
extension ATProtoClient {{
    public func call(endpoint _: String, method _: String, input _: Data?, queryItems _: [URLQueryItem]?) async throws -> (Data, HTTPURLResponse) {{
        throw NSError(domain: "stub", code: 0)
    }}
}}
public struct ComExampleOther: Codable, ATProtocolCodable, ATProtocolValue, Sendable {{
    public struct Card: Codable, ATProtocolCodable, ATProtocolValue, Sendable {{
        public let label: String
        public func isEqual(to other: any ATProtocolValue) -> Bool {{ true }}
        public func toCBORValue() throws -> Any {{ label }}
    }}
    public func isEqual(to other: any ATProtocolValue) -> Bool {{ true }}
    public func toCBORValue() throws -> Any {{ "" }}
}}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ComExampleOther.Card: PetrelJSONCodable, PetrelCBORCodable {{}}
{CONTAINER_STUB}
extension Bool {{ public func toCBORValue() throws -> Any {{ self }} }}
extension Int {{ public func toCBORValue() throws -> Any {{ self }} }}
extension String {{ public func toCBORValue() throws -> Any {{ self }} }}
"""

        def strip_imports_and_client(src: str) -> str:
            head, _, tail = src.partition("extension ATProtoClient")
            ext_idx = tail.find("\n@available(macOS 26")
            trailing = tail[ext_idx:] if ext_idx != -1 else ""
            combined = head + trailing
            return (
                combined.replace("import Foundation\n", "")
                .replace("import NewCodable\n", "")
                .replace("import SIMDSerialization\n", "")
                .replace("import PetrelCore\n", "")
            )

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "Stubs.swift").write_text(common_stubs)
            (root / "Post.swift").write_text("import Foundation\n" + strip_imports_and_client(post))
            (root / "Sub.swift").write_text("import Foundation\n" + strip_imports_and_client(sub))
            (root / "Query.swift").write_text("import Foundation\n" + strip_imports_and_client(query))
            proc = subprocess.run(
                [
                    "xcrun",
                    "--toolchain",
                    "XcodeDefault",
                    "swiftc",
                    "-typecheck",
                    "-parse-as-library",
                    str(root / "Stubs.swift"),
                    str(root / "Post.swift"),
                    str(root / "Sub.swift"),
                    str(root / "Query.swift"),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 0, f"swiftc -typecheck failed:\n{proc.stderr}")


if __name__ == "__main__":
    unittest.main()
