//! Inline-size budgets for the structs a timeline page is decoded into.
//!
//! Typed decode builds every struct on the stack and moves it into its parent
//! (and into `Vec` growth), so a multi-KB inline struct turns into memcpy and
//! stack-probe work on every post. The generator boxes struct fields whose
//! target def is large (see `compute_rust_boxed_fields` in
//! `generator/rust_type_converter.py`); these assertions keep that rule honest.
//! Bounds are for 64-bit targets.
#![cfg(all(
    feature = "app_bsky",
    feature = "com_atproto",
    target_pointer_width = "64"
))]

use petrel_api::generated::app::bsky::actor::defs::ProfileViewBasic;
use petrel_api::generated::app::bsky::feed::defs::{FeedViewPost, PostView, ReplyRef};
use std::mem::size_of;

#[test]
fn feed_view_post_stays_small() {
    let size = size_of::<FeedViewPost>();
    assert!(size < 600, "FeedViewPost is {size} bytes inline");
}

#[test]
fn post_view_stays_small() {
    let size = size_of::<PostView>();
    assert!(size < 512, "PostView is {size} bytes inline");
}

#[test]
fn reply_ref_stays_small() {
    let size = size_of::<ReplyRef>();
    assert!(size < 256, "ReplyRef is {size} bytes inline");
}

#[test]
fn profile_view_basic_stays_small() {
    let size = size_of::<ProfileViewBasic>();
    assert!(size < 512, "ProfileViewBasic is {size} bytes inline");
}
