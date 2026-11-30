//! XRPC inputs — object, union, and `ref` — decode strictly however they are
//! reached (including via `serde::Deserialize` / `axum::Json<Input>`), while
//! shared definitions referenced by them still decode leniently on their own.

use petrel_core::{DecodeError, FromValue, Value, from_json, to_json};

/// Decodes `json` the way an XRPC input is decoded: a malformed optional
/// field anywhere inside it is an error.
fn from_json_strict<T: FromValue>(json: &[u8]) -> Result<T, DecodeError> {
    T::from_value_strict(from_json::<Value>(json)?)
}

use petrel_lexicon_fixture::generated::com::example::widget::note::Note;
use petrel_lexicon_fixture::generated::com::example::widget::submit_union::{Input, InputUnion};
use petrel_lexicon_fixture::generated::io::my_site::_4ever::deep::nested::ns::submit_thing::{
    Input as SubmitThingInput, Thing,
};

/// A `note` member whose optional boolean `default` is a string.
const NOTE_WITH_BAD_DEFAULT: &[u8] = br#"{"$type":"com.example.widget.note","text":"x","created-at":"2026-11-25T00:00:00Z","default":"invalid"}"#;

fn path(error: &DecodeError) -> Vec<&str> {
    let mut fields = Vec::new();
    let mut current = error;
    while let DecodeError::Field { field, source } = current {
        fields.push(field.as_str());
        current = source;
    }
    fields
}

#[test]
fn a_union_input_rejects_a_member_field_that_does_not_decode() {
    let error = from_json::<Input>(NOTE_WITH_BAD_DEFAULT).unwrap_err();
    assert_eq!(path(&error), ["default"]);
}

#[test]
fn the_member_type_still_decodes_leniently_on_its_own() {
    let note: Note = from_json(NOTE_WITH_BAD_DEFAULT).unwrap();
    assert_eq!(note.default, None);
}

#[test]
fn a_union_input_accepts_a_valid_member_and_an_unknown_one() {
    let input: Input = from_json(
        br#"{"$type":"com.example.widget.note","text":"x","created-at":"2026-11-25T00:00:00Z","default":true}"#,
    )
    .unwrap();
    assert!(matches!(input, InputUnion::Note(note) if note.default == Some(true)));
    let input: Input = from_json(br#"{"$type":"com.example.future","anything":1}"#).unwrap();
    assert!(matches!(input, InputUnion::Unknown(_)));
}

#[test]
fn a_ref_input_is_strict_however_it_is_reached_while_the_target_stays_lenient() {
    const BAD_COUNT: &[u8] = br#"{"name":"x","count":"seven"}"#;
    // LB-06: `ref` XRPC input wrapper enforces strictness on `from_json`,
    // `serde::Deserialize`, and `XrpcInput::from_body`.
    let error = from_json::<SubmitThingInput>(BAD_COUNT).unwrap_err();
    assert_eq!(path(&error), ["count"]);
    assert!(serde_json::from_slice::<SubmitThingInput>(BAD_COUNT).is_err());

    // Floats in untyped/extra positions are rejected through `serde::Deserialize`
    // (`ValueVisitor::STRICT`) on both ref and union XRPC inputs.
    assert!(
        serde_json::from_slice::<SubmitThingInput>(br#"{"name":"x","extra":1.5}"#).is_err(),
        "LB-06: ref XRPC input must reject JSON floats via deserialize_strict"
    );
    assert!(
        serde_json::from_slice::<Input>(br#"{"$type":"com.example.future","floatField":1.5}"#,)
            .is_err(),
        "LB-06: union XRPC input must reject JSON floats via deserialize_strict"
    );

    // Valid ref input decodes cleanly and exposes inner fields via Deref.
    let valid: SubmitThingInput = serde_json::from_slice(br#"{"name":"x","count":7}"#).unwrap();
    assert_eq!(valid.name, "x");
    assert_eq!(valid.count, Some(7));

    // The referenced definition itself still decodes leniently on its own,
    // and strictly via `from_value_strict`.
    let mut thing: Thing = from_json(br#"{"name":"x","count":"seven","future":1}"#).unwrap();
    assert_eq!(thing.count, None);
    let target_err = from_json_strict::<Thing>(BAD_COUNT).unwrap_err();
    assert_eq!(path(&target_err), ["count"]);

    // LB-06: clearing an optional field or encoding without degraded fields
    // prevents resurrection while keeping genuine unknown fields.
    let clean_val = thing.to_value_without_degraded().unwrap();
    assert!(!clean_val.as_object().unwrap().contains_key("count"));
    assert_eq!(
        clean_val.as_object().unwrap().get("future"),
        Some(&Value::Integer(1))
    );

    thing.clear_count();
    let reencoded = to_json(&thing).unwrap();
    assert_eq!(reencoded, br#"{"future":1,"name":"x"}"#);

    // LB-06: spoofed wire `$type` is rejected in strict mode and stripped in lenient mode.
    const SPOOFED: &[u8] = br#"{"$type":"evil.spoof","name":"x"}"#;
    assert!(matches!(
        from_json_strict::<Thing>(SPOOFED),
        Err(DecodeError::TypeIdMismatch { .. })
    ));
    let lenient_spoofed: Thing = from_json(SPOOFED).unwrap();
    assert_eq!(to_json(&lenient_spoofed).unwrap(), br#"{"name":"x"}"#);
}
