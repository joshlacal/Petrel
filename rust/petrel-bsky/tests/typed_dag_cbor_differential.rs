//! Typed DAG-CBOR encoding streams through `serialize_value` instead of
//! building a `Value`. These cases pin that the streamed bytes are exactly
//! those of the `Value` path, `try_encode(&value.to_value()?)`, and that the
//! streamed path is the one taken for ordinary records and views.

#[path = "support/timeline_fixture.rs"]
mod fixture;

use petrel_api::generated::app::bsky::actor::profile::Profile;
use petrel_api::generated::app::bsky::feed::{get_timeline, post::Post};
use petrel_core::{ToValue, dagcbor, from_json, to_dag_cbor};

fn value_path<T: ToValue + ?Sized>(value: &T) -> Vec<u8> {
    dagcbor::try_encode(&value.to_value().unwrap()).unwrap()
}

/// Asserts the streamed bytes equal the `Value` path's, and that the stream
/// did not hand back.
fn assert_streams_identically<T: ToValue + ?Sized>(value: &T, what: &str) {
    let expected = value_path(value);
    let streamed = dagcbor::encode_streaming(value)
        .unwrap_or_else(|| panic!("{what}: the streamed path handed back"));
    assert_eq!(streamed, expected, "{what}: streamed bytes differ");
    assert_eq!(
        to_dag_cbor(value).unwrap(),
        expected,
        "{what}: to_dag_cbor differs"
    );
}

const BLOB_CID: &str = "bafkreiclp443lavogvhj3d2ob2cxbfuscni2k5jk7bebjzg7khl3esabwq";
const POST_CID: &str = "bafyreie5737gdxlw5i64vzichcalba3z2v5n6icifvx5xytvske7mr3hpm";

fn profile_json(extra: &str) -> String {
    format!(
        r#"{{"$type":"app.bsky.actor.profile","displayName":"Petrel 🐦","description":"A profile with every field.","pronouns":"they/them","website":"https://example.com","avatar":{{"$type":"blob","ref":{{"$link":"{BLOB_CID}"}},"mimeType":"image/jpeg","size":345678}},"banner":{{"$type":"blob","ref":{{"$link":"{BLOB_CID}"}},"mimeType":"image/png","size":12}},"labels":{{"$type":"com.atproto.label.defs#selfLabels","values":[{{"val":"porn"}}]}},"pinnedPost":{{"uri":"at://did:plc:abc/app.bsky.feed.post/3k2a","cid":"{POST_CID}"}},"links":[{{"uri":"at://did:plc:abc/app.bsky.actor.link/3k2b","cid":"{POST_CID}"}}],"createdAt":"2024-01-02T03:04:05.678Z"{extra}}}"#
    )
}

#[test]
fn profile_records_stream_to_the_same_bytes() {
    let full: Profile = from_json(profile_json("").as_bytes()).unwrap();
    assert_streams_identically(&full, "full profile");
    assert_streams_identically(&Profile::new(), "empty profile");

    // Unknown fields go through the merge path and still stream.
    let extra: Profile = from_json(
        profile_json(r#","zzUnknown":{"nested":[1,-2,true,null]},"a":"short key""#).as_bytes(),
    )
    .unwrap();
    assert!(extra.extra_data.is_some());
    assert_streams_identically(&extra, "profile with unknown fields");

    // An open union member this build does not know.
    let unknown_labels: Profile = from_json(
        profile_json("")
            .replace(
                "com.atproto.label.defs#selfLabels",
                "com.example.future#labels",
            )
            .as_bytes(),
    )
    .unwrap();
    assert_streams_identically(&unknown_labels, "profile with an unknown union member");
}

#[test]
fn post_records_and_timeline_views_stream_to_the_same_bytes() {
    let mut posts = 0;
    for seed in 0..8 {
        let json = fixture::timeline_value(seed).to_string();
        let output: get_timeline::Output = from_json(json.as_bytes()).unwrap();
        assert_streams_identically(&output, &format!("timeline seed {seed}"));
        for (i, item) in output.feed.iter().enumerate() {
            assert_streams_identically(item, &format!("seed {seed} item {i}"));
            let record = serde_json::to_vec(&item.post.record).unwrap();
            let post: Post = from_json(&record).unwrap();
            assert_streams_identically(&post, &format!("seed {seed} post record {i}"));
            assert_streams_identically(&item.post.record, &format!("seed {seed} raw record {i}"));
            posts += 1;
        }
    }
    assert!(posts > 100, "only {posts} posts checked");
}

#[test]
fn refusals_still_come_from_the_value_path() {
    // A float only reaches a record through lenient JSON decoding of an
    // unknown field; it is refused with the `Value` path's message.
    let floaty: Profile = from_json(profile_json(r#","ratio":1.5"#).as_bytes()).unwrap();
    assert!(dagcbor::encode_streaming(&floaty).is_none());
    let error = to_dag_cbor(&floaty).unwrap_err();
    let expected = dagcbor::try_encode(&floaty.to_value().unwrap()).unwrap_err();
    assert_eq!(error.to_string(), expected.to_string());
}
