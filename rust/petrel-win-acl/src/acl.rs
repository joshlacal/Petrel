//! Current-process SID lookup, `SE_DACL_PROTECTED` security descriptor
//! construction, and handle-based owner/DACL verification.

use std::ffi::c_void;
use std::io::{self, ErrorKind};
use std::marker::PhantomData;
use std::mem::{offset_of, size_of};
use std::os::windows::io::{AsRawHandle as _, BorrowedHandle, FromRawHandle as _, OwnedHandle};
use std::ptr;

use windows_sys::Win32::Foundation::{
    ERROR_INSUFFICIENT_BUFFER, ERROR_SUCCESS, HANDLE, HLOCAL, INVALID_HANDLE_VALUE, LocalFree,
};
use windows_sys::Win32::Security::Authorization::{GetSecurityInfo, SE_FILE_OBJECT};
use windows_sys::Win32::Security::{
    ACCESS_ALLOWED_ACE, ACE_FLAGS, ACE_HEADER, ACL, ACL_REVISION, ACL_SIZE_INFORMATION,
    AclSizeInformation, AddAccessAllowedAceEx, CONTAINER_INHERIT_ACE, CreateWellKnownSid,
    DACL_SECURITY_INFORMATION, EqualSid, GetAce, GetAclInformation, GetLengthSid,
    GetSecurityDescriptorControl, GetTokenInformation, InitializeAcl, InitializeSecurityDescriptor,
    IsValidAcl, IsValidSid, OBJECT_INHERIT_ACE, OWNER_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR,
    PSID, SE_DACL_PRESENT, SE_DACL_PROTECTED, SECURITY_DESCRIPTOR, SECURITY_MAX_SID_SIZE,
    SetSecurityDescriptorControl, SetSecurityDescriptorDacl, TOKEN_OWNER, TOKEN_QUERY, TOKEN_USER,
    TokenOwner, TokenUser, WELL_KNOWN_SID_TYPE, WinBuiltinAdministratorsSid, WinLocalSystemSid,
};
use windows_sys::Win32::Storage::FileSystem::FILE_ALL_ACCESS;
use windows_sys::Win32::System::SystemServices::{
    ACCESS_ALLOWED_ACE_TYPE, ACCESS_DENIED_ACE_TYPE, ACCESS_DENIED_OBJECT_ACE_TYPE,
    SECURITY_DESCRIPTOR_REVISION,
};
use windows_sys::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};

use crate::buf::AlignedBuf;

/// Minimum byte size of a Windows binary SID (`Revision` + `SubAuthorityCount`
/// + 6-byte `IdentifierAuthority`).
const MIN_SID_BYTES: usize = 8;
/// Maximum sub-authorities permitted in a valid Windows SID (`SID_MAX_SUB_AUTHORITIES`).
const MAX_SID_SUB_AUTHORITIES: u8 = 15;
/// Upper bound on `GetTokenInformation` buffer sizes we will allocate.
const MAX_TOKEN_INFO_BYTES: usize = 64 * 1024;

/// RAII guard for heap allocations returned by Win32 APIs that require `LocalFree`
/// (such as `GetSecurityInfo`).
struct LocalAllocGuard(HLOCAL);

impl Drop for LocalAllocGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: `self.0` was allocated by `GetSecurityInfo` via `LocalAlloc`
            // and is freed at most once here when the guard drops.
            #[allow(unsafe_code)]
            unsafe {
                let _ = LocalFree(self.0);
            }
        }
    }
}

/// Owned, 8-byte aligned copy of a validated Windows binary `SID`.
///
/// Windows SIDs are flat position-independent byte structures with no internal
/// pointers, so copying `GetLengthSid(psid)` bytes into an 8-byte aligned buffer
/// yields a `Send + Sync` value that can be passed to `EqualSid` /
/// `AddAccessAllowedAceEx` safely.
#[derive(Clone, Debug)]
pub(crate) struct SidBuf(AlignedBuf);

impl SidBuf {
    /// Validates `psid` and copies its exact binary representation.
    ///
    /// # Safety
    /// If non-null, `psid` must point to a readable, valid Windows `SID` buffer
    /// (such as one inside a live `GetTokenInformation` or `GetSecurityInfo`
    /// allocation) for the duration of this call.
    #[allow(unsafe_code)]
    unsafe fn copy_from_valid_psid(psid: PSID) -> io::Result<Self> {
        if psid.is_null() {
            return Err(ErrorKind::PermissionDenied.into());
        }
        // SAFETY: Caller guarantees `psid` points to a readable Win32 SID buffer
        // for this call, and we verified `psid` is non-null.
        let valid = unsafe { IsValidSid(psid) };
        if valid == 0 {
            return Err(ErrorKind::PermissionDenied.into());
        }
        // SAFETY: `IsValidSid(psid)` succeeded above, so `GetLengthSid` is defined.
        let len_u32 = unsafe { GetLengthSid(psid) };
        let len = usize::try_from(len_u32).map_err(|_| io::Error::from(ErrorKind::InvalidData))?;
        if !(MIN_SID_BYTES..=usize::try_from(SECURITY_MAX_SID_SIZE).unwrap_or(68)).contains(&len) {
            return Err(ErrorKind::PermissionDenied.into());
        }
        // SAFETY: `IsValidSid` succeeded and `GetLengthSid` reported `len` readable
        // bytes starting at `psid` within the live Win32 buffer.
        let raw_bytes = unsafe { std::slice::from_raw_parts(psid.cast::<u8>(), len) };
        Self::from_bytes_exact(raw_bytes)
    }

    /// Copies `bytes` into an 8-byte aligned buffer and verifies it forms a
    /// valid Windows `SID` whose exact binary length equals `bytes.len()`.
    fn from_bytes_exact(bytes: &[u8]) -> io::Result<Self> {
        let max_sid = usize::try_from(SECURITY_MAX_SID_SIZE).unwrap_or(68);
        if !(MIN_SID_BYTES..=max_sid).contains(&bytes.len()) {
            return Err(ErrorKind::PermissionDenied.into());
        }
        let sub_authority_count = bytes[1];
        if sub_authority_count > MAX_SID_SUB_AUTHORITIES {
            return Err(ErrorKind::PermissionDenied.into());
        }
        let expected_len = MIN_SID_BYTES + 4 * usize::from(sub_authority_count);
        if bytes.len() != expected_len {
            return Err(ErrorKind::PermissionDenied.into());
        }

        let copied = Self(AlignedBuf::from_bytes(bytes));
        // SAFETY: `copied.as_psid()` points to `expected_len` initialized,
        // 8-byte aligned bytes matching the binary SID header length.
        #[allow(unsafe_code)]
        let valid = unsafe { IsValidSid(copied.as_psid()) };
        if valid == 0 {
            return Err(ErrorKind::PermissionDenied.into());
        }
        // SAFETY: `IsValidSid` succeeded above.
        #[allow(unsafe_code)]
        let reported_len = unsafe { GetLengthSid(copied.as_psid()) };
        if usize::try_from(reported_len).ok() != Some(expected_len) {
            return Err(ErrorKind::PermissionDenied.into());
        }
        Ok(copied)
    }

    /// Creates a well-known Windows SID (e.g. `WinLocalSystemSid`, `WinBuiltinAdministratorsSid`).
    pub(crate) fn well_known(kind: WELL_KNOWN_SID_TYPE) -> io::Result<Self> {
        let mut size = SECURITY_MAX_SID_SIZE;
        let max_len =
            usize::try_from(size).map_err(|_| io::Error::from(ErrorKind::InvalidInput))?;
        let mut buf = AlignedBuf::zeroed(max_len);
        // SAFETY: `buf` is 8-byte aligned with `size == SECURITY_MAX_SID_SIZE`
        // writable bytes, `domainsid` is null for domain-independent well-known SIDs,
        // and `size` receives the written SID byte length.
        #[allow(unsafe_code)]
        let ok = unsafe {
            CreateWellKnownSid(
                kind,
                ptr::null_mut(),
                buf.as_mut_ptr().cast(),
                &raw mut size,
            )
        };
        if ok == 0 {
            return Err(io::Error::last_os_error());
        }
        let actual_len =
            usize::try_from(size).map_err(|_| io::Error::from(ErrorKind::InvalidData))?;
        if actual_len < MIN_SID_BYTES || actual_len > buf.byte_len() {
            return Err(ErrorKind::InvalidData.into());
        }
        buf.truncate(actual_len);
        let sid = Self(buf);
        // SAFETY: `sid.as_psid()` points to the valid SID just written by `CreateWellKnownSid`.
        #[allow(unsafe_code)]
        let valid = unsafe { IsValidSid(sid.as_psid()) };
        if valid == 0 {
            return Err(ErrorKind::InvalidData.into());
        }
        Ok(sid)
    }

    pub(crate) fn byte_len(&self) -> usize {
        self.0.byte_len()
    }

    /// Returns a `PSID` pointer for read-only Win32 APIs (`EqualSid`,
    /// `AddAccessAllowedAceEx`, etc.).
    ///
    /// Win32 types `PSID` as `*mut c_void` even for read-only parameters.
    pub(crate) fn as_psid(&self) -> PSID {
        self.0.as_ptr().cast_mut().cast()
    }

    /// Compares two validated, 8-byte aligned `SidBuf` values using `EqualSid`.
    fn equals(&self, other: &Self) -> bool {
        // SAFETY: Both `self` and `other` are owned, 8-byte aligned `SidBuf`
        // instances that passed `IsValidSid` at construction.
        #[allow(unsafe_code)]
        let eq = unsafe { EqualSid(self.as_psid(), other.as_psid()) };
        eq != 0
    }
}

/// Snapshot of the current process's user/owner SIDs and trusted system SIDs.
#[derive(Clone, Debug)]
pub(crate) struct ProcessIdentity {
    user: SidBuf,
    owner: SidBuf,
    system: SidBuf,
    admins: SidBuf,
}

impl ProcessIdentity {
    /// Queries `TokenUser`, `TokenOwner`, `NT AUTHORITY\SYSTEM`, and
    /// `BUILTIN\Administrators` for the current process.
    pub(crate) fn current() -> io::Result<Self> {
        let token = open_current_process_token()?;
        let user = query_token_user(&token)?;
        let owner = query_token_owner(&token)?;
        let system = SidBuf::well_known(WinLocalSystemSid)?;
        let admins = SidBuf::well_known(WinBuiltinAdministratorsSid)?;
        Ok(Self {
            user,
            owner,
            system,
            admins,
        })
    }

    pub(crate) fn user_sid(&self) -> &SidBuf {
        &self.user
    }

    pub(crate) fn owner_sid(&self) -> &SidBuf {
        &self.owner
    }

    /// Whether `TokenOwner` differs from `TokenUser` (true for elevated admin/CI tokens).
    pub(crate) fn has_distinct_owner(&self) -> bool {
        !self.user.equals(&self.owner)
    }

    /// Accepts `TokenUser` or `TokenOwner` as a legitimate file/directory owner.
    fn is_allowed_owner(&self, owner: &SidBuf) -> bool {
        self.user.equals(owner) || self.owner.equals(owner)
    }

    /// Accepts only `TokenUser`, `TokenOwner`, `NT AUTHORITY\SYSTEM`, or
    /// `BUILTIN\Administrators` on `ACCESS_ALLOWED_ACE` entries.
    fn is_allowed_trustee(&self, trustee: &SidBuf) -> bool {
        self.user.equals(trustee)
            || self.owner.equals(trustee)
            || self.system.equals(trustee)
            || self.admins.equals(trustee)
    }
}

/// Lifetime-bound reference to a stack-initialized absolute `SECURITY_DESCRIPTOR`
/// carrying a `SE_DACL_PROTECTED` private DACL.
pub(crate) struct SecurityDescriptorRef<'a> {
    ptr: *const SECURITY_DESCRIPTOR,
    _lifetime: PhantomData<&'a SECURITY_DESCRIPTOR>,
}

impl SecurityDescriptorRef<'_> {
    pub(crate) fn as_ptr(&self) -> *const SECURITY_DESCRIPTOR {
        self.ptr
    }
}

/// Owned, 8-byte aligned Win32 `ACL` granting `FILE_ALL_ACCESS` exclusively to
/// `TokenUser` (and `TokenOwner` when distinct).
///
/// Storing only the `ACL` bytes (never a self-referential `SECURITY_DESCRIPTOR`)
/// keeps this type trivially `Send + Sync` and safe to move.
#[derive(Clone, Debug)]
pub(crate) struct PrivateDacl {
    acl_buf: AlignedBuf,
}

impl PrivateDacl {
    /// Builds a private DACL for newly created store directories.
    ///
    /// Includes `OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE` so even external
    /// writers inside the store directory inherit only the private user/owner ACEs
    /// rather than falling back to a broader default DACL.
    pub(crate) fn for_directory(identity: &ProcessIdentity) -> io::Result<Self> {
        Self::build(identity, OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE)
    }

    /// Builds a private DACL for newly created entry and lock files.
    pub(crate) fn for_file(identity: &ProcessIdentity) -> io::Result<Self> {
        Self::build(identity, 0)
    }

    fn build(identity: &ProcessIdentity, ace_flags: ACE_FLAGS) -> io::Result<Self> {
        let ace_overhead = size_of::<ACCESS_ALLOWED_ACE>() - size_of::<u32>();
        let mut total = size_of::<ACL>()
            .checked_add(ace_overhead)
            .and_then(|n| n.checked_add(identity.user_sid().byte_len()))
            .ok_or_else(|| io::Error::from(ErrorKind::InvalidInput))?;
        if identity.has_distinct_owner() {
            total = total
                .checked_add(ace_overhead)
                .and_then(|n| n.checked_add(identity.owner_sid().byte_len()))
                .ok_or_else(|| io::Error::from(ErrorKind::InvalidInput))?;
        }
        // Win32 requires ACL sizes to be DWORD-aligned and fit in `u16`.
        let acl_size = total
            .checked_add(3)
            .map(|n| n & !3)
            .ok_or_else(|| io::Error::from(ErrorKind::InvalidInput))?;
        if acl_size > usize::from(u16::MAX) {
            return Err(ErrorKind::InvalidInput.into());
        }
        let acl_size_u32 =
            u32::try_from(acl_size).map_err(|_| io::Error::from(ErrorKind::InvalidInput))?;

        let mut acl_buf = AlignedBuf::zeroed(acl_size);
        let acl_ptr: *mut ACL = acl_buf.as_aligned_mut_ptr();

        // SAFETY: `acl_ptr` is 8-byte aligned (>= `align_of::<ACL>()`), points to
        // `acl_size_u32` writable zeroed bytes, and `acl_size_u32` is DWORD-aligned
        // and <= `u16::MAX`.
        #[allow(unsafe_code)]
        let init_ok = unsafe { InitializeAcl(acl_ptr, acl_size_u32, ACL_REVISION) };
        if init_ok == 0 {
            return Err(io::Error::last_os_error());
        }

        // SAFETY: `acl_ptr` was initialized by `InitializeAcl` with exact space
        // for this ACE, and `identity.user_sid().as_psid()` is a valid SID.
        #[allow(unsafe_code)]
        let user_ok = unsafe {
            AddAccessAllowedAceEx(
                acl_ptr,
                ACL_REVISION,
                ace_flags,
                FILE_ALL_ACCESS,
                identity.user_sid().as_psid(),
            )
        };
        if user_ok == 0 {
            return Err(io::Error::last_os_error());
        }

        if identity.has_distinct_owner() {
            // SAFETY: `acl_ptr` was sized to hold both the user and distinct owner
            // ACEs, and `identity.owner_sid().as_psid()` is a valid SID.
            #[allow(unsafe_code)]
            let owner_ok = unsafe {
                AddAccessAllowedAceEx(
                    acl_ptr,
                    ACL_REVISION,
                    ace_flags,
                    FILE_ALL_ACCESS,
                    identity.owner_sid().as_psid(),
                )
            };
            if owner_ok == 0 {
                return Err(io::Error::last_os_error());
            }
        }

        Ok(Self { acl_buf })
    }

    /// Constructs a temporary absolute `SECURITY_DESCRIPTOR` with `SE_DACL_PROTECTED`
    /// referencing this DACL and passes it to `f`.
    pub(crate) fn with_security_descriptor<R>(
        &self,
        f: impl FnOnce(&SecurityDescriptorRef<'_>) -> io::Result<R>,
    ) -> io::Result<R> {
        let mut sd = SECURITY_DESCRIPTOR::default();
        let sd_ptr: PSECURITY_DESCRIPTOR = (&raw mut sd).cast();

        // SAFETY: `sd_ptr` points to a valid writable `SECURITY_DESCRIPTOR` on the stack.
        #[allow(unsafe_code)]
        let init_ok = unsafe { InitializeSecurityDescriptor(sd_ptr, SECURITY_DESCRIPTOR_REVISION) };
        if init_ok == 0 {
            return Err(io::Error::last_os_error());
        }

        // SAFETY: `sd_ptr` was initialized above and `self.acl_buf` holds an
        // initialized `ACL` that outlives `sd` for the duration of this scope.
        #[allow(unsafe_code)]
        let dacl_ok =
            unsafe { SetSecurityDescriptorDacl(sd_ptr, 1, self.acl_buf.as_aligned_ptr(), 0) };
        if dacl_ok == 0 {
            return Err(io::Error::last_os_error());
        }

        // SAFETY: `sd_ptr` is an initialized absolute `SECURITY_DESCRIPTOR`; setting
        // `SE_DACL_PROTECTED` blocks parent ACE inheritance upon object creation.
        #[allow(unsafe_code)]
        let ctrl_ok =
            unsafe { SetSecurityDescriptorControl(sd_ptr, SE_DACL_PROTECTED, SE_DACL_PROTECTED) };
        if ctrl_ok == 0 {
            return Err(io::Error::last_os_error());
        }

        let sd_ref = SecurityDescriptorRef {
            ptr: &raw const sd,
            _lifetime: PhantomData,
        };
        f(&sd_ref)
    }
}

/// Verifies that an open file or directory handle is owned by the current
/// process (`TokenUser` or `TokenOwner`), has an explicit non-null DACL, and
/// grants access only to `{TokenUser, TokenOwner, NT AUTHORITY\SYSTEM,
/// BUILTIN\Administrators}`.
///
/// The handle must have been opened with `READ_CONTROL` access.
pub fn verify_handle_security(handle: BorrowedHandle<'_>) -> io::Result<()> {
    let identity = ProcessIdentity::current()?;
    verify_handle_security_with_identity(handle, &identity)
}

/// Verifies owner SID and DACL ACEs on `handle` against a pre-queried `ProcessIdentity`.
pub(crate) fn verify_handle_security_with_identity(
    handle: BorrowedHandle<'_>,
    identity: &ProcessIdentity,
) -> io::Result<()> {
    let mut owner_sid: PSID = ptr::null_mut();
    let mut dacl_ptr: *mut ACL = ptr::null_mut();
    let mut sd_ptr: PSECURITY_DESCRIPTOR = ptr::null_mut();

    // SAFETY: `handle` is a valid open file/directory handle for this call, all
    // output pointers are valid stack locations, and `sd_ptr` is immediately wrapped
    // in `LocalAllocGuard` upon success.
    #[allow(unsafe_code)]
    let err = unsafe {
        GetSecurityInfo(
            handle.as_raw_handle(),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &raw mut owner_sid,
            ptr::null_mut(),
            &raw mut dacl_ptr,
            ptr::null_mut(),
            &raw mut sd_ptr,
        )
    };
    if err != ERROR_SUCCESS {
        return Err(win32_error_to_io(err));
    }
    let _sd_guard = LocalAllocGuard(sd_ptr);

    if sd_ptr.is_null() || owner_sid.is_null() {
        return Err(ErrorKind::PermissionDenied.into());
    }

    // SAFETY: `owner_sid` points inside the live `sd_ptr` allocation guarded by
    // `_sd_guard` and was checked non-null above.
    #[allow(unsafe_code)]
    let owner = unsafe { SidBuf::copy_from_valid_psid(owner_sid) }?;
    if !identity.is_allowed_owner(&owner) {
        return Err(ErrorKind::PermissionDenied.into());
    }

    // Verify the security descriptor explicitly carries a DACL (`SE_DACL_PRESENT`)
    // and that the DACL pointer is non-null (a NULL DACL grants Everyone full access).
    let mut control: u16 = 0;
    let mut revision: u32 = 0;
    // SAFETY: `sd_ptr` is the live security descriptor allocated by `GetSecurityInfo`.
    #[allow(unsafe_code)]
    let ctrl_ok =
        unsafe { GetSecurityDescriptorControl(sd_ptr, &raw mut control, &raw mut revision) };
    if ctrl_ok == 0 {
        return Err(io::Error::last_os_error());
    }
    if control & SE_DACL_PRESENT == 0 || dacl_ptr.is_null() {
        return Err(ErrorKind::PermissionDenied.into());
    }

    // SAFETY: `dacl_ptr` is a non-null DACL inside the live `sd_ptr` buffer.
    #[allow(unsafe_code)]
    let acl_valid = unsafe { IsValidAcl(dacl_ptr) };
    if acl_valid == 0 {
        return Err(ErrorKind::PermissionDenied.into());
    }

    let mut size_info = ACL_SIZE_INFORMATION::default();
    let size_info_len = u32::try_from(size_of::<ACL_SIZE_INFORMATION>())
        .expect("ACL_SIZE_INFORMATION size fits in u32");
    // SAFETY: `dacl_ptr` passed `IsValidAcl` inside the live `sd_ptr` buffer and
    // `size_info` is a stack-allocated `ACL_SIZE_INFORMATION` of `size_info_len` bytes.
    #[allow(unsafe_code)]
    let acl_info_ok = unsafe {
        GetAclInformation(
            dacl_ptr,
            (&raw mut size_info).cast(),
            size_info_len,
            AclSizeInformation,
        )
    };
    if acl_info_ok == 0 {
        return Err(io::Error::last_os_error());
    }

    let acl_bytes_in_use = usize::try_from(size_info.AclBytesInUse)
        .map_err(|_| io::Error::from(ErrorKind::PermissionDenied))?;
    if acl_bytes_in_use < size_of::<ACL>() {
        return Err(ErrorKind::PermissionDenied.into());
    }
    let dacl_base = dacl_ptr.addr();

    for ace_index in 0..size_info.AceCount {
        let mut ace_ptr: *mut c_void = ptr::null_mut();
        // SAFETY: `dacl_ptr` passed `IsValidAcl` and `ace_index < size_info.AceCount`.
        #[allow(unsafe_code)]
        let ace_ok = unsafe { GetAce(dacl_ptr, ace_index, &raw mut ace_ptr) };
        if ace_ok == 0 {
            return Err(io::Error::last_os_error());
        }
        if ace_ptr.is_null() {
            return Err(ErrorKind::PermissionDenied.into());
        }
        let Some(ace_offset) = ace_ptr.addr().checked_sub(dacl_base) else {
            return Err(ErrorKind::PermissionDenied.into());
        };
        if ace_offset < size_of::<ACL>() || ace_offset >= acl_bytes_in_use {
            return Err(ErrorKind::PermissionDenied.into());
        }
        let remaining = acl_bytes_in_use - ace_offset;
        // SAFETY: `IsValidAcl` and `GetAclInformation(AclSizeInformation)`
        // establish that `[dacl_ptr, dacl_ptr + acl_bytes_in_use)` is valid
        // initialized memory inside the live `sd_ptr` buffer, and `ace_offset`
        // lies strictly within `size_of::<ACL>()..acl_bytes_in_use`.
        #[allow(unsafe_code)]
        let ace_tail = unsafe { std::slice::from_raw_parts(ace_ptr.cast::<u8>(), remaining) };
        inspect_ace(ace_tail, identity)?;
    }

    Ok(())
}

/// Validates one ACE slice bounded by the enclosing DACL's `AclBytesInUse`.
fn inspect_ace(ace_bytes: &[u8], identity: &ProcessIdentity) -> io::Result<()> {
    let header_len = size_of::<ACE_HEADER>();
    if ace_bytes.len() < header_len {
        return Err(ErrorKind::PermissionDenied.into());
    }
    let ace_type = ace_bytes[offset_of!(ACE_HEADER, AceType)];
    let size_pos = offset_of!(ACE_HEADER, AceSize);
    let ace_size = usize::from(u16::from_ne_bytes([
        ace_bytes[size_pos],
        ace_bytes[size_pos + 1],
    ]));
    if ace_size < header_len || ace_size > ace_bytes.len() {
        return Err(ErrorKind::PermissionDenied.into());
    }
    let ace_slice = &ace_bytes[..ace_size];

    match u32::from(ace_type) {
        // Deny ACEs only restrict access; never grant access.
        ACCESS_DENIED_ACE_TYPE | ACCESS_DENIED_OBJECT_ACE_TYPE => Ok(()),
        ACCESS_ALLOWED_ACE_TYPE => {
            let sid_offset = offset_of!(ACCESS_ALLOWED_ACE, SidStart);
            // Verify `AceSize` encloses the fixed `ACCESS_ALLOWED_ACE` header plus
            // at least the 8-byte binary SID header BEFORE reading any SID byte.
            let min_ace_len = size_of::<ACCESS_ALLOWED_ACE>().max(sid_offset + MIN_SID_BYTES);
            if ace_slice.len() < min_ace_len {
                return Err(ErrorKind::PermissionDenied.into());
            }

            // Read `SubAuthorityCount` (byte 1 of the binary SID) and bound the
            // full SID inside `ace_slice` BEFORE copying into an aligned `SidBuf`.
            let sub_authority_count = ace_slice[sid_offset + 1];
            if sub_authority_count > MAX_SID_SUB_AUTHORITIES {
                return Err(ErrorKind::PermissionDenied.into());
            }
            let expected_sid_len = MIN_SID_BYTES + 4 * usize::from(sub_authority_count);
            let sid_end = sid_offset
                .checked_add(expected_sid_len)
                .ok_or_else(|| io::Error::from(ErrorKind::PermissionDenied))?;
            let sid_bytes = ace_slice
                .get(sid_offset..sid_end)
                .ok_or_else(|| io::Error::from(ErrorKind::PermissionDenied))?;

            let trustee = SidBuf::from_bytes_exact(sid_bytes)?;
            if !identity.is_allowed_trustee(&trustee) {
                return Err(ErrorKind::PermissionDenied.into());
            }
            Ok(())
        }
        // Fail closed on object/callback/compound/unknown ACE types.
        _ => Err(ErrorKind::PermissionDenied.into()),
    }
}

fn open_current_process_token() -> io::Result<OwnedHandle> {
    let mut raw_token: HANDLE = ptr::null_mut();
    // SAFETY: `GetCurrentProcess()` returns the current-process pseudo-handle
    // (which must not be closed) and `OpenProcessToken` writes a new token handle
    // into `raw_token` when it returns non-zero.
    #[allow(unsafe_code)]
    let ok = unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &raw mut raw_token) };
    if ok == 0 {
        return Err(io::Error::last_os_error());
    }
    if raw_token.is_null() || raw_token == INVALID_HANDLE_VALUE {
        return Err(io::Error::other("OpenProcessToken returned invalid handle"));
    }
    // SAFETY: `OpenProcessToken` succeeded and returned a valid non-null owned handle.
    #[allow(unsafe_code)]
    Ok(unsafe { OwnedHandle::from_raw_handle(raw_token) })
}

fn query_token_info(
    token: &OwnedHandle,
    class: windows_sys::Win32::Security::TOKEN_INFORMATION_CLASS,
    min_size: usize,
) -> io::Result<AlignedBuf> {
    let mut needed: u32 = 0;
    // SAFETY: Passing null buffer with length 0 queries the required byte size
    // into `needed`.
    #[allow(unsafe_code)]
    let first_ok = unsafe {
        GetTokenInformation(
            token.as_raw_handle(),
            class,
            ptr::null_mut(),
            0,
            &raw mut needed,
        )
    };
    if first_ok != 0 {
        return Err(io::Error::other(
            "GetTokenInformation unexpectedly succeeded with zero-length buffer",
        ));
    }
    let last_err = io::Error::last_os_error();
    if last_err.raw_os_error() != i32::try_from(ERROR_INSUFFICIENT_BUFFER).ok() {
        return Err(last_err);
    }

    let needed_usize =
        usize::try_from(needed).map_err(|_| io::Error::from(ErrorKind::InvalidData))?;
    if needed_usize < min_size || needed_usize > MAX_TOKEN_INFO_BYTES {
        return Err(ErrorKind::InvalidData.into());
    }

    let mut buf = AlignedBuf::zeroed(needed_usize);
    let mut returned: u32 = 0;
    // SAFETY: `buf` is 8-byte aligned and owns `needed` writable bytes.
    #[allow(unsafe_code)]
    let second_ok = unsafe {
        GetTokenInformation(
            token.as_raw_handle(),
            class,
            buf.as_mut_ptr().cast(),
            needed,
            &raw mut returned,
        )
    };
    if second_ok == 0 {
        return Err(io::Error::last_os_error());
    }
    let returned_usize =
        usize::try_from(returned).map_err(|_| io::Error::from(ErrorKind::InvalidData))?;
    if returned_usize < min_size || returned_usize > buf.byte_len() {
        return Err(ErrorKind::InvalidData.into());
    }
    buf.truncate(returned_usize);
    Ok(buf)
}

fn query_token_user(token: &OwnedHandle) -> io::Result<SidBuf> {
    let buf = query_token_info(token, TokenUser, size_of::<TOKEN_USER>())?;
    // SAFETY: `buf` is 8-byte aligned (>= `align_of::<TOKEN_USER>()`) and has at
    // least `size_of::<TOKEN_USER>()` initialized bytes written by `GetTokenInformation`;
    // `User.Sid` points inside `buf`, which stays live across `copy_from_valid_psid`.
    #[allow(unsafe_code)]
    unsafe {
        let sid = (*buf.as_aligned_ptr::<TOKEN_USER>()).User.Sid;
        SidBuf::copy_from_valid_psid(sid)
    }
}

fn query_token_owner(token: &OwnedHandle) -> io::Result<SidBuf> {
    let buf = query_token_info(token, TokenOwner, size_of::<TOKEN_OWNER>())?;
    // SAFETY: `buf` is 8-byte aligned (>= `align_of::<TOKEN_OWNER>()`) and has at
    // least `size_of::<TOKEN_OWNER>()` initialized bytes written by `GetTokenInformation`;
    // `Owner` points inside `buf`, which stays live across `copy_from_valid_psid`.
    #[allow(unsafe_code)]
    unsafe {
        let sid = (*buf.as_aligned_ptr::<TOKEN_OWNER>()).Owner;
        SidBuf::copy_from_valid_psid(sid)
    }
}

pub(crate) fn win32_error_to_io(err: u32) -> io::Error {
    match i32::try_from(err) {
        Ok(code) => io::Error::from_raw_os_error(code),
        Err(_) => io::Error::other(format!("Win32 error 0x{err:08x}")),
    }
}

#[cfg(test)]
mod tests {
    use windows_sys::Win32::Security::{WinBuiltinUsersSid, WinWorldSid};
    use windows_sys::Win32::System::SystemServices::{
        ACCESS_ALLOWED_CALLBACK_ACE_TYPE, ACCESS_ALLOWED_OBJECT_ACE_TYPE,
    };

    use super::*;

    fn build_synthetic_allow_ace(
        ace_type: u8,
        sid: &SidBuf,
        declared_size: Option<u16>,
    ) -> AlignedBuf {
        let sid_offset = offset_of!(ACCESS_ALLOWED_ACE, SidStart);
        let actual_size = sid_offset + sid.byte_len();
        let mut buf = AlignedBuf::zeroed(actual_size.max(size_of::<ACCESS_ALLOWED_ACE>()));
        let ace_size = declared_size.unwrap_or_else(|| u16::try_from(actual_size).unwrap());
        let header = ACE_HEADER {
            AceType: ace_type,
            AceFlags: 0,
            AceSize: ace_size,
        };
        let bytes = buf.as_bytes_mut();
        bytes[0] = header.AceType;
        bytes[1] = header.AceFlags;
        bytes[2..4].copy_from_slice(&header.AceSize.to_ne_bytes());
        bytes[4..8].copy_from_slice(&FILE_ALL_ACCESS.to_ne_bytes());
        bytes[sid_offset..sid_offset + sid.byte_len()].copy_from_slice(sid.0.as_bytes());
        buf
    }

    #[test]
    fn inspect_ace_enforces_allowlist_bounds_and_fails_closed_on_unknown_types() {
        let identity = ProcessIdentity::current().unwrap();
        let everyone = SidBuf::well_known(WinWorldSid).unwrap();
        let users = SidBuf::well_known(WinBuiltinUsersSid).unwrap();

        // Allowed trustees pass.
        for sid in [
            identity.user_sid(),
            identity.owner_sid(),
            &identity.system,
            &identity.admins,
        ] {
            let ace = build_synthetic_allow_ace(
                u8::try_from(ACCESS_ALLOWED_ACE_TYPE).unwrap(),
                sid,
                None,
            );
            inspect_ace(ace.as_bytes(), &identity).unwrap();
        }

        // Untrusted trustees fail closed.
        for sid in [&everyone, &users] {
            let ace = build_synthetic_allow_ace(
                u8::try_from(ACCESS_ALLOWED_ACE_TYPE).unwrap(),
                sid,
                None,
            );
            assert_eq!(
                inspect_ace(ace.as_bytes(), &identity).unwrap_err().kind(),
                ErrorKind::PermissionDenied
            );
        }

        // Deny ACE types are allowed (restrictive only).
        for deny_type in [ACCESS_DENIED_ACE_TYPE, ACCESS_DENIED_OBJECT_ACE_TYPE] {
            let ace = build_synthetic_allow_ace(u8::try_from(deny_type).unwrap(), &everyone, None);
            inspect_ace(ace.as_bytes(), &identity).unwrap();
        }

        // Object / callback / unknown allow ACE types fail closed even for TokenUser.
        for unknown_type in [
            ACCESS_ALLOWED_OBJECT_ACE_TYPE,
            ACCESS_ALLOWED_CALLBACK_ACE_TYPE,
            0x7F,
        ] {
            let ace = build_synthetic_allow_ace(
                u8::try_from(unknown_type).unwrap(),
                identity.user_sid(),
                None,
            );
            assert_eq!(
                inspect_ace(ace.as_bytes(), &identity).unwrap_err().kind(),
                ErrorKind::PermissionDenied
            );
        }

        // Truncated AceSize (smaller than header, smaller than min ACE, smaller than SID) fails closed.
        let sid_offset = offset_of!(ACCESS_ALLOWED_ACE, SidStart);
        let full_size = u16::try_from(sid_offset + identity.user_sid().byte_len()).unwrap();
        for truncated in [0u16, 2, 8, 12, full_size - 1] {
            let ace = build_synthetic_allow_ace(
                u8::try_from(ACCESS_ALLOWED_ACE_TYPE).unwrap(),
                identity.user_sid(),
                Some(truncated),
            );
            assert_eq!(
                inspect_ace(ace.as_bytes(), &identity).unwrap_err().kind(),
                ErrorKind::PermissionDenied,
                "truncated AceSize={truncated} must fail closed"
            );
        }

        // Oversized AceSize exceeding the enclosing DACL slice must fail closed without OOB reads.
        let oversized = build_synthetic_allow_ace(
            u8::try_from(ACCESS_ALLOWED_ACE_TYPE).unwrap(),
            identity.user_sid(),
            Some(full_size + 1),
        );
        assert_eq!(
            inspect_ace(oversized.as_bytes(), &identity)
                .unwrap_err()
                .kind(),
            ErrorKind::PermissionDenied
        );

        // Slice shorter than ACE_HEADER must also fail closed.
        assert_eq!(
            inspect_ace(&[0u8; 2], &identity).unwrap_err().kind(),
            ErrorKind::PermissionDenied
        );

        // Bogus SubAuthorityCount > 15 fails closed before calling IsValidSid.
        let mut bad_subauth = build_synthetic_allow_ace(
            u8::try_from(ACCESS_ALLOWED_ACE_TYPE).unwrap(),
            identity.user_sid(),
            None,
        );
        bad_subauth.as_bytes_mut()[sid_offset + 1] = MAX_SID_SUB_AUTHORITIES + 1;
        assert_eq!(
            inspect_ace(bad_subauth.as_bytes(), &identity)
                .unwrap_err()
                .kind(),
            ErrorKind::PermissionDenied
        );
    }
}
