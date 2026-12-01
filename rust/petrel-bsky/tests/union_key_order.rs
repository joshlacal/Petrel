//! Differential tests: a union whose `"$type"` is not its first key decodes
//! exactly as the tree path (`FromValue::from_value` over a parsed
//! `petrel_core::Value`) decodes it, and exactly as the same document with
//! `"$type"` first, for known, unknown, degraded and malformed members, in
//! required and optional union positions, through both `petrel_core::from_json`
//! and the generated `serde::Deserialize` impl.

#[path = "support/timeline_fixture.rs"]
mod fixture;

use fixture::{ALL_ORDERS, TypeOrder, emit, profile_value, timeline_value};
use petrel_api::generated::app::bsky::{actor::get_profile, feed::get_timeline};
use petrel_core::{FromValue, ToValue, Value};
use serde_json::{Value as J, json};

/// Outcome of a decode: canonical JSON of the result or "error".
fn outcome<T: ToValue>(result: Result<T, String>) -> Result<String, ()> {
    match result {
        Ok(v) => Ok(String::from_utf8(petrel_core::to_json(&v).unwrap()).unwrap()),
        Err(_) => Err(()),
    }
}

/// The tree path: what a non-leading `"$type"` decoded through before.
fn reference<T: FromValue + ToValue>(text: &str) -> Result<String, ()> {
    outcome(
        petrel_core::from_json::<Value>(text.as_bytes())
            .map_err(|e| e.to_string())
            .and_then(|v| T::from_value(v).map_err(|e| e.to_string())),
    )
}

fn via_from_json<T: FromValue + ToValue>(text: &str) -> Result<String, ()> {
    outcome(petrel_core::from_json::<T>(text.as_bytes()).map_err(|e| e.to_string()))
}

fn via_serde<T: ToValue + serde::de::DeserializeOwned>(text: &str) -> Result<String, ()> {
    outcome(serde_json::from_str::<T>(text).map_err(|e| e.to_string()))
}

fn check<T: FromValue + ToValue + serde::de::DeserializeOwned>(label: &str, text: &str) -> usize {
    let want = reference::<T>(text);
    assert_eq!(via_from_json::<T>(text), want, "from_json differs: {label}");
    assert_eq!(
        via_serde::<T>(text),
        want,
        "serde Deserialize differs: {label}"
    );
    1
}

#[test]
fn realistic_pages_decode_identically_in_every_key_order() {
    let mut cases = 0;
    for seed in 0..6 {
        let page = timeline_value(seed);
        let first = via_from_json::<get_timeline::Output>(&emit(&page, TypeOrder::First));
        assert!(first.is_ok());
        for order in ALL_ORDERS {
            let text = emit(&page, order);
            cases += check::<get_timeline::Output>(&format!("timeline {seed} {order:?}"), &text);
            assert_eq!(
                via_from_json::<get_timeline::Output>(&text),
                first,
                "{order:?}"
            );
        }
        let profile = profile_value(seed);
        let first = via_from_json::<get_profile::Output>(&emit(&profile, TypeOrder::First));
        for order in ALL_ORDERS {
            let text = emit(&profile, order);
            cases += check::<get_profile::Output>(&format!("profile {seed} {order:?}"), &text);
            assert_eq!(
                via_from_json::<get_profile::Output>(&text),
                first,
                "{order:?}"
            );
        }
    }
    assert_eq!(cases, 48);
}

/// Structured mutations of one union member object.
fn mutations(member: &J) -> Vec<(&'static str, J)> {
    let mut out = vec![("unchanged", member.clone())];
    let with = |f: &dyn Fn(&mut serde_json::Map<String, J>)| {
        let mut m = member.clone();
        f(m.as_object_mut().unwrap());
        m
    };
    out.push((
        "unknown variant",
        with(&|m| {
            m.insert("$type".into(), json!("com.example.future#view"));
            m.insert("zeta".into(), json!({"a": [1, -2, {"b": null}]}));
        }),
    ));
    out.push((
        "degraded known member",
        with(&|m| {
            for v in m.values_mut() {
                if !v.is_string() {
                    *v = json!("not the declared shape");
                }
            }
            m.insert("cid".into(), json!(17));
        }),
    ));
    out.push((
        "integer $type",
        with(&|m| drop(m.insert("$type".into(), json!(42)))),
    ));
    out.push((
        "empty $type",
        with(&|m| drop(m.insert("$type".into(), json!("")))),
    ));
    out.push((
        "null $type",
        with(&|m| drop(m.insert("$type".into(), J::Null))),
    ));
    out.push((
        "object $type",
        with(&|m| drop(m.insert("$type".into(), json!({"x": 1})))),
    ));
    out.push(("missing $type", with(&|m| drop(m.remove("$type")))));
    out.push((
        "wrappers and unknown fields",
        with(&|m| {
            m.insert(
                "aaa".into(),
                json!({"l": {"$link": "bafyreie5737gdxlw5i64vzichcalba3z2v5n6icifvx5xytvske7mr3hpm"}, "b": {"$bytes": "aGVsbG8"}, "bad": {"$link": "nope"}, "two": {"$link": "x", "y": 1}}),
            );
            m.insert("aab".into(), json!([{"$bytes": "!!"}, [], {}, true, false, null, -5, 0]));
        }),
    ));
    out.push((
        "floats and big ints",
        with(&|m| {
            m.insert("aab".into(), json!(1.5));
            m.insert("aac".into(), json!(2.0));
            m.insert("aad".into(), json!(-0.0));
            m.insert("aae".into(), json!(9_007_199_254_740_993_u64));
        }),
    ));
    out.push((
        "u64 beyond i64",
        with(&|m| drop(m.insert("aad".into(), json!(u64::MAX)))),
    ));
    out.push((
        "deep nesting",
        with(&|m| {
            let mut v = json!(1);
            for _ in 0..70 {
                v = json!({"d": v});
            }
            m.insert("aaa".into(), v);
        }),
    ));
    out.push((
        "moderate nesting",
        with(&|m| {
            let mut v = json!([1]);
            for _ in 0..20 {
                v = json!([{"d": v}]);
            }
            m.insert("aaa".into(), v);
        }),
    ));
    out.push(("empty object", json!({})));
    out.push(("not an object", json!([1, 2])));
    out
}

/// Positions of union members inside a single-item timeline page.
const UNION_SLOTS: [&str; 5] = [
    "/post/embed",
    "/reply/root",
    "/reply/parent",
    "/reason",
    "/post/embed/record",
];

#[test]
fn mutated_union_members_decode_identically_in_every_key_order() {
    let mut cases = 0;
    // Items 0 (reply + images embed), 2 (record embed), 6 (reason + record embed).
    for (seed, idx) in [(0u64, 0usize), (0, 2), (0, 6), (0, 1), (1, 3)] {
        let page = timeline_value(seed);
        let item = page["feed"][idx].clone();
        for slot in UNION_SLOTS {
            let Some(member) = item.pointer(slot).cloned() else {
                continue;
            };
            if !member.is_object() {
                continue;
            }
            for (name, mutated) in mutations(&member) {
                let mut doc_item = item.clone();
                *doc_item.pointer_mut(slot).unwrap() = mutated;
                let doc = json!({"feed": [doc_item]});
                for order in ALL_ORDERS {
                    let text = emit(&doc, order);
                    cases += check::<get_timeline::Output>(
                        &format!("item {idx} {slot} {name} {order:?}"),
                        &text,
                    );
                }
            }
        }
    }
    assert!(cases >= 600, "{cases}");
}

#[test]
fn duplicate_keys_around_a_late_type_decode_identically() {
    let page = timeline_value(0);
    let doc = json!({"feed": [page["feed"][0].clone()]});
    let ty = r#""$type":"app.bsky.embed.images#view""#;
    let edits: [(&str, &str); 7] = [
        (r#""zz":1,"#, r#","zz":2"#),
        (r#""zz":{"k":1,"k":2},"#, ""),
        (r#""zz":1,"zz":2,"#, ""),
        ("", r#","$type":"app.bsky.embed.images#view""#),
        (r#""images":[],"#, ""),
        (r#""zz":{"$link":"a","$link":"b"},"#, ""),
        (r#""zz":{"$bytes":"aGk","$bytes":"aGk"},"#, ""),
    ];
    let mut cases = 0;
    for order in ALL_ORDERS {
        let text = emit(&doc, order);
        assert!(text.contains(ty));
        for (prefix, suffix) in edits {
            let edited = text.replacen(ty, &format!("{prefix}{ty}{suffix}"), 1);
            cases +=
                check::<get_timeline::Output>(&format!("{order:?} {prefix} {suffix}"), &edited);
        }
    }
    assert_eq!(cases, 28);
}
