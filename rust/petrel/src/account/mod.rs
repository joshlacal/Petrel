//! Multi-account catalog management and single-flight account switch coordination.

mod coordinator;

use std::{
    collections::{BTreeMap, HashMap, HashSet},
    fmt,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
};

use async_lock::Mutex;
use petrel_core::Did;

use crate::{
    oauth::Account,
    rt::{BoxFuture, MaybeSend, MaybeSync},
    storage::{SessionStore, StoreError},
};

pub use coordinator::{AccountSwitchCoordinator, AccountSwitchError, AccountSwitchGuard};

/// Optional application hook invoked by [`AccountManager::remove_account`] while the account's
/// credentials are still present.
///
/// The hook runs **in addition to** the built-in cleanup that [`crate::client::AtProtoClient::new`]
/// installs (OAuth token revocation, app-password `deleteSession`, custom
/// [`crate::oauth::DpopKeyStore`] key deletion and auth-cache clearing); installing one can never
/// replace or skip that cleanup. Order: the user hook runs first (so it can still read tokens),
/// then the built-in cleanup, then local credential erasure. A hook error does not stop either of
/// those; it is returned afterwards and the catalog entry is kept so the removal can be retried.
pub trait AccountRemovalHandler: MaybeSend + MaybeSync {
    /// Revokes remote session state for `did` before local removal proceeds.
    fn on_remove<'a>(&'a self, did: &'a Did) -> BoxFuture<'a, ()>;

    /// Revokes remote session state and performs fallible local credential cleanup (such as
    /// deleting keys from a custom [`crate::oauth::DpopKeyStore`]) during
    /// [`AccountManager::remove_account`].
    ///
    /// The default implementation delegates to [`Self::on_remove`] and returns `Ok(())`.
    fn on_remove_credentials<'a>(&'a self, did: &'a Did) -> BoxFuture<'a, Result<(), StoreError>> {
        Box::pin(async move {
            self.on_remove(did).await;
            Ok(())
        })
    }
}

impl<F> AccountRemovalHandler for F
where
    F: for<'a> Fn(&'a Did) -> BoxFuture<'a, ()> + MaybeSend + MaybeSync,
{
    fn on_remove<'a>(&'a self, did: &'a Did) -> BoxFuture<'a, ()> {
        (self)(did)
    }
}

/// Errors produced by [`AccountManager`].
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum AccountError {
    /// Underlying secret or session store error.
    #[error(transparent)]
    Store(#[from] StoreError),
    /// Requested DID does not exist in the account catalog.
    #[error("account not found: {0}")]
    NotFound(Did),
    /// Account metadata is invalid.
    #[error("invalid account metadata")]
    InvalidAccount,
    /// Non-fatal: the account and all of its local credentials were removed, but a stored remote
    /// session could not be revoked (network failure, server rejection, missing server metadata),
    /// so a refresh token may still be live at the server.
    #[error("account {0} was removed locally, but its remote session could not be revoked")]
    RemoteRevocationFailed(Did),
    /// Non-fatal: the account and every local credential record for it were removed, but at least
    /// one stored credential record could not be decoded, so a DPoP key it referenced (under an id
    /// that is not otherwise recoverable) may remain orphaned in the key store.
    #[error(
        "account {0} was removed, but a stored credential record was unreadable; a DPoP key may be orphaned"
    )]
    UnreadableCredentials(Did),
}

/// Outcome of remote session revocation performed during account removal.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum RemoteRevocation {
    /// No built-in cleanup is installed (an [`AccountManager`] used without
    /// [`crate::client::AtProtoClient`]), so no remote revocation was attempted.
    NotAttempted,
    /// No stored remote session (OAuth or app-password) existed for the account.
    NoRemoteSession,
    /// Every stored remote session was revoked.
    Revoked,
    /// At least one stored remote session could not be revoked, or a session record was
    /// unreadable so its token could not be sent for revocation.
    NotRevoked,
}

impl RemoteRevocation {
    /// Combines the outcomes of two independent revocations (`NotRevoked` dominates).
    #[must_use]
    pub(crate) const fn combine(self, other: Self) -> Self {
        match (self, other) {
            (Self::NotRevoked, _) | (_, Self::NotRevoked) => Self::NotRevoked,
            (Self::Revoked, _) | (_, Self::Revoked) => Self::Revoked,
            (Self::NoRemoteSession, _) | (_, Self::NoRemoteSession) => Self::NoRemoteSession,
            (Self::NotAttempted, Self::NotAttempted) => Self::NotAttempted,
        }
    }
}

/// Report returned by [`AccountManager::remove_account_with_report`] once local erasure and
/// catalog removal have completed.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct AccountRemovalReport {
    /// Whether the account's remote sessions were revoked.
    pub remote_revocation: RemoteRevocation,
    /// `true` when a stored credential record was undecodable and was deleted without its DPoP
    /// key id being recoverable (the key may be orphaned).
    pub unreadable_credentials: bool,
}

impl AccountRemovalReport {
    /// Maps the report to the non-fatal [`AccountError`] variants used by
    /// [`AccountManager::remove_account`]: [`AccountError::UnreadableCredentials`] takes precedence
    /// over [`AccountError::RemoteRevocationFailed`]. [`RemoteRevocation::NotAttempted`] is `Ok`.
    pub fn into_result(self, did: &Did) -> Result<(), AccountError> {
        if self.unreadable_credentials {
            return Err(AccountError::UnreadableCredentials(did.clone()));
        }
        if self.remote_revocation == RemoteRevocation::NotRevoked {
            return Err(AccountError::RemoteRevocationFailed(did.clone()));
        }
        Ok(())
    }
}

/// Result of the built-in (non-replaceable) removal cleanup.
pub(crate) struct BuiltinCleanupOutcome {
    pub(crate) remote: RemoteRevocation,
    pub(crate) unreadable: bool,
    /// Fatal local cleanup failure (for example a custom `DpopKeyStore` could not delete a key).
    pub(crate) error: Option<StoreError>,
}

/// Built-in account cleanup installed by [`crate::client::AtProtoClient::new`]; kept in a slot
/// separate from the user-replaceable [`AccountRemovalHandler`].
pub(crate) trait BuiltinAccountCleanup: MaybeSend + MaybeSync {
    fn cleanup<'a>(
        &'a self,
        storage: &'a SessionStore,
        did: &'a Did,
    ) -> BoxFuture<'a, BuiltinCleanupOutcome>;
}

/// Manages stored accounts, active account selection, and removal lifecycle.
pub struct AccountManager {
    storage: SessionStore,
    cache: Mutex<BTreeMap<Did, Account>>,
    auto_switch_on_removal: AtomicBool,
    selection_epoch: AtomicU64,
    removal_handler: std::sync::Mutex<Option<Arc<dyn AccountRemovalHandler>>>,
    builtin_cleanup: std::sync::Mutex<Option<Arc<dyn BuiltinAccountCleanup>>>,
    /// Serializes credential lifecycle writes (app-password login, logout, refresh commit)
    /// with the removal fence below. Never held across a removal handler.
    credential_lock: Mutex<()>,
    /// Per-DID removal generation, bumped under `credential_lock` when removal starts so an
    /// in-flight refresh cannot commit tokens for an account being removed.
    removal_epochs: std::sync::Mutex<HashMap<Did, u64>>,
}

impl fmt::Debug for AccountManager {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("AccountManager")
            .field("namespace", &self.storage.namespace())
            .field(
                "auto_switch_on_removal",
                &self.auto_switch_on_removal.load(Ordering::Relaxed),
            )
            .finish_non_exhaustive()
    }
}

impl AccountManager {
    /// Creates an [`AccountManager`] backed by `storage`.
    #[must_use]
    pub fn new(storage: SessionStore) -> Self {
        Self {
            storage,
            cache: Mutex::new(BTreeMap::new()),
            auto_switch_on_removal: AtomicBool::new(true),
            selection_epoch: AtomicU64::new(0),
            removal_handler: std::sync::Mutex::new(None),
            builtin_cleanup: std::sync::Mutex::new(None),
            credential_lock: Mutex::new(()),
            removal_epochs: std::sync::Mutex::new(HashMap::new()),
        }
    }

    /// Lock shared by every credential lifecycle writer for this catalog.
    pub(crate) const fn credential_lifecycle_lock(&self) -> &Mutex<()> {
        &self.credential_lock
    }

    /// Current removal generation for `did`; changes whenever removal of `did` starts.
    pub(crate) fn removal_epoch(&self, did: &Did) -> u64 {
        self.removal_epochs
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get(did)
            .copied()
            .unwrap_or(0)
    }

    /// Installs the non-replaceable built-in cleanup (used by `AtProtoClient::new`).
    pub(crate) fn set_builtin_removal_cleanup(&self, cleanup: Arc<dyn BuiltinAccountCleanup>) {
        *self
            .builtin_cleanup
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(cleanup);
    }

    /// Monotonic counter incremented whenever active account selection is updated or cleared.
    #[must_use]
    pub fn selection_epoch(&self) -> u64 {
        self.selection_epoch.load(Ordering::Acquire)
    }

    /// Returns the underlying [`SessionStore`].
    #[must_use]
    pub const fn storage(&self) -> &SessionStore {
        &self.storage
    }

    /// Configures whether removing the current account automatically switches to the next
    /// remaining account (`true` by default).
    pub fn set_auto_switch_on_removal(&self, enabled: bool) {
        self.auto_switch_on_removal
            .store(enabled, Ordering::Relaxed);
    }

    /// Installs (or clears, with `None`) an application hook invoked before
    /// [`Self::remove_account`] deletes local credentials.
    ///
    /// This slot only holds the application hook. The built-in cleanup installed by
    /// [`crate::client::AtProtoClient::new`] lives in a separate slot and always runs after the
    /// hook; see [`AccountRemovalHandler`] for ordering and error semantics.
    pub fn set_account_removal_handler(&self, handler: Option<Arc<dyn AccountRemovalHandler>>) {
        *self
            .removal_handler
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = handler;
    }

    /// Invalidates the in-memory account cache for `did` (or all accounts when `None`).
    pub async fn invalidate_cache(&self, did: Option<&Did>) {
        let mut cache = self.cache.lock().await;
        match did {
            Some(did) => {
                cache.remove(did);
            }
            None => cache.clear(),
        }
    }

    /// Adds or updates an account in the catalog; selects it if no current account is active.
    pub async fn add_account(&self, account: &Account) -> Result<(), AccountError> {
        let selected = self
            .storage
            .save_account_selecting_if_unset(account)
            .await?;
        self.cache
            .lock()
            .await
            .insert(account.did.clone(), account.clone());
        if selected {
            self.selection_epoch.fetch_add(1, Ordering::AcqRel);
        }
        Ok(())
    }

    /// Updates an already-registered account's metadata without altering current selection.
    /// Returns `Ok(false)` if the account no longer exists in storage.
    pub async fn update_account(&self, account: &Account) -> Result<bool, AccountError> {
        if !self.storage.update_account_if_exists(account).await? {
            self.cache.lock().await.remove(&account.did);
            return Ok(false);
        }
        self.cache
            .lock()
            .await
            .insert(account.did.clone(), account.clone());
        Ok(true)
    }

    /// Refreshes the in-memory cache for `did` from durable storage.
    pub async fn update_account_from_storage(&self, did: &Did) -> Result<(), AccountError> {
        let account = self.storage.get_account(did).await?;
        let mut cache = self.cache.lock().await;
        match account {
            Some(account) => {
                cache.insert(did.clone(), account);
            }
            None => {
                cache.remove(did);
            }
        }
        Ok(())
    }

    /// Returns an account by DID from cache or durable storage.
    pub async fn get_account(&self, did: &Did) -> Result<Option<Account>, AccountError> {
        if let Some(cached) = self.cache.lock().await.get(did).cloned() {
            return Ok(Some(cached));
        }
        let loaded = self.storage.get_account(did).await?;
        if let Some(ref account) = loaded {
            self.cache.lock().await.insert(did.clone(), account.clone());
        }
        Ok(loaded)
    }

    /// Sets `did` as the active account.
    pub async fn set_current_account(&self, did: &Did) -> Result<(), AccountError> {
        let Some(account) = self.storage.get_account(did).await? else {
            return Err(AccountError::NotFound(did.clone()));
        };
        if account.did.as_str().is_empty() {
            return Err(AccountError::InvalidAccount);
        }
        self.storage.save_current_did(did).await?;
        self.cache.lock().await.insert(did.clone(), account);
        self.selection_epoch.fetch_add(1, Ordering::AcqRel);
        Ok(())
    }

    /// Returns the currently selected DID, if any.
    pub async fn current_did(&self) -> Result<Option<Did>, AccountError> {
        Ok(self.storage.get_current_did().await?)
    }

    /// Returns the currently selected account, if any.
    pub async fn get_current_account(&self) -> Result<Option<Account>, AccountError> {
        let Some(did) = self.storage.get_current_did().await? else {
            return Ok(None);
        };
        self.get_account(&did).await
    }

    /// Clears the current account selection without deleting stored accounts or credentials.
    pub async fn clear_current_account(&self) -> Result<(), AccountError> {
        self.storage.delete_current_did().await?;
        self.selection_epoch.fetch_add(1, Ordering::AcqRel);
        Ok(())
    }

    /// Clears the current account selection only if it still points to `did`,
    /// returning `true` when `did` was cleared (or nothing was selected) and `false`
    /// if another account is now active.
    pub async fn clear_current_account_if_selected(&self, did: &Did) -> Result<bool, AccountError> {
        let cleared = self
            .storage
            .clear_current_did_if_selected_returning_cleared(did)
            .await?;
        if !cleared {
            return Ok(false);
        }
        self.selection_epoch.fetch_add(1, Ordering::AcqRel);
        Ok(true)
    }

    /// Lists all discoverable accounts in deterministic DID order.
    pub async fn list_accounts(&self) -> Result<Vec<Account>, AccountError> {
        let dids = self.storage.list_account_dids().await?;
        let mut accounts = Vec::with_capacity(dids.len());
        for did in dids {
            if let Some(account) = self.get_account(&did).await? {
                accounts.push(account);
            }
        }
        Ok(accounts)
    }

    /// Removes `did` and all of its local credentials.
    ///
    /// Equivalent to [`Self::remove_account_with_report`] followed by
    /// [`AccountRemovalReport::into_result`]: once local erasure and catalog removal completed it
    /// returns the non-fatal [`AccountError::UnreadableCredentials`] or
    /// [`AccountError::RemoteRevocationFailed`] if applicable. Any other error means removal did
    /// not finish (the catalog entry is kept) and should be retried.
    pub async fn remove_account(&self, did: &Did) -> Result<(), AccountError> {
        self.remove_account_with_report(did).await?.into_result(did)
    }

    /// Removes `did` and reports remote-revocation and record-readability outcomes.
    ///
    /// Steps: (1) fences in-flight app-password refreshes for `did` so they cannot re-create
    /// credentials; (2) runs the application [`AccountRemovalHandler`], if any; (3) runs the
    /// built-in cleanup (remote OAuth + app-password revocation from stored sessions regardless of
    /// the active auth mode, custom `DpopKeyStore` deletion, cache clearing); (4) deletes every
    /// referenced DPoP key, OAuth/pending/legacy session record and the legacy `dpopKey.<did>`
    /// entry — undecodable records are deleted too; (5) removes the catalog entry and
    /// conditionally auto-switches if `did` is still selected.
    ///
    /// Remote revocation failures and unreadable records never block local erasure; they are
    /// reported in the returned [`AccountRemovalReport`]. `Err` is returned only when local
    /// erasure or a hook failed; then the catalog entry is kept so a retry (which is idempotent)
    /// re-runs the remaining steps. If the built-in cleanup fails (for example a custom
    /// `DpopKeyStore` could not delete a key), the OAuth session records are left in place so a
    /// retry can still discover the key id.
    pub async fn remove_account_with_report(
        &self,
        did: &Did,
    ) -> Result<AccountRemovalReport, AccountError> {
        {
            let _fence = self.credential_lock.lock().await;
            let mut epochs = self
                .removal_epochs
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let epoch = epochs.entry(did.clone()).or_insert(0);
            *epoch = epoch.wrapping_add(1);
        }

        let user_handler = self
            .removal_handler
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone();
        let builtin = self
            .builtin_cleanup
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone();

        let mut first_error: Option<StoreError> = None;
        if let Some(handler) = user_handler
            && let Err(err) = handler.on_remove_credentials(did).await
        {
            first_error = Some(err);
        }

        let mut report = AccountRemovalReport {
            remote_revocation: RemoteRevocation::NotAttempted,
            unreadable_credentials: false,
        };
        if let Some(builtin) = builtin {
            let outcome = builtin.cleanup(&self.storage, did).await;
            report.remote_revocation = outcome.remote;
            report.unreadable_credentials |= outcome.unreadable;
            if let Some(err) = outcome.error {
                self.cache.lock().await.remove(did);
                // Keep OAuth session records so a retry can still discover `dpop_key_id`, but the
                // app-password session holds no key reference and is always safe to erase.
                let _ = self
                    .storage
                    .secrets()
                    .delete(
                        self.storage.namespace(),
                        &format!("legacySession.{}", did.as_str()),
                    )
                    .await;
                return Err(AccountError::Store(first_error.unwrap_or(err)));
            }
        }

        self.cache.lock().await.remove(did);
        match self.delete_local_credentials(did).await {
            Ok(unreadable) => report.unreadable_credentials |= unreadable,
            Err(err) => return Err(AccountError::Store(first_error.unwrap_or(err))),
        }
        if let Some(err) = first_error {
            return Err(AccountError::Store(err));
        }

        let auto_switch = self.auto_switch_on_removal.load(Ordering::Relaxed);
        let (previous, current) = self
            .storage
            .remove_account_and_update_selection(did, auto_switch)
            .await?;
        self.cache.lock().await.remove(did);
        if previous != current {
            self.selection_epoch.fetch_add(1, Ordering::AcqRel);
        }
        Ok(report)
    }

    /// Deletes all local credentials for `did`, returning `Ok(true)` if an undecodable record was
    /// deleted without its DPoP key id being recoverable.
    async fn delete_local_credentials(&self, did: &Did) -> Result<bool, StoreError> {
        let mut unreadable = false;
        let mut first_error: Option<StoreError> = None;
        let mut record_err = |err: StoreError| {
            if first_error.is_none() {
                first_error = Some(err);
            }
        };

        // Read committed and pending OAuth sessions before deleting them so we collect every
        // referenced `dpop_key_id` rather than deleting only the DID string.
        let mut dpop_key_ids: Vec<String> = Vec::new();
        let session = self
            .storage
            .get_session(did)
            .await
            .map(|record| record.map(|record| record.dpop_key_id));
        let (session_readable, session_key_id) =
            classify_record_read(session, &mut dpop_key_ids, &mut unreadable, &mut record_err);
        let pending = self
            .storage
            .get_pending_refresh(did)
            .await
            .map(|pending| pending.map(|pending| pending.record.dpop_key_id));
        let (pending_readable, pending_key_id) =
            classify_record_read(pending, &mut dpop_key_ids, &mut unreadable, &mut record_err);

        let mut deleted_keys = HashSet::with_capacity(dpop_key_ids.len());
        for key_id in &dpop_key_ids {
            match self.storage.delete_dpop_key(key_id).await {
                Ok(()) => {
                    deleted_keys.insert(key_id.as_str());
                }
                Err(err) => record_err(err),
            }
        }

        // Preserve legacy `dpopKey.<did>` cleanup only when distinct and actually present.
        if !dpop_key_ids.iter().any(|id| id == did.as_str()) {
            let legacy_dpop_key = format!("dpopKey.{}", did.as_str());
            match self
                .storage
                .secrets()
                .get(self.storage.namespace(), &legacy_dpop_key)
                .await
            {
                Ok(Some(_)) => {
                    if let Err(err) = self.storage.delete_dpop_key(did.as_str()).await {
                        record_err(err);
                    }
                }
                Ok(None) => {}
                Err(err) => record_err(err),
            }
        }

        let pending_key_cleared = pending_key_id
            .as_deref()
            .is_none_or(|id| id.is_empty() || deleted_keys.contains(id));
        if pending_readable
            && pending_key_cleared
            && let Err(err) = self.storage.delete_pending_session(did).await
        {
            record_err(err);
        }

        let session_key_cleared = session_key_id
            .as_deref()
            .is_none_or(|id| id.is_empty() || deleted_keys.contains(id));
        if session_readable
            && session_key_cleared
            && let Err(err) = self.storage.delete_session(did).await
        {
            record_err(err);
        }

        if let Err(err) = self
            .storage
            .secrets()
            .delete(
                self.storage.namespace(),
                &format!("legacySession.{}", did.as_str()),
            )
            .await
        {
            record_err(err);
        }

        match first_error {
            Some(err) => Err(err),
            None => Ok(unreadable),
        }
    }
}

/// Classifies a credential-record read for removal, returning `(deletable, key_id)`.
///
/// A decoded record contributes its DPoP key id. An undecodable record (`Corrupt`) is still
/// deletable, so it can never wedge removal, and sets `unreadable`. Any other error (for
/// example a temporarily unavailable store) keeps the record for a retry.
fn classify_record_read(
    read: Result<Option<String>, StoreError>,
    dpop_key_ids: &mut Vec<String>,
    unreadable: &mut bool,
    record_err: &mut impl FnMut(StoreError),
) -> (bool, Option<String>) {
    match read {
        Ok(Some(key_id)) => {
            if !key_id.is_empty() && !dpop_key_ids.contains(&key_id) {
                dpop_key_ids.push(key_id.clone());
            }
            (true, Some(key_id))
        }
        Ok(None) => (true, None),
        Err(StoreError::Corrupt(_)) => {
            *unreadable = true;
            (true, None)
        }
        Err(err) => {
            record_err(err);
            (false, None)
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    };

    use futures_util::future::join;

    use super::*;
    use crate::storage::{MemorySecretStore, SecretStore};

    const ALICE: &str = "did:plc:aliceaaaaaaaaaaaaaaaaa";
    const BOB: &str = "did:plc:bobbbbbbbbbbbbbbbbbbbb";
    const CAROL: &str = "did:plc:carolccccccccccccccccc";

    fn account(did: &str) -> Account {
        Account {
            did: did.parse().expect("valid did"),
            handle: None,
            pds: "https://pds.example".to_owned(),
            authorization_server: None,
            expected_issuer: None,
        }
    }

    struct AsyncBarrier {
        opened: AtomicBool,
        waiter: std::sync::Mutex<Option<std::task::Waker>>,
    }

    impl AsyncBarrier {
        fn new() -> Self {
            Self {
                opened: AtomicBool::new(false),
                waiter: std::sync::Mutex::new(None),
            }
        }

        fn open(&self) {
            self.opened.store(true, Ordering::Release);
            if let Some(waker) = self.waiter.lock().unwrap().take() {
                waker.wake();
            }
        }

        async fn wait(&self) {
            std::future::poll_fn(|cx| {
                if self.opened.load(Ordering::Acquire) {
                    return std::task::Poll::Ready(());
                }
                *self.waiter.lock().unwrap() = Some(cx.waker().clone());
                if self.opened.load(Ordering::Acquire) {
                    std::task::Poll::Ready(())
                } else {
                    std::task::Poll::Pending
                }
            })
            .await;
        }
    }

    struct PausedDeleteSecretStore {
        inner: Arc<MemorySecretStore>,
        pause_key: String,
        armed: AtomicBool,
        entered: Arc<AsyncBarrier>,
        release: Arc<AsyncBarrier>,
    }

    impl PausedDeleteSecretStore {
        fn new(pause_key: String) -> (Self, Arc<AsyncBarrier>, Arc<AsyncBarrier>) {
            let entered = Arc::new(AsyncBarrier::new());
            let release = Arc::new(AsyncBarrier::new());
            (
                Self {
                    inner: Arc::new(MemorySecretStore::new()),
                    pause_key,
                    armed: AtomicBool::new(false),
                    entered: Arc::clone(&entered),
                    release: Arc::clone(&release),
                },
                entered,
                release,
            )
        }

        fn arm(&self) {
            self.armed.store(true, Ordering::Release);
        }
    }

    impl SecretStore for PausedDeleteSecretStore {
        fn get<'a>(
            &'a self,
            namespace: &'a str,
            key: &'a str,
        ) -> BoxFuture<'a, Result<Option<Vec<u8>>, StoreError>> {
            self.inner.get(namespace, key)
        }

        fn put<'a>(
            &'a self,
            namespace: &'a str,
            key: &'a str,
            value: &'a [u8],
        ) -> BoxFuture<'a, Result<(), StoreError>> {
            self.inner.put(namespace, key, value)
        }

        fn delete<'a>(
            &'a self,
            namespace: &'a str,
            key: &'a str,
        ) -> BoxFuture<'a, Result<(), StoreError>> {
            Box::pin(async move {
                if key == self.pause_key && self.armed.swap(false, Ordering::AcqRel) {
                    self.entered.open();
                    self.release.wait().await;
                }
                self.inner.delete(namespace, key).await
            })
        }

        fn take<'a>(
            &'a self,
            namespace: &'a str,
            key: &'a str,
        ) -> BoxFuture<'a, Result<Option<Vec<u8>>, StoreError>> {
            self.inner.take(namespace, key)
        }

        fn delete_namespace<'a>(
            &'a self,
            namespace: &'a str,
        ) -> BoxFuture<'a, Result<(), StoreError>> {
            self.inner.delete_namespace(namespace)
        }

        fn compare_and_swap<'a>(
            &'a self,
            namespace: &'a str,
            key: &'a str,
            expected: Option<&'a [u8]>,
            new: Option<&'a [u8]>,
        ) -> BoxFuture<'a, Result<bool, StoreError>> {
            self.inner.compare_and_swap(namespace, key, expected, new)
        }
    }

    #[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
    async fn run_switch_during_removal_case(auto_switch: bool) {
        let alice: Did = ALICE.parse().unwrap();
        let _bob: Did = BOB.parse().unwrap();
        let carol: Did = CAROL.parse().unwrap();

        let (backend, entered, release) =
            PausedDeleteSecretStore::new(format!("legacySession.{ALICE}"));
        let backend = Arc::new(backend);
        let store = SessionStore::new(backend.clone(), "acct-race").unwrap();
        let mgr = Arc::new(AccountManager::new(store));
        mgr.set_auto_switch_on_removal(auto_switch);

        // `bob` sorts ahead of `carol`, so a naive fallback would replace `carol` with `bob`
        // when `auto_switch == true`, or clear `carol` when `auto_switch == false`.
        mgr.add_account(&account(ALICE)).await.unwrap();
        mgr.add_account(&account(BOB)).await.unwrap();
        mgr.add_account(&account(CAROL)).await.unwrap();
        assert_eq!(mgr.current_did().await.unwrap(), Some(alice.clone()));

        backend.arm();
        let epoch_before_remove = mgr.selection_epoch();
        let remove_fut = mgr.remove_account(&alice);
        let switch_fut = async {
            entered.wait().await;
            mgr.set_current_account(&carol).await.unwrap();
            let epoch_after_switch = mgr.selection_epoch();
            release.open();
            epoch_after_switch
        };
        let (remove_res, epoch_after_switch) = join(remove_fut, switch_fut).await;
        remove_res.unwrap();

        assert!(epoch_after_switch > epoch_before_remove);
        assert_eq!(mgr.current_did().await.unwrap(), Some(carol));
        assert_eq!(mgr.selection_epoch(), epoch_after_switch);
        assert!(mgr.get_account(&alice).await.unwrap().is_none());
    }

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
    async fn concurrent_switch_during_account_removal_preserves_new_selection() {
        run_switch_during_removal_case(true).await;
        run_switch_during_removal_case(false).await;
    }

    struct SwitchOnRemoveHandler {
        mgr: Arc<AccountManager>,
        target: Did,
    }

    impl AccountRemovalHandler for SwitchOnRemoveHandler {
        fn on_remove<'a>(&'a self, _did: &'a Did) -> BoxFuture<'a, ()> {
            Box::pin(async move {
                self.mgr.set_current_account(&self.target).await.unwrap();
            })
        }
    }

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
    #[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
    async fn removal_handler_switch_and_atomic_fallback_and_update_guard() {
        let alice: Did = ALICE.parse().unwrap();
        let bob: Did = BOB.parse().unwrap();
        let carol: Did = CAROL.parse().unwrap();

        let store = SessionStore::new(Arc::new(MemorySecretStore::new()), "acct-handler").unwrap();
        let mgr = Arc::new(AccountManager::new(store));
        mgr.add_account(&account(ALICE)).await.unwrap();
        mgr.add_account(&account(BOB)).await.unwrap();
        mgr.add_account(&account(CAROL)).await.unwrap();

        // Switch inside `AccountRemovalHandler::on_remove` must also be preserved.
        mgr.set_account_removal_handler(Some(Arc::new(SwitchOnRemoveHandler {
            mgr: Arc::clone(&mgr),
            target: carol.clone(),
        })));
        mgr.remove_account(&alice).await.unwrap();
        mgr.set_account_removal_handler(None);
        assert_eq!(mgr.current_did().await.unwrap(), Some(carol.clone()));

        // Without concurrent switch, removing active `carol` atomically falls back to `bob`.
        let epoch_before = mgr.selection_epoch();
        mgr.remove_account(&carol).await.unwrap();
        assert_eq!(mgr.current_did().await.unwrap(), Some(bob.clone()));
        assert_eq!(mgr.selection_epoch(), epoch_before + 1);

        // Removed account cannot be resurrected by `update_account`.
        assert!(!mgr.update_account(&account(CAROL)).await.unwrap());
        assert!(mgr.get_account(&carol).await.unwrap().is_none());
    }

    struct FailingDeleteSecretStore {
        inner: MemorySecretStore,
        fail_key: std::sync::Mutex<Option<String>>,
    }

    impl FailingDeleteSecretStore {
        fn new(fail_key: Option<String>) -> Self {
            Self {
                inner: MemorySecretStore::new(),
                fail_key: std::sync::Mutex::new(fail_key),
            }
        }

        fn clear_failure(&self) {
            *self.fail_key.lock().unwrap() = None;
        }
    }

    impl SecretStore for FailingDeleteSecretStore {
        fn get<'a>(
            &'a self,
            namespace: &'a str,
            key: &'a str,
        ) -> BoxFuture<'a, Result<Option<Vec<u8>>, StoreError>> {
            self.inner.get(namespace, key)
        }

        fn put<'a>(
            &'a self,
            namespace: &'a str,
            key: &'a str,
            value: &'a [u8],
        ) -> BoxFuture<'a, Result<(), StoreError>> {
            self.inner.put(namespace, key, value)
        }

        fn delete<'a>(
            &'a self,
            namespace: &'a str,
            key: &'a str,
        ) -> BoxFuture<'a, Result<(), StoreError>> {
            Box::pin(async move {
                if self.fail_key.lock().unwrap().as_deref() == Some(key) {
                    return Err(StoreError::Unavailable(format!(
                        "injected delete error: {key}"
                    )));
                }
                self.inner.delete(namespace, key).await
            })
        }

        fn take<'a>(
            &'a self,
            namespace: &'a str,
            key: &'a str,
        ) -> BoxFuture<'a, Result<Option<Vec<u8>>, StoreError>> {
            self.inner.take(namespace, key)
        }

        fn delete_namespace<'a>(
            &'a self,
            namespace: &'a str,
        ) -> BoxFuture<'a, Result<(), StoreError>> {
            self.inner.delete_namespace(namespace)
        }

        fn compare_and_swap<'a>(
            &'a self,
            namespace: &'a str,
            key: &'a str,
            expected: Option<&'a [u8]>,
            new: Option<&'a [u8]>,
        ) -> BoxFuture<'a, Result<bool, StoreError>> {
            self.inner.compare_and_swap(namespace, key, expected, new)
        }
    }

    fn make_session_record(
        did: &Did,
        dpop_key_id: &str,
        access_token: &str,
    ) -> crate::oauth::SessionRecord {
        let session: crate::oauth::Session = serde_json::from_value(serde_json::json!({
            "did": did,
            "access_token": access_token,
            "refresh_token": "refresh-tok",
            "created_at": 1_700_000_000_u64,
            "expires_in": 3600_u64,
            "scope": "atproto transition:generic"
        }))
        .unwrap();
        crate::oauth::SessionRecord {
            account: account(did.as_str()),
            session,
            dpop_key_id: dpop_key_id.to_owned(),
            dpop_jkt: "thumbprint".to_owned(),
        }
    }

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
    #[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
    async fn remove_account_deletes_real_session_and_pending_dpop_keys_and_surfaces_errors() {
        let alice: Did = ALICE.parse().unwrap();
        let committed_key_id = "random-committed-dpop-key-id-1234";
        let pending_key_id = "random-pending-dpop-key-id-5678";

        let backend = Arc::new(FailingDeleteSecretStore::new(Some(format!(
            "dpopKey.{committed_key_id}"
        ))));
        let store = SessionStore::new(backend.clone(), "acct-dpop").unwrap();
        let mgr = AccountManager::new(store.clone());

        let committed = make_session_record(&alice, committed_key_id, "jwt-committed");
        let pending = crate::storage::PendingRefresh {
            based_on: committed.generation(),
            record: make_session_record(&alice, pending_key_id, "jwt-pending"),
        };

        store
            .save_dpop_key(committed_key_id, &[11_u8; 32])
            .await
            .unwrap();
        store
            .save_dpop_key(pending_key_id, &[22_u8; 32])
            .await
            .unwrap();
        store
            .save_dpop_key(alice.as_str(), &[33_u8; 32])
            .await
            .unwrap();
        store.save_session(&committed).await.unwrap();
        store.save_pending_refresh(&pending).await.unwrap();
        mgr.add_account(&account(ALICE)).await.unwrap();

        // First removal fails while deleting the real committed DPoP key:
        // error MUST be surfaced, catalog entry MUST stay present, and committed session
        // MUST remain so retry can still locate `committed_key_id`, while independent keys
        // (pending key + legacy DID fallback key) are already erased.
        let err = mgr.remove_account(&alice).await.unwrap_err();
        assert!(matches!(
            err,
            AccountError::Store(StoreError::Unavailable(_))
        ));
        assert!(mgr.get_account(&alice).await.unwrap().is_some());
        assert!(
            store
                .get_dpop_key(committed_key_id)
                .await
                .unwrap()
                .is_some()
        );
        assert!(store.get_session(&alice).await.unwrap().is_some());
        assert!(store.get_dpop_key(pending_key_id).await.unwrap().is_none());
        assert!(store.get_pending_refresh(&alice).await.unwrap().is_none());
        assert!(store.get_dpop_key(alice.as_str()).await.unwrap().is_none());

        // Once the storage fault clears, retrying `remove_account` cleans up the remaining
        // real DPoP key, session, and account catalog entry completely.
        backend.clear_failure();
        mgr.remove_account(&alice).await.unwrap();
        assert!(
            store
                .get_dpop_key(committed_key_id)
                .await
                .unwrap()
                .is_none()
        );
        assert!(store.get_session(&alice).await.unwrap().is_none());
        assert!(mgr.get_account(&alice).await.unwrap().is_none());
    }
}
