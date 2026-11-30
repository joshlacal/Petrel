use std::{
    collections::BTreeMap,
    future::poll_fn,
    sync::{
        Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    task::{Poll, Waker},
};

use petrel_core::Did;

/// Errors raised during account-switch coordination.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum AccountSwitchError {
    /// Another account switch is already in progress.
    #[error("another account switch is already in progress")]
    SwitchInProgress,
    /// Failed to synchronize state across components.
    #[error("failed to synchronize account state: {0}")]
    FailedToSynchronizeState(String),
    /// Failed to load or update account metadata.
    #[error("failed to load account metadata: {0}")]
    FailedToLoadMetadata(String),
    /// Invalid DPoP key binding detected during switch.
    #[error("invalid DPoP key binding detected")]
    InvalidDPoP,
}

/// RAII guard releasing an [`AccountSwitchCoordinator`] slot on drop, panic, or cancellation.
#[must_use = "dropping AccountSwitchGuard immediately releases the account switch lock"]
#[derive(Debug)]
pub struct AccountSwitchGuard<'a> {
    coordinator: &'a AccountSwitchCoordinator,
    released: bool,
}

impl AccountSwitchGuard<'_> {
    /// Marks the active account switch complete and releases the lock immediately.
    pub fn complete(mut self) {
        self.released = true;
        self.coordinator.complete_account_switch();
    }
}

impl Drop for AccountSwitchGuard<'_> {
    fn drop(&mut self) {
        if !self.released {
            self.coordinator.complete_account_switch();
        }
    }
}

/// Single-flight coordinator serializing account switch transitions across async callers.
#[derive(Debug, Default)]
pub struct AccountSwitchCoordinator {
    in_progress: AtomicBool,
    next_waiter_id: AtomicU64,
    waiters: Mutex<BTreeMap<u64, Waker>>,
}

impl AccountSwitchCoordinator {
    /// Creates a new coordinator with no active switch.
    #[must_use]
    pub const fn new() -> Self {
        Self {
            in_progress: AtomicBool::new(false),
            next_waiter_id: AtomicU64::new(1),
            waiters: Mutex::new(BTreeMap::new()),
        }
    }

    /// Returns `true` if an account switch is currently underway.
    #[must_use]
    pub fn is_account_switch_in_progress(&self) -> bool {
        self.in_progress.load(Ordering::SeqCst)
    }

    /// Acquires the switch slot or fails with [`AccountSwitchError::SwitchInProgress`].
    ///
    /// Prefer [`Self::begin_account_switch_guard`] so panics and future cancellations release
    /// the slot automatically.
    pub fn begin_account_switch(
        &self,
        _from_did: Option<&Did>,
        _to_did: &Did,
    ) -> Result<(), AccountSwitchError> {
        self.try_acquire_raw()
    }

    /// Acquires the switch slot as an RAII [`AccountSwitchGuard`] or fails immediately with
    /// [`AccountSwitchError::SwitchInProgress`].
    pub fn begin_account_switch_guard(
        &self,
        _from_did: Option<&Did>,
        _to_did: &Did,
    ) -> Result<AccountSwitchGuard<'_>, AccountSwitchError> {
        self.try_acquire_raw()?;
        Ok(AccountSwitchGuard {
            coordinator: self,
            released: false,
        })
    }

    /// Waits for any in-flight account mutation or switch to finish, then acquires an exclusive
    /// RAII [`AccountSwitchGuard`] for the caller's transition.
    pub async fn lock_transition(&self) -> AccountSwitchGuard<'_> {
        loop {
            if self.try_acquire_raw().is_ok() {
                return AccountSwitchGuard {
                    coordinator: self,
                    released: false,
                };
            }
            self.wait_for_switch_to_complete().await;
        }
    }

    fn try_acquire_raw(&self) -> Result<(), AccountSwitchError> {
        self.in_progress
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .map(|_| ())
            .map_err(|_| AccountSwitchError::SwitchInProgress)
    }

    /// Marks the active account switch complete and wakes all waiting tasks.
    pub fn complete_account_switch(&self) {
        self.in_progress.store(false, Ordering::SeqCst);
        let waiters = {
            let mut guard = self
                .waiters
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            std::mem::take(&mut *guard)
        };
        for (_, waker) in waiters {
            waker.wake();
        }
    }

    /// Releases the switch lock after an error, allowing callers to proceed.
    pub fn handle_switch_error(&self, _error: &dyn std::fmt::Display) {
        self.complete_account_switch();
    }

    /// Suspends until any active account switch completes.
    pub async fn wait_for_switch_to_complete(&self) {
        struct WaiterCleanup<'a> {
            waiters: &'a Mutex<BTreeMap<u64, Waker>>,
            id: u64,
        }
        impl Drop for WaiterCleanup<'_> {
            fn drop(&mut self) {
                let mut guard = self
                    .waiters
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                guard.remove(&self.id);
            }
        }

        let waiter_id = self.next_waiter_id.fetch_add(1, Ordering::Relaxed);
        let cleanup = WaiterCleanup {
            waiters: &self.waiters,
            id: waiter_id,
        };
        poll_fn(|cx| {
            if !self.in_progress.load(Ordering::SeqCst) {
                return Poll::Ready(());
            }
            let mut guard = self
                .waiters
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if !self.in_progress.load(Ordering::SeqCst) {
                guard.remove(&cleanup.id);
                return Poll::Ready(());
            }
            guard.insert(cleanup.id, cx.waker().clone());
            Poll::Pending
        })
        .await;
    }
}

#[cfg(test)]
mod tests {
    use std::{
        future::Future,
        pin::pin,
        task::{Context, Waker},
    };

    use super::*;

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
    async fn guard_releases_on_drop_and_waiters_do_not_duplicate_or_leak() {
        let coord = AccountSwitchCoordinator::new();
        let did: Did = "did:plc:coord1111111111111111111".parse().unwrap();
        {
            let guard = coord.begin_account_switch_guard(None, &did).unwrap();
            assert!(coord.is_account_switch_in_progress());
            assert_eq!(
                coord.begin_account_switch_guard(None, &did).unwrap_err(),
                AccountSwitchError::SwitchInProgress
            );

            // Poll a waiting future multiple times, then cancel it; map should
            // keep at most one entry while live and zero once dropped.
            {
                let mut wait = pin!(coord.wait_for_switch_to_complete());
                let waker = Waker::noop();
                let mut cx = Context::from_waker(waker);
                assert!(wait.as_mut().poll(&mut cx).is_pending());
                assert!(wait.as_mut().poll(&mut cx).is_pending());
                assert_eq!(coord.waiters.lock().unwrap().len(), 1);
            }
            assert!(coord.waiters.lock().unwrap().is_empty());
            drop(guard);
        }
        assert!(!coord.is_account_switch_in_progress());
        let transition = coord.lock_transition().await;
        assert!(coord.is_account_switch_in_progress());
        transition.complete();
        assert!(!coord.is_account_switch_in_progress());
    }
}
