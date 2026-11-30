use std::fmt;

use js_sys::{Array, Error as JsError, Function, Promise, Uint8Array};
use wasm_bindgen::{JsCast, JsValue};
use wasm_bindgen_futures::JsFuture;

use crate::rt::BoxFuture;

use super::{SecretStore, StoreError, validate_key, validate_namespace};

/// Browser storage backed by an embedder callback.
///
/// The callback accepts `(operation, namespace, key, value, nextValue)` and
/// returns the result directly or as a Promise:
/// - `get` and `take` return a `Uint8Array` or `null` for a missing item.
/// - `put`, `delete`, and `delete_namespace` resolve upon success.
/// - `compare_and_swap` receives `(operation, namespace, key, expected, new)`
///   where `expected` and `new` are `Uint8Array | null`, and returns a boolean
///   indicating whether the atomic swap committed (e.g. inside one IndexedDB
///   `readwrite` transaction or `navigator.locks` critical section). Returning
///   `undefined`/`null`/`"unsupported"` or rejecting with an error containing
///   `"unsupported"` maps to [`StoreError::Unsupported`] for backwards
///   compatibility with embedders that do not implement CAS yet.
///
/// Embedders can alternatively register a dedicated CAS callback via
/// [`Self::with_compare_and_swap`]. Implement `take` and `compare_and_swap` in
/// a single atomic transaction. The callback owns concurrency across browser
/// contexts.
pub struct CallbackSecretStore {
    dispatch: Function,
    compare_and_swap: Option<Function>,
}

impl CallbackSecretStore {
    pub fn new(dispatch: Function) -> Self {
        Self {
            dispatch,
            compare_and_swap: None,
        }
    }

    /// Registers a dedicated `(namespace, key, expected, new) -> boolean | Promise<boolean>`
    /// callback backing [`SecretStore::compare_and_swap`].
    #[must_use]
    pub fn with_compare_and_swap(mut self, compare_and_swap: Function) -> Self {
        self.compare_and_swap = Some(compare_and_swap);
        self
    }

    async fn call(
        &self,
        operation: &str,
        ns: &str,
        key: Option<&str>,
        value: Option<&[u8]>,
    ) -> Result<JsValue, StoreError> {
        validate_namespace(ns)?;
        if let Some(key) = key {
            validate_key(key)?;
        }

        let result = self
            .dispatch
            .call4(
                &JsValue::NULL,
                &operation.into(),
                &ns.into(),
                &key.map_or(JsValue::NULL, JsValue::from_str),
                &value.map_or(JsValue::NULL, |bytes| Uint8Array::from(bytes).into()),
            )
            .map_err(|_| StoreError::Unavailable("browser callback threw".into()))?;
        JsFuture::from(Promise::resolve(&result))
            .await
            .map_err(|_| StoreError::Unavailable("browser callback rejected".into()))
    }

    async fn call_cas(
        &self,
        ns: &str,
        key: &str,
        expected: Option<&[u8]>,
        new: Option<&[u8]>,
    ) -> Result<bool, StoreError> {
        validate_namespace(ns)?;
        validate_key(key)?;

        let expected_js = expected.map_or(JsValue::NULL, |bytes| Uint8Array::from(bytes).into());
        let new_js = new.map_or(JsValue::NULL, |bytes| Uint8Array::from(bytes).into());
        let raw = if let Some(ref cas) = self.compare_and_swap {
            cas.call4(
                &JsValue::NULL,
                &ns.into(),
                &key.into(),
                &expected_js,
                &new_js,
            )
        } else {
            let args = Array::new();
            args.push(&JsValue::from_str("compare_and_swap"));
            args.push(&JsValue::from_str(ns));
            args.push(&JsValue::from_str(key));
            args.push(&expected_js);
            args.push(&new_js);
            self.dispatch.apply(&JsValue::NULL, &args)
        }
        .map_err(|error| map_cas_js_error(&error))?;

        let resolved = JsFuture::from(Promise::resolve(&raw))
            .await
            .map_err(|error| map_cas_js_error(&error))?;

        if resolved.is_undefined()
            || resolved.is_null()
            || resolved
                .as_string()
                .is_some_and(|s| s.eq_ignore_ascii_case("unsupported"))
        {
            return Err(StoreError::Unsupported);
        }
        resolved.as_bool().ok_or_else(|| {
            StoreError::Corrupt(
                "browser callback compare_and_swap must return a boolean or null/undefined".into(),
            )
        })
    }

    async fn read(&self, op: &str, ns: &str, key: &str) -> Result<Option<Vec<u8>>, StoreError> {
        let result = self.call(op, ns, Some(key), None).await?;
        if result.is_null() {
            return Ok(None);
        }
        let bytes = result.dyn_into::<Uint8Array>().map_err(|_| {
            StoreError::Corrupt("browser callback must return bytes or null".into())
        })?;
        Ok(Some(bytes.to_vec()))
    }
}

fn map_cas_js_error(error: &JsValue) -> StoreError {
    let message = error.as_string().or_else(|| {
        error
            .dyn_ref::<JsError>()
            .and_then(|err| err.message().as_string())
    });
    if message
        .as_deref()
        .is_some_and(|text| text.to_ascii_lowercase().contains("unsupported"))
    {
        return StoreError::Unsupported;
    }
    StoreError::Unavailable("browser callback compare_and_swap failed".into())
}

impl fmt::Debug for CallbackSecretStore {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CallbackSecretStore")
            .finish_non_exhaustive()
    }
}

impl SecretStore for CallbackSecretStore {
    fn get<'a>(
        &'a self,
        ns: &'a str,
        key: &'a str,
    ) -> BoxFuture<'a, Result<Option<Vec<u8>>, StoreError>> {
        Box::pin(self.read("get", ns, key))
    }

    fn put<'a>(
        &'a self,
        ns: &'a str,
        key: &'a str,
        value: &'a [u8],
    ) -> BoxFuture<'a, Result<(), StoreError>> {
        Box::pin(async move {
            self.call("put", ns, Some(key), Some(value))
                .await
                .map(|_| ())
        })
    }

    fn delete<'a>(&'a self, ns: &'a str, key: &'a str) -> BoxFuture<'a, Result<(), StoreError>> {
        Box::pin(async move { self.call("delete", ns, Some(key), None).await.map(|_| ()) })
    }

    fn take<'a>(
        &'a self,
        ns: &'a str,
        key: &'a str,
    ) -> BoxFuture<'a, Result<Option<Vec<u8>>, StoreError>> {
        Box::pin(self.read("take", ns, key))
    }

    fn delete_namespace<'a>(&'a self, ns: &'a str) -> BoxFuture<'a, Result<(), StoreError>> {
        Box::pin(async move {
            self.call("delete_namespace", ns, None, None)
                .await
                .map(|_| ())
        })
    }

    fn compare_and_swap<'a>(
        &'a self,
        ns: &'a str,
        key: &'a str,
        expected: Option<&'a [u8]>,
        new: Option<&'a [u8]>,
    ) -> BoxFuture<'a, Result<bool, StoreError>> {
        Box::pin(self.call_cas(ns, key, expected, new))
    }
}

#[cfg(test)]
mod tests {
    use wasm_bindgen::prelude::*;

    use super::*;
    use crate::storage::contract_tests::secret_store_conformance;

    #[wasm_bindgen_test::wasm_bindgen_test]
    async fn callback_store_contract_and_compare_and_swap() {
        // Rust callback returning JavaScript promises, with one atomic map mutation per operation.
        let data =
            std::cell::RefCell::new(std::collections::HashMap::<(String, String), Vec<u8>>::new());
        let callback =
            Closure::<dyn FnMut(String, String, JsValue, JsValue, JsValue) -> Promise>::new(
                move |op: String,
                      ns: String,
                      key: JsValue,
                      value: JsValue,
                      next_value: JsValue|
                      -> Promise {
                    let mut values = data.borrow_mut();
                    let key = (ns.clone(), key.as_string().unwrap_or_default());
                    match op.as_str() {
                        "get" if key.1 == "fault" => {
                            Promise::reject(&JsValue::from_str("injected error"))
                        }
                        "get" => Promise::resolve(
                            &values
                                .get(&key)
                                .map_or(JsValue::NULL, |b| Uint8Array::from(b.as_slice()).into()),
                        ),
                        "take" => Promise::resolve(
                            &values
                                .remove(&key)
                                .map_or(JsValue::NULL, |b| Uint8Array::from(b.as_slice()).into()),
                        ),
                        "put" => {
                            values.insert(key, value.dyn_into::<Uint8Array>().unwrap().to_vec());
                            Promise::resolve(&JsValue::UNDEFINED)
                        }
                        "delete" => {
                            values.remove(&key);
                            Promise::resolve(&JsValue::UNDEFINED)
                        }
                        "delete_namespace" => {
                            values.retain(|(namespace, _), _| namespace != &ns);
                            Promise::resolve(&JsValue::UNDEFINED)
                        }
                        "compare_and_swap" => {
                            let expected = if value.is_null() || value.is_undefined() {
                                None
                            } else {
                                Some(value.dyn_into::<Uint8Array>().unwrap().to_vec())
                            };
                            let next = if next_value.is_null() || next_value.is_undefined() {
                                None
                            } else {
                                Some(next_value.dyn_into::<Uint8Array>().unwrap().to_vec())
                            };
                            if values.get(&key) != expected.as_ref() {
                                return Promise::resolve(&JsValue::from_bool(false));
                            }
                            match next {
                                Some(bytes) => {
                                    values.insert(key, bytes);
                                }
                                None => {
                                    values.remove(&key);
                                }
                            }
                            Promise::resolve(&JsValue::from_bool(true))
                        }
                        _ => Promise::reject(&JsValue::from_str("invalid operation")),
                    }
                },
            );
        let store = CallbackSecretStore::new(callback.as_ref().unchecked_ref::<Function>().clone());
        secret_store_conformance(&store).await;
        assert!(matches!(
            store.get("one", "fault").await,
            Err(StoreError::Unavailable(_))
        ));
        assert!(
            store
                .compare_and_swap("cas", "k", None, Some(b"v1"))
                .await
                .unwrap()
        );
        assert!(
            !store
                .compare_and_swap("cas", "k", None, Some(b"v2"))
                .await
                .unwrap()
        );
        assert!(
            store
                .compare_and_swap("cas", "k", Some(b"v1"), Some(b"v2"))
                .await
                .unwrap()
        );
        assert_eq!(
            store.get("cas", "k").await.unwrap().as_deref(),
            Some(b"v2".as_slice())
        );
        assert!(
            store
                .compare_and_swap("cas", "k", Some(b"v2"), None)
                .await
                .unwrap()
        );
        assert_eq!(store.get("cas", "k").await.unwrap(), None);

        // Legacy callback that does not support compare_and_swap returns Unsupported.
        let legacy = Closure::<dyn FnMut(String, String, JsValue, JsValue) -> Promise>::new(
            move |op: String, _ns: String, _key: JsValue, _value: JsValue| -> Promise {
                if op == "compare_and_swap" {
                    Promise::resolve(&JsValue::UNDEFINED)
                } else {
                    Promise::resolve(&JsValue::NULL)
                }
            },
        );
        let legacy_store =
            CallbackSecretStore::new(legacy.as_ref().unchecked_ref::<Function>().clone());
        assert_eq!(
            legacy_store
                .compare_and_swap("cas", "k", None, Some(b"v1"))
                .await,
            Err(StoreError::Unsupported)
        );
    }
}
