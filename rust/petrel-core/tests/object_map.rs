//! `Value::Object` is an insertion-ordered [`Map`]. These pin what must not
//! depend on that order: equality, duplicate-key refusal and the bytes every
//! encoder writes.

use std::fmt::Write as _;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD_NO_PAD;
use petrel_core::{
    DagCborError, DecodeError, Map, Value, dagcbor, from_json, to_dag_cbor, to_json,
};
use serde::Deserialize;
use serde_json::value::RawValue;

#[derive(Deserialize)]
struct Fixture<'a> {
    #[serde(borrow)]
    json: &'a RawValue,
    cbor_base64: &'a str,
}

fn fixtures() -> Vec<(Value, Vec<u8>, String)> {
    let raw = include_bytes!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../Tests/PetrelRepoTests/Vectors/data-model/data-model-fixtures.json",
    ));
    let fixtures: Vec<Fixture<'_>> = serde_json::from_slice(raw).unwrap();
    fixtures
        .into_iter()
        .map(|fixture| {
            let text = fixture.json.get().to_owned();
            let value = Value::from_json_data_model(text.as_bytes()).unwrap();
            (
                value,
                STANDARD_NO_PAD.decode(fixture.cbor_base64).unwrap(),
                text,
            )
        })
        .collect()
}

/// The same logical value with every object's fields in reverse order.
fn reversed(value: &Value) -> Value {
    match value {
        Value::Array(items) => Value::Array(items.iter().map(reversed).collect()),
        Value::Object(map) => {
            let mut out = Map::new();
            for (key, item) in map.iter().rev() {
                out.insert(key.clone(), reversed(item));
            }
            Value::Object(out)
        }
        other => other.clone(),
    }
}

fn first_keys(value: &Value) -> Vec<String> {
    value.as_object().unwrap().keys().cloned().collect()
}

fn obj(entries: &[(&str, Value)]) -> Value {
    let mut map = Map::new();
    for (key, value) in entries {
        map.insert((*key).to_owned(), value.clone());
    }
    Value::Object(map)
}

#[test]
fn object_equality_ignores_field_order() {
    let ab = Value::from_json_data_model(br#"{"a":1,"b":{"x":true,"y":null}}"#).unwrap();
    let ba = Value::from_json_data_model(br#"{"b":{"y":null,"x":true},"a":1}"#).unwrap();
    assert_ne!(first_keys(&ab), first_keys(&ba), "decoders keep wire order");
    assert_eq!(ab, ba);
    let lenient_ba: Value = from_json(br#"{"b":{"y":null,"x":true},"a":1}"#).unwrap();
    assert_eq!(ab, lenient_ba);
    let different = Value::from_json_data_model(br#"{"b":{"y":null,"x":false},"a":1}"#).unwrap();
    assert_ne!(ab, different);
    let missing = Value::from_json_data_model(br#"{"b":{"y":null,"x":true}}"#).unwrap();
    assert_ne!(ab, missing);
}

#[test]
fn duplicate_json_keys_are_still_refused() {
    let strict = Value::from_json_data_model(br#"{"a":1,"b":2,"a":3}"#).unwrap_err();
    assert!(
        matches!(&strict, DecodeError::DuplicateKey(key) if key == "a"),
        "{strict:?}"
    );
    // The duplicate wins over a later syntax error, as when it was found
    // through a BTreeMap entry.
    let first = Value::from_json_data_model(br#"{"a":1,"a":2,}"#).unwrap_err();
    assert!(matches!(first, DecodeError::DuplicateKey(_)), "{first:?}");
    let lenient = from_json::<Value>(br#"{"a":1,"b":2,"a":3}"#).unwrap_err();
    assert!(lenient.to_string().contains("duplicate"), "{lenient}");
    for wrapper in ["$link", "$bytes"] {
        let text = format!(r#"{{"{wrapper}":"x","b":1,"b":2}}"#);
        let error = from_json::<Value>(text.as_bytes()).unwrap_err();
        assert!(error.to_string().contains("duplicate"), "{error}");
    }
}

#[test]
fn duplicate_json_keys_are_refused_in_large_objects() {
    // Past the size where the builder switches to a hash index.
    let mut text = String::from("{");
    for index in 0..300 {
        write!(text, r#""k{index}":{index},"#).unwrap();
    }
    let unique = format!("{}}}", text.trim_end_matches(','));
    let value = Value::from_json_data_model(unique.as_bytes()).unwrap();
    assert_eq!(value.as_object().unwrap().len(), 300);
    assert_eq!(from_json::<Value>(unique.as_bytes()).unwrap(), value);
    let repeated = format!(r#"{text}"k7":0}}"#);
    let strict = Value::from_json_data_model(repeated.as_bytes()).unwrap_err();
    assert!(
        matches!(&strict, DecodeError::DuplicateKey(key) if key == "k7"),
        "{strict:?}"
    );
    let lenient = from_json::<Value>(repeated.as_bytes()).unwrap_err();
    assert!(lenient.to_string().contains("duplicate"), "{lenient}");
}

#[test]
fn duplicate_dag_cbor_keys_are_still_refused() {
    // {"a": 1, "a": 2}
    let bytes = [0xa2, 0x61, b'a', 0x01, 0x61, b'a', 0x02];
    assert!(matches!(
        dagcbor::decode(&bytes),
        Err(DagCborError::KeyOrder)
    ));
    // {"b": 1, "a": 2}: out of canonical order.
    let bytes = [0xa2, 0x61, b'b', 0x01, 0x61, b'a', 0x02];
    assert!(matches!(
        dagcbor::decode(&bytes),
        Err(DagCborError::KeyOrder)
    ));
}

#[test]
fn encoders_sort_keys_whatever_the_insertion_order() {
    let forward = obj(&[
        ("a", Value::Integer(1)),
        ("bb", Value::Integer(2)),
        (
            "c",
            obj(&[("z", Value::Null), ("$type", Value::String("t".into()))]),
        ),
    ]);
    let backward = reversed(&forward);
    assert_ne!(first_keys(&forward), first_keys(&backward));
    assert_eq!(forward, backward);
    // DAG-CBOR: length first, then bytes.
    let cbor = dagcbor::encode(&backward);
    assert_eq!(cbor, dagcbor::encode(&forward));
    assert_eq!(
        first_keys(&dagcbor::decode(&cbor).unwrap()),
        ["a", "c", "bb"]
    );
    assert_eq!(to_dag_cbor(&backward).unwrap(), cbor);
    // JSON: byte order, as the BTreeMap representation wrote it.
    let json = to_json(&backward).unwrap();
    assert_eq!(json, to_json(&forward).unwrap());
    assert_eq!(
        std::str::from_utf8(&json).unwrap(),
        r#"{"a":1,"bb":2,"c":{"$type":"t","z":null}}"#
    );
    assert_eq!(backward.cid(), forward.cid());
}

#[test]
fn official_vectors_encode_identically_from_any_field_order() {
    for (index, (value, cbor, _)) in fixtures().into_iter().enumerate() {
        let shuffled = reversed(&value);
        assert_eq!(shuffled, value, "fixture {index}");
        assert_eq!(dagcbor::encode(&shuffled), cbor, "fixture {index}");
        assert_eq!(
            to_json(&shuffled).unwrap(),
            to_json(&value).unwrap(),
            "fixture {index}"
        );
        // Decoded DAG-CBOR re-encodes byte for byte.
        let decoded = dagcbor::decode(&cbor).unwrap();
        assert_eq!(dagcbor::encode(&decoded), cbor, "fixture {index}");
        assert_eq!(decoded, value, "fixture {index}");
    }
}

#[test]
fn official_vectors_decode_the_same_through_both_json_paths() {
    for (index, (value, cbor, text)) in fixtures().into_iter().enumerate() {
        let lenient: Value = from_json(text.as_bytes()).unwrap();
        assert_eq!(lenient, value, "fixture {index}");
        assert_eq!(dagcbor::encode(&lenient), cbor, "fixture {index}");
    }
}

#[test]
fn debug_output_is_in_byte_order() {
    let value = obj(&[("b", Value::Integer(2)), ("a", Value::Integer(1))]);
    assert_eq!(
        format!("{value:?}"),
        r#"Object({"a": Integer(1), "b": Integer(2)})"#
    );
}
