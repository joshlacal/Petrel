#![forbid(unsafe_code)]

//! Atmosphere Groups (`org.atgrp.*` / `bluesky-social/group-host` v0.16.0)
//! Lexicon overlay and [`GroupHostClient`] for Petrel.
//!
//! By default, [`generated`] exposes the 32 public Atmosphere Groups spec
//! lexicons (`org.atgrp.*` and `org.atgrp.mod.*`) plus shared view definitions
//! in `org.atgrp.internal.defs`. Enable the `internal` Cargo feature to also
//! expose the 65 host-specific `org.atgrp.internal.*` endpoint modules.

#[allow(
    clippy::all,
    clippy::pedantic,
    missing_debug_implementations,
    unreachable_pub,
    rustdoc::bare_urls,
    rustdoc::broken_intra_doc_links,
    rustdoc::invalid_html_tags
)]
#[rustfmt::skip]
pub mod generated;

pub mod admission;
pub mod client;
pub mod error;
pub mod policy;

pub use admission::{
    DEFAULT_ADMISSION_LIFETIME, FounderAdmissionRequest, MAX_ADMISSION_LIFETIME,
    REDEEM_ADMISSION_NSID, console_admission_url, create_founder_admission,
};
pub use client::{
    DEFAULT_DID_VERIFICATION_DELAYS, GET_ACTOR_GROUPS_NSID, GET_GROUP_AUTH_NSID, GET_GROUP_NSID,
    GROUP_SERVICE_FRAGMENT, GetActorGroupsResponse, GetGroupAuthResponse, GetGroupResponse,
    GroupCallAuth, GroupHostClient, GroupHostConfig, GroupSession, LIST_MEMBERS_NSID,
    LIST_SPACE_RECORDS_NSID, ListMembersResponse, ListSpaceRecordsParams, ListSpaceRecordsResponse,
    PROVISION_GROUP_NSID, ProvisionGroupRequest, ProvisionedGroup, RedeemAdmissionResponse,
    SpaceRecordEntry,
};
pub use error::GroupHostError;
pub use policy::{OrgAtgrpPolicy, OrgAtgrpPolicyBuilder, OrgAtgrpRoleGrant, PolicyBuildError};
