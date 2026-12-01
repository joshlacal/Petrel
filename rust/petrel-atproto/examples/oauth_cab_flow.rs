//! Run an interactive, native OAuth sign-in using a registered confidential client and its
//! Client Assertion Backend. Supply a metadata URL and redirect URI registered for that client.
//! Set up the backend first so it can sign client assertions during the flow.
#[cfg(not(target_arch = "wasm32"))]
#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    use std::sync::Arc;

    use petrel_atproto::auth::AuthMode;
    use petrel_atproto::client::AtProtoClient;
    use petrel_atproto::identity::{HickoryResolver, IdentityOptions, IdentityResolver};
    use petrel_atproto::net::{ReqwestTransport, SharedTransport};
    use petrel_atproto::oauth::{
        ClientAuth, OAuthClient, OAuthConfig, OAuthIdentityAdapter, OAuthStartOptions,
    };
    use petrel_atproto::storage::{MemorySecretStore, SessionStore};
    use petrel_core::AtIdentifier;
    use url::Url;

    let args: Vec<String> = std::env::args().skip(1).collect();
    if args
        .first()
        .is_some_and(|arg| arg == "--help" || arg == "-h")
    {
        println!("Usage: oauth_cab_flow HANDLE CLIENT_METADATA_URL REDIRECT_URI CAB_URL");
        return Ok(());
    }
    let [handle, client_id, redirect, backend] = args.as_slice() else {
        return Err("Expected HANDLE CLIENT_METADATA_URL REDIRECT_URI CAB_URL (see --help)".into());
    };
    let redirect_uri = Url::parse(redirect)?;
    let backend_url = Url::parse(backend)?;

    let transport: SharedTransport = Arc::new(ReqwestTransport::new()?);
    let dns = HickoryResolver::system()?;
    let resolver = IdentityResolver::new(Arc::clone(&transport), dns, IdentityOptions::default());
    let oauth_identity = Arc::new(OAuthIdentityAdapter::new(resolver));
    let storage = SessionStore::new(Arc::new(MemorySecretStore::new()), "com-example-app")?;

    let oauth_config = OAuthConfig::new(
        client_id,
        redirect_uri,
        "atproto transition:generic",
        ClientAuth::Cab {
            backend_url: backend_url.clone(),
            client_id: client_id.to_owned(),
        },
    )?;
    let oauth_client = Arc::new(OAuthClient::new(
        Arc::clone(&transport),
        Arc::clone(&oauth_identity) as _,
        storage.clone(),
        oauth_config,
    )?);

    let client = AtProtoClient::new(
        Url::parse("https://bsky.social")?,
        transport,
        storage,
        oauth_identity,
        Some(oauth_client),
        AuthMode::Cab { backend_url },
        false,
    )?;

    // 1. Resolve the user's handle -> DID -> PDS -> Authorization Server and push PAR.
    let actor: AtIdentifier = handle.parse()?;
    let pending = client
        .start_oauth_flow(Some(&actor), None, OAuthStartOptions::default())
        .await?;
    println!("Open in browser: {}", pending.authorize_url);

    // 2. Exchange the authorization callback (verifying state, iss, PKCE, DPoP, and sub -> PDS).
    println!("After approval, paste the complete redirect URL and press Enter:");
    let mut callback = String::new();
    std::io::stdin().read_line(&mut callback)?;
    let (did, verified_handle) = client
        .handle_oauth_callback(&Url::parse(callback.trim())?)
        .await?;
    println!("Signed in as {did} ({verified_handle:?})");

    // 3. Issue a DPoP-bound XRPC request with automatic nonce & single-flight refresh handling.
    let status = client.fetch_account_status().await?;
    println!("Account hosting status: {status:?}");
    Ok(())
}

#[cfg(target_arch = "wasm32")]
fn main() {}
