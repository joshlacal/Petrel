use std::collections::BTreeMap;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD_NO_PAD;
use petrel_core::{Cid, ToValue, Value};
use petrel_lexicon::{LexBlobRef, LexValue, LexValueError, ParseOptions};
use serde::Deserialize;

#[derive(Deserialize)]
struct ValidVector {
    note: String,
    json: serde_json::Value,
}

#[derive(Deserialize)]
struct InvalidVector {
    note: String,
    json: serde_json::Value,
}

#[derive(Deserialize)]
struct FixtureVector {
    json: serde_json::Value,
    cbor_base64: String,
    cid: String,
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(not(target_arch = "wasm32"), test)]
fn official_data_model_valid_vectors() {
    let raw =
        include_str!("../../../Tests/PetrelLexiconTests/Vectors/data-model/data-model-valid.json");
    let cases: Vec<ValidVector> = serde_json::from_str(raw).expect("parse data-model-valid.json");
    assert!(!cases.is_empty());

    for case in cases {
        let json_bytes = serde_json::to_vec(&case.json).expect("re-encode fixture");
        let parsed = LexValue::from_record_json_bytes(&json_bytes, ParseOptions::standard())
            .unwrap_or_else(|e| panic!("valid vector {:?} failed: {e}", case.note));
        let cbor = parsed.to_dag_cbor();
        let from_cbor = LexValue::from_record_dag_cbor(&cbor, ParseOptions::standard())
            .unwrap_or_else(|e| panic!("cbor roundtrip {:?} failed: {e}", case.note));
        assert_eq!(from_cbor, parsed, "roundtrip mismatch for {}", case.note);
    }
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(not(target_arch = "wasm32"), test)]
fn official_data_model_invalid_vectors() {
    let raw = include_str!(
        "../../../Tests/PetrelLexiconTests/Vectors/data-model/data-model-invalid.json"
    );
    let cases: Vec<InvalidVector> =
        serde_json::from_str(raw).expect("parse data-model-invalid.json");
    assert!(!cases.is_empty());

    for case in cases {
        let json_bytes = serde_json::to_vec(&case.json).expect("re-encode fixture");
        let result = LexValue::from_record_json_bytes(&json_bytes, ParseOptions::standard());
        assert!(
            result.is_err(),
            "expected invalid vector {:?} to fail, got {result:?}",
            case.note
        );
    }
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(not(target_arch = "wasm32"), test)]
fn official_data_model_fixtures_match_cbor_and_cid() {
    let raw = include_str!(
        "../../../Tests/PetrelLexiconTests/Vectors/data-model/data-model-fixtures.json"
    );
    let cases: Vec<FixtureVector> =
        serde_json::from_str(raw).expect("parse data-model-fixtures.json");
    assert_eq!(cases.len(), 3);

    for (idx, case) in cases.iter().enumerate() {
        let json_bytes = serde_json::to_vec(&case.json).expect("re-encode fixture json");
        let val = LexValue::from_record_json_bytes(&json_bytes, ParseOptions::standard())
            .unwrap_or_else(|e| panic!("fixture #{idx} JSON decode failed: {e}"));
        let expected_cbor = STANDARD_NO_PAD
            .decode(case.cbor_base64.as_bytes())
            .expect("decode fixture cbor_base64");
        assert_eq!(val.to_dag_cbor(), expected_cbor, "CBOR mismatch #{idx}");
        assert_eq!(val.cid().to_string(), case.cid, "CID mismatch #{idx}");

        let decoded_cbor = LexValue::from_record_dag_cbor(&expected_cbor, ParseOptions::standard())
            .unwrap_or_else(|e| panic!("fixture #{idx} CBOR decode failed: {e}"));
        assert_eq!(decoded_cbor, val, "CBOR/JSON equality #{idx}");
    }
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(not(target_arch = "wasm32"), test)]
fn strict_json_edge_cases_and_options() {
    // UTF-8 BOM rejected
    assert!(matches!(
        LexValue::from_json_bytes(b"\xEF\xBB\xBF{}", ParseOptions::standard()),
        Err(LexValueError::InvalidUtf8 { .. })
    ));

    // Duplicate key rejected
    assert!(matches!(
        LexValue::from_json_bytes(br#"{"a":1,"a":2}"#, ParseOptions::standard()),
        Err(LexValueError::DuplicateKey { .. })
    ));

    // Integer-like float accepted, fractional float & -0 rejected
    assert_eq!(
        LexValue::from_json_bytes(b"123.0", ParseOptions::standard()).unwrap(),
        LexValue::integer(123)
    );
    assert_eq!(
        LexValue::from_json_bytes(b"9007199254740993e0", ParseOptions::standard()).unwrap(),
        LexValue::integer(9_007_199_254_740_993)
    );
    assert_eq!(
        LexValue::from_json_bytes(b"9223372036854775807e0", ParseOptions::standard()).unwrap(),
        LexValue::integer(i64::MAX)
    );
    assert_eq!(
        LexValue::from_json_bytes(b"-9223372036854775808e0", ParseOptions::standard()).unwrap(),
        LexValue::integer(i64::MIN)
    );
    assert_eq!(
        LexValue::from_json_bytes(b"1.5e2", ParseOptions::standard()).unwrap(),
        LexValue::integer(150)
    );
    assert_eq!(
        LexValue::from_json_bytes(b"100e-2", ParseOptions::standard()).unwrap(),
        LexValue::integer(1)
    );
    assert_eq!(
        LexValue::from_json_bytes(b"0e999999", ParseOptions::standard()).unwrap(),
        LexValue::integer(0)
    );
    assert!(matches!(
        LexValue::from_json_bytes(b"1000000000000000001e-18", ParseOptions::standard()),
        Err(LexValueError::InvalidNumber { .. })
    ));
    assert!(matches!(
        LexValue::from_json_bytes(b"9223372036854775808e0", ParseOptions::standard()),
        Err(LexValueError::InvalidNumber { .. })
    ));
    assert!(matches!(
        LexValue::from_json_bytes(b"-0e0", ParseOptions::standard()),
        Err(LexValueError::InvalidNumber { .. })
    ));
    assert!(matches!(
        LexValue::from_json_bytes(b"1e1000", ParseOptions::standard()),
        Err(LexValueError::InvalidNumber { .. })
    ));
    assert!(matches!(
        LexValue::from_json_bytes(b"123.45", ParseOptions::standard()),
        Err(LexValueError::InvalidNumber { .. })
    ));
    assert!(matches!(
        LexValue::from_json_bytes(b"-0", ParseOptions::standard()),
        Err(LexValueError::InvalidNumber { .. })
    ));

    // Padded base64 rejected in $bytes
    assert!(matches!(
        LexValue::from_json_bytes(br#"{"$bytes":"AQID="}"#, ParseOptions::standard()),
        Err(LexValueError::InvalidBytesEncoding { .. })
    ));

    // Depth limit enforced
    let deep = format!("{}{}", "[".repeat(129), "]".repeat(129));
    assert!(matches!(
        LexValue::from_json_bytes(deep.as_bytes(), ParseOptions::standard()),
        Err(LexValueError::DepthExceeded { .. })
    ));

    // Blob with dag-cbor CID: accepted under standard(), rejected under strict()
    let blob_json = br#"{"$type":"blob","ref":{"$link":"bafyreidfayvfuwqa7qlnopdjiqrxzs6blmoeu4rujcjtnci5beludirz2a"},"mimeType":"image/png","size":42}"#;
    let standard = LexValue::from_json_bytes(blob_json, ParseOptions::standard()).unwrap();
    assert!(
        standard
            .as_blob_ref(&ParseOptions::standard())
            .unwrap()
            .is_some()
    );
    assert!(matches!(
        LexValue::from_json_bytes(blob_json, ParseOptions::strict()),
        Err(LexValueError::InvalidLink { .. })
    ));

    // Large (400KB+) multi-byte UTF-8 JSON string parses cleanly in linear time
    let big_text = "é😀a".repeat(100_000);
    let big_json = format!(r#"{{"text":"{big_text}"}}"#);
    let parsed_big =
        LexValue::from_json_bytes(big_json.as_bytes(), ParseOptions::standard()).unwrap();
    assert_eq!(
        parsed_big
            .as_object()
            .and_then(|m| m.get("text"))
            .and_then(Value::as_str),
        Some(big_text.as_str())
    );
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(not(target_arch = "wasm32"), test)]
fn strict_dag_cbor_rejections_and_nfc_nfd_keys() {
    // Non-canonical key order: "bb" before "a" (longer before shorter)
    let non_canonical = [0xA2, 0x62, b'b', b'b', 0x01, 0x61, b'a', 0x02];
    assert!(matches!(
        LexValue::from_dag_cbor(&non_canonical, ParseOptions::standard()),
        Err(LexValueError::InvalidCbor { .. })
    ));

    // Non-minimal integer (0x18 0x05 instead of 0x05)
    assert!(matches!(
        LexValue::from_dag_cbor(&[0x18, 0x05], ParseOptions::standard()),
        Err(LexValueError::InvalidCbor { .. })
    ));

    // Float64 rejected
    assert!(matches!(
        LexValue::from_dag_cbor(
            &[0xFB, 0x3F, 0xF0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00],
            ParseOptions::standard()
        ),
        Err(LexValueError::InvalidCbor { .. })
    ));

    // Indefinite array rejected
    assert!(matches!(
        LexValue::from_dag_cbor(&[0x9F, 0xFF], ParseOptions::standard()),
        Err(LexValueError::InvalidCbor { .. })
    ));

    // Non-42 tag rejected
    assert!(matches!(
        LexValue::from_dag_cbor(&[0xC1, 0x00], ParseOptions::standard()),
        Err(LexValueError::InvalidCbor { .. })
    ));

    // Trailing bytes rejected
    assert!(matches!(
        LexValue::from_dag_cbor(&[0x01, 0x02], ParseOptions::standard()),
        Err(LexValueError::InvalidCbor { .. })
    ));

    // NFC vs NFD keys stay distinct
    let mut map = BTreeMap::new();
    map.insert("\u{00E9}".to_owned(), Value::Integer(1));
    map.insert("e\u{0301}".to_owned(), Value::Integer(2));
    let val = LexValue::object(map);
    let cbor = val.to_dag_cbor();
    let rt = LexValue::from_dag_cbor(&cbor, ParseOptions::standard()).unwrap();
    assert_eq!(rt.as_object().unwrap().len(), 2);

    // JSON-only reserved `$bytes` and `$link` keys rejected in DAG-CBOR maps (top-level & nested)
    let cbor_reserved_bytes: [u8; 11] = [
        0xA1, 0x66, b'$', b'b', b'y', b't', b'e', b's', 0x62, b'A', b'A',
    ];
    assert!(matches!(
        LexValue::from_dag_cbor(&cbor_reserved_bytes, ParseOptions::standard()),
        Err(LexValueError::InvalidBytesEncoding { ref path, .. }) if path.is_empty()
    ));

    let mut nested_link = BTreeMap::new();
    nested_link.insert("$link".to_owned(), Value::String("AA".to_owned()));
    let mut outer = BTreeMap::new();
    outer.insert("inner".to_owned(), Value::Object(nested_link.into()));
    let nested_cbor = petrel_core::dagcbor::encode(&Value::Object(outer.into()));
    assert!(matches!(
        LexValue::from_dag_cbor(&nested_cbor, ParseOptions::standard()),
        Err(LexValueError::InvalidLink { ref path, .. }) if path == "/inner"
    ));

    // Real CBOR bytes/CID survive CBOR -> JSON -> CBOR round-trip unchanged
    let mut mixed = BTreeMap::new();
    mixed.insert("raw".to_owned(), Value::Bytes(vec![1, 2, 3]));
    mixed.insert("cid".to_owned(), Value::Link(Cid::for_raw(b"link-payload")));
    let mixed_val = LexValue::object(mixed);
    let json_rt =
        LexValue::from_json_bytes(&mixed_val.to_json_bytes(), ParseOptions::standard()).unwrap();
    assert_eq!(json_rt, mixed_val);
    assert_eq!(json_rt.to_dag_cbor(), mixed_val.to_dag_cbor());
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(not(target_arch = "wasm32"), test)]
fn generated_type_and_blob_ref_bridge() {
    let cid = Cid::for_raw(b"hello blob");
    let blob = LexBlobRef::new(cid.clone(), "text/plain", 10);
    let val = LexValue::from_value(blob.to_value());
    let roundtrip = val
        .as_blob_ref(&ParseOptions::strict())
        .unwrap()
        .expect("blob ref");
    assert_eq!(roundtrip, blob);

    let strong = petrel_api::generated::com::atproto::repo::strong_ref::StrongRef::new(
        petrel_core::AtUri::parse("at://did:plc:alice/app.bsky.feed.post/3k2y").unwrap(),
        petrel_core::CidString::parse(cid.to_string()).unwrap(),
    );
    let encoded = LexValue::from_encoding(&strong).expect("encode StrongRef");
    let decoded: petrel_api::generated::com::atproto::repo::strong_ref::StrongRef =
        encoded.decode().expect("decode StrongRef");
    assert_eq!(decoded, strong);
    let _ = strong.to_value().unwrap();
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(not(target_arch = "wasm32"), test)]
fn unicode_escape_rejects_non_hex_signs_and_whitespace() {
    for raw in [
        br#""\u+041""#.as_slice(),
        br#""\u-041""#.as_slice(),
        br#""\u0+41""#.as_slice(),
        br#""\u 041""#.as_slice(),
        br#""\u004""#.as_slice(),
    ] {
        assert!(
            matches!(
                LexValue::from_json_bytes(raw, ParseOptions::standard()),
                Err(LexValueError::InvalidJson { .. })
            ),
            "expected InvalidJson for {:?}",
            std::str::from_utf8(raw)
        );
    }
    assert_eq!(
        LexValue::from_json_bytes(br#""\u0041\u00e9""#, ParseOptions::standard())
            .unwrap()
            .0
            .as_str(),
        Some("A\u{00E9}")
    );
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(not(target_arch = "wasm32"), test)]
fn deeply_prefixed_nested_objects_wrapping_large_array_parse_linearly() {
    // VD-01: 10 nested objects with 50 KiB keys (~500 KiB cumulative JSON-pointer prefix)
    // wrapping a 50,000-element array. Eager `join_pointer` allocation per element previously
    // triggered ~25 GiB of allocations/copies in both JSON and DAG-CBOR decoders.
    let key = "k".repeat(50_000);
    let depth = 10_usize;
    let array_len = 50_000_usize;

    let mut json = String::with_capacity(depth * (key.len() + 6) + array_len * 2 + 16);
    for _ in 0..depth {
        json.push_str("{\"");
        json.push_str(&key);
        json.push_str("\":");
    }
    json.push('[');
    for i in 0..array_len {
        if i > 0 {
            json.push(',');
        }
        json.push('0');
    }
    json.push(']');
    for _ in 0..depth {
        json.push('}');
    }

    let parsed_json = LexValue::from_json_bytes(json.as_bytes(), ParseOptions::standard()).unwrap();
    let cbor_bytes = parsed_json.to_dag_cbor();
    let parsed_cbor = LexValue::from_dag_cbor(&cbor_bytes, ParseOptions::standard()).unwrap();

    // Unwrap to the inner array and confirm exact length.
    for parsed in [&parsed_json, &parsed_cbor] {
        let mut cur = parsed.inner();
        for _ in 0..depth {
            cur = cur.as_object().unwrap().get(&key).unwrap();
        }
        let Value::Array(items) = cur else {
            panic!("expected inner array, got {cur:?}");
        };
        assert_eq!(items.len(), array_len);
    }

    // Verify lazy RFC 6901 pointer formatting still reports exact escaped error paths.
    let err_json = LexValue::from_json_bytes(br#"{"a/b":[{"c~d":1.5}]}"#, ParseOptions::standard())
        .unwrap_err();
    assert!(matches!(
        err_json,
        LexValueError::InvalidNumber { ref path, .. } if path == "/a~1b/0/c~0d"
    ));

    // Verify lazy RFC 6901 pointer formatting on DAG-CBOR errors as well (float at /a~1b/0/c~0d).
    let mut bad_cbor = Vec::new();
    bad_cbor.extend_from_slice(&[0xa1, 0x63, b'a', b'/', b'b']); // {"a/b":
    bad_cbor.push(0x81); // [
    bad_cbor.extend_from_slice(&[0xa1, 0x63, b'c', b'~', b'd']); // {"c~d":
    bad_cbor.extend_from_slice(&[0xfb, 0x3f, 0xf8, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]); // 1.5
    let err_cbor = LexValue::from_dag_cbor(&bad_cbor, ParseOptions::standard()).unwrap_err();
    assert!(matches!(
        err_cbor,
        LexValueError::InvalidCbor { ref path, .. } if path == "/a~1b/0/c~0d"
    ));
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(not(target_arch = "wasm32"), test)]
fn parse_options_enforce_node_and_container_budgets_in_json_and_cbor() {
    let tight_nodes = ParseOptions {
        max_nodes: 5,
        ..ParseOptions::standard()
    };
    // 1 array + 4 items = 5 nodes (ok); + 5 items = 6 nodes (exceeds).
    let ok_arr = LexValue::from_json_bytes(b"[1,2,3,4]", tight_nodes).unwrap();
    assert_eq!(
        LexValue::from_dag_cbor(&ok_arr.to_dag_cbor(), tight_nodes).unwrap(),
        ok_arr
    );
    assert!(matches!(
        LexValue::from_json_bytes(b"[1,2,3,4,5]", tight_nodes),
        Err(LexValueError::NodeLimitExceeded { limit: 5, .. })
    ));
    let too_many_nodes_cbor = LexValue::array(vec![Value::Integer(1); 5]).to_dag_cbor();
    assert!(matches!(
        LexValue::from_dag_cbor(&too_many_nodes_cbor, tight_nodes),
        Err(LexValueError::NodeLimitExceeded { limit: 5, .. })
    ));

    // Objects/maps count both keys and values (1 root + 2*(1+1) = 5 ok, 3 entries = 7 exceeds).
    let ok_obj = LexValue::from_json_bytes(br#"{"a":1,"b":2}"#, tight_nodes).unwrap();
    assert_eq!(
        LexValue::from_dag_cbor(&ok_obj.to_dag_cbor(), tight_nodes).unwrap(),
        ok_obj
    );
    assert!(matches!(
        LexValue::from_json_bytes(br#"{"a":1,"b":2,"c":3}"#, tight_nodes),
        Err(LexValueError::NodeLimitExceeded { limit: 5, .. })
    ));
    let mut three_obj = BTreeMap::new();
    three_obj.insert("a".to_owned(), Value::Integer(1));
    three_obj.insert("b".to_owned(), Value::Integer(2));
    three_obj.insert("c".to_owned(), Value::Integer(3));
    assert!(matches!(
        LexValue::from_dag_cbor(&LexValue::object(three_obj).to_dag_cbor(), tight_nodes),
        Err(LexValueError::NodeLimitExceeded { limit: 5, .. })
    ));

    // Container element cap in JSON and CBOR.
    let tight_container = ParseOptions {
        max_container_elements: 2,
        ..ParseOptions::standard()
    };
    assert!(matches!(
        LexValue::from_json_bytes(b"[1,2,3]", tight_container),
        Err(LexValueError::ContainerLimitExceeded { limit: 2, .. })
    ));
    assert!(matches!(
        LexValue::from_dag_cbor(&[0x83, 1, 2, 3], tight_container),
        Err(LexValueError::ContainerLimitExceeded { limit: 2, .. })
    ));
    assert!(matches!(
        LexValue::from_json_bytes(br#"{"a":1,"b":2,"c":3}"#, tight_container),
        Err(LexValueError::ContainerLimitExceeded { limit: 2, .. })
    ));
    assert!(matches!(
        LexValue::from_dag_cbor(
            &[0xa3, 0x61, b'a', 1, 0x61, b'b', 2, 0x61, b'c', 3],
            tight_container
        ),
        Err(LexValueError::ContainerLimitExceeded { limit: 2, .. })
    ));

    // Nested CBOR array headers cannot double-spend node/byte budgets in LexValue::from_dag_cbor.
    let mut nested_cbor_bomb = Vec::with_capacity(262_144);
    for _ in 0..64 {
        nested_cbor_bomb.push(0x9a);
        nested_cbor_bomb.extend_from_slice(&60_000_u32.to_be_bytes());
    }
    nested_cbor_bomb.resize(262_144, 0xf6);
    assert!(matches!(
        LexValue::from_dag_cbor(&nested_cbor_bomb, ParseOptions::standard()),
        Err(LexValueError::InvalidCbor { .. } | LexValueError::NodeLimitExceeded { .. })
    ));
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(not(target_arch = "wasm32"), test)]
fn lb11_base64_trailing_bits_gated_on_strict_parse_options() {
    // Interop vector `"$bytes": "123"` has non-zero trailing bits (0b11).
    let non_canonical = br#"{"$bytes":"123"}"#;
    let standard = LexValue::from_json_bytes(non_canonical, ParseOptions::standard())
        .expect("standard() remains compatible with record-data-valid.json");
    assert_eq!(standard.inner(), &Value::Bytes(vec![0xd7, 0x6d]));

    // strict() rejects non-zero trailing bits ("123", "AB", "AC", "AD") while accepting canonical ("120", "AA").
    for bad in [
        br#"{"$bytes":"123"}"#.as_slice(),
        br#"{"$bytes":"AB"}"#,
        br#"{"$bytes":"AC"}"#,
        br#"{"$bytes":"AD"}"#,
    ] {
        assert!(
            matches!(
                LexValue::from_json_bytes(bad, ParseOptions::strict()),
                Err(LexValueError::InvalidBytesEncoding { .. })
            ),
            "expected strict() to reject non-canonical base64 {}",
            String::from_utf8_lossy(bad)
        );
    }
    let canonical = LexValue::from_json_bytes(br#"{"$bytes":"AA"}"#, ParseOptions::strict())
        .expect("canonical base64 accepted in strict()");
    assert_eq!(canonical.inner(), &Value::Bytes(vec![0x00]));
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(not(target_arch = "wasm32"), test)]
fn lb12_blob_ref_enforces_rfc9110_mime_syntax() {
    let valid_cid = "bafkreiclp443lavogvhj3d2ob2cxbfuscni2k5jk7bebjzg7khl3esabwq";
    for ok_mime in [
        "image/png",
        "image/svg+xml",
        "application/vnd.example+json",
        "text/plain; charset=utf-8",
        "text/plain; charset=\"utf-8\"",
        "*/*",
    ] {
        let json = serde_json::json!({
            "$type": "blob",
            "ref": { "$link": valid_cid },
            "mimeType": ok_mime,
            "size": 10
        })
        .to_string();
        assert!(
            LexValue::from_json_bytes(json.as_bytes(), ParseOptions::strict()).is_ok(),
            "expected valid mimeType {ok_mime:?} to pass"
        );
    }

    for bad_mime in [
        "",
        "image",
        "image/",
        "/png",
        "image/\r\nfoo",
        "image/png\r\nX-Injected: 1",
        "image/png/extra",
        "image/png ",
        " image/png",
        "text/plain; badparam",
        "text/plain; charset=utf-8\r\n",
    ] {
        let json = serde_json::json!({
            "$type": "blob",
            "ref": { "$link": valid_cid },
            "mimeType": bad_mime,
            "size": 10
        })
        .to_string();
        assert!(
            matches!(
                LexValue::from_json_bytes(json.as_bytes(), ParseOptions::standard()),
                Err(LexValueError::InvalidObject { .. })
            ),
            "expected malformed mimeType {bad_mime:?} to be rejected"
        );
    }
}
