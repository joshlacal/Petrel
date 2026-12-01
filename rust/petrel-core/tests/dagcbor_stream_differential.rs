//! Differential tests: the streaming typed decoder (`dagcbor::from_slice`,
//! `dagcbor::stream_prefix_with`) against the reference path
//! `T::from_value(dagcbor::decode_with(..))`.
//!
//! For every input the raw streaming pass (no fallback) must either agree with
//! the reference exactly (same value, or the same `DagCborError`), or stop on
//! something it leaves to the reference (a visitor-level refusal or a literal
//! `$link`/`$bytes` key) while the reference decodes. It must never accept
//! what the reference refuses, and never refuse with a CBOR error what the
//! reference accepts. The public `from_slice*` functions must return exactly
//! the reference result.

#![allow(
    clippy::cast_possible_truncation,
    clippy::cast_possible_wrap,
    clippy::cast_sign_loss
)]

use std::collections::BTreeMap;
use std::fmt::Debug;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD_NO_PAD;
use petrel_core::dagcbor::{self, Limits, StreamError};
use petrel_core::{Blob, Bytes, Cid, CidLink, Datetime, DecodeError, Did, FromValue, Value};
use serde::Deserialize;
use serde_json::value::RawValue;

#[derive(Default, Debug)]
struct Stats {
    cases: usize,
    both_ok: usize,
    both_err: usize,
    left_to_reference: usize,
}

fn check<T>(bytes: &[u8], limits: Limits, stats: &mut Stats)
where
    T: FromValue + PartialEq + Debug,
{
    stats.cases += 1;
    let reference: Result<T, DecodeError> = dagcbor::decode_with(bytes, limits)
        .map_err(DecodeError::from)
        .and_then(T::from_value);
    let streamed: Result<T, StreamError> = dagcbor::stream_prefix_with::<T>(bytes, limits)
        .and_then(|(value, rest)| {
            if rest.is_empty() {
                Ok(value)
            } else {
                Err(StreamError::Cbor(petrel_core::DagCborError::TrailingBytes))
            }
        });
    match (&reference, &streamed) {
        (Ok(a), Ok(b)) => {
            assert_eq!(a, b, "value mismatch for {bytes:02x?}");
            stats.both_ok += 1;
        }
        (Err(DecodeError::DagCbor(a)), Err(StreamError::Cbor(b))) => {
            assert_eq!(a, b, "CBOR error mismatch for {bytes:02x?}");
            stats.both_err += 1;
        }
        (Err(_), Err(StreamError::Cbor(b))) => {
            panic!("reference decoded the CBOR but streaming refused it with {b:?}: {bytes:02x?}")
        }
        (Err(_), Err(_)) => stats.both_err += 1,
        (Err(error), Ok(value)) => {
            panic!("streaming accepted {value:?}, reference refused with {error:?}: {bytes:02x?}")
        }
        (Ok(_), Err(StreamError::Cbor(error))) => {
            panic!("streaming refused canonical input with {error:?}: {bytes:02x?}")
        }
        (Ok(_), Err(_)) => stats.left_to_reference += 1,
    }

    // Public API: exactly the reference result, every time.
    let public = dagcbor::from_slice_with::<T>(bytes, limits);
    assert_eq!(
        public, reference,
        "from_slice_with diverged for {bytes:02x?}"
    );

    // Prefix variant against decode_prefix_with + from_value.
    let reference_prefix = dagcbor::decode_prefix_with(bytes, limits)
        .map_err(DecodeError::from)
        .and_then(|(value, rest)| T::from_value(value).map(|typed| (typed, rest)));
    assert_eq!(
        dagcbor::from_slice_prefix_with::<T>(bytes, limits),
        reference_prefix,
        "from_slice_prefix_with diverged for {bytes:02x?}"
    );
}

fn check_value_round_trip(bytes: &[u8]) {
    if let Ok(value) = dagcbor::from_slice::<Value>(bytes) {
        assert_eq!(dagcbor::encode(&value), bytes, "re-encode differs");
    }
}

// ---------------------------------------------------------------- generator

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        // splitmix64
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }

    fn pick<'a, T>(&mut self, items: &'a [T]) -> &'a T {
        &items[self.below(items.len() as u64) as usize]
    }
}

const KEYS: &[&str] = &[
    "a",
    "b",
    "$type",
    "ref",
    "cid",
    "uri",
    "text",
    "size",
    "mimeType",
    "createdAt",
    "$link",
    "$bytes",
    "é",
    "e\u{301}",
    "facets",
    "embed",
    "",
    "zz",
];

const STRINGS: &[&str] = &[
    "",
    "hello",
    "blob",
    "app.bsky.feed.post",
    "2026-12-01T12:34:56.789Z",
    "did:plc:abcdefghijklmnopqrstuvwx",
    "bafyreie5737gdxlw5i64vzichcalba3z2v5n6icifvx5xytvske7mr3hpm",
    "image/jpeg",
    "ünïcödé",
];

fn random_cid(rng: &mut Rng) -> Cid {
    match rng.below(4) {
        0 => Cid::for_dag_cbor(&rng.next().to_be_bytes()),
        1 => Cid::for_raw(&rng.next().to_be_bytes()),
        2 => {
            // Unblessed: identity hash, short digest.
            let mut bytes = vec![0x01, 0x55, 0x00, 0x04];
            bytes.extend_from_slice(&rng.next().to_be_bytes()[..4]);
            Cid::from_bytes(&bytes).unwrap()
        }
        _ => {
            // Unblessed codec (dag-pb) with sha2-256.
            let mut bytes = vec![0x01, 0x70, 0x12, 0x20];
            for _ in 0..4 {
                bytes.extend_from_slice(&rng.next().to_be_bytes());
            }
            Cid::from_bytes(&bytes).unwrap()
        }
    }
}

fn random_value(rng: &mut Rng, depth: usize) -> Value {
    let leaf_only = depth >= 5;
    match rng.below(if leaf_only { 7 } else { 10 }) {
        0 => Value::Null,
        1 => Value::Bool(rng.below(2) == 0),
        2 => {
            let random = rng.next() as i64;
            Value::Integer(*rng.pick(&[
                0,
                1,
                -1,
                23,
                24,
                -24,
                -25,
                255,
                256,
                65_535,
                65_536,
                i64::from(u32::MAX),
                i64::from(u32::MAX) + 1,
                i64::MAX,
                i64::MIN,
                random,
            ]))
        }
        3 => Value::String((*rng.pick(STRINGS)).to_owned()),
        4 => Value::Bytes((0..rng.below(40)).map(|_| rng.next() as u8).collect()),
        5 => Value::Link(random_cid(rng)),
        6 => Value::String(format!("{}", rng.next())),
        7 => Value::Array(
            (0..rng.below(5))
                .map(|_| random_value(rng, depth + 1))
                .collect(),
        ),
        _ => {
            let mut map = BTreeMap::new();
            for _ in 0..rng.below(6) {
                // Literal wrapper keys only occasionally.
                let key = *rng.pick(KEYS);
                if (key == "$link" || key == "$bytes") && rng.below(4) != 0 {
                    continue;
                }
                map.insert(key.to_owned(), random_value(rng, depth + 1));
            }
            if rng.below(3) == 0 {
                // A blob-shaped object.
                map.insert("$type".into(), Value::String("blob".into()));
                map.insert("ref".into(), Value::Link(random_cid(rng)));
                map.insert("mimeType".into(), Value::String("image/png".into()));
                map.insert("size".into(), Value::Integer(rng.below(1 << 20) as i64));
            }
            Value::Object(map.into())
        }
    }
}

const SPECIAL_BYTES: &[u8] = &[
    0x00, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1f, 0x20, 0x38, 0x3b, 0x40, 0x58, 0x5f, 0x60, 0x78,
    0x7f, 0x80, 0x98, 0x9f, 0xa0, 0xa1, 0xb8, 0xbf, 0xc0, 0xd8, 0x2a, 0xd9, 0xf4, 0xf5, 0xf6, 0xf7,
    0xf8, 0xf9, 0xfa, 0xfb, 0xff,
];

fn mutate(rng: &mut Rng, bytes: &[u8]) -> Vec<u8> {
    let mut out = bytes.to_vec();
    let rounds = 1 + rng.below(3);
    for _ in 0..rounds {
        if out.is_empty() {
            out.push(*rng.pick(SPECIAL_BYTES));
            continue;
        }
        let at = rng.below(out.len() as u64) as usize;
        match rng.below(9) {
            0 => out[at] ^= 1 << rng.below(8),
            1 => out.truncate(at),
            2 => out[at] = *rng.pick(SPECIAL_BYTES),
            3 => out.insert(at, *rng.pick(SPECIAL_BYTES)),
            4 => {
                out.remove(at);
            }
            5 => {
                // Length/argument edit: bump the low bits of a head.
                out[at] = (out[at] & 0xe0) | ((out[at] & 0x1f).wrapping_add(1) & 0x1f);
            }
            6 => {
                let end = (at + 1 + rng.below(16) as usize).min(out.len());
                let chunk = out[at..end].to_vec();
                out.splice(at..at, chunk);
            }
            7 => out.push(rng.next() as u8),
            _ => {
                let other = rng.below(out.len() as u64) as usize;
                out.swap(at, other);
            }
        }
    }
    out
}

/// Hand-built inputs for each refusal the decoder knows.
fn structured_cases(rng: &mut Rng) -> Vec<Vec<u8>> {
    let mut cases: Vec<Vec<u8>> = vec![
        vec![],
        // Non-minimal integers and lengths.
        vec![0x18, 0x05],
        vec![0x19, 0x00, 0xff],
        vec![0x1a, 0x00, 0x00, 0xff, 0xff],
        vec![0x1b, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff],
        vec![0x38, 0x00],
        vec![0x58, 0x01, 0xaa],
        vec![0x78, 0x01, b'a'],
        vec![0x98, 0x01, 0x01],
        vec![0xb8, 0x01, 0x61, b'a', 0x01],
        // Integer range.
        vec![0x1b, 0x80, 0, 0, 0, 0, 0, 0, 0],
        vec![0x3b, 0x80, 0, 0, 0, 0, 0, 0, 0],
        vec![0x3b, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff],
        // Key order, duplicate keys, non-text keys.
        vec![0xa2, 0x61, b'b', 0x01, 0x61, b'a', 0x01],
        vec![0xa2, 0x62, b'a', b'a', 0x01, 0x61, b'b', 0x01],
        vec![0xa2, 0x61, b'a', 0x01, 0x61, b'a', 0x02],
        vec![0xa1, 0x01, 0x01],
        vec![0xa1, 0x41, b'a', 0x01],
        // Literal wrapper keys (valid DAG-CBOR, plain maps).
        vec![0xa1, 0x65, b'$', b'l', b'i', b'n', b'k', 0x61, b'x'],
        vec![0xa1, 0x66, b'$', b'b', b'y', b't', b'e', b's', 0x61, b'x'],
        // Floats, undefined, simple values, indefinite lengths.
        vec![0xf9, 0x3c, 0x00],
        vec![0xfa, 0x3f, 0x80, 0x00, 0x00],
        vec![0xfb, 0x3f, 0xf0, 0, 0, 0, 0, 0, 0],
        vec![0xf7],
        vec![0xf0],
        vec![0xf8, 0x20],
        vec![0x9f, 0xff],
        vec![0xbf, 0xff],
        vec![0x5f, 0xff],
        vec![0x7f, 0xff],
        // Tags.
        vec![0xc0, 0x60],
        vec![0xd8, 0x2b, 0x40],
        vec![0xd8, 0x2a, 0x60],
        vec![0xd8, 0x2a, 0x41, 0x00],
        vec![0xd8, 0x2a, 0x42, 0x01, 0x01],
        vec![0xd8, 0x2a, 0x45, 0x00, 0x01, 0x71, 0x12, 0x00],
        // Invalid UTF-8, lengths past the end, trailing bytes.
        vec![0x62, 0xc3, 0x28],
        vec![0x65, b'a'],
        vec![0x9a, 0xff, 0xff, 0xff, 0xff],
        vec![0xba, 0xff, 0xff, 0xff, 0xff],
        vec![0x01, 0x01],
        vec![0xf6, 0x00],
        // A byte string where text is expected (serde's String impl would
        // take UTF-8 bytes as text), an empty one, and a map holding a link.
        vec![0x43, b'a', b'b', b'c'],
        vec![0x40],
        vec![0xa1, 0x61, b'a', 0x43, b'a', b'b', b'c'],
    ];
    let mut link_map = BTreeMap::new();
    link_map.insert("a".to_owned(), Value::Link(random_cid(rng)));
    cases.push(dagcbor::encode(&Value::Object(link_map.into())));
    // Deep nesting around the depth limit, with and without a link inside.
    for depth in [62, 63, 64, 65, 66] {
        let mut nested = vec![0x81; depth];
        nested.push(0x01);
        cases.push(nested.clone());
        let mut with_link = vec![0x81; depth];
        with_link.extend_from_slice(&dagcbor::encode(&Value::Link(random_cid(rng))));
        cases.push(with_link);
        let mut maps = Vec::new();
        for _ in 0..depth {
            maps.extend_from_slice(&[0xa1, 0x61, b'a']);
        }
        maps.push(0xf6);
        cases.push(maps);
    }
    // A valid link of every CID kind.
    for _ in 0..8 {
        cases.push(dagcbor::encode(&Value::Link(random_cid(rng))));
    }
    cases
}

// -------------------------------------------------------------------- tests

#[test]
fn stream_matches_reference_on_official_fixtures() {
    #[derive(Deserialize)]
    struct Fixture<'a> {
        #[serde(borrow)]
        json: &'a RawValue,
        cbor_base64: &'a str,
    }
    #[derive(Deserialize)]
    struct Case<'a> {
        #[serde(borrow)]
        json: &'a RawValue,
    }
    let dir = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../Tests/PetrelRepoTests/Vectors/data-model/"
    );
    let fixtures_text = std::fs::read(format!("{dir}data-model-fixtures.json")).unwrap();
    let fixtures: Vec<Fixture<'_>> = serde_json::from_slice(&fixtures_text).unwrap();
    let valid_text = std::fs::read(format!("{dir}data-model-valid.json")).unwrap();
    let valid: Vec<Case<'_>> = serde_json::from_slice(&valid_text).unwrap();

    let mut inputs: Vec<Vec<u8>> = fixtures
        .iter()
        .map(|f| STANDARD_NO_PAD.decode(f.cbor_base64).unwrap())
        .collect();
    for (fixture, bytes) in fixtures.iter().zip(&inputs) {
        let value = Value::from_json_data_model(fixture.json.get().as_bytes()).unwrap();
        assert_eq!(dagcbor::from_slice::<Value>(bytes).unwrap(), value);
    }
    for case in &valid {
        if let Ok(value) = Value::from_json_data_model(case.json.get().as_bytes())
            && let Ok(bytes) = dagcbor::try_encode(&value)
        {
            inputs.push(bytes);
        }
    }
    assert!(inputs.len() > 3);
    let mut stats = Stats::default();
    for bytes in &inputs {
        check::<Value>(bytes, Limits::STANDARD, &mut stats);
        check_value_round_trip(bytes);
    }
    assert_eq!(stats.both_ok, stats.cases, "{stats:?}");
}

#[test]
fn stream_matches_reference_on_structured_refusals() {
    let mut rng = Rng(7);
    let mut stats = Stats::default();
    for bytes in structured_cases(&mut rng) {
        check::<Value>(&bytes, Limits::STANDARD, &mut stats);
        check::<CidLink>(&bytes, Limits::STANDARD, &mut stats);
        check::<Bytes>(&bytes, Limits::STANDARD, &mut stats);
        check::<String>(&bytes, Limits::STANDARD, &mut stats);
        check::<i64>(&bytes, Limits::STANDARD, &mut stats);
        check_value_round_trip(&bytes);
    }
    eprintln!("structured: {stats:?}");
    assert!(stats.both_err > 0 && stats.both_ok > 0);
}

#[test]
fn stream_matches_reference_on_typed_core_values() {
    let mut rng = Rng(11);
    let mut stats = Stats::default();
    for _ in 0..2_000 {
        let cid = random_cid(&mut rng);
        let blob = {
            let mut map = BTreeMap::new();
            map.insert("$type".to_owned(), Value::String("blob".into()));
            map.insert("ref".to_owned(), Value::Link(cid.clone()));
            map.insert("mimeType".to_owned(), Value::String("image/png".into()));
            map.insert("size".to_owned(), Value::Integer(rng.below(1 << 20) as i64));
            if rng.below(2) == 0 {
                map.insert("extra".to_owned(), random_value(&mut rng, 3));
            }
            Value::Object(map.into())
        };
        for value in [
            blob,
            Value::Link(cid.clone()),
            Value::String(cid.to_string()),
            Value::String("did:plc:abcdefghijklmnopqrstuvwx".into()),
            Value::String("2026-12-01T12:34:56.789Z".into()),
            random_value(&mut rng, 0),
        ] {
            let bytes = dagcbor::encode(&value);
            for input in [bytes.clone(), mutate(&mut rng, &bytes)] {
                check::<Blob>(&input, Limits::STANDARD, &mut stats);
                check::<CidLink>(&input, Limits::STANDARD, &mut stats);
                check::<Cid>(&input, Limits::STANDARD, &mut stats);
                check::<Did>(&input, Limits::STANDARD, &mut stats);
                check::<Datetime>(&input, Limits::STANDARD, &mut stats);
                check::<Vec<Value>>(&input, Limits::STANDARD, &mut stats);
                check::<BTreeMap<String, Value>>(&input, Limits::STANDARD, &mut stats);
            }
        }
    }
    eprintln!("typed core: {stats:?}");
    assert!(stats.cases >= 100_000, "{stats:?}");
}

#[test]
fn stream_matches_reference_on_seeded_mutations() {
    let mut rng = Rng(0x5eed);
    let mut stats = Stats::default();
    let mut tight = Limits::STANDARD;
    tight.max_depth = 4;
    tight.max_nodes = 24;
    tight.max_container_elements = 6;
    while stats.cases < 60_000 {
        let value = random_value(&mut rng, 0);
        let bytes = dagcbor::encode(&value);
        check::<Value>(&bytes, Limits::STANDARD, &mut stats);
        check_value_round_trip(&bytes);
        for _ in 0..4 {
            let mutated = mutate(&mut rng, &bytes);
            check::<Value>(&mutated, Limits::STANDARD, &mut stats);
            check::<Value>(&mutated, tight, &mut stats);
            check_value_round_trip(&mutated);
        }
    }
    eprintln!("mutations: {stats:?}");
    assert!(stats.both_ok > 1_000 && stats.both_err > 1_000, "{stats:?}");
}
