//! Handle-pinned, DACL-verified Windows private directory for `FileSecretStore`.

use std::fmt;
use std::fs::File;
use std::io::{self, ErrorKind};
use std::os::windows::io::{AsHandle as _, OwnedHandle};
use std::path::{Component, Path, Prefix};

use windows_sys::Wdk::Storage::FileSystem::{
    FILE_CREATE, FILE_DIRECTORY_FILE, FILE_NON_DIRECTORY_FILE, FILE_OPEN, FILE_OPEN_IF,
};
use windows_sys::Win32::Storage::FileSystem::{
    DELETE, FILE_ACCESS_RIGHTS, FILE_ADD_FILE, FILE_ATTRIBUTE_NORMAL, FILE_GENERIC_READ,
    FILE_GENERIC_WRITE, FILE_LIST_DIRECTORY, FILE_READ_ATTRIBUTES, FILE_SHARE_DELETE,
    FILE_SHARE_READ, FILE_SHARE_WRITE, FILE_TRAVERSE, FILE_WRITE_ATTRIBUTES, READ_CONTROL,
    SYNCHRONIZE,
};

use crate::acl::{PrivateDacl, ProcessIdentity, verify_handle_security_with_identity};
use crate::nt::{
    check_directory_handle, check_regular_file_handle, encode_component_utf16,
    encode_entry_name_utf16, nt_create_relative, open_drive_root, query_directory_names,
    set_delete_disposition, set_link_relative, set_rename_relative,
};

// `FILE_TRAVERSE` shares the `FILE_EXECUTE` bit (0x20), which participates in
// Windows `IoCheckShareAccess`, so holding ancestor handles without
// `FILE_SHARE_DELETE` pins every ancestor against rename/delete/junction-swap
// while requiring only least-privilege traverse access.
const DIR_ANCESTOR_ACCESS: FILE_ACCESS_RIGHTS = FILE_TRAVERSE | FILE_READ_ATTRIBUTES | SYNCHRONIZE;
// Include `FILE_ADD_FILE` on the final store directory handle for MS-FSA /
// container / filter checks when `self.handle` is passed as `RootDirectory`
// to `FileRenameInformation` and `FileLinkInformation`.
const DIR_FINAL_ACCESS: FILE_ACCESS_RIGHTS = FILE_LIST_DIRECTORY
    | FILE_ADD_FILE
    | FILE_TRAVERSE
    | FILE_READ_ATTRIBUTES
    | READ_CONTROL
    | SYNCHRONIZE;

/// Handle-pinned Windows directory enforcing owner-SID/DACL privacy and
/// zero-path-based handle-relative child operations.
pub struct PrivateDirectory {
    handle: OwnedHandle,
    /// Pinned handles on every walked ancestor below the drive root, held
    /// without `FILE_SHARE_DELETE` so no ancestor can be renamed, deleted, or
    /// replaced with a junction while the store is open.
    pinned_ancestors: Vec<OwnedHandle>,
    identity: ProcessIdentity,
    file_dacl: PrivateDacl,
}

impl fmt::Debug for PrivateDirectory {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PrivateDirectory")
            .field("pinned_ancestors", &self.pinned_ancestors.len())
            .finish_non_exhaustive()
    }
}

impl PrivateDirectory {
    /// Opens or creates a private store directory at `path`.
    ///
    /// - Accepts only local drive-letter paths (`C:\...` or `\\?\C:\...`);
    ///   rejects UNC, device, verbatim non-disk, drive-relative, `..`, and ADS paths.
    /// - Anchors at `\\?\X:\` and walks every component handle-relative via
    ///   `NtCreateFile(..., FILE_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT)`,
    ///   pinning each ancestor without `FILE_SHARE_DELETE`.
    /// - Creates missing components with a `SE_DACL_PROTECTED` DACL granting
    ///   `FILE_ALL_ACCESS` exclusively to `TokenUser` (and `TokenOwner` if distinct).
    /// - Verifies attributes, `!DeletePending`, owner SID, and DACL ACEs on the
    ///   final store directory handle before returning.
    pub fn open(path: &Path) -> io::Result<Self> {
        if path.as_os_str().is_empty() {
            return Err(ErrorKind::InvalidInput.into());
        }
        let absolute = std::env::current_dir()?.join(path);
        let (drive_letter, components) = parse_local_drive_components(&absolute)?;

        let identity = ProcessIdentity::current()?;
        let dir_dacl = PrivateDacl::for_directory(&identity)?;
        let file_dacl = PrivateDacl::for_file(&identity)?;

        let root_handle = open_drive_root(drive_letter)?;
        check_directory_handle(root_handle.as_handle())?;

        let mut pinned_ancestors: Vec<OwnedHandle> =
            Vec::with_capacity(components.len().saturating_sub(1));
        let mut final_handle: Option<OwnedHandle> = None;

        for (index, component_utf16) in components.iter().enumerate() {
            let is_final = index + 1 == components.len();
            let access = if is_final {
                DIR_FINAL_ACCESS
            } else {
                DIR_ANCESTOR_ACCESS
            };
            let parent = pinned_ancestors.last().unwrap_or(&root_handle).as_handle();

            let next = match nt_create_relative(
                parent,
                component_utf16,
                access,
                FILE_ATTRIBUTE_NORMAL,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                FILE_OPEN,
                FILE_DIRECTORY_FILE,
                None,
            ) {
                Ok(handle) => handle,
                Err(error) if error.kind() == ErrorKind::NotFound => {
                    match dir_dacl.with_security_descriptor(|sd| {
                        nt_create_relative(
                            parent,
                            component_utf16,
                            access,
                            FILE_ATTRIBUTE_NORMAL,
                            FILE_SHARE_READ | FILE_SHARE_WRITE,
                            FILE_CREATE,
                            FILE_DIRECTORY_FILE,
                            Some(sd),
                        )
                    }) {
                        Ok(handle) => handle,
                        Err(create_err) if create_err.kind() == ErrorKind::AlreadyExists => {
                            nt_create_relative(
                                parent,
                                component_utf16,
                                access,
                                FILE_ATTRIBUTE_NORMAL,
                                FILE_SHARE_READ | FILE_SHARE_WRITE,
                                FILE_OPEN,
                                FILE_DIRECTORY_FILE,
                                None,
                            )?
                        }
                        Err(create_err) => return Err(create_err),
                    }
                }
                Err(error) => return Err(error),
            };

            check_directory_handle(next.as_handle())?;
            if is_final {
                verify_handle_security_with_identity(next.as_handle(), &identity)?;
                final_handle = Some(next);
            } else {
                pinned_ancestors.push(next);
            }
        }

        let handle = final_handle.ok_or_else(|| io::Error::from(ErrorKind::PermissionDenied))?;
        Ok(Self {
            handle,
            pinned_ancestors,
            identity,
            file_dacl,
        })
    }

    /// Re-verifies the pinned store directory handle's attributes,
    /// `!DeletePending` state, owner SID, and DACL.
    pub fn check_security(&self) -> io::Result<()> {
        check_directory_handle(self.handle.as_handle())?;
        verify_handle_security_with_identity(self.handle.as_handle(), &self.identity)
    }

    /// Opens or creates the store lock file handle-relative with a
    /// `SE_DACL_PROTECTED` private DACL and without `FILE_SHARE_DELETE`.
    pub fn open_lock_file(&self, name: &str) -> io::Result<File> {
        self.check_security()?;
        let utf16 = encode_entry_name_utf16(name)?;
        let handle = self.file_dacl.with_security_descriptor(|sd| {
            nt_create_relative(
                self.handle.as_handle(),
                &utf16,
                FILE_GENERIC_READ | FILE_GENERIC_WRITE,
                FILE_ATTRIBUTE_NORMAL,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                FILE_OPEN_IF,
                FILE_NON_DIRECTORY_FILE,
                Some(sd),
            )
        })?;
        self.verify_regular_file(&handle)?;
        Ok(File::from(handle))
    }

    /// Enumerates entry names inside the pinned directory using a fresh
    /// reopened handle so concurrent callers never corrupt each other's scan.
    pub fn names(&self) -> io::Result<Vec<String>> {
        self.check_security()?;
        query_directory_names(self.handle.as_handle())
    }

    /// Opens an existing entry file for synchronous reading relative to the
    /// pinned directory, verifying regular-file attributes, owner SID, and DACL.
    pub fn read_file(&self, name: &str) -> io::Result<Option<File>> {
        self.check_security()?;
        let utf16 = encode_entry_name_utf16(name)?;
        let open = nt_create_relative(
            self.handle.as_handle(),
            &utf16,
            FILE_GENERIC_READ,
            FILE_ATTRIBUTE_NORMAL,
            // Preserve `FILE_SHARE_DELETE` so `FileSecretStore::take` can rename
            // or unlink an entry while reading through this handle.
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            FILE_OPEN,
            FILE_NON_DIRECTORY_FILE,
            None,
        );
        let handle = match open {
            Ok(handle) => handle,
            Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error),
        };
        self.verify_regular_file(&handle)?;
        Ok(Some(File::from(handle)))
    }

    /// Exclusively creates a new entry file relative to the pinned directory
    /// with a `SE_DACL_PROTECTED` private DACL and `share_access = 0`.
    pub fn create_file(&self, name: &str) -> io::Result<File> {
        self.check_security()?;
        let utf16 = encode_entry_name_utf16(name)?;
        let handle = self.file_dacl.with_security_descriptor(|sd| {
            nt_create_relative(
                self.handle.as_handle(),
                &utf16,
                FILE_GENERIC_WRITE | FILE_READ_ATTRIBUTES,
                FILE_ATTRIBUTE_NORMAL,
                0,
                FILE_CREATE,
                FILE_NON_DIRECTORY_FILE,
                Some(sd),
            )
        })?;
        self.verify_regular_file(&handle)?;
        Ok(File::from(handle))
    }

    /// Atomically renames `source` to `target` relative to the pinned directory,
    /// replacing an existing regular private `target` if present.
    pub fn rename(&self, source: &str, target: &str) -> io::Result<()> {
        self.check_security()?;
        let source_utf16 = encode_entry_name_utf16(source)?;
        let target_utf16 = encode_entry_name_utf16(target)?;

        let source_handle = nt_create_relative(
            self.handle.as_handle(),
            &source_utf16,
            DELETE | FILE_READ_ATTRIBUTES | READ_CONTROL | SYNCHRONIZE,
            FILE_ATTRIBUTE_NORMAL,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            FILE_OPEN,
            FILE_NON_DIRECTORY_FILE,
            None,
        )?;
        self.verify_regular_file(&source_handle)?;

        // Before replacing an existing target, verify it is a regular non-reparse
        // file passing owner/DACL security checks, then drop the check handle.
        let _ = self.inspect_optional_regular_file(&target_utf16)?;

        set_rename_relative(
            source_handle.as_handle(),
            self.handle.as_handle(),
            &target_utf16,
        )
    }

    /// Creates a hard link `target` pointing to `source` relative to the pinned
    /// directory, failing with `AlreadyExists` if `target` already exists.
    pub fn link(&self, source: &str, target: &str) -> io::Result<()> {
        self.check_security()?;
        let source_utf16 = encode_entry_name_utf16(source)?;
        let target_utf16 = encode_entry_name_utf16(target)?;

        let source_handle = nt_create_relative(
            self.handle.as_handle(),
            &source_utf16,
            FILE_WRITE_ATTRIBUTES | FILE_READ_ATTRIBUTES | READ_CONTROL | SYNCHRONIZE,
            FILE_ATTRIBUTE_NORMAL,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            FILE_OPEN,
            FILE_NON_DIRECTORY_FILE,
            None,
        )?;
        self.verify_regular_file(&source_handle)?;

        if self.inspect_optional_regular_file(&target_utf16)? {
            return Err(ErrorKind::AlreadyExists.into());
        }

        set_link_relative(
            source_handle.as_handle(),
            self.handle.as_handle(),
            &target_utf16,
        )
    }

    /// Removes `name` relative to the pinned directory using POSIX unlink
    /// semantics when available. Returns `Ok(false)` if `name` does not exist.
    pub fn remove(&self, name: &str) -> io::Result<bool> {
        self.check_security()?;
        let utf16 = encode_entry_name_utf16(name)?;
        let open = nt_create_relative(
            self.handle.as_handle(),
            &utf16,
            DELETE | FILE_READ_ATTRIBUTES | READ_CONTROL | SYNCHRONIZE,
            FILE_ATTRIBUTE_NORMAL,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            FILE_OPEN,
            FILE_NON_DIRECTORY_FILE,
            None,
        );
        let handle = match open {
            Ok(handle) => handle,
            Err(error) if error.kind() == ErrorKind::NotFound => return Ok(false),
            Err(error) => return Err(error),
        };
        self.verify_regular_file(&handle)?;
        set_delete_disposition(handle.as_handle())?;
        Ok(true)
    }

    fn verify_regular_file(&self, handle: &OwnedHandle) -> io::Result<()> {
        check_regular_file_handle(handle.as_handle())?;
        verify_handle_security_with_identity(handle.as_handle(), &self.identity)
    }

    fn inspect_optional_regular_file(&self, name_utf16: &[u16]) -> io::Result<bool> {
        let open = nt_create_relative(
            self.handle.as_handle(),
            name_utf16,
            FILE_READ_ATTRIBUTES | READ_CONTROL | SYNCHRONIZE,
            FILE_ATTRIBUTE_NORMAL,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            FILE_OPEN,
            FILE_NON_DIRECTORY_FILE,
            None,
        );
        let handle = match open {
            Ok(handle) => handle,
            Err(error) if error.kind() == ErrorKind::NotFound => return Ok(false),
            Err(error) => return Err(error),
        };
        self.verify_regular_file(&handle)?;
        Ok(true)
    }
}

/// Validates that `path` is a local drive-letter rooted path with at least one
/// normal directory component and no parent traversals, ADS colons, or NULs.
fn parse_local_drive_components(path: &Path) -> io::Result<(u8, Vec<Vec<u16>>)> {
    let mut components = path.components();

    let Some(Component::Prefix(prefix)) = components.next() else {
        return Err(ErrorKind::PermissionDenied.into());
    };
    let drive_letter = match prefix.kind() {
        Prefix::Disk(letter) | Prefix::VerbatimDisk(letter) if letter.is_ascii_alphabetic() => {
            letter.to_ascii_uppercase()
        }
        _ => return Err(ErrorKind::PermissionDenied.into()),
    };

    if !matches!(components.next(), Some(Component::RootDir)) {
        return Err(ErrorKind::InvalidInput.into());
    }

    let mut normal_components = Vec::new();
    for component in components {
        match component {
            Component::CurDir => {}
            Component::ParentDir | Component::Prefix(_) | Component::RootDir => {
                return Err(ErrorKind::InvalidInput.into());
            }
            Component::Normal(name) => {
                normal_components.push(encode_component_utf16(name)?);
            }
        }
    }

    // A bare volume root (`C:\`) cannot serve as a private secret store directory.
    if normal_components.is_empty() {
        return Err(ErrorKind::PermissionDenied.into());
    }

    Ok((drive_letter, normal_components))
}

#[cfg(test)]
mod tests {
    use std::fs::{self, OpenOptions};
    use std::io::{Read as _, Write as _};
    use std::mem::size_of;
    use std::os::windows::fs::OpenOptionsExt as _;
    use std::os::windows::io::AsRawHandle as _;
    use std::path::Path;
    use std::process::Command;
    use std::ptr;
    use std::sync::Arc;
    use std::thread;

    use windows_sys::Win32::Foundation::ERROR_SUCCESS;
    use windows_sys::Win32::Security::Authorization::{
        GetSecurityInfo, SE_FILE_OBJECT, SetSecurityInfo,
    };
    use windows_sys::Win32::Security::{
        ACCESS_ALLOWED_ACE, ACCESS_DENIED_ACE, ACL, ACL_REVISION, AddAccessAllowedAceEx,
        AddAccessDeniedAceEx, DACL_SECURITY_INFORMATION, GetSecurityDescriptorControl,
        InitializeAcl, PROTECTED_DACL_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR,
        SE_DACL_PROTECTED, WELL_KNOWN_SID_TYPE, WinAnonymousSid, WinAuthenticatedUserSid,
        WinBuiltinUsersSid, WinWorldSid,
    };
    use windows_sys::Win32::Storage::FileSystem::{
        FILE_ALL_ACCESS, FILE_FLAG_BACKUP_SEMANTICS, FILE_GENERIC_READ, FILE_SHARE_DELETE,
        FILE_SHARE_READ, FILE_SHARE_WRITE, READ_CONTROL, WRITE_DAC,
    };

    use super::*;
    use crate::acl::{ProcessIdentity, SidBuf, verify_handle_security};
    use crate::buf::AlignedBuf;

    fn assert_send_sync<T: Send + Sync>() {}

    #[test]
    fn private_directory_is_send_and_sync() {
        assert_send_sync::<PrivateDirectory>();
    }

    fn canonical_store_path(root: &tempfile::TempDir) -> std::path::PathBuf {
        root.path().canonicalize().unwrap().join("store")
    }

    fn open_for_dacl_edit(path: &Path, is_dir: bool) -> File {
        let mut opts = OpenOptions::new();
        opts.access_mode(READ_CONTROL | WRITE_DAC)
            .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE);
        if is_dir {
            opts.custom_flags(FILE_FLAG_BACKUP_SEMANTICS);
        }
        opts.open(path).unwrap()
    }

    fn set_dacl_with_extra_allow(path: &Path, is_dir: bool, extra_sid_kind: WELL_KNOWN_SID_TYPE) {
        let identity = ProcessIdentity::current().unwrap();
        let extra = SidBuf::well_known(extra_sid_kind).unwrap();
        let ace_overhead = size_of::<ACCESS_ALLOWED_ACE>() - size_of::<u32>();
        let mut total = size_of::<ACL>()
            + ace_overhead
            + identity.user_sid().byte_len()
            + ace_overhead
            + extra.byte_len();
        if identity.has_distinct_owner() {
            total += ace_overhead + identity.owner_sid().byte_len();
        }
        let acl_size = (total + 3) & !3;
        let mut buf = AlignedBuf::zeroed(acl_size);
        let acl_ptr: *mut ACL = buf.as_aligned_mut_ptr();
        let handle = open_for_dacl_edit(path, is_dir);

        // SAFETY: Test-only Win32 DACL construction on a temp file/dir owned by this test.
        #[allow(unsafe_code)]
        unsafe {
            assert_ne!(
                InitializeAcl(acl_ptr, u32::try_from(acl_size).unwrap(), ACL_REVISION),
                0
            );
            assert_ne!(
                AddAccessAllowedAceEx(
                    acl_ptr,
                    ACL_REVISION,
                    0,
                    FILE_ALL_ACCESS,
                    identity.user_sid().as_psid(),
                ),
                0
            );
            if identity.has_distinct_owner() {
                assert_ne!(
                    AddAccessAllowedAceEx(
                        acl_ptr,
                        ACL_REVISION,
                        0,
                        FILE_ALL_ACCESS,
                        identity.owner_sid().as_psid(),
                    ),
                    0
                );
            }
            assert_ne!(
                AddAccessAllowedAceEx(acl_ptr, ACL_REVISION, 0, FILE_GENERIC_READ, extra.as_psid(),),
                0
            );
            let err = SetSecurityInfo(
                handle.as_raw_handle(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                ptr::null_mut(),
                ptr::null_mut(),
                acl_ptr,
                ptr::null(),
            );
            assert_eq!(err, ERROR_SUCCESS);
        }
    }

    fn set_null_dacl(path: &Path, is_dir: bool) {
        let handle = open_for_dacl_edit(path, is_dir);
        // SAFETY: Test-only call setting a NULL DACL on a temp path to verify rejection.
        #[allow(unsafe_code)]
        unsafe {
            let err = SetSecurityInfo(
                handle.as_raw_handle(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null(),
                ptr::null(),
            );
            assert_eq!(err, ERROR_SUCCESS);
        }
    }

    fn set_dacl_with_deny_and_user_allow(path: &Path, is_dir: bool) {
        let identity = ProcessIdentity::current().unwrap();
        // Deny ANONYMOUS LOGON (not Everyone, which includes the current user).
        let anonymous = SidBuf::well_known(WinAnonymousSid).unwrap();
        let deny_overhead = size_of::<ACCESS_DENIED_ACE>() - size_of::<u32>();
        let allow_overhead = size_of::<ACCESS_ALLOWED_ACE>() - size_of::<u32>();
        let mut total = size_of::<ACL>()
            + deny_overhead
            + anonymous.byte_len()
            + allow_overhead
            + identity.user_sid().byte_len();
        if identity.has_distinct_owner() {
            total += allow_overhead + identity.owner_sid().byte_len();
        }
        let acl_size = (total + 3) & !3;
        let mut buf = AlignedBuf::zeroed(acl_size);
        let acl_ptr: *mut ACL = buf.as_aligned_mut_ptr();
        let handle = open_for_dacl_edit(path, is_dir);

        // SAFETY: Test-only Win32 DACL construction with a restrictive deny ACE + user allow ACE.
        #[allow(unsafe_code)]
        unsafe {
            assert_ne!(
                InitializeAcl(acl_ptr, u32::try_from(acl_size).unwrap(), ACL_REVISION),
                0
            );
            assert_ne!(
                AddAccessDeniedAceEx(
                    acl_ptr,
                    ACL_REVISION,
                    0,
                    FILE_GENERIC_READ,
                    anonymous.as_psid(),
                ),
                0
            );
            assert_ne!(
                AddAccessAllowedAceEx(
                    acl_ptr,
                    ACL_REVISION,
                    0,
                    FILE_ALL_ACCESS,
                    identity.user_sid().as_psid(),
                ),
                0
            );
            if identity.has_distinct_owner() {
                assert_ne!(
                    AddAccessAllowedAceEx(
                        acl_ptr,
                        ACL_REVISION,
                        0,
                        FILE_ALL_ACCESS,
                        identity.owner_sid().as_psid(),
                    ),
                    0
                );
            }
            let err = SetSecurityInfo(
                handle.as_raw_handle(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                ptr::null_mut(),
                ptr::null_mut(),
                acl_ptr,
                ptr::null(),
            );
            assert_eq!(err, ERROR_SUCCESS);
        }
    }

    fn has_protected_dacl(path: &Path, is_dir: bool) -> bool {
        let mut opts = OpenOptions::new();
        opts.access_mode(READ_CONTROL)
            .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE);
        if is_dir {
            opts.custom_flags(FILE_FLAG_BACKUP_SEMANTICS);
        }
        let file = opts.open(path).unwrap();
        let mut sd_ptr: PSECURITY_DESCRIPTOR = ptr::null_mut();
        let mut control: u16 = 0;
        let mut revision: u32 = 0;
        // SAFETY: Test-only inspection of `SE_DACL_PROTECTED` on a live handle.
        #[allow(unsafe_code)]
        unsafe {
            let err = GetSecurityInfo(
                file.as_raw_handle(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION,
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null_mut(),
                &raw mut sd_ptr,
            );
            assert_eq!(err, ERROR_SUCCESS);
            assert!(!sd_ptr.is_null());
            let ok = GetSecurityDescriptorControl(sd_ptr, &raw mut control, &raw mut revision);
            let _ = windows_sys::Win32::Foundation::LocalFree(sd_ptr);
            assert_ne!(ok, 0);
        }
        control & SE_DACL_PROTECTED != 0
    }

    #[test]
    fn creates_protected_dacl_on_directory_and_files() {
        let root = tempfile::tempdir().unwrap();
        let path = canonical_store_path(&root);
        let dir = PrivateDirectory::open(&path).unwrap();
        assert!(has_protected_dacl(&path, true));

        let mut file = dir.create_file("secret-entry").unwrap();
        file.write_all(b"top-secret-bytes").unwrap();
        file.sync_all().unwrap();
        drop(file);

        let entry_path = path.join("secret-entry");
        assert!(has_protected_dacl(&entry_path, false));

        let mut read = dir.read_file("secret-entry").unwrap().unwrap();
        verify_handle_security(read.as_handle()).unwrap();
        let mut content = Vec::new();
        read.read_to_end(&mut content).unwrap();
        assert_eq!(content, b"top-secret-bytes");
    }

    #[test]
    fn rejects_directory_with_everyone_users_authenticated_or_null_dacl() {
        for bad_sid in [WinWorldSid, WinBuiltinUsersSid, WinAuthenticatedUserSid] {
            let root = tempfile::tempdir().unwrap();
            let path = canonical_store_path(&root);
            let dir = PrivateDirectory::open(&path).unwrap();
            set_dacl_with_extra_allow(&path, true, bad_sid);

            assert_eq!(
                dir.check_security().unwrap_err().kind(),
                ErrorKind::PermissionDenied
            );
            assert_eq!(dir.names().unwrap_err().kind(), ErrorKind::PermissionDenied);
            assert_eq!(
                PrivateDirectory::open(&path).unwrap_err().kind(),
                ErrorKind::PermissionDenied
            );
        }

        // NULL DACL must also be rejected.
        let root = tempfile::tempdir().unwrap();
        let path = canonical_store_path(&root);
        let dir = PrivateDirectory::open(&path).unwrap();
        set_null_dacl(&path, true);
        assert_eq!(
            dir.check_security().unwrap_err().kind(),
            ErrorKind::PermissionDenied
        );
        assert_eq!(
            PrivateDirectory::open(&path).unwrap_err().kind(),
            ErrorKind::PermissionDenied
        );
    }

    #[test]
    fn rejects_file_with_everyone_or_users_or_null_dacl_and_allows_deny_ace() {
        let root = tempfile::tempdir().unwrap();
        let path = canonical_store_path(&root);
        let dir = PrivateDirectory::open(&path).unwrap();

        let mut file = dir.create_file("entry").unwrap();
        file.write_all(b"payload").unwrap();
        drop(file);
        let mut src = dir.create_file("staging").unwrap();
        src.write_all(b"replacement").unwrap();
        drop(src);

        // Restrictive ACCESS_DENIED_ACE alongside user allow ACE is permitted.
        set_dacl_with_deny_and_user_allow(&path.join("entry"), false);
        assert!(dir.read_file("entry").unwrap().is_some());

        // Granting BUILTIN\Users breaks read, rename (as target), link, and remove.
        set_dacl_with_extra_allow(&path.join("entry"), false, WinBuiltinUsersSid);
        assert_eq!(
            dir.read_file("entry").unwrap_err().kind(),
            ErrorKind::PermissionDenied
        );
        assert_eq!(
            dir.rename("staging", "entry").unwrap_err().kind(),
            ErrorKind::PermissionDenied
        );
        assert_eq!(
            dir.link("staging", "entry").unwrap_err().kind(),
            ErrorKind::PermissionDenied
        );
        assert_eq!(
            dir.remove("entry").unwrap_err().kind(),
            ErrorKind::PermissionDenied
        );

        // Granting Everyone or NULL DACL also fails closed.
        set_dacl_with_extra_allow(&path.join("staging"), false, WinWorldSid);
        assert_eq!(
            dir.read_file("staging").unwrap_err().kind(),
            ErrorKind::PermissionDenied
        );
        set_null_dacl(&path.join("staging"), false);
        assert_eq!(
            dir.read_file("staging").unwrap_err().kind(),
            ErrorKind::PermissionDenied
        );
    }

    #[test]
    fn handle_relative_lifecycle_link_rename_remove_lock_and_concurrent_names() {
        let root = tempfile::tempdir().unwrap();
        let path = canonical_store_path(&root);
        let dir = Arc::new(PrivateDirectory::open(&path).unwrap());

        let _lock = dir.open_lock_file(".petrel-lock").unwrap();

        // Create and read.
        let mut f = dir.create_file("alpha").unwrap();
        f.write_all(b"one").unwrap();
        drop(f);
        assert_eq!(
            dir.create_file("alpha").unwrap_err().kind(),
            ErrorKind::AlreadyExists
        );

        // Hard link succeeds once, then fails with AlreadyExists.
        dir.link("alpha", "beta").unwrap();
        assert_eq!(
            dir.link("alpha", "beta").unwrap_err().kind(),
            ErrorKind::AlreadyExists
        );

        // Atomic rename replacement.
        let mut staged = dir.create_file("staged").unwrap();
        staged.write_all(b"two").unwrap();
        drop(staged);
        dir.rename("staged", "alpha").unwrap();
        assert!(dir.read_file("staged").unwrap().is_none());

        let mut alpha = dir.read_file("alpha").unwrap().unwrap();
        let mut bytes = Vec::new();
        alpha.read_to_end(&mut bytes).unwrap();
        assert_eq!(bytes, b"two");
        drop(alpha);

        // Concurrent `names()` calls must not corrupt each other's scan cursor.
        let handles: Vec<_> = (0..4)
            .map(|_| {
                let d = Arc::clone(&dir);
                thread::spawn(move || {
                    for _ in 0..20 {
                        let mut listed = d.names().unwrap();
                        listed.sort();
                        assert!(listed.contains(&".petrel-lock".to_owned()));
                        assert!(listed.contains(&"alpha".to_owned()));
                        assert!(listed.contains(&"beta".to_owned()));
                        assert!(!listed.contains(&".".to_owned()));
                        assert!(!listed.contains(&"..".to_owned()));
                    }
                })
            })
            .collect();
        for handle in handles {
            handle.join().unwrap();
        }

        // Remove returns true then false when absent.
        assert!(dir.remove("beta").unwrap());
        assert!(!dir.remove("beta").unwrap());
        assert!(dir.read_file("beta").unwrap().is_none());
    }

    #[test]
    fn posix_rename_and_delete_while_open_supports_take_semantics() {
        let root = tempfile::tempdir().unwrap();
        let path = canonical_store_path(&root);
        let dir = PrivateDirectory::open(&path).unwrap();

        let mut f = dir.create_file("entry").unwrap();
        f.write_all(b"single-use-secret").unwrap();
        drop(f);

        // Mirrors `FileSecretStore::take`: open read handle, rename while open, read, remove.
        let mut reader = dir.read_file("entry").unwrap().unwrap();
        dir.rename("entry", "claimed").unwrap();
        assert!(dir.read_file("entry").unwrap().is_none());

        let mut data = Vec::new();
        reader.read_to_end(&mut data).unwrap();
        assert_eq!(data, b"single-use-secret");

        // Unlink while `reader` is still open (POSIX semantics).
        assert!(dir.remove("claimed").unwrap());
        assert!(dir.read_file("claimed").unwrap().is_none());
        // Recreating the same filename succeeds immediately even before `reader` drops.
        let mut recreated = dir.create_file("claimed").unwrap();
        recreated.write_all(b"fresh").unwrap();
        drop(recreated);
        drop(reader);

        // Mirrors `FileSecretStoreInner::replace`: hold an open `read_file` handle
        // on the target file while atomically replacing it with a staged file.
        let mut old_target_reader = dir.read_file("claimed").unwrap().unwrap();
        let mut staged = dir.create_file("staged").unwrap();
        staged.write_all(b"replaced-while-open").unwrap();
        drop(staged);
        dir.rename("staged", "claimed").unwrap();

        let mut old_bytes = Vec::new();
        old_target_reader.read_to_end(&mut old_bytes).unwrap();
        assert_eq!(old_bytes, b"fresh");
        drop(old_target_reader);

        let mut new_target_reader = dir.read_file("claimed").unwrap().unwrap();
        let mut new_bytes = Vec::new();
        new_target_reader.read_to_end(&mut new_bytes).unwrap();
        assert_eq!(new_bytes, b"replaced-while-open");
    }

    #[test]
    fn rejects_ntfs_junctions_and_invalid_paths_or_entry_names() {
        let root = tempfile::tempdir().unwrap();
        let base = root.path().canonicalize().unwrap();
        let real_dir = base.join("real");
        let store = PrivateDirectory::open(&real_dir).unwrap();

        let junction = base.join("junction");
        let strip_verbatim = |p: &Path| {
            let s = p.to_str().unwrap();
            s.strip_prefix(r"\\?\").unwrap_or(s).to_owned()
        };
        let status = Command::new("cmd")
            .args([
                "/C",
                "mklink",
                "/J",
                &strip_verbatim(&junction),
                &strip_verbatim(&real_dir),
            ])
            .status()
            .unwrap();
        assert!(status.success(), "mklink /J should succeed on local NTFS");

        assert_eq!(
            PrivateDirectory::open(&junction).unwrap_err().kind(),
            ErrorKind::PermissionDenied
        );
        assert_eq!(
            PrivateDirectory::open(&junction.join("nested"))
                .unwrap_err()
                .kind(),
            ErrorKind::PermissionDenied
        );
        // Clean up the junction before TempDir drops.
        let _ = fs::remove_dir(&junction);

        // Reject UNC, device, verbatim non-disk, bare root, traversal, drive-relative, ADS.
        for bad_path in [
            r"\\server\share\store",
            r"\\?\UNC\server\share\store",
            r"\\.\C:\store",
            r"\\?\GLOBALROOT\Device\HarddiskVolume1\store",
            r"\\?\Volume{00000000-0000-0000-0000-000000000000}\store",
            r"C:\",
            r"C:relative",
            r"C:\store\..\escape",
            r"C:\store:ads",
            "",
        ] {
            assert!(
                PrivateDirectory::open(Path::new(bad_path)).is_err(),
                "expected error for path {bad_path:?}"
            );
        }

        // Reject invalid child entry names.
        for bad_name in [
            "",
            ".",
            "..",
            "a/b",
            r"a\b",
            "entry:ads",
            "C:entry",
            "bad\0name",
        ] {
            assert_eq!(
                store.read_file(bad_name).unwrap_err().kind(),
                ErrorKind::InvalidInput,
                "expected InvalidInput for {bad_name:?}"
            );
        }
    }
}
