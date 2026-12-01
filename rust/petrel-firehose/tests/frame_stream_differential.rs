//! Differential tests: `RelayFrameDecoder::decode_frame` (streaming fast path
//! with generic fallback) against `decode_frame_generic` (`parse` +
//! `decode_parsed`, the pre-streaming path), in both modes, on synthesized
//! frames of every event type and on seeded mutations of them.
//!
//! Also checks `dagcbor::from_slice` against `from_dag_cbor` for generated
//! record types (`app.bsky.feed.post`, `com.atproto.sync.subscribeRepos#commit`).

#![allow(
    clippy::cast_possible_truncation,
    clippy::cast_possible_wrap,
    clippy::cast_sign_loss
)]

use std::collections::BTreeMap;

use petrel_api::generated::app::bsky::feed::post::Post;
use petrel_api::generated::com::atproto::repo::strong_ref::StrongRef;
use petrel_api::generated::com::atproto::sync::subscribe_repos::Commit;
use petrel_core::{Cid, DecodeError, FromValue, ToValue, Value, dagcbor};
use petrel_firehose::{RelayFrameDecoder, RelayFrameDecodingMode};

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }

    fn chance(&mut self, one_in: u64) -> bool {
        self.below(one_in) == 0
    }
}

fn s(text: &str) -> Value {
    Value::String(text.to_owned())
}

fn obj(entries: Vec<(&str, Value)>) -> Value {
    Value::Object(
        entries
            .into_iter()
            .map(|(k, v)| (k.to_owned(), v))
            .collect::<BTreeMap<_, _>>()
            .into(),
    )
}

fn repo_link(rng: &mut Rng) -> Value {
    Value::Link(Cid::for_dag_cbor(&rng.next().to_be_bytes()))
}

/// A field value: usually the valid one, sometimes a near miss.
fn vary(rng: &mut Rng, valid: Value) -> Value {
    if !rng.chance(15) {
        return valid;
    }
    match rng.below(10) {
        0 => Value::Null,
        1 => s(""),
        2 => Value::Integer(-1),
        3 => Value::Bool(true),
        4 => Value::Bytes(vec![1, 2, 3]),
        5 => Value::Link(Cid::for_raw(b"raw")),
        6 => s("not valid at all"),
        7 => Value::Integer(9_007_199_254_740_992),
        8 => Value::Array(vec![]),
        _ => obj(vec![("x", Value::Integer(1))]),
    }
}

fn tid(rng: &mut Rng) -> String {
    const CHARS: &[u8] = b"234567abcdefghijklmnopqrstuvwxyz";
    let mut out = String::from("3");
    for _ in 0..12 {
        out.push(CHARS[rng.below(32) as usize] as char);
    }
    out
}

fn insert_maybe(rng: &mut Rng, map: &mut BTreeMap<String, Value>, key: &str, valid: Value) {
    if rng.chance(60) {
        return; // missing
    }
    let value = vary(rng, valid);
    map.insert(key.to_owned(), value);
}

fn extra_keys(rng: &mut Rng, map: &mut BTreeMap<String, Value>) {
    if rng.chance(5) {
        let key = ["extra", "zzz", "é", "e\u{301}", "$type", "blobs"][rng.below(6) as usize];
        let value = match rng.below(4) {
            0 => obj(vec![
                ("é", Value::Integer(1)),
                ("e\u{301}", Value::Integer(2)),
            ]),
            1 => Value::Array(vec![repo_link(rng), Value::Null]),
            2 => obj(vec![("nested", obj(vec![("k", s("v"))]))]),
            _ => Value::Integer(7),
        };
        map.insert(key.to_owned(), value);
    }
}

fn op(rng: &mut Rng) -> Value {
    let mut map = BTreeMap::new();
    let action = ["create", "update", "delete", "upsert"][rng.below(4) as usize];
    insert_maybe(rng, &mut map, "action", s(action));
    let path = match rng.below(8) {
        0 => "app.bsky.feed.post".to_owned(),
        1 => "app.bsky.feed.post/a/b".to_owned(),
        2 => "/rkey".to_owned(),
        3 => "notansid/3k7v2abc23456".to_owned(),
        _ => format!("app.bsky.feed.post/{}", tid(rng)),
    };
    insert_maybe(rng, &mut map, "path", s(&path));
    let cid = if action == "delete" {
        Value::Null
    } else {
        repo_link(rng)
    };
    insert_maybe(rng, &mut map, "cid", cid);
    if action != "create" || rng.chance(8) {
        {
            let value = repo_link(rng);
            insert_maybe(rng, &mut map, "prev", value);
        }
    }
    extra_keys(rng, &mut map);
    Value::Object(map.into())
}

fn header(rng: &mut Rng, t: &str) -> Value {
    let mut map = BTreeMap::new();
    let op = match rng.below(20) {
        0 => Value::Integer(-1),
        1 => Value::Integer(2),
        2 => s("1"),
        _ => Value::Integer(1),
    };
    map.insert("op".to_owned(), op);
    if !rng.chance(30) {
        map.insert("t".to_owned(), vary(rng, s(t)));
    }
    extra_keys(rng, &mut map);
    Value::Object(map.into())
}

fn body(rng: &mut Rng, t: &str) -> Value {
    let mut map = BTreeMap::new();
    let seq = Value::Integer(rng.below(1 << 40) as i64);
    let did = s("did:plc:abcdefghijklmnopqrstuvwx");
    let time = s("2026-12-01T12:34:56.789Z");
    match t {
        "#commit" => {
            insert_maybe(rng, &mut map, "seq", seq);
            insert_maybe(rng, &mut map, "rebase", Value::Bool(false));
            insert_maybe(rng, &mut map, "tooBig", Value::Bool(false));
            insert_maybe(rng, &mut map, "repo", did);
            {
                let value = repo_link(rng);
                insert_maybe(rng, &mut map, "commit", value);
            }
            {
                let value = s(&tid(rng));
                insert_maybe(rng, &mut map, "rev", value);
            }
            {
                let value = s(&tid(rng));
                insert_maybe(rng, &mut map, "since", value);
            }
            let blocks: Vec<u8> = (0..rng.below(64)).map(|_| rng.next() as u8).collect();
            insert_maybe(rng, &mut map, "blocks", Value::Bytes(blocks));
            let ops = (0..rng.below(4)).map(|_| op(rng)).collect();
            insert_maybe(rng, &mut map, "ops", Value::Array(ops));
            let blobs = if rng.chance(10) {
                vec![s("bafy")]
            } else {
                vec![repo_link(rng)]
            };
            insert_maybe(rng, &mut map, "blobs", Value::Array(blobs));
            if rng.chance(2) {
                {
                    let value = repo_link(rng);
                    insert_maybe(rng, &mut map, "prevData", value);
                }
            }
            insert_maybe(rng, &mut map, "time", time);
        }
        "#identity" => {
            insert_maybe(rng, &mut map, "seq", seq);
            insert_maybe(rng, &mut map, "did", did);
            insert_maybe(rng, &mut map, "time", time);
            if rng.chance(2) {
                insert_maybe(rng, &mut map, "handle", s("alice.example.com"));
            }
        }
        "#account" => {
            insert_maybe(rng, &mut map, "seq", seq);
            insert_maybe(rng, &mut map, "did", did);
            insert_maybe(rng, &mut map, "time", time);
            let active = rng.chance(2);
            insert_maybe(rng, &mut map, "active", Value::Bool(active));
            if !active || rng.chance(5) {
                let status = ["deactivated", "takendown", "weird"][rng.below(3) as usize];
                insert_maybe(rng, &mut map, "status", s(status));
            }
        }
        "#sync" => {
            insert_maybe(rng, &mut map, "seq", seq);
            insert_maybe(rng, &mut map, "did", did);
            let len = if rng.chance(10) { 10_001 } else { 32 };
            insert_maybe(rng, &mut map, "blocks", Value::Bytes(vec![7; len]));
            {
                let value = s(&tid(rng));
                insert_maybe(rng, &mut map, "rev", value);
            }
            insert_maybe(rng, &mut map, "time", time);
        }
        "#info" | "#error" => {
            let key = if t == "#info" { "name" } else { "error" };
            insert_maybe(rng, &mut map, key, s("OutdatedCursor"));
            if rng.chance(2) {
                insert_maybe(rng, &mut map, "message", s("too old"));
            }
        }
        _ => {
            insert_maybe(rng, &mut map, "seq", seq);
        }
    }
    extra_keys(rng, &mut map);
    Value::Object(map.into())
}

fn frame(rng: &mut Rng) -> Vec<u8> {
    let t = [
        "#commit",
        "#commit",
        "#commit",
        "#identity",
        "#account",
        "#sync",
        "#info",
        "#error",
        "#handle",
    ][rng.below(9) as usize];
    let mut out = dagcbor::encode(&header(rng, t));
    out.extend_from_slice(&dagcbor::encode(&body(rng, t)));
    if rng.chance(40) {
        // DRISL float64 in an unknown body field: patch `extra: 7` if present.
        if let Some(at) = out.windows(6).position(|w| w == b"extra\x07") {
            out.splice(at + 5..at + 6, [0xfb, 0x3f, 0xf0, 0, 0, 0, 0, 0, 0]);
        }
    }
    out
}

fn mutate(rng: &mut Rng, bytes: &[u8]) -> Vec<u8> {
    const SPECIAL: &[u8] = &[
        0x00, 0x18, 0x19, 0x1a, 0x1b, 0x20, 0x40, 0x58, 0x60, 0x78, 0x80, 0x9f, 0xa0, 0xbf, 0xd8,
        0x2a, 0xf4, 0xf5, 0xf6, 0xf7, 0xfb, 0xff,
    ];
    let mut out = bytes.to_vec();
    for _ in 0..=rng.below(3) {
        if out.is_empty() {
            out.push(SPECIAL[rng.below(SPECIAL.len() as u64) as usize]);
            continue;
        }
        let at = rng.below(out.len() as u64) as usize;
        match rng.below(7) {
            0 => out[at] ^= 1 << rng.below(8),
            1 => out.truncate(at),
            2 => out[at] = SPECIAL[rng.below(SPECIAL.len() as u64) as usize],
            3 => out.insert(at, SPECIAL[rng.below(SPECIAL.len() as u64) as usize]),
            4 => {
                out.remove(at);
            }
            5 => out[at] = (out[at] & 0xe0) | ((out[at] & 0x1f).wrapping_add(1) & 0x1f),
            _ => out.push(rng.next() as u8),
        }
    }
    out
}

#[derive(Default, Debug)]
struct Stats {
    cases: usize,
    events: usize,
    ignored: usize,
    errors: usize,
}

fn compare(frame: &[u8], stats: &mut Stats) {
    for mode in [
        RelayFrameDecodingMode::Lenient,
        RelayFrameDecodingMode::Strict,
    ] {
        stats.cases += 1;
        let fast = RelayFrameDecoder::decode_frame(frame, mode);
        let generic = RelayFrameDecoder::decode_frame_generic(frame, mode);
        assert_eq!(fast, generic, "{mode:?} diverged for {frame:02x?}");
        match generic {
            Ok(petrel_firehose::RelayFrame::Event(_)) => stats.events += 1,
            Ok(petrel_firehose::RelayFrame::Ignored(_)) => stats.ignored += 1,
            Err(_) => stats.errors += 1,
        }
        // The convenience entry points sit on decode_frame.
        let via_mode = RelayFrameDecoder::decode_with_mode(frame, mode);
        if let Ok(petrel_firehose::RelayFrame::Event(event)) = &fast {
            assert_eq!(via_mode.as_ref(), Ok(event));
        } else {
            assert!(via_mode.is_err());
        }
    }
}

#[test]
fn streaming_frame_decode_matches_generic_path() {
    let mut rng = Rng(0xf1e5);
    let mut stats = Stats::default();
    while stats.cases < 60_000 {
        let frame = frame(&mut rng);
        compare(&frame, &mut stats);
        let mutated = mutate(&mut rng, &frame);
        compare(&mutated, &mut stats);
    }
    eprintln!("frames: {stats:?}");
    assert!(
        stats.events > 5_000 && stats.errors > 5_000 && stats.ignored > 100,
        "{stats:?}"
    );
}

#[test]
fn streaming_frame_decode_matches_on_edge_frames() {
    let mut stats = Stats::default();
    let header = dagcbor::encode(&obj(vec![("op", Value::Integer(1)), ("t", s("#info"))]));
    let body = dagcbor::encode(&obj(vec![("name", s("x"))]));
    let mut both = header.clone();
    both.extend_from_slice(&body);
    let mut trailing = both.clone();
    trailing.push(0x00);
    let big = vec![0xa0; petrel_firehose::FirehoseFrameLimits::MAXIMUM_FRAME_BYTES + 1];
    let literal_link = {
        let mut f = header.clone();
        f.extend_from_slice(&dagcbor::encode(&obj(vec![
            ("name", s("x")),
            ("$link", s("bafy")),
        ])));
        f
    };
    for frame in [vec![], header, both, trailing, big, literal_link] {
        compare(&frame, &mut stats);
    }
}

/// A known event whose body carries one unknown field `extra`.
fn info_frame_with_extra(extra: Value) -> Vec<u8> {
    let mut frame = dagcbor::encode(&obj(vec![("op", Value::Integer(1)), ("t", s("#info"))]));
    frame.extend_from_slice(&dagcbor::encode(&obj(vec![
        ("extra", extra),
        ("name", s("OutdatedCursor")),
    ])));
    frame
}

fn ascii_map(entries: usize) -> Value {
    Value::Object(
        (0..entries)
            .map(|i| (format!("k{i:04}"), Value::Integer(i as i64)))
            .collect(),
    )
}

fn nested_arrays(depth: usize) -> Value {
    (0..depth).fold(Value::Integer(0), |inner, _| Value::Array(vec![inner]))
}

/// The generic path bounds every map at 128 entries, the whole frame at
/// 10,000 CBOR nodes and nesting at 64 levels. The fast path must not accept a
/// frame that any of those bounds refuses.
#[test]
fn streaming_frame_decode_keeps_the_reference_resource_bounds() {
    let mut stats = Stats::default();

    // Map entry limit, at the top of an unknown field and nested inside one.
    for entries in [127, 128, 129, 130, 500] {
        compare(&info_frame_with_extra(ascii_map(entries)), &mut stats);
        compare(
            &info_frame_with_extra(Value::Array(vec![obj(vec![("m", ascii_map(entries))])])),
            &mut stats,
        );
    }
    let oversized = info_frame_with_extra(ascii_map(129));
    assert!(
        RelayFrameDecoder::decode_frame(&oversized, RelayFrameDecodingMode::Lenient).is_err(),
        "a 129-entry map must be refused, as on the generic path"
    );

    // Aggregate node budget: the header and the body share one budget.
    for elements in [
        4_000, 4_100, 9_980, 9_985, 9_990, 9_994, 9_995, 9_999, 10_000, 10_010,
    ] {
        let array = Value::Array(vec![Value::Integer(0); elements]);
        compare(&info_frame_with_extra(array), &mut stats);
    }

    // Nesting depth, on both sides of each path's limit.
    for depth in 28..=70 {
        compare(&info_frame_with_extra(nested_arrays(depth)), &mut stats);
    }

    assert!(stats.events > 0 && stats.errors > 0, "{stats:?}");
}

fn check_typed<T: FromValue + ToValue + PartialEq + std::fmt::Debug>(
    bytes: &[u8],
    canonical_source: bool,
) -> bool {
    let reference: Result<T, DecodeError> = petrel_core::from_dag_cbor(bytes);
    assert_eq!(dagcbor::from_slice::<T>(bytes), reference, "{bytes:02x?}");
    let streamed = dagcbor::stream_prefix_with::<T>(bytes, dagcbor::Limits::STANDARD);
    if let (Ok(value), Ok((streamed, []))) = (&reference, &streamed) {
        assert_eq!(value, streamed);
    }
    match &reference {
        Ok(value) => {
            // Re-encoding a typed value decoded from generator output gives
            // back the input bytes. (A mutated input can decode to a value
            // that re-encodes differently on both paths alike, e.g. an edited
            // `$type`; equality with the reference already covers it.)
            if canonical_source {
                assert_eq!(petrel_core::to_dag_cbor(value).as_deref(), Ok(bytes));
            }
            true
        }
        Err(_) => false,
    }
}

fn post_value(rng: &mut Rng) -> Value {
    let strong_ref = |rng: &mut Rng| {
        obj(vec![
            (
                "uri",
                s("at://did:plc:abcdefghijklmnopqrstuvwx/app.bsky.feed.post/3k7v2abc23456"),
            ),
            (
                "cid",
                s(&Cid::for_dag_cbor(&rng.next().to_be_bytes()).to_string()),
            ),
        ])
    };
    let mut entries = vec![
        ("$type", s("app.bsky.feed.post")),
        ("text", s("hello @alice.example.com #petrel")),
        ("createdAt", s("2026-12-01T12:34:56.789Z")),
    ];
    if rng.chance(2) {
        entries.push(("langs", Value::Array(vec![s("en"), s("de")])));
    }
    if rng.chance(2) {
        entries.push((
            "facets",
            Value::Array(vec![obj(vec![
                (
                    "index",
                    obj(vec![
                        ("byteStart", Value::Integer(6)),
                        ("byteEnd", Value::Integer(24)),
                    ]),
                ),
                (
                    "features",
                    Value::Array(vec![obj(vec![
                        ("$type", s("app.bsky.richtext.facet#mention")),
                        ("did", s("did:plc:abcdefghijklmnopqrstuvwx")),
                    ])]),
                ),
            ])]),
        ));
    }
    if rng.chance(2) {
        let root = strong_ref(rng);
        let parent = strong_ref(rng);
        entries.push(("reply", obj(vec![("root", root), ("parent", parent)])));
    }
    if rng.chance(2) {
        entries.push((
            "embed",
            obj(vec![
                ("$type", s("app.bsky.embed.images")),
                (
                    "images",
                    Value::Array(vec![obj(vec![
                        ("alt", s("alt")),
                        (
                            "image",
                            obj(vec![
                                ("$type", s("blob")),
                                ("ref", Value::Link(Cid::for_raw(&rng.next().to_be_bytes()))),
                                ("mimeType", s("image/jpeg")),
                                ("size", Value::Integer(1234)),
                            ]),
                        ),
                    ])]),
                ),
            ]),
        ));
    }
    if rng.chance(3) {
        entries.push(("unknownField", Value::Bytes(vec![1, 2, 3])));
    }
    if rng.chance(4) {
        // A malformed optional field (kept raw in extra_data, lenient).
        entries.push(("langs", Value::Integer(5)));
    }
    obj(entries)
}

#[test]
fn from_slice_matches_reference_for_generated_records() {
    let mut rng = Rng(0xb5);
    let mut ok = 0;
    let mut cases = 0;
    for _ in 0..4_000 {
        let post = dagcbor::encode(&post_value(&mut rng));
        for (bytes, source) in [(post.clone(), true), (mutate(&mut rng, &post), false)] {
            cases += 1;
            ok += usize::from(check_typed::<Post>(&bytes, source));
            check_typed::<StrongRef>(&bytes, source);
        }
        let strong = dagcbor::encode(&obj(vec![
            (
                "uri",
                s("at://did:plc:abcdefghijklmnopqrstuvwx/app.bsky.feed.post/3k7v2abc23456"),
            ),
            (
                "cid",
                s(&Cid::for_dag_cbor(&rng.next().to_be_bytes()).to_string()),
            ),
        ]));
        for (bytes, source) in [(strong.clone(), true), (mutate(&mut rng, &strong), false)] {
            cases += 1;
            check_typed::<StrongRef>(&bytes, source);
        }
    }
    // The body of a #commit frame as a generated type.
    for _ in 0..2_000 {
        let body = dagcbor::encode(&body(&mut rng, "#commit"));
        for bytes in [body.clone(), mutate(&mut rng, &body)] {
            cases += 1;
            // Generator bodies may hold values the lexicon type drops or
            // normalizes, so compare with the reference only.
            check_typed::<Commit>(&bytes, false);
        }
    }
    eprintln!("generated records: {cases} cases, {ok} Post decodes");
    assert!(cases >= 20_000 && ok > 2_000);
}
