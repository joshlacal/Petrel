//! [`Map`]: the string-keyed object of the data model.
//!
//! A [`Value::Object`] holds its fields in a flat vector in the order they
//! were read. Decoders push fields without sorting or allocating tree nodes,
//! which is most of what an object used to cost to decode. Order is still
//! not part of the value:
//!
//! - equality ignores it (two maps are equal when they hold the same keys
//!   with equal values);
//! - every encoder that has a defined key order sorts at write time: DAG-CBOR
//!   in canonical length-then-bytes order, JSON (plain and canonical) in byte
//!   order, which is what the earlier `BTreeMap` representation produced;
//! - [`Debug`](fmt::Debug) prints fields in byte order too.
//!
//! Iteration ([`Map::iter`], [`Map::keys`], `for (k, v) in &map`) follows
//! insertion order. Code that needs byte order asks for
//! [`Map::sorted_entries`].
//!
//! A map never holds a key twice: [`Map::insert`] replaces in place, and the
//! decoders refuse a repeated key exactly as before.

use std::collections::{BTreeMap, HashMap};
use std::fmt;

use crate::value::Value;

/// Above this many fields, uniqueness checks during a build switch from a
/// linear scan to a hash index, so a hostile object with very many keys stays
/// linear-time.
const INDEX_THRESHOLD: usize = 32;

/// The fields of a [`Value::Object`]: string keys, each at most once, in the
/// order they were added. See the [module docs](self).
#[derive(Clone, Default)]
pub struct Map {
    entries: Vec<(String, Value)>,
}

/// Borrowing iterator over a [`Map`], in insertion order.
pub type Iter<'a> = std::iter::Map<std::slice::Iter<'a, (String, Value)>, EntryRef>;
/// Mutable iterator over a [`Map`], in insertion order.
pub type IterMut<'a> = std::iter::Map<std::slice::IterMut<'a, (String, Value)>, EntryMut>;
/// Owning iterator over a [`Map`], in insertion order.
pub type IntoIter = std::vec::IntoIter<(String, Value)>;

#[doc(hidden)]
pub type EntryRef = for<'a> fn(&'a (String, Value)) -> (&'a String, &'a Value);
#[doc(hidden)]
pub type EntryMut = for<'a> fn(&'a mut (String, Value)) -> (&'a String, &'a mut Value);

fn entry_ref(entry: &(String, Value)) -> (&String, &Value) {
    (&entry.0, &entry.1)
}

fn entry_mut(entry: &mut (String, Value)) -> (&String, &mut Value) {
    (&entry.0, &mut entry.1)
}

impl Map {
    /// An empty map.
    pub const fn new() -> Self {
        Self {
            entries: Vec::new(),
        }
    }

    /// An empty map with room for `capacity` fields.
    pub fn with_capacity(capacity: usize) -> Self {
        Self {
            entries: Vec::with_capacity(capacity),
        }
    }

    /// The number of fields.
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    /// Whether the map has no fields.
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    fn position(&self, key: &str) -> Option<usize> {
        self.entries.iter().position(|(k, _)| k == key)
    }

    /// The value at `key`.
    pub fn get(&self, key: &str) -> Option<&Value> {
        self.entries.iter().find(|(k, _)| k == key).map(|(_, v)| v)
    }

    /// The key and value at `key`.
    pub fn get_key_value(&self, key: &str) -> Option<(&String, &Value)> {
        self.entries.iter().find(|(k, _)| k == key).map(entry_ref)
    }

    /// The value at `key`, mutably.
    pub fn get_mut(&mut self, key: &str) -> Option<&mut Value> {
        self.entries
            .iter_mut()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v)
    }

    /// Whether `key` is present.
    pub fn contains_key(&self, key: &str) -> bool {
        self.position(key).is_some()
    }

    /// Sets `key` to `value`, returning the value it replaces. A new key goes
    /// at the end; an existing one keeps its place.
    pub fn insert(&mut self, key: String, value: Value) -> Option<Value> {
        if let Some(index) = self.position(&key) {
            return Some(std::mem::replace(&mut self.entries[index].1, value));
        }
        self.entries.push((key, value));
        None
    }

    /// Removes `key`, keeping the order of the other fields.
    pub fn remove(&mut self, key: &str) -> Option<Value> {
        self.remove_entry(key).map(|(_, v)| v)
    }

    /// Removes `key` and returns it with its value, keeping the order of the
    /// other fields.
    pub fn remove_entry(&mut self, key: &str) -> Option<(String, Value)> {
        let index = self.position(key)?;
        Some(self.entries.remove(index))
    }

    /// Removes `key`, moving the last field into its place. Cheaper than
    /// [`remove`](Self::remove) when order no longer matters.
    pub fn swap_remove(&mut self, key: &str) -> Option<Value> {
        let index = self.position(key)?;
        Some(self.entries.swap_remove(index).1)
    }

    /// Keeps only the fields for which `keep` returns `true`.
    pub fn retain(&mut self, mut keep: impl FnMut(&String, &mut Value) -> bool) {
        self.entries.retain_mut(|(k, v)| keep(k, v));
    }

    /// Removes every field.
    pub fn clear(&mut self) {
        self.entries.clear();
    }

    /// Fields in insertion order.
    pub fn iter(&self) -> Iter<'_> {
        self.entries.iter().map(entry_ref as EntryRef)
    }

    /// Fields in insertion order, values mutable.
    pub fn iter_mut(&mut self) -> IterMut<'_> {
        self.entries.iter_mut().map(entry_mut as EntryMut)
    }

    /// Keys in insertion order.
    pub fn keys(&self) -> impl DoubleEndedIterator<Item = &String> + ExactSizeIterator + Clone {
        self.entries.iter().map(|(k, _)| k)
    }

    /// Values in insertion order.
    pub fn values(&self) -> impl DoubleEndedIterator<Item = &Value> + ExactSizeIterator + Clone {
        self.entries.iter().map(|(_, v)| v)
    }

    /// Values in insertion order, mutable.
    pub fn values_mut(
        &mut self,
    ) -> impl DoubleEndedIterator<Item = &mut Value> + ExactSizeIterator {
        self.entries.iter_mut().map(|(_, v)| v)
    }

    /// Owned keys in insertion order.
    pub fn into_keys(self) -> impl DoubleEndedIterator<Item = String> + ExactSizeIterator {
        self.entries.into_iter().map(|(k, _)| k)
    }

    /// Owned values in insertion order.
    pub fn into_values(self) -> impl DoubleEndedIterator<Item = Value> + ExactSizeIterator {
        self.entries.into_iter().map(|(_, v)| v)
    }

    /// Fields sorted by key in byte order: the order a `BTreeMap` iterates
    /// in, and the order JSON is written in.
    pub fn sorted_entries(&self) -> Vec<(&String, &Value)> {
        let mut entries: Vec<_> = self.iter().collect();
        if entries.len() > 1 {
            entries.sort_unstable_by(|a, b| a.0.cmp(b.0));
        }
        entries
    }

    /// The fields as a `BTreeMap`.
    pub fn into_btree_map(self) -> BTreeMap<String, Value> {
        self.entries.into_iter().collect()
    }

    /// Fields as a slice in insertion order.
    pub fn as_slice(&self) -> &[(String, Value)] {
        &self.entries
    }

    /// Appends a field whose key the caller has already checked is absent,
    /// without looking. For decoders that prove uniqueness another way, such
    /// as DAG-CBOR's strictly increasing key order. A repeated key breaks the
    /// map's invariant (lookups see the first, equality may misjudge), so
    /// debug builds assert the key is new; use [`insert`](Self::insert) when
    /// unsure.
    ///
    /// Hidden from the documentation: it exists for the decoders in this
    /// workspace, and the encoders do not check for repeated keys.
    #[doc(hidden)]
    pub fn push_unchecked(&mut self, key: String, value: Value) {
        debug_assert!(!self.contains_key(&key), "duplicate key {key:?}");
        self.entries.push((key, value));
    }

    fn from_unique_entries(entries: Vec<(String, Value)>) -> Self {
        Self { entries }
    }
}

/// Builds a [`Map`] one field at a time while keeping keys unique in linear
/// time: a scan for small maps, a hash index once the map grows past 32
/// fields.
#[derive(Debug, Default)]
pub struct MapBuilder {
    map: Map,
    index: Option<HashMap<String, usize>>,
}

impl MapBuilder {
    /// An empty builder.
    pub fn new() -> Self {
        Self::default()
    }

    /// Continues building from an existing map.
    pub fn from_map(map: Map) -> Self {
        let mut builder = Self { map, index: None };
        builder.ensure_index();
        builder
    }

    fn ensure_index(&mut self) {
        if self.index.is_none() && self.map.len() >= INDEX_THRESHOLD {
            self.index = Some(
                self.map
                    .entries
                    .iter()
                    .enumerate()
                    .map(|(i, (k, _))| (k.clone(), i))
                    .collect(),
            );
        }
    }

    fn position(&self, key: &str) -> Option<usize> {
        match &self.index {
            Some(index) => index.get(key).copied(),
            None => self.map.position(key),
        }
    }

    /// Whether `key` is already present.
    pub fn contains_key(&self, key: &str) -> bool {
        self.position(key).is_some()
    }

    /// The number of fields so far.
    pub fn len(&self) -> usize {
        self.map.len()
    }

    /// Whether no field has been added yet.
    pub fn is_empty(&self) -> bool {
        self.map.is_empty()
    }

    /// Adds a field whose key the caller has checked with
    /// [`contains_key`](Self::contains_key).
    pub fn push_new(&mut self, key: String, value: Value) {
        if let Some(index) = &mut self.index {
            index.insert(key.clone(), self.map.entries.len());
        }
        self.map.entries.push((key, value));
        self.ensure_index();
    }

    /// Adds a field, or returns it back if the key is already present.
    pub fn try_push(&mut self, key: String, value: Value) -> Result<(), (String, Value)> {
        if self.contains_key(&key) {
            return Err((key, value));
        }
        self.push_new(key, value);
        Ok(())
    }

    /// Sets a field, replacing any earlier value for the key in place.
    pub fn insert(&mut self, key: String, value: Value) -> Option<Value> {
        if let Some(index) = self.position(&key) {
            return Some(std::mem::replace(&mut self.map.entries[index].1, value));
        }
        self.push_new(key, value);
        None
    }

    /// The finished map.
    pub fn finish(self) -> Map {
        self.map
    }
}

/// Order-independent: equal when both hold the same keys with equal values.
impl PartialEq for Map {
    fn eq(&self, other: &Self) -> bool {
        if self.len() != other.len() {
            return false;
        }
        if self
            .entries
            .iter()
            .zip(&other.entries)
            .all(|((ka, _), (kb, _))| ka == kb)
        {
            return self
                .entries
                .iter()
                .zip(&other.entries)
                .all(|((_, va), (_, vb))| va == vb);
        }
        if self.len() <= INDEX_THRESHOLD {
            return self.keys().all(|k| other.contains_key(k))
                && self.iter().all(|(k, v)| other.get(k) == Some(v));
        }
        let left = self.sorted_entries();
        let right = other.sorted_entries();
        left.iter().zip(&right).all(|((ka, _), (kb, _))| ka == kb)
            && left
                .into_iter()
                .zip(right)
                .all(|((_, va), (_, vb))| va == vb)
    }
}

impl Eq for Map {}

/// Prints fields in byte order, as the earlier `BTreeMap` did.
impl fmt::Debug for Map {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_map().entries(self.sorted_entries()).finish()
    }
}

impl std::ops::Index<&str> for Map {
    type Output = Value;

    fn index(&self, key: &str) -> &Value {
        self.get(key).expect("no entry found for key")
    }
}

/// Later duplicates replace earlier ones, as collecting into a `BTreeMap` did.
impl FromIterator<(String, Value)> for Map {
    fn from_iter<I: IntoIterator<Item = (String, Value)>>(iter: I) -> Self {
        let mut builder = MapBuilder::new();
        for (key, value) in iter {
            builder.insert(key, value);
        }
        builder.finish()
    }
}

impl Extend<(String, Value)> for Map {
    fn extend<I: IntoIterator<Item = (String, Value)>>(&mut self, iter: I) {
        let mut builder = MapBuilder::from_map(std::mem::take(self));
        for (key, value) in iter {
            builder.insert(key, value);
        }
        *self = builder.finish();
    }
}

impl From<BTreeMap<String, Value>> for Map {
    fn from(map: BTreeMap<String, Value>) -> Self {
        Self::from_unique_entries(map.into_iter().collect())
    }
}

impl From<Map> for BTreeMap<String, Value> {
    fn from(map: Map) -> Self {
        map.into_btree_map()
    }
}

impl<const N: usize> From<[(String, Value); N]> for Map {
    fn from(entries: [(String, Value); N]) -> Self {
        entries.into_iter().collect()
    }
}

impl IntoIterator for Map {
    type Item = (String, Value);
    type IntoIter = IntoIter;

    fn into_iter(self) -> IntoIter {
        self.entries.into_iter()
    }
}

impl<'a> IntoIterator for &'a Map {
    type Item = (&'a String, &'a Value);
    type IntoIter = Iter<'a>;

    fn into_iter(self) -> Iter<'a> {
        self.iter()
    }
}

impl<'a> IntoIterator for &'a mut Map {
    type Item = (&'a String, &'a mut Value);
    type IntoIter = IterMut<'a>;

    fn into_iter(self) -> IterMut<'a> {
        self.iter_mut()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(text: &str) -> Value {
        Value::String(text.to_owned())
    }

    #[test]
    fn equality_ignores_insertion_order() {
        let ab: Map = [("a".to_owned(), s("1")), ("b".to_owned(), s("2"))].into();
        let ba: Map = [("b".to_owned(), s("2")), ("a".to_owned(), s("1"))].into();
        assert_eq!(ab, ba);
        assert_eq!(Value::Object(ab.clone()), Value::Object(ba));
        let other: Map = [("a".to_owned(), s("1")), ("b".to_owned(), s("3"))].into();
        assert_ne!(ab, other);
    }

    #[test]
    fn equality_ignores_order_past_the_index_threshold() {
        let forward: Map = (0..100)
            .map(|i| (format!("k{i}"), Value::Integer(i)))
            .collect();
        let backward: Map = (0..100)
            .rev()
            .map(|i| (format!("k{i}"), Value::Integer(i)))
            .collect();
        assert_eq!(forward, backward);
        let mut changed = backward.clone();
        changed.insert("k50".to_owned(), Value::Null);
        assert_ne!(forward, changed);
    }

    #[test]
    fn insert_replaces_in_place_and_collect_keeps_the_last_value() {
        let mut map = Map::new();
        assert_eq!(map.insert("b".to_owned(), s("1")), None);
        map.insert("a".to_owned(), s("2"));
        assert_eq!(map.insert("b".to_owned(), s("3")), Some(s("1")));
        assert_eq!(
            map.keys().map(String::as_str).collect::<Vec<_>>(),
            ["b", "a"]
        );
        let collected: Map = [("x".to_owned(), s("1")), ("x".to_owned(), s("2"))]
            .into_iter()
            .collect();
        assert_eq!(collected.len(), 1);
        assert_eq!(collected["x"], s("2"));
    }

    #[test]
    fn builder_refuses_duplicates_on_both_sides_of_the_threshold() {
        let mut builder = MapBuilder::new();
        for i in 0..200 {
            builder
                .try_push(format!("k{i}"), Value::Integer(i))
                .unwrap();
            assert!(builder.try_push(format!("k{i}"), Value::Null).is_err());
            assert!(builder.try_push("k0".to_owned(), Value::Null).is_err());
        }
        assert_eq!(builder.finish().len(), 200);
    }

    #[test]
    fn debug_prints_in_byte_order() {
        let map: Map = [("b".to_owned(), s("2")), ("a".to_owned(), s("1"))].into();
        assert_eq!(
            format!("{map:?}"),
            r#"{"a": String("1"), "b": String("2")}"#
        );
    }

    #[test]
    fn deep_nested_maps_with_leaf_difference_compare_in_linear_time() {
        fn nested_single_key(depth: usize, leaf: i64) -> Value {
            let mut current = Value::Integer(leaf);
            for _ in 0..depth {
                let mut map = Map::new();
                map.insert("a".to_owned(), current);
                current = Value::Object(map);
            }
            current
        }

        fn nested_reordered_two_key(depth: usize, leaf: i64, reverse: bool) -> Value {
            let mut current = Value::Integer(leaf);
            for _ in 0..depth {
                let entries = if reverse {
                    [("z".to_owned(), Value::Null), ("a".to_owned(), current)]
                } else {
                    [("a".to_owned(), current), ("z".to_owned(), Value::Null)]
                };
                current = Value::Object(entries.into());
            }
            current
        }

        let start = std::time::Instant::now();
        let left = nested_single_key(64, 1);
        let right_diff = nested_single_key(64, 2);
        let right_same = nested_single_key(64, 1);
        assert_ne!(left, right_diff);
        assert_eq!(left, right_same);

        let reordered_left = nested_reordered_two_key(64, 1, false);
        let reordered_diff = nested_reordered_two_key(64, 2, true);
        let reordered_same = nested_reordered_two_key(64, 1, true);
        assert_ne!(reordered_left, reordered_diff);
        assert_eq!(reordered_left, reordered_same);
        assert!(
            start.elapsed() < std::time::Duration::from_secs(1),
            "depth-64 map comparison took {:?}",
            start.elapsed()
        );
    }
}
