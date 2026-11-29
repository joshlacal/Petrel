//! Windows `FileSecretStore` directory backend (pure safe Rust under workspace
//! `unsafe_code = "forbid"`).
//!
//! # What this backend does
//! - Accepts only drive-letter paths (`C:\...` or `\\?\C:\...`). UNC shares, the device
//!   namespace (`\\.\`), `\\?\GLOBALROOT\...`, `\\?\Volume{guid}\...` and every other
//!   verbatim prefix are rejected.
//! - Walks every path component from the root, rejecting `..`, symlinks and NTFS reparse points,
//!   and opens each walked component with `FILE_LIST_DIRECTORY | FILE_TRAVERSE |
//!   FILE_READ_ATTRIBUTES`, `FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT`,
//!   `SECURITY_ANONYMOUS` and a share mode without `FILE_SHARE_DELETE`. Because these handles
//!   carry data access, the share mode participates in Windows sharing checks, so while the
//!   store is open nobody can open the store directory or any walked ancestor for `DELETE`,
//!   which is what renaming, deleting or replacing it (for example with a junction) requires.
//!   All of these handles are kept for the lifetime of the [`Directory`]. Consequence: while a
//!   store is open, the store directory and its ancestors (below the drive root) cannot be
//!   renamed or deleted by any process, and opening one of them fails if another process
//!   already holds it open for `DELETE`.
//! - Validates single-component entry names (rejecting path separators, `:`, NUL, `.`, and `..`)
//!   to block traversal and NTFS Alternate Data Streams (ADS).
//! - Applies `FILE_FLAG_OPEN_REPARSE_POINT`, `SECURITY_ANONYMOUS`, restrictive `share_mode`,
//!   and handle-based `File::metadata()` checks across `open`, `lock`, `names`, `read_file`,
//!   `create_file`, `rename`, `link`, and `remove`.
//!
//! # What this backend does NOT do (OA-02 remains open on Windows)
//! - **No owner-SID or DACL verification.** Safe `std` exposes no Win32 security-descriptor
//!   APIs (`GetSecurityInfo`, `SECURITY_ATTRIBUTES`, protected DACLs), and the workspace forbids
//!   `unsafe`, so the backend never checks who owns the store directory or entry files, nor who
//!   may read or write them, and creates them with inherited ACLs. Closing this needs a
//!   workspace-approved Win32 FFI wrapper.
//! - **No handle-relative operations.** Entry files are opened, renamed, linked and removed by
//!   full path, not relative to the pinned directory handle (`NtCreateFile` with
//!   `RootDirectory` / `SetFileInformationByHandle` also need FFI). The pinned handles stop the
//!   directory chain being renamed or swapped, but they do not stop an attacker who can already
//!   write inside the store directory.
//! - **Identity re-checks are weak.** [`Directory`] re-validates the store directory by
//!   reopening the path and comparing creation time with the pinned handle. Creation time can
//!   be set by anyone with write-attributes access to the directory (including its owner), so
//!   this detects accidental replacement, not a deliberate attacker.
//!
//! The store is therefore only safe on Windows inside a directory whose ACL already restricts
//! access to the current user (for example a directory under `%LOCALAPPDATA%` or
//! `%USERPROFILE%` that has not been shared), on a local NTFS volume.

use std::fs::{self, File, Metadata, OpenOptions};
use std::io::{self, ErrorKind};
use std::os::windows::fs::{MetadataExt as _, OpenOptionsExt as _};
use std::path::{Component, Path, PathBuf, Prefix};

use super::{optional, validate_entry_filename};

// Win32 access, share, SQOS, flag, and attribute constants.
const FILE_LIST_DIRECTORY: u32 = 0x0000_0001;
const FILE_TRAVERSE: u32 = 0x0000_0020;
const FILE_READ_ATTRIBUTES: u32 = 0x0000_0080;
const FILE_SHARE_READ: u32 = 0x0000_0001;
const FILE_SHARE_WRITE: u32 = 0x0000_0002;
const FILE_SHARE_DELETE: u32 = 0x0000_0004;
const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x0200_0000;
const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x0000_0010;
const FILE_ATTRIBUTE_DEVICE: u32 = 0x0000_0040;
const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0000_0400;
const SECURITY_ANONYMOUS: u32 = 0x0000_0000;

pub(super) struct Directory {
    path: PathBuf,
    handle: File,
    /// Handles on every walked ancestor, held for the store's lifetime so no ancestor can be
    /// renamed or replaced with a junction after `open` (see module docs).
    _pinned_ancestors: Vec<File>,
}

impl Directory {
    pub(super) fn open(path: &Path) -> io::Result<Self> {
        if path.as_os_str().is_empty() {
            return Err(ErrorKind::InvalidInput.into());
        }
        let absolute = std::env::current_dir()?.join(path);
        let mut directory = PathBuf::new();
        let mut pinned_ancestors: Vec<File> = Vec::new();
        for component in absolute.components() {
            match component {
                Component::ParentDir => return Err(ErrorKind::InvalidInput.into()),
                Component::CurDir => {}
                Component::Prefix(prefix) => {
                    // Allow-list: only local drive letters. `\\?\GLOBALROOT\...` and
                    // `\\?\Volume{guid}\` parse as `Prefix::Verbatim` and must be rejected too.
                    if !matches!(prefix.kind(), Prefix::Disk(_) | Prefix::VerbatimDisk(_)) {
                        return Err(ErrorKind::PermissionDenied.into());
                    }
                    directory.push(component.as_os_str());
                }
                Component::RootDir => {
                    directory.push(component.as_os_str());
                }
                Component::Normal(_) => {
                    directory.push(component.as_os_str());
                    match optional(fs::symlink_metadata(&directory))? {
                        None => match fs::create_dir(&directory) {
                            Ok(()) => {}
                            Err(error) if error.kind() == ErrorKind::AlreadyExists => {}
                            Err(error) => return Err(error),
                        },
                        Some(meta) => check_directory_metadata(&meta)?,
                    }
                    // Pin each walked component (kept for the store's lifetime) so no ancestor can
                    // be swapped with an NTFS junction during or after traversal.
                    pinned_ancestors.push(open_directory_handle(&directory)?);
                }
            }
        }
        let handle = match pinned_ancestors.pop() {
            Some(handle) => handle,
            None => open_directory_handle(&directory)?,
        };
        let dir = Self {
            path: directory,
            handle,
            _pinned_ancestors: pinned_ancestors,
        };
        dir.check_directory()?;
        Ok(dir)
    }

    fn check_directory(&self) -> io::Result<()> {
        let pinned_meta = check_directory_handle(&self.handle)?;
        let reopened = open_directory_handle(&self.path)?;
        let fresh_meta = check_directory_handle(&reopened)?;
        if fresh_meta.creation_time() != pinned_meta.creation_time() {
            return Err(ErrorKind::PermissionDenied.into());
        }
        Ok(())
    }

    fn child_path(&self, name: &str) -> io::Result<PathBuf> {
        validate_entry_filename(name)?;
        Ok(self.path.join(name))
    }

    pub(super) fn lock(&self) -> io::Result<File> {
        self.check_directory()?;
        let path = self.child_path(".petrel-lock")?;
        if let Some(meta) = optional(fs::symlink_metadata(&path))? {
            check_file_metadata(&meta)?;
        }
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            // Omit `FILE_SHARE_DELETE` so the lock file cannot be unlinked/swapped while locked,
            // while keeping `READ | WRITE` so concurrent store instances can serialize via `flock`.
            .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
            .security_qos_flags(SECURITY_ANONYMOUS)
            .open(&path)?;
        check_file(&file)?;
        fs4::FileExt::lock(&file)?;
        Ok(file)
    }

    pub(super) fn names(&self) -> io::Result<Vec<String>> {
        self.check_directory()?;
        let mut names = Vec::new();
        for entry in fs::read_dir(&self.path)? {
            if let Ok(name) = entry?.file_name().into_string() {
                names.push(name);
            }
        }
        Ok(names)
    }

    pub(super) fn read_file(&self, name: &str) -> io::Result<Option<File>> {
        self.check_directory()?;
        let path = self.child_path(name)?;
        if let Some(meta) = optional(fs::symlink_metadata(&path))? {
            check_file_metadata(&meta)?;
        }
        let open = OpenOptions::new()
            .read(true)
            // Keep `FILE_SHARE_DELETE` so `FileSecretStore::take` can rename an entry while
            // holding its opened read handle.
            .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
            .security_qos_flags(SECURITY_ANONYMOUS)
            .open(&path);
        let Some(file) = optional(open)? else {
            return Ok(None);
        };
        check_file(&file)?;
        Ok(Some(file))
    }

    pub(super) fn create_file(&self, name: &str) -> io::Result<File> {
        self.check_directory()?;
        let path = self.child_path(name)?;
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            // Exclusive access while staging and flushing temporary ciphertext files.
            .share_mode(0)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
            .security_qos_flags(SECURITY_ANONYMOUS)
            .open(&path)?;
        check_file(&file)?;
        Ok(file)
    }

    pub(super) fn rename(&self, source: &str, target: &str) -> io::Result<()> {
        self.check_directory()?;
        let source_path = self.child_path(source)?;
        let target_path = self.child_path(target)?;
        check_regular_file_path(&source_path, false)?;
        check_regular_file_path(&target_path, true)?;
        fs::rename(&source_path, &target_path)
    }

    pub(super) fn link(&self, source: &str, target: &str) -> io::Result<()> {
        self.check_directory()?;
        let source_path = self.child_path(source)?;
        let target_path = self.child_path(target)?;
        check_regular_file_path(&source_path, false)?;
        if check_regular_file_path(&target_path, true)? {
            return Err(ErrorKind::AlreadyExists.into());
        }
        fs::hard_link(&source_path, &target_path)
    }

    pub(super) fn remove(&self, name: &str) -> io::Result<bool> {
        self.check_directory()?;
        let path = self.child_path(name)?;
        if !check_regular_file_path(&path, true)? {
            return Ok(false);
        }
        Ok(optional(fs::remove_file(&path))?.is_some())
    }

    // File data is flushed before replacement. std has no Windows directory fsync.
    #[allow(clippy::unnecessary_wraps, clippy::unused_self)]
    pub(super) fn sync(&self) -> io::Result<()> {
        Ok(())
    }
}

fn open_directory_handle(directory: &Path) -> io::Result<File> {
    let handle = OpenOptions::new()
        // Data access (`FILE_LIST_DIRECTORY`) is required: Windows skips share-mode checks for
        // handles opened with only attribute access, so a `FILE_READ_ATTRIBUTES`-only handle
        // would block nothing. With it, omitting `FILE_SHARE_DELETE` makes any later open for
        // `DELETE` (needed to rename, delete or replace the directory) fail while held.
        .access_mode(FILE_LIST_DIRECTORY | FILE_TRAVERSE | FILE_READ_ATTRIBUTES)
        .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE)
        .custom_flags(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT)
        .security_qos_flags(SECURITY_ANONYMOUS)
        .open(directory)?;
    check_directory_handle(&handle)?;
    Ok(handle)
}

fn check_directory_metadata(metadata: &Metadata) -> io::Result<()> {
    let attrs = metadata.file_attributes();
    if !metadata.is_dir()
        || metadata.file_type().is_symlink()
        || attrs & FILE_ATTRIBUTE_DIRECTORY == 0
        || attrs & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE) != 0
    {
        return Err(ErrorKind::PermissionDenied.into());
    }
    Ok(())
}

fn check_directory_handle(handle: &File) -> io::Result<Metadata> {
    let metadata = handle.metadata()?;
    check_directory_metadata(&metadata)?;
    Ok(metadata)
}

fn check_file_metadata(metadata: &Metadata) -> io::Result<()> {
    let attrs = metadata.file_attributes();
    if !metadata.is_file()
        || metadata.file_type().is_symlink()
        || attrs & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_DEVICE)
            != 0
    {
        return Err(ErrorKind::PermissionDenied.into());
    }
    Ok(())
}

fn check_file(file: &File) -> io::Result<()> {
    let metadata = file.metadata()?;
    check_file_metadata(&metadata)
}

fn check_regular_file_path(path: &Path, allow_missing: bool) -> io::Result<bool> {
    let Some(meta) = optional(fs::symlink_metadata(path))? else {
        return if allow_missing {
            Ok(false)
        } else {
            Err(ErrorKind::NotFound.into())
        };
    };
    check_file_metadata(&meta)?;
    let open = OpenOptions::new()
        .access_mode(FILE_READ_ATTRIBUTES)
        .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
        .security_qos_flags(SECURITY_ANONYMOUS)
        .open(path);
    let Some(handle) = optional(open)? else {
        return if allow_missing {
            Ok(false)
        } else {
            Err(ErrorKind::NotFound.into())
        };
    };
    check_file(&handle)?;
    Ok(true)
}
