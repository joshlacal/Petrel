//! Identifier syntax checks used by service authentication.

use crate::did_key::PLCDIDKeyCodec;

pub(crate) const MAXIMUM_DID_BYTES: usize = 2048;
pub(crate) const MAXIMUM_NSID_BYTES: usize = 317;
pub(crate) const MAXIMUM_FRAGMENT_BYTES: usize = 512;

/// Generic DID syntax: `did:<lowercase-method>:<id>`, not ending in `:` or `%`.
pub(crate) fn is_generic_did(value: &str) -> bool {
    let bytes = value.as_bytes();
    if bytes.len() > MAXIMUM_DID_BYTES || bytes.len() < 7 || !bytes.starts_with(b"did:") {
        return false;
    }
    let mut index = 4;
    let method_start = index;
    while index < bytes.len() && bytes[index].is_ascii_lowercase() {
        index += 1;
    }
    if index == method_start || index >= bytes.len() || bytes[index] != b':' {
        return false;
    }
    index += 1;
    if index >= bytes.len() {
        return false;
    }
    for &byte in &bytes[index..] {
        if !(byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b':' | b'%' | b'-')) {
            return false;
        }
    }
    let last = bytes[bytes.len() - 1];
    last != b':' && last != b'%'
}

/// Reserved top-level domains disallowed in `did:web` hostnames.
const RESERVED_TLDS: &[&str] = &[
    "alt",
    "arpa",
    "example",
    "internal",
    "invalid",
    "local",
    "localhost",
    "onion",
];

/// Service-auth DID syntax, enforcing method rules for `did:plc`, `did:web`, and `did:key`.
///
/// Rejects `did:web:localhost`, reserved/development TLDs (including `.test`), and unknown
/// DID methods by default.
pub(crate) fn is_did(value: &str) -> bool {
    is_did_with_options(value, false)
}

/// Service-auth DID syntax with explicit opt-in for development `did:web` hosts
/// (`localhost`, `localhost%3A<port>`, and `.test` TLDs).
pub(crate) fn is_did_with_options(value: &str, allow_development_hosts: bool) -> bool {
    if !is_generic_did(value) {
        return false;
    }
    let mut parts = value.splitn(3, ':');
    let (Some(_scheme), Some(method), Some(identifier)) =
        (parts.next(), parts.next(), parts.next())
    else {
        return false;
    };
    match method {
        "plc" => {
            identifier.len() == 24
                && identifier
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || (b'2'..=b'7').contains(&b))
        }
        "web" => is_web_did_identifier(identifier, allow_development_hosts),
        "key" => PLCDIDKeyCodec::decode(value).is_ok(),
        _ => false,
    }
}

fn is_web_did_identifier(identifier: &str, allow_development_hosts: bool) -> bool {
    if identifier.contains(':') {
        return false;
    }
    let port_sep = identifier
        .as_bytes()
        .windows(3)
        .position(|w| w.eq_ignore_ascii_case(b"%3a"));
    if let Some(idx) = port_sep {
        let host = &identifier[..idx];
        let port = &identifier[idx + 3..];
        if !allow_development_hosts
            || host != "localhost"
            || port.is_empty()
            || !port.bytes().all(|b| b.is_ascii_digit())
            || (port.len() > 1 && port.starts_with('0'))
        {
            return false;
        }
        return port.parse::<u16>().is_ok_and(|n| n > 0);
    }
    if identifier.contains('%') {
        return false;
    }
    if identifier == "localhost" {
        return allow_development_hosts;
    }
    is_hostname(identifier, allow_development_hosts)
}

fn is_hostname(name: &str, allow_development_hosts: bool) -> bool {
    if name.len() > 253 {
        return false;
    }
    let labels: Vec<&str> = name.split('.').collect();
    if labels.len() < 2 {
        return false;
    }
    for &label in &labels {
        let bytes = label.as_bytes();
        if bytes.is_empty()
            || bytes.len() > 63
            || !bytes
                .iter()
                .all(|&b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
            || bytes.first() == Some(&b'-')
            || bytes.last() == Some(&b'-')
        {
            return false;
        }
    }
    let tld = labels[labels.len() - 1];
    if tld.as_bytes().first().is_some_and(u8::is_ascii_digit) {
        return false;
    }
    if RESERVED_TLDS.contains(&tld) {
        return false;
    }
    if tld == "test" && !allow_development_hosts {
        return false;
    }
    true
}

/// Splits `did` or `did#fragment`, validating both parts under strict production DID rules.
pub(crate) fn split_did_reference(value: &str) -> Option<(&str, Option<&str>)> {
    split_did_reference_with_options(value, false)
}

/// Splits `did` or `did#fragment`, with optional opt-in for development `did:web` hosts.
pub(crate) fn split_did_reference_with_options(
    value: &str,
    allow_development_hosts: bool,
) -> Option<(&str, Option<&str>)> {
    if let Some((did, fragment)) = value.split_once('#') {
        if is_did_with_options(did, allow_development_hosts) && is_fragment(fragment) {
            Some((did, Some(fragment)))
        } else {
            None
        }
    } else if is_did_with_options(value, allow_development_hosts) {
        Some((value, None))
    } else {
        None
    }
}

/// Validates a DID document fragment name without its `#`.
pub(crate) fn is_fragment(value: &str) -> bool {
    let bytes = value.as_bytes();
    !bytes.is_empty()
        && bytes.len() <= MAXIMUM_FRAGMENT_BYTES
        && bytes.iter().all(|&b| {
            b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'~' | b':' | b'%' | b'-')
        })
}

/// Validates a `kid` header value (`#` followed by a fragment name).
pub(crate) fn is_key_id(value: &str) -> bool {
    value.strip_prefix('#').is_some_and(is_fragment)
}

/// Validates AT Protocol NSID syntax.
pub(crate) fn is_nsid(value: &str) -> bool {
    if value.len() > MAXIMUM_NSID_BYTES || !value.is_ascii() {
        return false;
    }
    let segments: Vec<&[u8]> = value.split('.').map(str::as_bytes).collect();
    if segments.len() < 3 {
        return false;
    }
    for (index, &segment) in segments[..segments.len() - 1].iter().enumerate() {
        if segment.is_empty()
            || segment.len() > 63
            || !segment
                .iter()
                .all(|&b| b.is_ascii_alphanumeric() || b == b'-')
            || segment.first() == Some(&b'-')
            || segment.last() == Some(&b'-')
        {
            return false;
        }
        if index == 0 && segment.first().is_some_and(u8::is_ascii_digit) {
            return false;
        }
    }
    let name = segments[segments.len() - 1];
    !name.is_empty()
        && name.len() <= 63
        && name.iter().all(u8::is_ascii_alphanumeric)
        && !name[0].is_ascii_digit()
}

/// Validates a non-empty printable ASCII string without spaces up to `maximum_bytes`.
pub(crate) fn is_printable_ascii(value: &str, maximum_bytes: usize) -> bool {
    let bytes = value.as_bytes();
    !bytes.is_empty()
        && bytes.len() <= maximum_bytes
        && bytes.iter().all(|&b| (0x21..=0x7E).contains(&b))
}
