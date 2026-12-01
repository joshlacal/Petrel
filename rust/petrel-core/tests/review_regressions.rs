//! Cases found by the review of the first integrated Rust SDK.

use std::collections::BTreeMap;

use petrel_core::{Blob, Cid, FromValue, Value, dagcbor, from_dag_cbor, to_json};

fn object(fields: impl IntoIterator<Item = (&'static str, Value)>) -> Value {
    Value::Object(
        fields
            .into_iter()
            .map(|(key, value)| (key.to_owned(), value))
            .collect::<BTreeMap<_, _>>()
            .into(),
    )
}

#[test]
fn a_cbor_map_that_would_read_back_as_a_link_or_bytes_has_no_json_form() {
    let cid = Cid::for_raw(b"content").to_string();
    for (key, text) in [("$link", cid.as_str()), ("$bytes", "AAEC")] {
        // DAG-CBOR holds this as a plain map with a text value.
        let block = dagcbor::encode(&object([(key, Value::String(text.to_owned()))]));
        let decoded: Value = from_dag_cbor(&block).unwrap();
        assert!(matches!(decoded, Value::Object(_)));
        // As JSON it would come back as a link or bytes: a different value.
        assert!(to_json(&decoded).is_err(), "{key}");
    }
    // The same key next to another field is an ordinary object.
    let ordinary = object([
        ("$link", Value::String(cid.clone())),
        ("note", Value::String("x".into())),
    ]);
    assert!(to_json(&ordinary).is_ok());
}

#[test]
fn a_link_object_with_other_fields_is_not_a_cid() {
    let cid = Cid::for_raw(b"content");
    let exact = object([("$link", Value::String(cid.to_string()))]);
    assert_eq!(Cid::from_value(exact).unwrap(), cid);
    let padded = object([
        ("$link", Value::String(cid.to_string())),
        ("extra", Value::Integer(1)),
    ]);
    assert!(Cid::from_value(padded).is_err());
}

#[test]
fn a_typed_blob_requires_a_raw_codec_ref_like_record_validation_does() {
    let blob = |reference: Cid| {
        object([
            ("$type", Value::String("blob".into())),
            ("ref", Value::Link(reference)),
            ("mimeType", Value::String("image/png".into())),
            ("size", Value::Integer(7)),
        ])
    };
    assert!(Blob::from_value(blob(Cid::for_raw(b"content"))).is_ok());
    assert!(Blob::from_value(blob(Cid::for_dag_cbor(b"content"))).is_err());
}

#[test]
fn nested_array_and_map_headers_cannot_double_spend_budgets_or_preallocate_gigabytes() {
    use petrel_core::DagCborError;

    // RS-01: 64 nested 5-byte array headers each declaring 999_424 elements inside a 1 MiB
    // payload. Previously each depth passed `len <= remaining_bytes` and `len <= remaining_nodes`
    // and called `Vec::with_capacity(999_424)` (~56 MB * 64 = ~3.58 GB).
    let mut array_bomb = Vec::with_capacity(1_048_576);
    let len_be = 999_424_u32.to_be_bytes();
    for _ in 0..64 {
        array_bomb.push(0x9a); // major 4 (array), 4-byte uint32 length
        array_bomb.extend_from_slice(&len_be);
    }
    array_bomb.resize(1_048_576, 0xf6); // pad with CBOR null bytes
    assert_eq!(
        dagcbor::decode_with(&array_bomb, dagcbor::Limits::REPOSITORY_BLOCK),
        Err(DagCborError::LengthExceedsInput)
    );

    // 64 nested 5-byte map headers each declaring 499_712 entries (with empty string key 0x60
    // before recursing into value 0) inside a 1 MiB payload.
    let mut map_bomb = Vec::with_capacity(1_048_576);
    let map_len_be = 499_712_u32.to_be_bytes();
    for _ in 0..64 {
        map_bomb.push(0xba); // major 5 (map), 4-byte uint32 length
        map_bomb.extend_from_slice(&map_len_be);
        map_bomb.push(0x60); // 0-length text key ""
    }
    map_bomb.resize(1_048_576, 0xf6);
    assert_eq!(
        dagcbor::decode_with(&map_bomb, dagcbor::Limits::REPOSITORY_BLOCK),
        Err(DagCborError::LengthExceedsInput)
    );

    // Eager node-budget reservation prevents nested arrays from double-spending `max_nodes`
    // even when plenty of input bytes remain.
    let mut custom = dagcbor::Limits::STANDARD;
    custom.max_nodes = 100;
    let mut nested_node_bomb = vec![0x98, 60, 0x98, 60];
    nested_node_bomb.resize(256, 0xf6);
    assert_eq!(
        dagcbor::decode_with(&nested_node_bomb, custom),
        Err(DagCborError::NodeLimitExceeded(100))
    );

    // Maps reserve 2 items (key + value) per declared entry against `remaining_nodes`.
    let mut map_limits = dagcbor::Limits::STANDARD;
    map_limits.max_nodes = 10;
    // Outer map declares 3 entries (1 root + 6 = 7 nodes), inner map at entry 0 value declares
    // 2 entries (+4 = 11 > 10 nodes).
    let mut nested_map_nodes = vec![0xa3, 0x60, 0xa2];
    nested_map_nodes.resize(64, 0x60);
    assert_eq!(
        dagcbor::decode_with(&nested_map_nodes, map_limits),
        Err(DagCborError::NodeLimitExceeded(10))
    );

    // Single outer array declaring 999_000 elements followed by an invalid element fails cleanly
    // without pre-allocating a ~56 MB Vec.
    let mut single_huge_header = vec![0x9a];
    single_huge_header.extend_from_slice(&999_000_u32.to_be_bytes());
    single_huge_header.push(0xf7); // unsupported CBOR undefined
    single_huge_header.resize(1_048_576, 0xf6);
    assert_eq!(
        dagcbor::decode_with(&single_huge_header, dagcbor::Limits::REPOSITORY_BLOCK),
        Err(DagCborError::Unsupported(0xf7))
    );
}
