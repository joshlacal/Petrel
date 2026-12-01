//! Deterministic `app.bsky.feed.getTimeline` / `getProfile` fixtures shared by
//! the JSON decode bench (`examples/bench_json.rs`) and the union key-order
//! differential tests. Objects are emitted with sorted keys and `"$type"`
//! placed first, last, or in the middle, so decoders see every key order a
//! real server or a canonical DAG-CBOR-to-JSON bridge can produce.
#![allow(dead_code)]

use serde_json::{Value as J, json};

/// Where `"$type"` sits among an object's (otherwise sorted) keys.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum TypeOrder {
    First,
    Middle,
    Last,
    /// Second position (`"$type"` after exactly one key).
    Second,
}

pub(crate) const ALL_ORDERS: [TypeOrder; 4] = [
    TypeOrder::First,
    TypeOrder::Second,
    TypeOrder::Middle,
    TypeOrder::Last,
];

const CIDS: [&str; 4] = [
    "bafyreie5737gdxlw5i64vzichcalba3z2v5n6icifvx5xytvske7mr3hpm",
    "bafyreidfayvfuwqa7qlnopdjiqrxzs6blmoeu4rujcjtnci5beludirz2a",
    "bafyreib2rxk3rh6kzwq4ndp6ou7n3ftfvykw6bc5ddzrrdnt4tqx4x2wee",
    "bafkreibme22gw2h7y2h7tg2fhqotaqjucnbc24deqo72b6mkl2egezxhvy",
];

/// Small deterministic PRNG (splitmix64) so fixtures need no dependency.
pub(crate) struct Rng(u64);

impl Rng {
    pub(crate) fn new(seed: u64) -> Self {
        Self(seed)
    }

    pub(crate) fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    pub(crate) fn below(&mut self, n: u64) -> u64 {
        self.next_u64() % n
    }
}

fn did(i: u64) -> String {
    const ALPHA: &[u8] = b"abcdefghijklmnopqrstuvwxyz234567";
    let mut x = i.wrapping_mul(0x2545_F491_4F6C_DD1D) | 1;
    let mut s = String::from("did:plc:");
    for _ in 0..24 {
        s.push(ALPHA[(x % 32) as usize] as char);
        x = x.rotate_right(5) ^ 0x9E37;
    }
    s
}

fn tid(i: u64) -> String {
    const ALPHA: &[u8] = b"234567abcdefghijklmnopqrstuvwxyz";
    let mut x = 0x3_0000_0000_0000u64 + i * 7919;
    let mut out = [b'2'; 13];
    for slot in out.iter_mut().rev() {
        *slot = ALPHA[(x % 32) as usize];
        x /= 32;
    }
    out[0] = b'3';
    String::from_utf8(out.to_vec()).unwrap()
}

fn cid(i: u64) -> &'static str {
    CIDS[(i % 3) as usize]
}

fn at_uri(author: u64, collection: &str, i: u64) -> String {
    format!("at://{}/{collection}/{}", did(author), tid(i))
}

fn ts(i: u64) -> String {
    format!(
        "2026-11-{:02}T{:02}:{:02}:{:02}.{:03}Z",
        1 + i % 28,
        i % 24,
        (i * 7) % 60,
        (i * 13) % 60,
        (i * 37) % 1000
    )
}

fn profile_basic(i: u64) -> J {
    let mut p = json!({
        "did": did(i),
        "handle": format!("user{i}.bsky.social"),
        "displayName": format!("User Number {i} \u{1F426}"),
        "avatar": format!("https://cdn.bsky.app/img/avatar/plain/{}/{}@jpeg", did(i), CIDS[3]),
        "viewer": {"muted": false, "blockedBy": false, "following": at_uri(1, "app.bsky.graph.follow", i)},
        "labels": [],
        "createdAt": ts(i + 3),
    });
    if i.is_multiple_of(4) {
        p["associated"] = json!({"chat": {"allowIncoming": "following"}, "activitySubscription": {"allowSubscriptions": "followers"}});
        p["verification"] =
            json!({"verifications": [], "verifiedStatus": "none", "trustedVerifierStatus": "none"});
    }
    p
}

fn post_record(i: u64) -> J {
    let text = format!(
        "Post {i}: checking out https://example.com/article/{i} with @user{}.bsky.social #petrel",
        i + 1
    );
    let mut r = json!({
        "$type": "app.bsky.feed.post",
        "text": text,
        "createdAt": ts(i),
        "langs": ["en"],
        "facets": [
            {"index": {"byteStart": 20, "byteEnd": 48},
             "features": [{"$type": "app.bsky.richtext.facet#link", "uri": format!("https://example.com/article/{i}")}]},
            {"index": {"byteStart": 54, "byteEnd": 75},
             "features": [{"$type": "app.bsky.richtext.facet#mention", "did": did(i + 1)}]},
            {"index": {"byteStart": 76, "byteEnd": 83},
             "features": [{"$type": "app.bsky.richtext.facet#tag", "tag": "petrel"}]}
        ],
    });
    match i % 4 {
        0 => {
            r["embed"] = json!({"$type": "app.bsky.embed.images", "images": [
                {"alt": "a bird", "aspectRatio": {"width": 1200, "height": 800},
                 "image": {"$type": "blob", "ref": {"$link": CIDS[3]}, "mimeType": "image/jpeg", "size": 345_678}}
            ]});
        }
        1 => {
            r["embed"] = json!({"$type": "app.bsky.embed.external", "external": {
                "uri": format!("https://example.com/article/{i}"), "title": "An article", "description": "Words.",
                "thumb": {"$type": "blob", "ref": {"$link": CIDS[3]}, "mimeType": "image/jpeg", "size": 12_345}}});
        }
        2 => {
            r["embed"] = json!({"$type": "app.bsky.embed.record", "record": {
                "uri": at_uri(i + 7, "app.bsky.feed.post", i + 7), "cid": cid(i + 7)}});
        }
        _ => {}
    }
    if i.is_multiple_of(3) {
        r["reply"] = json!({
            "root": {"uri": at_uri(i + 2, "app.bsky.feed.post", i + 2), "cid": cid(i + 2)},
            "parent": {"uri": at_uri(i + 1, "app.bsky.feed.post", i + 1), "cid": cid(i + 1)}
        });
    }
    r
}

fn embed_view(i: u64) -> Option<J> {
    let img = |n: u64| {
        json!({
            "thumb": format!("https://cdn.bsky.app/img/feed_thumbnail/plain/{}/{}@jpeg", did(n), CIDS[3]),
            "fullsize": format!("https://cdn.bsky.app/img/feed_fullsize/plain/{}/{}@jpeg", did(n), CIDS[3]),
            "alt": "a bird",
            "aspectRatio": {"width": 1200, "height": 800}
        })
    };
    match i % 4 {
        0 => Some(json!({"$type": "app.bsky.embed.images#view", "images": [img(i)]})),
        1 => Some(
            json!({"$type": "app.bsky.embed.external#view", "external": {
            "uri": format!("https://example.com/article/{i}"), "title": "An article", "description": "Words.",
            "thumb": format!("https://cdn.bsky.app/img/feed_thumbnail/plain/{}/{}@jpeg", did(i), CIDS[3])}}),
        ),
        2 => Some(json!({"$type": "app.bsky.embed.record#view", "record": {
            "$type": "app.bsky.embed.record#viewRecord",
            "uri": at_uri(i + 7, "app.bsky.feed.post", i + 7),
            "cid": cid(i + 7),
            "author": profile_basic(i + 7),
            "value": post_record(i + 11),
            "labels": [],
            "likeCount": 3, "replyCount": 0, "repostCount": 1, "quoteCount": 0,
            "indexedAt": ts(i + 7),
            "embeds": [{"$type": "app.bsky.embed.images#view", "images": [img(i + 7)]}]
        }})),
        _ => None,
    }
}

fn post_view(i: u64, with_type: bool) -> J {
    let mut p = json!({
        "uri": at_uri(i, "app.bsky.feed.post", i),
        "cid": cid(i),
        "author": profile_basic(i),
        "record": post_record(i),
        "bookmarkCount": i % 3, "replyCount": i % 5, "repostCount": i % 7,
        "likeCount": i * 3 % 101, "quoteCount": i % 2,
        "indexedAt": ts(i),
        "viewer": {"bookmarked": false, "threadMuted": false, "embeddingDisabled": false,
                   "like": at_uri(1, "app.bsky.feed.like", i)},
        "labels": if i.is_multiple_of(6) {
            json!([{"src": did(i), "uri": at_uri(i, "app.bsky.feed.post", i), "cid": cid(i),
                    "val": "porn", "cts": ts(i), "ver": 1}])
        } else { json!([]) },
    });
    if let Some(embed) = embed_view(i) {
        p["embed"] = embed;
    }
    if with_type {
        p["$type"] = json!("app.bsky.feed.defs#postView");
    }
    p
}

fn feed_item(i: u64) -> J {
    let mut item = json!({"post": post_view(i, false), "feedContext": format!("ctx-{i}")});
    if i.is_multiple_of(3) {
        item["reply"] = json!({
            "root": post_view(i + 2, true),
            "parent": post_view(i + 1, true),
            "grandparentAuthor": profile_basic(i + 9),
        });
    }
    if i % 5 == 1 {
        item["reason"] = json!({"$type": "app.bsky.feed.defs#reasonRepost", "by": profile_basic(i + 4),
            "uri": at_uri(i + 4, "app.bsky.feed.repost", i), "cid": cid(i), "indexedAt": ts(i + 1)});
    }
    item
}

/// A 50-post `getTimeline` output as a structured value.
pub(crate) fn timeline_value(seed: u64) -> J {
    let feed: Vec<J> = (0..50).map(|n| feed_item(seed * 1000 + n)).collect();
    json!({"cursor": "2026-11-30T00:00:00.000Z::bafyreie5737gdx", "feed": feed})
}

/// A `getProfile` (`profileViewDetailed`) output as a structured value.
pub(crate) fn profile_value(i: u64) -> J {
    let mut p = profile_basic(i);
    p["description"] = json!("Building Bluesky clients. Opinions are my own. https://example.com");
    p["banner"] = json!(format!(
        "https://cdn.bsky.app/img/banner/plain/{}/{}@jpeg",
        did(i),
        CIDS[3]
    ));
    p["followersCount"] = json!(12_345);
    p["followsCount"] = json!(678);
    p["postsCount"] = json!(9_012);
    p["indexedAt"] = json!(ts(i));
    p["pinnedPost"] = json!({"uri": at_uri(i, "app.bsky.feed.post", i), "cid": cid(i)});
    p["joinedViaStarterPack"] = json!({"$type": "app.bsky.graph.defs#starterPackViewBasic",
        "uri": at_uri(i, "app.bsky.graph.starterpack", i), "cid": cid(i), "record": {"$type": "app.bsky.graph.starterpack", "name": "Pack", "createdAt": ts(i), "list": at_uri(i, "app.bsky.graph.list", i)},
        "creator": profile_basic(i + 1), "listItemCount": 12, "joinedWeekCount": 1, "joinedAllTimeCount": 40, "indexedAt": ts(i)});
    p
}

/// Serializes `value` with sorted keys and `"$type"` placed per `order`.
pub(crate) fn emit(value: &J, order: TypeOrder) -> String {
    let mut out = String::with_capacity(64 * 1024);
    emit_into(value, order, &mut out);
    out
}

fn emit_into(value: &J, order: TypeOrder, out: &mut String) {
    match value {
        J::Object(map) => {
            let mut keys: Vec<&String> = map.keys().filter(|k| *k != "$type").collect();
            keys.sort();
            if map.contains_key("$type") {
                let at = match order {
                    TypeOrder::First => 0,
                    TypeOrder::Second => keys.len().min(1),
                    TypeOrder::Middle => keys.len() / 2,
                    TypeOrder::Last => keys.len(),
                };
                let type_key = map.keys().find(|k| *k == "$type").unwrap();
                keys.insert(at, type_key);
            }
            out.push('{');
            for (n, key) in keys.iter().enumerate() {
                if n > 0 {
                    out.push(',');
                }
                out.push_str(&serde_json::to_string(key).unwrap());
                out.push(':');
                emit_into(&map[key.as_str()], order, out);
            }
            out.push('}');
        }
        J::Array(items) => {
            out.push('[');
            for (n, item) in items.iter().enumerate() {
                if n > 0 {
                    out.push(',');
                }
                emit_into(item, order, out);
            }
            out.push(']');
        }
        other => out.push_str(&serde_json::to_string(other).unwrap()),
    }
}
