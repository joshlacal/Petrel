use petrel_oauth_scopes::{
    AtProtoScope, ExpansionRejectionReason as Reason, IncludeScope, LexiconPermissionSet,
    OAuthScopeAdmissionError, OAuthScopeAdmissionPolicy as Policy, OAuthUnknownScopePolicy,
    ScopeDenied, ScopeParseError, ScopeSet, SpaceManageOp, SpaceOperation, SpacePermission,
    SpaceTarget,
};

const FORUM: SpaceTarget<'static> =
    SpaceTarget::new("com.atmoboards.forum", "did:plc:abc", "default");
const WILDCARD: SpaceTarget<'static> = SpaceTarget::new("*", "*", "*");
const THREAD: &str = "com.atmoboards.thread";

fn forum_grant(params: &str) -> SpacePermission {
    SpacePermission::parse(&format!("space:com.atmoboards.forum?authority=*{params}")).unwrap()
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn parses_defaults_and_full_space_scopes() {
    // Applies defaults: authority=self, skey=*, read and writes, no collection, no manage
    let bare = SpacePermission::parse("space:com.atmoboards.forum").unwrap();
    assert_eq!(bare.space_type(), "com.atmoboards.forum");
    assert_eq!(bare.authority(), "self");
    assert_eq!(bare.skey(), "*");
    assert_eq!(bare.collections(), [] as [&str; 0]);
    assert!(!bare.has_collections());
    assert!(bare.is_self_authority());
    assert_eq!(bare.actions(), ["read", "create", "update", "delete"]);
    assert_eq!(bare.manage(), [] as [&str; 0]);
    assert!(!bare.parameters().was_stated("authority"));
    assert!(!bare.parameters().was_stated("skey"));
    assert!(!bare.parameters().was_stated("action"));
    assert!(!bare.parameters().was_stated("collection"));
    assert!(!bare.parameters().was_stated("manage"));

    // Parses a fully-specified scope
    let full = SpacePermission::parse(
        "space:com.atmoboards.forum?authority=did:plc:abc&skey=default&collection=com.atmoboards.thread&action=create&action=update&manage=update&manage=delete",
    )
    .unwrap();
    assert_eq!(full.space_type(), "com.atmoboards.forum");
    assert_eq!(full.authority(), "did:plc:abc");
    assert_eq!(full.skey(), "default");
    assert_eq!(full.collections(), [THREAD]);
    assert!(full.has_collections());
    assert!(!full.is_self_authority());
    assert_eq!(full.actions(), ["create", "update"]);
    assert_eq!(full.manage(), ["update", "delete"]);
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn rejects_invalid_space_scopes_from_ts_and_go_vectors() {
    // Ported from TS space-permission.test.ts + Go indigo permission_scopes_invalid.txt
    // + abandoned `spaceDid` parameter (proposals#145 / atproto#5953 closed unmerged).
    for invalid in [
        "repo:com.atmoboards.forum",
        "space",
        "space:",
        "space:invalid",
        "space:123",
        "space?type=com.atmoboards.forum",
        "space?spaceType=123",
        "space?spaceType=com.example.bookmarks&spaceType=com.example.prefs",
        "space:com.example.bookmarks?spaceType=com.example.bookmarks",
        "space:*?authority=not-a-did",
        "space:com.example.forum?authority=123",
        "space:com.example.forum?authority=did:web:example.com&authority=did:web:example.org",
        "space:com.atmoboards.forum?spaceDid=did:plc:abc",
        "space:com.atmoboards.forum?spaceDid=*",
        "space:com.atmoboards.forum?action=bogus",
        "space:com.example.forum?action=123",
        "space:com.atmoboards.forum?manage=bogus",
        "space:com.example.forum?manage=123",
        "space:com.atmoboards.forum?manage=read",
        "space:com.atmoboards.forum?collection=not_an_nsid",
        "space:com.example.forum?collection=123",
        "space:com.atmoboards.forum?skey=",
        "space:com.atmoboards.forum?skey=.",
        "space:com.atmoboards.forum?skey=..",
        "space:com.atmoboards.forum?skey=a%2Fb",
        "space:com.example.forum?skey=/",
        "space:com.example.forum?skey=1&skey=2",
    ] {
        assert!(
            SpacePermission::parse(invalid).is_err(),
            "expected SpacePermission::parse({invalid:?}) to fail"
        );
        if invalid.starts_with("space") {
            assert!(
                AtProtoScope::parse(invalid).is_err(),
                "expected AtProtoScope::parse({invalid:?}) to fail"
            );
        }
    }

    // Confirm `spaceDid` specifically fails as UnknownParameter.
    assert_eq!(
        SpacePermission::parse("space:com.atmoboards.forum?spaceDid=did:plc:abc"),
        Err(ScopeParseError::UnknownParameter {
            prefix: "space",
            key: "spaceDid".to_owned(),
        })
    );
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn accepts_all_go_indigo_valid_space_vectors() {
    // Ported from indigo-main/atproto/auth/testdata/permission_scopes_valid.txt
    for valid in [
        "space:com.example.bookmarks",
        "space:com.atmoboards.forum?authority=*",
        "space:com.atmoboards.forum?authority=*&action=read",
        "space:com.atmoboards.forum?authority=*&action=read_self",
        "space:com.atmoboards.forum?authority=*&collection=*",
        "space:com.atmoboards.forum?authority=did:plc:abc123&skey=default&collection=com.atmoboards.thread&action=create&action=update",
        "space:com.atmoboards.forum?authority=*&action=read_self&manage=update&manage=delete",
        "space:com.atmoboards.forum?authority=*&manage=update&manage=delete",
        "space:*?authority=did:plc:abc123",
        "space?spaceType=com.example.bookmarks",
        "space:*",
        "space:com.example.bookmarks?authority=self",
        "space:com.example.bookmarks?skey=*",
        "space:com.example.bookmarks?collection=*",
        "space:com.example.forum?action=read_self&authority=%2A",
    ] {
        let parsed = SpacePermission::parse(valid)
            .unwrap_or_else(|e| panic!("expected {valid:?} to parse: {e}"));
        let scope = AtProtoScope::parse(valid)
            .unwrap_or_else(|e| panic!("expected AtProtoScope::parse({valid:?}) to pass: {e}"));
        assert_eq!(scope, AtProtoScope::Space(parsed));
    }

    // Also verify real Catbird Labyrinth space scopes parse strictly.
    let labyrinth = ScopeSet::parse_strict(
        "atproto \
         space:blue.catbird.labyrinth.conversation?action=create&action=delete&action=read&action=update&authority=*&collection=blue.catbird.labyrinth.attachmentManifest&collection=blue.catbird.labyrinth.authorRedaction&collection=blue.catbird.labyrinth.batch&collection=blue.catbird.labyrinth.mek \
         space:blue.catbird.labyrinth.mailbox?action=create&action=delete&action=read&action=update&collection=blue.catbird.labyrinth.attachmentManifest&collection=blue.catbird.labyrinth.circleOwnerState&collection=blue.catbird.labyrinth.device&collection=blue.catbird.labyrinth.epoch&collection=blue.catbird.labyrinth.epochMember&collection=blue.catbird.labyrinth.otcSession&collection=blue.catbird.labyrinth.ownerBatch&collection=blue.catbird.labyrinth.readState&collection=blue.catbird.labyrinth.virtualDevice&manage=create&manage=delete",
    )
    .unwrap();
    assert_eq!(labyrinth.space_permissions().count(), 2);
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn canonical_formatting_consistency_matches_ts() {
    // Ported verbatim from TS space-permission.test.ts consistency suite
    for (input, expected) in [
        ("space:com.atmoboards.forum", "space:com.atmoboards.forum"),
        (
            "space?spaceType=com.atmoboards.forum",
            "space:com.atmoboards.forum",
        ),
        (
            "space:com.atmoboards.forum?authority=self&skey=*",
            "space:com.atmoboards.forum",
        ),
        (
            "space:com.atmoboards.forum?action=delete&action=update&action=create&action=read",
            "space:com.atmoboards.forum",
        ),
        (
            "space:com.atmoboards.forum?action=delete&action=read_self",
            "space:com.atmoboards.forum?action=read_self&action=delete",
        ),
        (
            "space:com.atmoboards.forum?manage=delete&manage=update",
            "space:com.atmoboards.forum?manage=update&manage=delete",
        ),
        (
            "space:com.atmoboards.forum?collection=com.atmoboards.thread&collection=com.atmoboards.reply&collection=com.atmoboards.thread",
            "space:com.atmoboards.forum?collection=com.atmoboards.reply&collection=com.atmoboards.thread",
        ),
        (
            "space:com.atmoboards.forum?collection=com.atmoboards.thread&collection=*",
            "space:com.atmoboards.forum?collection=*",
        ),
        ("space:*?authority=*", "space:*?authority=*"),
        (
            "space?action=create&collection=com.atmoboards.thread&skey=default&authority=did:plc:abc&spaceType=com.atmoboards.forum",
            "space:com.atmoboards.forum?authority=did:plc:abc&skey=default&collection=com.atmoboards.thread&action=create",
        ),
        (
            "space:com.atmoboards.forum?action=read&manage=update",
            "space:com.atmoboards.forum?action=read&manage=update",
        ),
        (
            "space:com.example.forum?action=read_self&authority=%2A",
            "space:com.example.forum?authority=*&action=read_self",
        ),
    ] {
        let parsed = SpacePermission::parse(input).unwrap();
        assert_eq!(
            parsed.canonical_scope_string().unwrap(),
            expected,
            "{input}"
        );
        assert_eq!(parsed.wire_scope_string().unwrap(), expected, "{input}");
    }

    // Builder formatting
    let built = SpacePermission::new(
        "com.atmoboards.forum",
        Some("did:plc:abc"),
        Some("default"),
        &[THREAD],
        &["create"],
        &[],
    )
    .unwrap();
    assert_eq!(
        built.canonical_scope_string().unwrap(),
        "space:com.atmoboards.forum?authority=did:plc:abc&skey=default&collection=com.atmoboards.thread&action=create"
    );
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[allow(
    clippy::too_many_lines,
    reason = "Ports the full upstream space-permission matching matrix"
)]
fn matches_and_scope_needed_match_ts() {
    // scopeNeededFor vectors
    assert_eq!(
        SpacePermission::scope_needed(FORUM, SpaceOperation::Read).unwrap(),
        "space:com.atmoboards.forum?authority=did:plc:abc&skey=default&action=read"
    );
    assert_eq!(
        SpacePermission::scope_needed(FORUM, SpaceOperation::Create { collection: THREAD })
            .unwrap(),
        "space:com.atmoboards.forum?authority=did:plc:abc&skey=default&collection=com.atmoboards.thread&action=create"
    );
    assert_eq!(
        SpacePermission::scope_needed(FORUM, SpaceOperation::Manage(SpaceManageOp::Update))
            .unwrap(),
        "space:com.atmoboards.forum?authority=did:plc:abc&skey=default&action=read_self&manage=update"
    );
    assert_eq!(
        SpacePermission::scope_needed(WILDCARD, SpaceOperation::ReadSelf).unwrap(),
        "space:*?authority=*&action=read_self"
    );

    for op in [
        SpaceOperation::Read,
        SpaceOperation::ReadSelf,
        SpaceOperation::Create { collection: THREAD },
        SpaceOperation::Delete { collection: "*" },
        SpaceOperation::Manage(SpaceManageOp::Delete),
    ] {
        let suggested = SpacePermission::granting_scope(FORUM, op).unwrap();
        assert!(
            SpacePermission::parse(&suggested)
                .unwrap()
                .matches(FORUM, op)
        );
    }

    // Read & write matching rules
    assert!(forum_grant("").matches(FORUM, SpaceOperation::Read));
    assert!(!forum_grant("&action=create").matches(FORUM, SpaceOperation::Read));
    assert!(
        !forum_grant("&action=read&collection=*")
            .matches(FORUM, SpaceOperation::Create { collection: THREAD })
    );
    assert!(!forum_grant("").matches(FORUM, SpaceOperation::Create { collection: THREAD }));
    assert!(
        forum_grant("&collection=*").matches(FORUM, SpaceOperation::Create { collection: THREAD })
    );

    let delete_all = SpaceOperation::Delete { collection: "*" };
    assert!(forum_grant("&collection=*").matches(FORUM, delete_all));
    assert!(!forum_grant(&format!("&collection={THREAD}")).matches(FORUM, delete_all));

    let single_coll = forum_grant(&format!("&collection={THREAD}"));
    assert!(single_coll.matches(FORUM, SpaceOperation::Create { collection: THREAD }));
    assert!(!single_coll.matches(
        FORUM,
        SpaceOperation::Create {
            collection: "com.atmoboards.reply",
        }
    ));

    // Manage verbs
    let mgmt = forum_grant("&manage=update");
    assert!(mgmt.matches(FORUM, SpaceOperation::Manage(SpaceManageOp::Update)));
    assert!(!mgmt.matches(FORUM, SpaceOperation::Manage(SpaceManageOp::Delete)));
    assert!(!forum_grant("").matches(FORUM, SpaceOperation::Manage(SpaceManageOp::Update)));

    // read implies read_self; read_self does not imply read; read_self ignores collection
    assert!(forum_grant("&action=read").matches(FORUM, SpaceOperation::ReadSelf));
    let read_self = forum_grant("&action=read_self");
    assert!(read_self.matches(FORUM, SpaceOperation::ReadSelf));
    assert!(!read_self.matches(FORUM, SpaceOperation::Read));
    assert!(
        forum_grant(&format!("&action=read_self&collection={THREAD}"))
            .matches(FORUM, SpaceOperation::ReadSelf)
    );

    // spaceType, authority, skey matching
    let any_space = SpacePermission::parse("space:*?authority=*").unwrap();
    assert!(any_space.matches(
        SpaceTarget::new("com.example.group", "did:plc:abc", "default"),
        SpaceOperation::Read
    ));
    assert!(!forum_grant("").matches(
        SpaceTarget::new("com.example.group", "did:plc:abc", "default"),
        SpaceOperation::Read
    ));

    let pinned =
        SpacePermission::parse("space:com.atmoboards.forum?authority=did:plc:abc&skey=default")
            .unwrap();
    assert!(pinned.matches(FORUM, SpaceOperation::Read));
    assert!(!pinned.matches(
        SpaceTarget::new("com.atmoboards.forum", "did:plc:other", "default"),
        SpaceOperation::Read
    ));
    assert!(!pinned.matches(
        SpaceTarget::new("com.atmoboards.forum", "did:plc:abc", "other"),
        SpaceOperation::Read
    ));

    // Wildcard target requires wildcard grant
    assert!(!forum_grant("").matches(WILDCARD, SpaceOperation::ReadSelf));
    assert!(any_space.matches(WILDCARD, SpaceOperation::ReadSelf));

    // Unresolved `self` authority does not match concrete DID targets
    assert!(
        !SpacePermission::parse("space:com.atmoboards.forum")
            .unwrap()
            .matches(FORUM, SpaceOperation::Read)
    );

    // Invalid targets/collections are rejected even under wildcard grants
    let all_wild = SpacePermission::parse("space:*?authority=*&collection=*").unwrap();
    assert!(!all_wild.matches(
        SpaceTarget::new("bad", "did:plc:abc", "default"),
        SpaceOperation::Read
    ));
    assert!(!all_wild.matches(
        SpaceTarget::new("com.atmoboards.forum", "not-a-did", "default"),
        SpaceOperation::Read
    ));
    assert!(!all_wild.matches(
        SpaceTarget::new("com.atmoboards.forum", "did:plc:abc", ".."),
        SpaceOperation::Read
    ));
    assert!(!all_wild.matches(
        FORUM,
        SpaceOperation::Create {
            collection: "not_an_nsid",
        }
    ));
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn with_resolved_authority_and_with_default_collections() {
    let resolved = SpacePermission::parse("space:com.atmoboards.forum?action=read")
        .unwrap()
        .with_resolved_authority("did:plc:abc")
        .unwrap();
    assert_eq!(
        resolved.canonical_scope_string().unwrap(),
        "space:com.atmoboards.forum?authority=did:plc:abc&action=read"
    );
    assert!(resolved.matches(FORUM, SpaceOperation::Read));

    let unchanged_auth = forum_grant("");
    assert_eq!(
        unchanged_auth
            .with_resolved_authority("did:plc:abc")
            .unwrap(),
        unchanged_auth
    );
    assert_eq!(
        unchanged_auth.with_resolved_authority("not-a-did"),
        Err(ScopeParseError::InvalidParameter { key: "authority" })
    );

    let materialized = forum_grant("")
        .with_default_collections(&[THREAD, "com.atmoboards.reply"])
        .unwrap();
    assert_eq!(
        materialized.canonical_scope_string().unwrap(),
        "space:com.atmoboards.forum?authority=*&collection=com.atmoboards.reply&collection=com.atmoboards.thread"
    );
    assert!(materialized.matches(FORUM, SpaceOperation::Create { collection: THREAD }));

    let explicit = forum_grant(&format!("&collection={THREAD}"));
    assert_eq!(
        explicit
            .with_default_collections(&["com.atmoboards.reply"])
            .unwrap(),
        explicit
    );

    let bare = forum_grant("");
    assert_eq!(bare.with_default_collections(&[]).unwrap(), bare);
    assert_eq!(
        bare.with_default_collections(&["invalid"]),
        Err(ScopeParseError::InvalidParameter { key: "collection" })
    );
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn scope_set_allows_require_transition_and_space_ref_parsing() {
    let space_uri = "at:space/did:plc:owner/com.atmoboards.forum/default";
    let target = SpaceTarget::parse_space_ref(space_uri).unwrap();
    assert_eq!(
        target,
        SpaceTarget::new("com.atmoboards.forum", "did:plc:owner", "default")
    );

    // Record URIs (6 segments) and malformed space refs must be rejected.
    assert!(
        SpaceTarget::parse_space_ref(
            "at:space/did:plc:owner/com.atmoboards.forum/default/did:plc:alice/com.atmoboards.thread/abc"
        )
        .is_none()
    );
    assert!(
        SpaceTarget::parse_space_ref("at://did:plc:owner/com.atmoboards.forum/default").is_none()
    );
    assert!(
        SpaceTarget::parse_space_ref("at:space/did:plc:owner/com.atmoboards.forum/default#frag")
            .is_none()
    );
    assert!(
        SpaceTarget::parse_space_ref("at:space/handle.example/com.atmoboards.forum/default")
            .is_none()
    );

    // transition:generic NEVER grants space access.
    let generic =
        ScopeSet::parse_strict("atproto transition:generic transition:chat.bsky transition:email")
            .unwrap();
    assert!(!generic.allows_space(target, SpaceOperation::Read));
    assert!(!generic.allows_space(target, SpaceOperation::ReadSelf));
    assert!(!generic.allows_space(target, SpaceOperation::Create { collection: THREAD }));
    assert!(!generic.allows_space(target, SpaceOperation::Manage(SpaceManageOp::Update)));
    assert_eq!(
        generic.require_space(target, SpaceOperation::Read),
        Err(ScopeDenied {
            needed: "space:com.atmoboards.forum?authority=did:plc:owner&skey=default&action=read"
                .to_owned(),
        })
    );
    assert_eq!(
        generic.require_space(WILDCARD, SpaceOperation::Read),
        Err(ScopeDenied {
            needed: "space:*?authority=*&action=read".to_owned(),
        })
    );

    // Multi-grant satisfaction
    let combined = ScopeSet::parse_strict(
        "atproto space:com.atmoboards.forum?authority=*&action=read space:com.atmoboards.forum?authority=did:plc:owner&collection=com.atmoboards.thread&action=create",
    )
    .unwrap();
    assert!(combined.require_space(target, SpaceOperation::Read).is_ok());
    assert!(
        combined
            .require_space(target, SpaceOperation::Create { collection: THREAD })
            .is_ok()
    );
    assert!(
        combined
            .require_space(target, SpaceOperation::Delete { collection: THREAD })
            .is_err()
    );
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[allow(
    clippy::too_many_lines,
    reason = "The case table carries the space coverage and admission vectors"
)]
fn scope_set_coverage_and_admission_for_spaces() {
    let cases = [
        (
            "space:com.atmoboards.forum",
            "space:com.atmoboards.forum",
            true,
        ),
        (
            "space:com.atmoboards.forum?authority=*",
            "space:com.atmoboards.forum",
            true,
        ),
        (
            "space:com.atmoboards.forum",
            "space:com.atmoboards.forum?authority=*",
            false,
        ),
        (
            "space:com.atmoboards.forum?action=read",
            "space:com.atmoboards.forum?action=read_self",
            true,
        ),
        (
            "space:com.atmoboards.forum?action=read_self",
            "space:com.atmoboards.forum?action=read",
            false,
        ),
        (
            "space:com.atmoboards.forum?action=read",
            "space:com.atmoboards.forum",
            false,
        ),
        (
            "space:com.atmoboards.forum?collection=*",
            "space:com.atmoboards.forum",
            true,
        ),
        (
            "space:com.atmoboards.forum?collection=com.atmoboards.thread",
            "space:com.atmoboards.forum",
            false,
        ),
        (
            "space:*?authority=*&collection=*",
            "space:com.atmoboards.forum",
            true,
        ),
        ("space:*?authority=*", "space:com.atmoboards.forum", false),
        (
            "space:*?authority=*",
            "space:com.atmoboards.forum?action=read",
            true,
        ),
        (
            "space:com.atmoboards.forum?authority=*&action=read&manage=update&manage=delete",
            "space:com.atmoboards.forum?authority=did:plc:abc&action=read_self&manage=update",
            true,
        ),
        (
            "space:com.atmoboards.forum?authority=*&action=read&manage=update",
            "space:com.atmoboards.forum?authority=did:plc:abc&action=read_self&manage=delete",
            false,
        ),
        (
            "transition:generic",
            "space:com.atmoboards.forum?action=read",
            false,
        ),
    ];
    for (have, need, expected) in cases {
        let granted = ScopeSet::parse_strict(have).unwrap();
        let needed = ScopeSet::parse_strict(need).unwrap();
        assert_eq!(granted.covers(&needed), expected, "{have:?} vs {need:?}");
        assert!(granted.covers(&granted), "{have:?}");
        assert!(needed.covers(&needed), "{need:?}");
    }

    // Admission semantic equivalence (`same_grant`)
    let a = ScopeSet::parse_strict("atproto space:com.atmoboards.forum").unwrap();
    let b = ScopeSet::parse_strict(
        "atproto space?spaceType=com.atmoboards.forum&authority=self&skey=*&action=delete&action=update&action=create&action=read&action=read_self",
    )
    .unwrap();
    assert!(Policy::is_declared(&a, &b));
    assert!(Policy::is_declared(&b, &a));
    assert!(Policy::admit(&b, &a, OAuthUnknownScopePolicy::Reject).is_ok());

    let read_only =
        ScopeSet::parse_strict("atproto space:com.atmoboards.forum?action=read").unwrap();
    let read_plus_self =
        ScopeSet::parse_strict("atproto space:com.atmoboards.forum?action=read&action=read_self")
            .unwrap();
    assert!(Policy::is_declared(&read_only, &read_plus_self));
    assert!(Policy::is_declared(&read_plus_self, &read_only));

    let bad_space_did =
        ScopeSet::parse("atproto space:com.atmoboards.forum?spaceDid=did:plc:abc").unwrap();
    assert!(matches!(
        Policy::admit(&bad_space_did, &a, OAuthUnknownScopePolicy::Reject),
        Err(OAuthScopeAdmissionError::UnparseableScope(
            ScopeParseError::UnknownParameter {
                prefix: "space",
                ..
            }
        ))
    ));
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[allow(
    clippy::too_many_lines,
    reason = "The case table carries the space permission-set expansion vectors"
)]
fn include_permission_set_expands_space_permissions() {
    type Case<'a> = (&'a str, &'a str, &'a str, &'a [&'a str], &'a [Reason]);
    let cases: &[Case<'_>] = &[
        (
            "space: type only with default actions",
            "include:com.example.calendar.auth",
            r#"[{"type":"permission","resource":"space","spaceType":"com.example.calendar.group","action":["read","create","update","delete"]}]"#,
            &["space:com.example.calendar.group"],
            &[],
        ),
        (
            "space: type, collection, and partial actions",
            "include:com.example.calendar.auth",
            r#"[{"type":"permission","resource":"space","spaceType":"com.example.calendar.group","collection":["com.example.calendar.event"],"action":["create","update"]}]"#,
            &[
                "space:com.example.calendar.group?collection=com.example.calendar.event&action=create&action=update",
            ],
            &[],
        ),
        (
            "space: authority wildcard, skey, and manage",
            "include:com.example.calendar.auth",
            r#"[{"type":"permission","resource":"space","spaceType":"com.example.calendar.group","authority":"*","skey":"default","action":["read_self"],"manage":["delete","update"]}]"#,
            &[
                "space:com.example.calendar.group?authority=*&skey=default&action=read_self&manage=update&manage=delete",
            ],
            &[],
        ),
        (
            "space: cross-namespace collection allowed",
            "include:com.example.calendar.auth",
            r#"[{"type":"permission","resource":"space","spaceType":"com.example.calendar.group","collection":["app.bsky.feed.post"]}]"#,
            &["space:com.example.calendar.group?collection=app.bsky.feed.post"],
            &[],
        ),
        (
            "space: wildcard collection allowed",
            "include:com.example.calendar.auth",
            r#"[{"type":"permission","resource":"space","spaceType":"com.example.calendar.group","collection":["*"]}]"#,
            &["space:com.example.calendar.group?collection=*"],
            &[],
        ),
        (
            "space: rejects spaceType outside include namespace",
            "include:com.example.calendar.auth",
            r#"[{"type":"permission","resource":"space","spaceType":"app.bsky.group"}]"#,
            &[],
            &[Reason::OutsideNamespaceAuthority],
        ),
        (
            "space: rejects wildcard spaceType",
            "include:com.example.calendar.auth",
            r#"[{"type":"permission","resource":"space","spaceType":"*"}]"#,
            &[],
            &[Reason::OutsideNamespaceAuthority],
        ),
        (
            "space: rejects missing spaceType",
            "include:com.example.calendar.auth",
            r#"[{"type":"permission","resource":"space","action":["read"]}]"#,
            &[],
            &[Reason::InvalidPermission],
        ),
        (
            "space: rejects array spaceType",
            "include:com.example.calendar.auth",
            r#"[{"type":"permission","resource":"space","spaceType":["com.example.calendar.group"]}]"#,
            &[],
            &[Reason::InvalidPermission],
        ),
        (
            "space: rejects string collection",
            "include:com.example.calendar.auth",
            r#"[{"type":"permission","resource":"space","spaceType":"com.example.calendar.group","collection":"com.example.calendar.event"}]"#,
            &[],
            &[Reason::InvalidPermission],
        ),
        (
            "space: rejects abandoned spaceDid field",
            "include:com.example.calendar.auth",
            r#"[{"type":"permission","resource":"space","spaceType":"com.example.calendar.group","spaceDid":"*"}]"#,
            &[],
            &[Reason::InvalidPermission],
        ),
        (
            "space: rejects empty collection array",
            "include:com.example.calendar.auth",
            r#"[{"type":"permission","resource":"space","spaceType":"com.example.calendar.group","collection":[]}]"#,
            &[],
            &[Reason::InvalidPermission],
        ),
    ];

    for &(name, scope, entries, expected, reasons) in cases {
        let include = IncludeScope::parse(scope).unwrap();
        let definition = format!(r#"{{"type":"permission-set", "permissions":{entries}}}"#);
        let set: LexiconPermissionSet = serde_json::from_str(&definition).unwrap();
        let expansion = include.expansion(&set);
        assert_eq!(
            include.expand_to_scope_strings(&set).unwrap(),
            expected,
            "{name}"
        );
        let observed: Vec<_> = expansion.rejections.iter().map(|r| r.reason).collect();
        assert_eq!(observed, reasons, "{name}");
    }
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn group_host_split_scope_coverage_and_empty_write_collection_fail_closed() {
    let group_did = "did:plc:group1234567890abcdefg";

    // Combined scope requesting both record collections and space management
    // (mirrors Tidder's authority scope and org.atgrp.authManageAdmin entries).
    let combined = SpacePermission::parse(
        "space:online.tidder.communitySpace?authority=self&collection=online.tidder.community&collection=online.tidder.post&manage=create&manage=update",
    )
    .unwrap();
    assert!(combined.has_collections());
    assert!(combined.has_manage());

    // `split_management` / `separate_management` splits into 2 concrete scopes:
    // record writes (no `manage`) and management (`action=read` + `manage`, no `collection`).
    let [records, manages] = combined.split_management().unwrap();
    assert!(records.has_collections());
    assert!(!records.has_manage());
    assert!(!manages.has_collections());
    assert!(manages.has_manage());
    assert_eq!(manages.actions(), ["read"]);
    assert_eq!(manages.manage(), ["create", "update"]);

    // Non-combined scopes return `None` from `split_management` and a 1-element vec.
    assert!(records.split_management().is_none());
    assert!(manages.split_management().is_none());
    assert_eq!(records.separate_management().len(), 1);

    // When `action` lacks `read`, management split narrows to `read_self` (never escalating).
    let write_and_manage = SpacePermission::parse(
        "space:com.example.board?collection=com.example.post&action=create&manage=update",
    )
    .unwrap();
    let [w_rec, w_mgmt] = write_and_manage.split_management().unwrap();
    assert_eq!(w_rec.actions(), ["create"]);
    assert_eq!(w_mgmt.actions(), ["read_self"]);
    assert_eq!(w_mgmt.manage(), ["update"]);

    // Simulate `group-host` `separate_management` + `concrete()` output (authority=self -> group DID).
    let requested = ScopeSet::parse_strict(
        "atproto \
         repo:online.tidder.community \
         space:online.tidder.communitySpace?authority=self&collection=online.tidder.community&collection=online.tidder.post&manage=create&manage=update",
    )
    .unwrap();
    let split_granted = ScopeSet::parse_strict(&format!(
        "atproto \
         repo:online.tidder.community \
         space:online.tidder.communitySpace?authority={group_did}&collection=online.tidder.community&collection=online.tidder.post \
         space:online.tidder.communitySpace?authority={group_did}&action=read&manage=create&manage=update"
    ))
    .unwrap();

    // Direct `covers` without resolving `authority=self` does NOT match concrete group DID.
    assert!(!split_granted.covers(&requested));
    // `covers_for_subject` resolves `authority=self` -> `group_did` and matches split scopes!
    assert!(split_granted.covers_for_subject(&requested, group_did));
    assert!(split_granted.covers_space_for_subject(&combined, group_did));

    // Helper `with_separate_space_management` + `with_resolved_authority` produces equivalent coverage.
    let normalized = requested
        .with_separate_space_management()
        .unwrap()
        .with_resolved_authority(group_did)
        .unwrap();
    assert!(normalized.covers_for_subject(&requested, group_did));
    assert!(split_granted.covers_for_subject(&normalized, group_did));

    // Missing `manage=update` fails coverage.
    let missing_manage = ScopeSet::parse_strict(&format!(
        "atproto \
         repo:online.tidder.community \
         space:online.tidder.communitySpace?authority={group_did}&collection=online.tidder.community&collection=online.tidder.post \
         space:online.tidder.communitySpace?authority={group_did}&action=read&manage=create"
    ))
    .unwrap();
    assert!(!missing_manage.covers_for_subject(&requested, group_did));

    // Wrong authority DID or invalid subject DID fails closed.
    assert!(!split_granted.covers_for_subject(&requested, "did:plc:othergroup1234567890"));
    assert!(!split_granted.covers_for_subject(&requested, "not-a-did"));

    // Fail closed on empty write `collection`: a required write scope without `collection=`
    // MUST NOT be satisfied by a single-collection grant or a management-only grant
    // (even when `manage=` omitted `action=` so default actions included `create`).
    let needed_empty_write =
        ScopeSet::parse_strict("space:online.tidder.communitySpace?authority=self&action=create")
            .unwrap();
    let single_coll_grant = ScopeSet::parse_strict(&format!(
        "space:online.tidder.communitySpace?authority={group_did}&collection=online.tidder.post&action=create"
    ))
    .unwrap();
    let manage_only_default_actions = ScopeSet::parse_strict(&format!(
        "space:online.tidder.communitySpace?authority={group_did}&manage=update"
    ))
    .unwrap();
    let bare_grant = ScopeSet::parse_strict(&format!(
        "space:online.tidder.communitySpace?authority={group_did}"
    ))
    .unwrap();
    let wildcard_coll_grant = ScopeSet::parse_strict(&format!(
        "space:online.tidder.communitySpace?authority={group_did}&collection=*&action=create"
    ))
    .unwrap();

    assert!(!single_coll_grant.covers_for_subject(&needed_empty_write, group_did));
    assert!(!manage_only_default_actions.covers_for_subject(&needed_empty_write, group_did));
    assert!(!manage_only_default_actions.covers(&needed_empty_write));
    assert!(!bare_grant.covers_for_subject(&needed_empty_write, group_did));
    assert!(wildcard_coll_grant.covers_for_subject(&needed_empty_write, group_did));
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn org_atgrp_permission_sets_expand_and_match_concrete_group_host_grants() {
    let group_did = "did:plc:atgrptestgroup12345678";
    let include = IncludeScope::parse("include:org.atgrp.authManageAdmin").unwrap();
    let admin_set: LexiconPermissionSet = serde_json::from_str(
        r#"{
            "type": "permission-set",
            "title": "Group administration",
            "permissions": [
                {
                    "type": "permission",
                    "resource": "space",
                    "spaceType": "org.atgrp.meta",
                    "authority": "self",
                    "skey": "self",
                    "collection": ["org.atgrp.about", "org.atgrp.config", "com.atproto.label.record"],
                    "action": ["read", "create", "update", "delete"],
                    "manage": ["update"]
                },
                {
                    "type": "permission",
                    "resource": "space",
                    "spaceType": "org.atgrp.members",
                    "authority": "self",
                    "skey": "self",
                    "collection": ["org.atgrp.rule", "org.atgrp.labeler", "org.atgrp.role", "org.atgrp.membership", "com.atproto.label.record"],
                    "action": ["read", "create", "update", "delete"],
                    "manage": ["update"]
                },
                {
                    "type": "permission",
                    "resource": "space",
                    "spaceType": "org.atgrp.inbox",
                    "authority": "*",
                    "skey": "self",
                    "collection": ["org.atgrp.invite"],
                    "action": ["read_self", "create", "update", "delete"]
                },
                {
                    "type": "permission",
                    "resource": "rpc",
                    "aud": "*",
                    "lxm": [
                        "org.atgrp.listJoinRequests",
                        "org.atgrp.denyJoinRequest",
                        "org.atgrp.internal.listInvites",
                        "org.atgrp.mod.querySubjects",
                        "org.atgrp.mod.querySubjectHistory",
                        "org.atgrp.internal.getModSubjectBlob",
                        "org.atgrp.mod.updateSubject"
                    ]
                }
            ]
        }"#,
    )
    .unwrap();

    let expansion = include.expansion(&admin_set);
    assert!(
        expansion.rejections.is_empty(),
        "unexpected rejections: {:?}",
        expansion.rejections
    );
    let expanded_strings = include.expand_to_scope_strings(&admin_set).unwrap();
    let expanded_set = ScopeSet::parse_strict(&expanded_strings.join(" ")).unwrap();

    // Concrete split scopes returned by `group-host` when granting `include:org.atgrp.authManageAdmin`.
    let group_host_concrete = ScopeSet::parse_strict(&format!(
        "atproto \
         space:org.atgrp.meta?authority={group_did}&skey=self&collection=org.atgrp.about&collection=org.atgrp.config&collection=com.atproto.label.record \
         space:org.atgrp.meta?authority={group_did}&skey=self&action=read&manage=update \
         space:org.atgrp.members?authority={group_did}&skey=self&collection=org.atgrp.rule&collection=org.atgrp.labeler&collection=org.atgrp.role&collection=org.atgrp.membership&collection=com.atproto.label.record \
         space:org.atgrp.members?authority={group_did}&skey=self&action=read&manage=update \
         space:org.atgrp.inbox?authority=*&skey=self&collection=org.atgrp.invite&action=read_self&action=create&action=update&action=delete \
         rpc:org.atgrp.listJoinRequests?aud=* \
         rpc:org.atgrp.denyJoinRequest?aud=* \
         rpc:org.atgrp.internal.listInvites?aud=* \
         rpc:org.atgrp.mod.querySubjects?aud=* \
         rpc:org.atgrp.mod.querySubjectHistory?aud=* \
         rpc:org.atgrp.internal.getModSubjectBlob?aud=* \
         rpc:org.atgrp.mod.updateSubject?aud=*"
    ))
    .unwrap();

    assert!(group_host_concrete.covers_for_subject(&expanded_set, group_did));
}
