//! Windows `FileSecretStore` directory backend backed by the workspace's
//! internal `petrel-win-acl` Win32 wrapper crate (`OA-02`).
//!
//! `petrel` itself retains workspace-wide `unsafe_code = "forbid"`; all Win32
//! security-descriptor and NT handle-relative FFI calls are isolated inside
//! `petrel-win-acl` (which enforces `unsafe_code = "deny"` and
//! `clippy::undocumented_unsafe_blocks = "deny"`).
//!
//! # Guarantees
//! - **Local drive paths only**: accepts only `C:\...` or `\\?\C:\...` paths
//!   and rejects UNC shares, device namespaces (`\\.\`), non-disk verbatim
//!   prefixes (`\\?\GLOBALROOT\...`, `\\?\Volume{guid}\...`), drive-relative
//!   paths, `..`, NULs, and NTFS Alternate Data Streams (ADS).
//! - **Handle-relative traversal and ancestor pinning**: opens `\\?\X:\` and
//!   walks every path component handle-relative via `NtCreateFile` with
//!   `FILE_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT` and `SecurityAnonymous`,
//!   holding every walked ancestor below the drive root without
//!   `FILE_SHARE_DELETE` so no ancestor can be renamed, deleted, or swapped
//!   with a junction while the store is open.
//! - **Private `SE_DACL_PROTECTED` creation**: creates missing directory
//!   components, entry files, and `.petrel-lock` with `SE_DACL_PROTECTED`
//!   DACLs granting `FILE_ALL_ACCESS` exclusively to `TokenUser` (and
//!   `TokenOwner` when distinct, such as elevated/CI tokens), blocking
//!   inherited parent ACEs.
//! - **Owner-SID, DACL, and handle-state verification**: re-checks the pinned
//!   store directory handle and every opened/created child file handle via
//!   `GetFileInformationByHandle`, `GetFileInformationByHandleEx(FileStandardInfo)`
//!   (`!DeletePending`, non-reparse, non-device), and `GetSecurityInfo` (owner
//!   must be `TokenUser` or `TokenOwner`; DACL must be present and non-null;
//!   every allow ACE must name only `TokenUser`, `TokenOwner`,
//!   `NT AUTHORITY\SYSTEM`, or `BUILTIN\Administrators`; unknown allow ACE
//!   types fail closed).
//! - **Zero path-based child operations**: `lock`, `names` (via a fresh
//!   reopened directory handle so concurrent scans never share a cursor),
//!   `read_file`, `create_file`, `rename` (`FileRenameInformationEx` with POSIX
//!   replace semantics + `FileRenameInformation` fallback), `link`
//!   (`FileLinkInformation`, `ReplaceIfExists = false`), and `remove`
//!   (`FileDispositionInformationEx` with POSIX unlink semantics +
//!   `FileDispositionInformation` fallback) all operate directly relative to
//!   the pinned directory handle.
//!
//! # Platform note
//! - File data is flushed before atomic rename, while Windows does not expose
//!   an explicit directory metadata fsync.
//! - End-to-end runtime verification on a live Windows host is covered by the
//!   `windows` job in `.github/workflows/rust.yml` and must pass in CI prior to
//!   publishing the Rust SDK for Windows.

use std::fs::File;
use std::io;
use std::path::Path;

use petrel_win_acl::PrivateDirectory;

use super::validate_entry_filename;

pub(super) struct Directory(PrivateDirectory);

impl Directory {
    pub(super) fn open(path: &Path) -> io::Result<Self> {
        PrivateDirectory::open(path).map(Self)
    }

    pub(super) fn lock(&self) -> io::Result<File> {
        let lock_name = ".petrel-lock";
        validate_entry_filename(lock_name)?;
        let file = self.0.open_lock_file(lock_name)?;
        fs4::FileExt::lock(&file)?;
        Ok(file)
    }

    pub(super) fn names(&self) -> io::Result<Vec<String>> {
        self.0.names()
    }

    pub(super) fn read_file(&self, name: &str) -> io::Result<Option<File>> {
        validate_entry_filename(name)?;
        self.0.read_file(name)
    }

    pub(super) fn create_file(&self, name: &str) -> io::Result<File> {
        validate_entry_filename(name)?;
        self.0.create_file(name)
    }

    pub(super) fn rename(&self, source: &str, target: &str) -> io::Result<()> {
        validate_entry_filename(source)?;
        validate_entry_filename(target)?;
        self.0.rename(source, target)
    }

    pub(super) fn link(&self, source: &str, target: &str) -> io::Result<()> {
        validate_entry_filename(source)?;
        validate_entry_filename(target)?;
        self.0.link(source, target)
    }

    pub(super) fn remove(&self, name: &str) -> io::Result<bool> {
        validate_entry_filename(name)?;
        self.0.remove(name)
    }

    // File data is flushed before replacement. Windows has no directory fsync API.
    #[allow(clippy::unnecessary_wraps, clippy::unused_self)]
    pub(super) fn sync(&self) -> io::Result<()> {
        Ok(())
    }
}
