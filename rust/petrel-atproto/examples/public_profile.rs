//! Fetch a public Bluesky profile with `petrel` and `petrel-api`.
//!
//! Run with:
//! ```bash
//! cargo run -p petrel-atproto --example public_profile -- bsky.app
//! ```

#[cfg(not(target_arch = "wasm32"))]
#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    use std::sync::Arc;

    use petrel_api::generated::app::bsky::actor::get_profile::{GetProfile, Parameters};
    use petrel_atproto::net::{ReqwestTransport, SharedTransport};
    use petrel_atproto::xrpc::{CallOptions, XrpcClient};
    use petrel_core::AtIdentifier;
    use url::Url;

    let raw_actor = std::env::args()
        .nth(1)
        .unwrap_or_else(|| "bsky.app".to_owned());
    let actor: AtIdentifier = raw_actor.parse()?;

    let transport: SharedTransport = Arc::new(ReqwestTransport::new()?);
    let base_url = Url::parse("https://public.api.bsky.app")?;
    let xrpc = XrpcClient::new(base_url, transport)?;

    let profile = xrpc
        .send::<GetProfile>(Parameters { actor }, (), &CallOptions::default())
        .await?;

    let display = profile
        .display_name
        .as_deref()
        .unwrap_or(profile.handle.as_str());
    println!("{display} (@{}) — {}", profile.handle, profile.did);
    Ok(())
}

#[cfg(target_arch = "wasm32")]
fn main() {}
