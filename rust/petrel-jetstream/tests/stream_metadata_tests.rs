//! Wire fields that the domain events do not carry: the legacy `cursor` and v2 `witnessedAt`.

use petrel_jetstream::{JetstreamEvent, JetstreamFrameMetadata, JetstreamWire, JetstreamWireFrame};

const LEGACY_WITH_CURSOR: &str = r#"{"did":"did:plc:a","time_us":1796918438985603,"cursor":28462861146,"kind":"identity","identity":{"did":"did:plc:a","seq":36355460894,"time":"2026-12-10T16:00:38.655Z"}}"#;
const LEGACY_COMMIT_WITH_CURSOR: &str = r#"{"did":"did:plc:a","time_us":1796918438985604,"kind":"commit","commit":{"rev":"3k7a","operation":"create","collection":"app.bsky.feed.post","rkey":"1","cid":"bafy","record":{"text":"hi"}},"cursor":28462861147}"#;
const LEGACY_WITHOUT_CURSOR: &str = r#"{"did":"did:plc:a","time_us":1700000000000000,"kind":"account","account":{"active":true,"did":"did:plc:a","seq":5,"time":"2026-01-01T00:00:00Z"}}"#;
const V2_WITH_WITNESSED_AT: &str = r#"{"$type":"message","payload":{"$type":"network.bsky.jetstream.subscribeEvents#identity","did":"did:plc:a","identity":{"did":"did:plc:a","seq":36356030539,"time":"2026-12-10T16:02:50.122Z"},"seq":29455193872,"time":"2026-12-10T16:02:50.421020Z","witnessedAt":"2026-12-10T16:02:50.421021Z"}}"#;
const V2_COMMIT_WITNESSED_DIFFERS: &str = r#"{"$type":"message","payload":{"$type":"network.bsky.jetstream.subscribeEvents#commit","seq":7,"did":"did:plc:a","time":"2024-01-01T00:00:00Z","witnessedAt":"2026-12-10T16:02:50.000001Z","rev":"3k7","operation":"create","collection":"app.bsky.feed.post","rkey":"3k7","cid":"bafy","record":{"text":"x"}}}"#;
const V2_BAD_WITNESSED_AT: &str = r#"{"$type":"message","payload":{"$type":"network.bsky.jetstream.subscribeEvents#identity","did":"did:plc:a","identity":{"did":"did:plc:a","seq":1,"time":"2026-12-10T16:02:50.122Z"},"seq":3,"time":"2026-12-10T16:02:50.421020Z","witnessedAt":"yesterday"}}"#;

fn legacy(frame: &str) -> (JetstreamWireFrame, JetstreamFrameMetadata) {
    JetstreamWire::decode_legacy_frame_with_metadata(frame.as_bytes()).unwrap()
}

fn v2(frame: &str) -> (JetstreamWireFrame, JetstreamFrameMetadata) {
    JetstreamWire::decode_frame_with_metadata(frame.as_bytes()).unwrap()
}

#[test]
fn legacy_frame_metadata_carries_the_captured_cursor() {
    let (frame, meta) = legacy(LEGACY_WITH_CURSOR);
    assert_eq!(meta.cursor, Some(28_462_861_146));
    assert_eq!(meta.witnessed_at_us, None);
    // The event itself is unchanged: seq stays time_us on the legacy dialect.
    assert_eq!(
        frame,
        JetstreamWire::decode_legacy_frame(LEGACY_WITH_CURSOR.as_bytes()).unwrap()
    );
    let JetstreamWireFrame::Message(JetstreamEvent::Identity(ev)) = frame else {
        panic!("expected identity")
    };
    assert_eq!(ev.seq, 1_796_918_438_985_603);

    let (frame, meta) = legacy(LEGACY_COMMIT_WITH_CURSOR);
    assert_eq!(meta.cursor, Some(28_462_861_147));
    assert!(matches!(
        frame,
        JetstreamWireFrame::Message(JetstreamEvent::Commit(_))
    ));
}

#[test]
fn legacy_frame_without_cursor_has_empty_metadata() {
    let (_, meta) = legacy(LEGACY_WITHOUT_CURSOR);
    assert_eq!(meta, JetstreamFrameMetadata::default());
}

#[test]
fn legacy_invalid_cursor_is_ignored_not_rejected() {
    for bad in ["1.5", "\"28462861146\"", "-3", "0", "true"] {
        let frame = LEGACY_WITHOUT_CURSOR.replacen('{', &format!("{{\"cursor\":{bad},"), 1);
        let (decoded, meta) = legacy(&frame);
        assert_eq!(meta.cursor, None, "cursor {bad}");
        assert!(
            matches!(
                decoded,
                JetstreamWireFrame::Message(JetstreamEvent::Account(_))
            ),
            "cursor {bad}"
        );
    }
}

#[test]
fn v2_frame_metadata_carries_witnessed_at() {
    let (frame, meta) = v2(V2_WITH_WITNESSED_AT);
    assert_eq!(meta.witnessed_at_us, Some(1_796_918_570_421_021));
    assert_eq!(meta.cursor, None);
    assert_eq!(
        frame,
        JetstreamWire::decode_frame(V2_WITH_WITNESSED_AT.as_bytes()).unwrap()
    );

    let (frame, meta) = v2(V2_COMMIT_WITNESSED_DIFFERS);
    let JetstreamWireFrame::Message(JetstreamEvent::Commit(c)) = frame else {
        panic!("expected commit")
    };
    assert_eq!(c.time_us, 1_704_067_200_000_000);
    assert_eq!(meta.witnessed_at_us, Some(1_796_918_570_000_001));
}

#[test]
fn v2_unparseable_witnessed_at_is_ignored_not_rejected() {
    let (frame, meta) = v2(V2_BAD_WITNESSED_AT);
    assert_eq!(meta.witnessed_at_us, None);
    assert!(matches!(
        frame,
        JetstreamWireFrame::Message(JetstreamEvent::Identity(_))
    ));
}
