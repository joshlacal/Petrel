use petrel_oauth_scopes::{
    AtProtoScope, IncludeScope, LexiconPermissionSet, ScopeDenied, ScopeParseError, ScopeSet,
    encode_form_component, encode_uri_component, is_accept, is_atproto_did_ref_absolute, is_mime,
    is_nsid, is_parent_authority_of,
};
use serde_json::Value;

const CORPUS: &str =
    include_str!("../../../Tests/PetrelOAuthScopesTests/Fixtures/upstream-oauth-scopes.json");

fn corpus() -> Value {
    let fixture: Value = serde_json::from_str(CORPUS).unwrap();
    assert_eq!(
        fixture["referenceCommit"],
        "0e1042e65d5df27030849167773728b84d469182"
    );
    assert_eq!(
        fixture["referenceRepository"],
        "https://github.com/bluesky-social/atproto"
    );
    assert_eq!(fixture["source"], "packages/oauth/oauth-scopes");
    assert!(
        fixture["$comment"]
            .as_str()
            .unwrap()
            .contains("regenerate.sh")
    );
    assert_eq!(fixture.as_object().unwrap().len(), 14);
    fixture
}

fn rows<'a>(fixture: &'a Value, key: &str, expected: usize) -> &'a [Value] {
    let entries = fixture[key].as_array().unwrap();
    assert_eq!(entries.len(), expected, "{key}");
    entries
}

fn string<'a>(value: &'a Value, key: &str) -> &'a str {
    value[key].as_str().unwrap()
}

fn canonical(input: &str) -> Option<String> {
    AtProtoScope::parse(input)
        .ok()?
        .canonical_scope_string()
        .ok()
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn scope_values() {
    let fixture = corpus();
    for row in rows(&fixture, "values", 184) {
        let input = string(row, "input");
        let expected = row["canonical"].as_str();
        if matches!(input, "blob:im*ge/*" | "blob:*a/*") {
            assert!(expected.is_some());
            assert_eq!(canonical(input), None);
            continue;
        }
        // SP-NEW-04: `space:` scopes were added after the pre-Spaces fixture commit 0e1042e65.
        if matches!(
            input,
            "space:com.example.group" | "space:com.example.group?action=read"
        ) {
            assert_eq!(expected, None);
            assert_eq!(canonical(input).as_deref(), Some(input));
            continue;
        }
        if row["threw"].is_string() {
            assert!(
                matches!(
                    AtProtoScope::parse(input),
                    Err(ScopeParseError::MalformedPercentEncoding)
                ),
                "{input:?}"
            );
            assert!(row["isAtprotoOauthScope"].is_null(), "{input:?}");
        } else {
            assert_eq!(
                AtProtoScope::parse(input).is_ok(),
                row["isAtprotoOauthScope"].as_bool().unwrap(),
                "{input:?}"
            );
        }
        // OA-04: canonical_scope_string no longer unescapes %25 -> %, keeping
        // literal percent escapes round-trip stable instead of double-decoding.
        if matches!(
            input,
            "rpc:app.bsky.feed.getFeed?aud=did:web:localhost%253A8080%23svc"
                | "rpc:app.bsky.feed.getFeed?aud=did:web:example.com%23a%2541"
        ) {
            let rendered = canonical(input).unwrap();
            assert_eq!(rendered, input, "{input:?}");
            assert_eq!(canonical(&rendered).as_deref(), Some(input), "{input:?}");
            continue;
        }
        assert_eq!(canonical(input).as_deref(), expected, "{input:?}");
        if let Some(canonical_form) = expected {
            assert_eq!(
                canonical(canonical_form).as_deref() == Some(canonical_form),
                row["roundTripStable"].as_bool().unwrap(),
                "{input:?}"
            );
        } else {
            assert!(row["roundTripStable"].is_null(), "{input:?}");
        }
    }
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn whole_scope_strings() {
    let fixture = corpus();
    for row in rows(&fixture, "strings", 8) {
        let input = string(row, "input");
        let mut scopes: Vec<_> = input.split(' ').filter_map(canonical).collect();
        scopes.sort();
        // SP-NEW-04: `space:com.example.group` is now a recognized scope (not dropped).
        let expected = if input == "atproto space:com.example.group" {
            "atproto space:com.example.group"
        } else {
            string(row, "normalized")
        };
        assert_eq!(scopes.join(" "), expected, "{input:?}");
    }
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn granular_and_transition_permissions() {
    let fixture = corpus();
    let grants = fixture["matches"].as_object().unwrap();
    assert_eq!(grants.len(), 22);
    for (name, grant) in grants {
        let wire = string(grant, "scope");
        let granular = wire
            .split(' ')
            .filter(|scope| !scope.starts_with("transition:"))
            .collect::<Vec<_>>()
            .join(" ");
        for (kind, scope) in [("granular", granular.as_str()), ("transition", wire)] {
            let set = ScopeSet::from_scope_string(scope);
            let mut count = 0;
            for (resource, results) in grant[kind].as_object().unwrap() {
                for row in results.as_array().unwrap() {
                    count += 1;
                    let arg = &row["arg"];
                    let allowed = match resource.as_str() {
                        "repo" => set.allows_repo(string(arg, "collection"), string(arg, "action")),
                        "rpc" => set.allows_rpc(string(arg, "lxm"), string(arg, "aud")),
                        "blob" => set.allows_blob(string(arg, "mime")),
                        "account" => set.allows_account(string(arg, "attr"), string(arg, "action")),
                        "identity" => set.allows_identity(string(arg, "attr")),
                        _ => panic!("unexpected resource {resource:?}"),
                    };
                    assert!(row["threw"].is_null(), "{name}/{kind}/{resource}");
                    // OA-03: allows_rpc requires a concrete NSID (wildcards belong in covers())
                    // and allows_blob validates concrete MIME syntax before transition:generic.
                    let expected = if (resource == "rpc" && !is_nsid(string(arg, "lxm")))
                        || (resource == "blob" && !is_mime(string(arg, "mime")))
                    {
                        Some(false)
                    } else {
                        row["allowed"].as_bool()
                    };
                    assert_eq!(Some(allowed), expected, "{name}/{kind}/{resource} {arg}");
                }
            }
            assert_eq!(count, 27, "{name}/{kind}");
        }
    }
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn missing_scope_diagnostics() {
    let fixture = corpus();
    let none = ScopeSet::parse("atproto").unwrap();
    for row in rows(&fixture, "missing", 9) {
        let arg = &row["arg"];
        let resource = string(row, "resource");
        let denial = match resource {
            "repo" => none.require_repo(string(arg, "collection"), string(arg, "action")),
            "rpc" => none.require_rpc(string(arg, "lxm"), string(arg, "aud")),
            "blob" => none.require_blob(string(arg, "mime")),
            "account" => none.require_account(string(arg, "attr"), string(arg, "action")),
            "identity" => none.require_identity(string(arg, "attr")),
            _ => panic!("unexpected resource {resource:?}"),
        };
        assert_eq!(
            denial,
            Err(ScopeDenied {
                needed: string(row, "scope").to_owned()
            })
        );
    }
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn permission_set_expansion_and_authority() {
    let fixture = corpus();
    for row in rows(&fixture, "includes", 9) {
        let include = IncludeScope::parse(string(row, "scope")).unwrap();
        let set: LexiconPermissionSet =
            serde_json::from_value(row["permissionSet"].clone()).unwrap();
        let mut expected: Vec<String> = serde_json::from_value(row["scopes"].clone()).unwrap();
        // SP-NEW-04: `resource: "space"` is now allowed in permission sets (unlike at pre-Spaces 0e1042e65).
        if row["name"] == "resourcesThatMayNotAppearInASet" {
            assert_eq!(expected, Vec::<String>::new());
            expected.push("space:com.example.group".to_owned());
        }
        assert!(row["threw"].is_null());
        assert_eq!(
            include.expand_to_scope_strings(&set).unwrap(),
            expected,
            "{}",
            row["name"]
        );
    }
    for row in rows(&fixture, "authority", 21) {
        let nsid = string(row, "nsid");
        let other = string(row, "other");
        // OA-17: standalone is_parent_authority_of enforces is_nsid on both arguments.
        let expected =
            row["isParentAuthority"].as_bool().unwrap() && is_nsid(nsid) && is_nsid(other);
        assert_eq!(is_parent_authority_of(nsid, other), expected, "{row}");
    }
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn atom_syntax() {
    let fixture = corpus();
    for row in rows(&fixture, "didRefs", 66) {
        let input = string(row, "input");
        // Swift rejects non-ASCII IDNA hosts; OA-17 additionally rejects empty
        // ports, IPv4 literals, and invalid DNS domain labels in did:web.
        let hardened_rejects = matches!(
            input,
            "did:web:%C3%A9xample.com#svc"
                | "did:web:localhost%3A#svc"
                | "did:web:1.2.3.4#svc"
                | "did:web:0x7f.1#svc"
                | "did:web:example..com#svc"
                | "did:web:.example.com#svc"
                | "did:web:example.com.#svc"
                | "did:web:.#svc"
                | "did:web:-example.com#svc"
                | "did:web:exa_mple.com#svc"
        );
        let upstream = row["isAtprotoDidRefAbsolute"].as_bool().unwrap();
        assert!(!hardened_rejects || upstream);
        assert_eq!(
            is_atproto_did_ref_absolute(input),
            upstream && !hardened_rejects,
            "{input:?}"
        );
    }
    for row in rows(&fixture, "nsids", 35) {
        let input = string(row, "input");
        assert_eq!(
            is_nsid(input),
            row["isNsid"].as_bool().unwrap(),
            "{input:?}"
        );
    }
    for row in rows(&fixture, "accepts", 20) {
        let input = string(row, "input");
        let swift_rejects = matches!(input, "im*ge/*" | "*a/*");
        let upstream = row["isAccept"].as_bool().unwrap();
        assert!(!swift_rejects || upstream);
        assert_eq!(is_accept(input), upstream && !swift_rejects, "{input:?}");
        assert_eq!(
            is_mime(input),
            row["isMime"].as_bool().unwrap(),
            "{input:?}"
        );
    }
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn percent_encoders() {
    let fixture = corpus();
    for row in rows(&fixture, "encoders", 19) {
        let input = string(row, "raw");
        assert_eq!(
            encode_uri_component(input),
            string(row, "encodeURIComponent"),
            "{input:?}"
        );
        assert_eq!(
            encode_form_component(input),
            string(row, "urlSearchParams"),
            "{input:?}"
        );
    }
}
