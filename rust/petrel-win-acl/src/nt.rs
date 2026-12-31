//! Safe wrappers over NT handle-relative file system calls (`NtCreateFile`,
//! `NtQueryDirectoryFile`, `NtSetInformationFile`) and Win32 handle inspection
//! (`GetFileInformationByHandle`, `GetFileInformationByHandleEx`).

use std::ffi::OsStr;
use std::io::{self, ErrorKind};
use std::mem::{align_of, offset_of, size_of};
use std::os::windows::ffi::OsStrExt as _;
use std::os::windows::io::{AsRawHandle as _, BorrowedHandle, FromRawHandle as _, OwnedHandle};
use std::ptr;

use windows_sys::Wdk::Foundation::OBJECT_ATTRIBUTES;
use windows_sys::Wdk::Storage::FileSystem::{
    FILE_DIRECTORY_FILE, FILE_DISPOSITION_DELETE, FILE_DISPOSITION_INFORMATION,
    FILE_DISPOSITION_INFORMATION_EX, FILE_DISPOSITION_POSIX_SEMANTICS, FILE_LINK_INFORMATION,
    FILE_NAMES_INFORMATION, FILE_OPEN, FILE_OPEN_REPARSE_POINT, FILE_RENAME_INFORMATION,
    FILE_RENAME_POSIX_SEMANTICS, FILE_RENAME_REPLACE_IF_EXISTS, FILE_SYNCHRONOUS_IO_NONALERT,
    FileDispositionInformation, FileDispositionInformationEx, FileLinkInformation,
    FileNamesInformation, FileRenameInformation, FileRenameInformationEx,
    NTCREATEFILE_CREATE_DISPOSITION, NTCREATEFILE_CREATE_OPTIONS, NtCreateFile,
    NtQueryDirectoryFile, NtSetInformationFile,
};
use windows_sys::Win32::Foundation::{
    ERROR_MR_MID_NOT_FOUND, ERROR_SHARING_VIOLATION, HANDLE, INVALID_HANDLE_VALUE, NTSTATUS,
    OBJ_CASE_INSENSITIVE, RtlNtStatusToDosError, STATUS_ACCESS_DENIED, STATUS_BUFFER_OVERFLOW,
    STATUS_DELETE_PENDING, STATUS_INVALID_INFO_CLASS, STATUS_INVALID_PARAMETER,
    STATUS_NO_MORE_FILES, STATUS_NO_SUCH_FILE, STATUS_NOT_SUPPORTED, STATUS_OBJECT_NAME_COLLISION,
    STATUS_OBJECT_NAME_NOT_FOUND, STATUS_OBJECT_PATH_NOT_FOUND, STATUS_SHARING_VIOLATION,
    STATUS_SUCCESS, UNICODE_STRING,
};
use windows_sys::Win32::Security::{
    SECURITY_QUALITY_OF_SERVICE, SECURITY_STATIC_TRACKING, SecurityAnonymous,
};
use windows_sys::Win32::Storage::FileSystem::{
    BY_HANDLE_FILE_INFORMATION, CreateFileW, FILE_ACCESS_RIGHTS, FILE_ATTRIBUTE_DEVICE,
    FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_NORMAL, FILE_ATTRIBUTE_REPARSE_POINT,
    FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT, FILE_FLAGS_AND_ATTRIBUTES,
    FILE_LIST_DIRECTORY, FILE_READ_ATTRIBUTES, FILE_SHARE_DELETE, FILE_SHARE_MODE, FILE_SHARE_READ,
    FILE_SHARE_WRITE, FILE_STANDARD_INFO, FILE_TRAVERSE, FileStandardInfo,
    GetFileInformationByHandle, GetFileInformationByHandleEx, OPEN_EXISTING, SECURITY_ANONYMOUS,
    SECURITY_SQOS_PRESENT, SYNCHRONIZE,
};
use windows_sys::Win32::System::IO::IO_STATUS_BLOCK;

use crate::acl::SecurityDescriptorRef;
use crate::buf::AlignedBuf;

/// Initial buffer size (8 KiB) for `NtQueryDirectoryFile`.
const DIR_ENUM_INITIAL_BYTES: usize = 8192;
/// Maximum buffer size (64 KiB) if a directory entry triggers `STATUS_BUFFER_OVERFLOW`.
const DIR_ENUM_MAX_BYTES: usize = 65536;

/// Mirror of `FILE_STANDARD_INFO` using `u8` for NT `BOOLEAN` fields so a
/// non-0/1 byte from any filesystem filter can never cause Rust `bool` UB.
#[repr(C)]
#[derive(Clone, Copy, Default)]
struct RawFileStandardInfo {
    allocation_size: i64,
    end_of_file: i64,
    number_of_links: u32,
    delete_pending: u8,
    directory: u8,
}

const _: () = {
    assert!(size_of::<RawFileStandardInfo>() == size_of::<FILE_STANDARD_INFO>());
    assert!(align_of::<RawFileStandardInfo>() == align_of::<FILE_STANDARD_INFO>());
    assert!(
        offset_of!(RawFileStandardInfo, delete_pending)
            == offset_of!(FILE_STANDARD_INFO, DeletePending)
    );
    assert!(
        offset_of!(RawFileStandardInfo, directory) == offset_of!(FILE_STANDARD_INFO, Directory)
    );
};

/// Handle metadata queried directly from an open kernel handle.
#[derive(Clone, Copy, Debug)]
pub(crate) struct HandleMetadata {
    pub(crate) attributes: u32,
    pub(crate) delete_pending: bool,
    pub(crate) is_directory: bool,
}

/// Validates and UTF-16-encodes a single relative component name (`&OsStr`).
///
/// Rejects empty strings, `.`, `..`, embedded NULs, path separators (`/`, `\`),
/// drive/ADS colons (`:`), and names whose UTF-16 byte length exceeds `u16::MAX`.
pub(crate) fn encode_component_utf16(component: &OsStr) -> io::Result<Vec<u16>> {
    let utf16: Vec<u16> = component.encode_wide().collect();
    validate_utf16_component(&utf16)?;
    Ok(utf16)
}

/// Validates and UTF-16-encodes a single entry filename (`&str`).
pub(crate) fn encode_entry_name_utf16(name: &str) -> io::Result<Vec<u16>> {
    let utf16: Vec<u16> = name.encode_utf16().collect();
    validate_utf16_component(&utf16)?;
    Ok(utf16)
}

fn validate_utf16_component(utf16: &[u16]) -> io::Result<()> {
    if utf16.is_empty() {
        return Err(ErrorKind::InvalidInput.into());
    }
    if utf16 == [u16::from(b'.')] || utf16 == [u16::from(b'.'), u16::from(b'.')] {
        return Err(ErrorKind::InvalidInput.into());
    }
    if utf16.iter().any(|&unit| {
        unit == 0 || unit == u16::from(b'/') || unit == u16::from(b'\\') || unit == u16::from(b':')
    }) {
        return Err(ErrorKind::InvalidInput.into());
    }
    let byte_len = utf16
        .len()
        .checked_mul(size_of::<u16>())
        .ok_or_else(|| io::Error::from(ErrorKind::InvalidInput))?;
    if byte_len > usize::from(u16::MAX) {
        return Err(ErrorKind::InvalidInput.into());
    }
    Ok(())
}

/// Opens a local drive root (`\\?\X:\`) with `FILE_FLAG_OPEN_REPARSE_POINT` and
/// `SECURITY_ANONYMOUS` to anchor handle-relative component traversal.
pub(crate) fn open_drive_root(drive_letter: u8) -> io::Result<OwnedHandle> {
    if !drive_letter.is_ascii_alphabetic() {
        return Err(ErrorKind::PermissionDenied.into());
    }
    let upper = drive_letter.to_ascii_uppercase();
    let root_wide: [u16; 8] = [
        u16::from(b'\\'),
        u16::from(b'\\'),
        u16::from(b'?'),
        u16::from(b'\\'),
        u16::from(upper),
        u16::from(b':'),
        u16::from(b'\\'),
        0,
    ];

    // SAFETY: `root_wide` is NUL-terminated UTF-16, no security attributes or
    // template handle are passed, and `INVALID_HANDLE_VALUE`/null are checked below.
    #[allow(unsafe_code)]
    let raw = unsafe {
        CreateFileW(
            root_wide.as_ptr(),
            FILE_TRAVERSE | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS
                | FILE_FLAG_OPEN_REPARSE_POINT
                | SECURITY_SQOS_PRESENT
                | SECURITY_ANONYMOUS,
            ptr::null_mut(),
        )
    };
    if raw == INVALID_HANDLE_VALUE || raw.is_null() {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `CreateFileW` returned a valid non-null owned handle.
    #[allow(unsafe_code)]
    Ok(unsafe { OwnedHandle::from_raw_handle(raw) })
}

/// Opens or creates a child object relative to `root_dir` via `NtCreateFile`.
///
/// Passing an empty `relative_name_utf16` reopens `root_dir` itself with a new
/// kernel file object (and independent directory-enumeration cursor).
///
/// Always forces `SYNCHRONIZE`, `FILE_SYNCHRONOUS_IO_NONALERT`,
/// `FILE_OPEN_REPARSE_POINT`, and `SecurityAnonymous` SQOS so:
/// - returned handles work with synchronous `std::fs::File` I/O and never return
///   `STATUS_PENDING` against a stack `IO_STATUS_BLOCK`;
/// - NTFS symlinks and junctions are never transparently traversed.
#[allow(clippy::too_many_arguments)]
pub(crate) fn nt_create_relative(
    root_dir: BorrowedHandle<'_>,
    relative_name_utf16: &[u16],
    desired_access: FILE_ACCESS_RIGHTS,
    file_attributes: FILE_FLAGS_AND_ATTRIBUTES,
    share_access: FILE_SHARE_MODE,
    create_disposition: NTCREATEFILE_CREATE_DISPOSITION,
    create_options: NTCREATEFILE_CREATE_OPTIONS,
    security_descriptor: Option<&SecurityDescriptorRef<'_>>,
) -> io::Result<OwnedHandle> {
    let unicode_name = if relative_name_utf16.is_empty() {
        UNICODE_STRING {
            Length: 0,
            MaximumLength: 0,
            Buffer: ptr::null_mut(),
        }
    } else {
        validate_utf16_component(relative_name_utf16)?;
        let byte_len = relative_name_utf16
            .len()
            .checked_mul(size_of::<u16>())
            .and_then(|n| u16::try_from(n).ok())
            .ok_or_else(|| io::Error::from(ErrorKind::InvalidInput))?;
        UNICODE_STRING {
            Length: byte_len,
            MaximumLength: byte_len,
            // `NtCreateFile` only reads `ObjectName->Buffer`.
            Buffer: relative_name_utf16.as_ptr().cast_mut(),
        }
    };

    let sqos = SECURITY_QUALITY_OF_SERVICE {
        Length: u32::try_from(size_of::<SECURITY_QUALITY_OF_SERVICE>())
            .expect("SECURITY_QUALITY_OF_SERVICE size fits in u32"),
        ImpersonationLevel: SecurityAnonymous,
        ContextTrackingMode: SECURITY_STATIC_TRACKING,
        EffectiveOnly: u8::from(true),
    };

    let obj_attrs = OBJECT_ATTRIBUTES {
        Length: u32::try_from(size_of::<OBJECT_ATTRIBUTES>())
            .expect("OBJECT_ATTRIBUTES size fits in u32"),
        RootDirectory: root_dir.as_raw_handle(),
        ObjectName: &raw const unicode_name,
        Attributes: OBJ_CASE_INSENSITIVE,
        SecurityDescriptor: security_descriptor.map_or(ptr::null(), SecurityDescriptorRef::as_ptr),
        SecurityQualityOfService: &raw const sqos,
    };

    let desired_access = desired_access | SYNCHRONIZE;
    let create_options = create_options | FILE_SYNCHRONOUS_IO_NONALERT | FILE_OPEN_REPARSE_POINT;

    let mut raw_handle: HANDLE = ptr::null_mut();
    let mut io_status = IO_STATUS_BLOCK::default();

    // SAFETY: `obj_attrs` references `unicode_name`, `sqos`, and any optional
    // `SecurityDescriptorRef`, all of which remain valid for the entire synchronous
    // syscall (`FILE_SYNCHRONOUS_IO_NONALERT` + `SYNCHRONIZE`). `io_status` and
    // `raw_handle` are valid stack outputs.
    #[allow(unsafe_code)]
    let status = unsafe {
        NtCreateFile(
            &raw mut raw_handle,
            desired_access,
            &raw const obj_attrs,
            &raw mut io_status,
            ptr::null(),
            file_attributes,
            share_access,
            create_disposition,
            create_options,
            ptr::null(),
            0,
        )
    };
    if status != STATUS_SUCCESS {
        return Err(ntstatus_to_io_error(status));
    }
    if raw_handle.is_null() || raw_handle == INVALID_HANDLE_VALUE {
        return Err(io::Error::other("NtCreateFile returned invalid handle"));
    }
    // SAFETY: `NtCreateFile` returned `STATUS_SUCCESS` with a valid non-null handle.
    #[allow(unsafe_code)]
    Ok(unsafe { OwnedHandle::from_raw_handle(raw_handle) })
}

/// Queries file attributes and `FileStandardInfo` directly on an open handle.
pub(crate) fn query_handle_metadata(handle: BorrowedHandle<'_>) -> io::Result<HandleMetadata> {
    let mut by_handle = BY_HANDLE_FILE_INFORMATION::default();
    // SAFETY: `handle` is an open handle for this call and `by_handle` is a valid
    // stack-allocated `BY_HANDLE_FILE_INFORMATION`.
    #[allow(unsafe_code)]
    let info_ok = unsafe { GetFileInformationByHandle(handle.as_raw_handle(), &raw mut by_handle) };
    if info_ok == 0 {
        return Err(io::Error::last_os_error());
    }

    let mut std_info = RawFileStandardInfo::default();
    let std_info_len = u32::try_from(size_of::<RawFileStandardInfo>())
        .expect("RawFileStandardInfo size fits in u32");
    // SAFETY: `RawFileStandardInfo` has identical size, alignment, and field
    // offsets to `FILE_STANDARD_INFO` (verified by compile-time assertions above),
    // and `handle` is valid for this call.
    #[allow(unsafe_code)]
    let std_ok = unsafe {
        GetFileInformationByHandleEx(
            handle.as_raw_handle(),
            FileStandardInfo,
            (&raw mut std_info).cast(),
            std_info_len,
        )
    };
    if std_ok == 0 {
        return Err(io::Error::last_os_error());
    }

    Ok(HandleMetadata {
        attributes: by_handle.dwFileAttributes,
        delete_pending: std_info.delete_pending != 0,
        is_directory: std_info.directory != 0,
    })
}

/// Verifies an open handle refers to an active, non-reparse, non-device directory.
pub(crate) fn check_directory_handle(handle: BorrowedHandle<'_>) -> io::Result<()> {
    let meta = query_handle_metadata(handle)?;
    if meta.delete_pending {
        return Err(ErrorKind::NotFound.into());
    }
    if !meta.is_directory
        || meta.attributes & FILE_ATTRIBUTE_DIRECTORY == 0
        || meta.attributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE) != 0
    {
        return Err(ErrorKind::PermissionDenied.into());
    }
    Ok(())
}

/// Verifies an open handle refers to a regular, non-reparse, non-device file.
pub(crate) fn check_regular_file_handle(handle: BorrowedHandle<'_>) -> io::Result<()> {
    let meta = query_handle_metadata(handle)?;
    if meta.delete_pending {
        return Err(ErrorKind::NotFound.into());
    }
    if meta.is_directory
        || meta.attributes
            & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE)
            != 0
    {
        return Err(ErrorKind::PermissionDenied.into());
    }
    Ok(())
}

/// Lists entry filenames inside `dir_handle` using a fresh reopened directory
/// handle so concurrent callers never share an enumeration cursor.
pub(crate) fn query_directory_names(dir_handle: BorrowedHandle<'_>) -> io::Result<Vec<String>> {
    let enum_handle = nt_create_relative(
        dir_handle,
        &[],
        FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
        FILE_ATTRIBUTE_NORMAL,
        FILE_SHARE_READ | FILE_SHARE_WRITE,
        FILE_OPEN,
        FILE_DIRECTORY_FILE,
        None,
    )?;

    let mut buf = AlignedBuf::zeroed(DIR_ENUM_INITIAL_BYTES);
    let mut names = Vec::new();
    let mut restart_scan = true;

    loop {
        let buf_len_u32 =
            u32::try_from(buf.byte_len()).map_err(|_| io::Error::from(ErrorKind::InvalidInput))?;
        let mut io_status = IO_STATUS_BLOCK::default();

        // SAFETY: `enum_handle` was opened synchronously (`FILE_SYNCHRONOUS_IO_NONALERT`
        // + `SYNCHRONIZE`), `buf` is 8-byte aligned with `buf_len_u32` writable bytes,
        // and `io_status` lives on the stack until the synchronous call returns.
        #[allow(unsafe_code)]
        let status = unsafe {
            NtQueryDirectoryFile(
                enum_handle.as_raw_handle(),
                ptr::null_mut(),
                None,
                ptr::null(),
                &raw mut io_status,
                buf.as_mut_ptr().cast(),
                buf_len_u32,
                FileNamesInformation,
                u8::from(false),
                ptr::null(),
                u8::from(restart_scan),
            )
        };

        if status == STATUS_NO_MORE_FILES || status == STATUS_NO_SUCH_FILE {
            break;
        }
        if status == STATUS_BUFFER_OVERFLOW {
            let next_size = buf.byte_len().saturating_mul(2);
            if next_size > DIR_ENUM_MAX_BYTES {
                return Err(ntstatus_to_io_error(status));
            }
            buf = AlignedBuf::zeroed(next_size);
            names.clear();
            restart_scan = true;
            continue;
        }
        if status != STATUS_SUCCESS {
            return Err(ntstatus_to_io_error(status));
        }

        restart_scan = false;

        let bytes_written = io_status.Information.min(buf.byte_len());
        if bytes_written == 0 {
            break;
        }
        parse_directory_names_batch(buf.as_bytes(), bytes_written, &mut names)?;
    }

    Ok(names)
}

fn parse_directory_names_batch(
    raw: &[u8],
    bytes_written: usize,
    names: &mut Vec<String>,
) -> io::Result<()> {
    let name_field_offset = offset_of!(FILE_NAMES_INFORMATION, FileName);
    let next_offset_pos = offset_of!(FILE_NAMES_INFORMATION, NextEntryOffset);
    let name_len_pos = offset_of!(FILE_NAMES_INFORMATION, FileNameLength);
    let mut offset = 0usize;

    loop {
        if offset
            .checked_add(name_field_offset)
            .is_none_or(|end| end > bytes_written)
        {
            break;
        }
        let next_entry_offset = read_ne_u32(raw, offset + next_offset_pos)?;
        let name_byte_len_u32 = read_ne_u32(raw, offset + name_len_pos)?;
        let name_byte_len = usize::try_from(name_byte_len_u32)
            .map_err(|_| io::Error::from(ErrorKind::InvalidData))?;
        if name_byte_len % size_of::<u16>() != 0 {
            return Err(ErrorKind::InvalidData.into());
        }
        let name_start = offset + name_field_offset;
        let name_end = name_start
            .checked_add(name_byte_len)
            .ok_or_else(|| io::Error::from(ErrorKind::InvalidData))?;
        if name_end > bytes_written {
            return Err(ErrorKind::InvalidData.into());
        }

        let (pairs, _) = raw[name_start..name_end].as_chunks::<2>();
        let utf16: Vec<u16> = pairs.iter().map(|&pair| u16::from_ne_bytes(pair)).collect();
        if let Ok(name) = String::from_utf16(&utf16)
            && name != "."
            && name != ".."
        {
            names.push(name);
        }

        if next_entry_offset == 0 {
            break;
        }
        let step = usize::try_from(next_entry_offset)
            .map_err(|_| io::Error::from(ErrorKind::InvalidData))?;
        if step < name_field_offset {
            return Err(ErrorKind::InvalidData.into());
        }
        offset = offset
            .checked_add(step)
            .ok_or_else(|| io::Error::from(ErrorKind::InvalidData))?;
        if offset >= bytes_written {
            break;
        }
    }

    Ok(())
}

/// Atomically renames `file_handle` to `target_utf16` relative to `root_dir`.
///
/// Prefers `FileRenameInformationEx` with
/// `FILE_RENAME_REPLACE_IF_EXISTS | FILE_RENAME_POSIX_SEMANTICS`, falling back
/// to `FileRenameInformation` (`ReplaceIfExists = true`) if the filesystem does
/// not support the Ex information class.
pub(crate) fn set_rename_relative(
    file_handle: BorrowedHandle<'_>,
    root_dir: BorrowedHandle<'_>,
    target_utf16: &[u16],
) -> io::Result<()> {
    validate_utf16_component(target_utf16)?;

    let name_offset = offset_of!(FILE_RENAME_INFORMATION, FileName);
    let name_byte_len = target_utf16
        .len()
        .checked_mul(size_of::<u16>())
        .ok_or_else(|| io::Error::from(ErrorKind::InvalidInput))?;
    let name_byte_len_u32 =
        u32::try_from(name_byte_len).map_err(|_| io::Error::from(ErrorKind::InvalidInput))?;
    let total_len = name_offset
        .checked_add(name_byte_len)
        .ok_or_else(|| io::Error::from(ErrorKind::InvalidInput))?
        .max(size_of::<FILE_RENAME_INFORMATION>());
    let total_len_u32 =
        u32::try_from(total_len).map_err(|_| io::Error::from(ErrorKind::InvalidInput))?;

    let mut buf = AlignedBuf::zeroed(total_len);
    write_utf16_at(&mut buf, name_offset, target_utf16)?;

    // SAFETY: `buf` is 8-byte aligned (>= `align_of::<FILE_RENAME_INFORMATION>()`)
    // and at least `size_of::<FILE_RENAME_INFORMATION>()` bytes long.
    #[allow(unsafe_code)]
    unsafe {
        let info = &mut *buf.as_aligned_mut_ptr::<FILE_RENAME_INFORMATION>();
        info.Anonymous.Flags = FILE_RENAME_REPLACE_IF_EXISTS | FILE_RENAME_POSIX_SEMANTICS;
        info.RootDirectory = root_dir.as_raw_handle();
        info.FileNameLength = name_byte_len_u32;
    }

    let mut io_status = IO_STATUS_BLOCK::default();
    // SAFETY: `file_handle` was opened synchronously with `DELETE`, `root_dir`
    // remains open for the duration of the syscall, and `buf` holds a properly
    // aligned `FILE_RENAME_INFORMATION` + UTF-16 name of `total_len_u32` bytes.
    #[allow(unsafe_code)]
    let status = unsafe {
        NtSetInformationFile(
            file_handle.as_raw_handle(),
            &raw mut io_status,
            buf.as_ptr().cast(),
            total_len_u32,
            FileRenameInformationEx,
        )
    };
    if status == STATUS_SUCCESS {
        return Ok(());
    }
    if !is_ex_info_fallback_status(status) {
        return Err(ntstatus_to_io_error(status));
    }

    // Fallback for filesystems that do not support `FileRenameInformationEx`.
    // SAFETY: `buf` is 8-byte aligned and holds `FILE_RENAME_INFORMATION`.
    // Zeroing `Flags` first clears the upper bytes of the union before setting
    // `ReplaceIfExists = true`.
    #[allow(unsafe_code)]
    unsafe {
        let info = &mut *buf.as_aligned_mut_ptr::<FILE_RENAME_INFORMATION>();
        info.Anonymous.Flags = 0;
        info.Anonymous.ReplaceIfExists = u8::from(true);
    }

    let mut fallback_status = IO_STATUS_BLOCK::default();
    // SAFETY: Same synchronous handle and aligned buffer invariants as above.
    #[allow(unsafe_code)]
    let status = unsafe {
        NtSetInformationFile(
            file_handle.as_raw_handle(),
            &raw mut fallback_status,
            buf.as_ptr().cast(),
            total_len_u32,
            FileRenameInformation,
        )
    };
    if status == STATUS_SUCCESS {
        Ok(())
    } else {
        Err(ntstatus_to_io_error(status))
    }
}

/// Creates a hard link named `target_utf16` relative to `root_dir` pointing to
/// `file_handle`, failing with `AlreadyExists` if `target_utf16` exists.
pub(crate) fn set_link_relative(
    file_handle: BorrowedHandle<'_>,
    root_dir: BorrowedHandle<'_>,
    target_utf16: &[u16],
) -> io::Result<()> {
    validate_utf16_component(target_utf16)?;

    let name_offset = offset_of!(FILE_LINK_INFORMATION, FileName);
    let name_byte_len = target_utf16
        .len()
        .checked_mul(size_of::<u16>())
        .ok_or_else(|| io::Error::from(ErrorKind::InvalidInput))?;
    let name_byte_len_u32 =
        u32::try_from(name_byte_len).map_err(|_| io::Error::from(ErrorKind::InvalidInput))?;
    let total_len = name_offset
        .checked_add(name_byte_len)
        .ok_or_else(|| io::Error::from(ErrorKind::InvalidInput))?
        .max(size_of::<FILE_LINK_INFORMATION>());
    let total_len_u32 =
        u32::try_from(total_len).map_err(|_| io::Error::from(ErrorKind::InvalidInput))?;

    let mut buf = AlignedBuf::zeroed(total_len);
    write_utf16_at(&mut buf, name_offset, target_utf16)?;

    // SAFETY: `buf` is 8-byte aligned (>= `align_of::<FILE_LINK_INFORMATION>()`)
    // and at least `size_of::<FILE_LINK_INFORMATION>()` bytes long.
    // `Flags = 0` sets `ReplaceIfExists = false`.
    #[allow(unsafe_code)]
    unsafe {
        let info = &mut *buf.as_aligned_mut_ptr::<FILE_LINK_INFORMATION>();
        info.Anonymous.Flags = 0;
        info.RootDirectory = root_dir.as_raw_handle();
        info.FileNameLength = name_byte_len_u32;
    }

    let mut io_status = IO_STATUS_BLOCK::default();
    // SAFETY: `file_handle` was opened synchronously with `FILE_WRITE_ATTRIBUTES`,
    // `root_dir` stays open for the syscall, and `buf` holds a properly aligned
    // `FILE_LINK_INFORMATION` + UTF-16 name of `total_len_u32` bytes.
    #[allow(unsafe_code)]
    let status = unsafe {
        NtSetInformationFile(
            file_handle.as_raw_handle(),
            &raw mut io_status,
            buf.as_ptr().cast(),
            total_len_u32,
            FileLinkInformation,
        )
    };
    if status == STATUS_SUCCESS {
        Ok(())
    } else {
        Err(ntstatus_to_io_error(status))
    }
}

/// Marks `file_handle` for deletion using POSIX unlink semantics when supported,
/// falling back to standard `FileDispositionInformation`.
pub(crate) fn set_delete_disposition(file_handle: BorrowedHandle<'_>) -> io::Result<()> {
    let ex = FILE_DISPOSITION_INFORMATION_EX {
        Flags: FILE_DISPOSITION_DELETE | FILE_DISPOSITION_POSIX_SEMANTICS,
    };
    let ex_len = u32::try_from(size_of::<FILE_DISPOSITION_INFORMATION_EX>())
        .expect("FILE_DISPOSITION_INFORMATION_EX size fits in u32");
    let mut io_status = IO_STATUS_BLOCK::default();

    // SAFETY: `file_handle` was opened synchronously with `DELETE`, and `ex` is
    // a properly aligned stack value of `ex_len` bytes.
    #[allow(unsafe_code)]
    let status = unsafe {
        NtSetInformationFile(
            file_handle.as_raw_handle(),
            &raw mut io_status,
            (&raw const ex).cast(),
            ex_len,
            FileDispositionInformationEx,
        )
    };
    if status == STATUS_SUCCESS {
        return Ok(());
    }
    if !is_ex_info_fallback_status(status) {
        return Err(ntstatus_to_io_error(status));
    }

    let basic = FILE_DISPOSITION_INFORMATION {
        DeleteFile: u8::from(true),
    };
    let basic_len = u32::try_from(size_of::<FILE_DISPOSITION_INFORMATION>())
        .expect("FILE_DISPOSITION_INFORMATION size fits in u32");
    let mut fallback_status = IO_STATUS_BLOCK::default();

    // SAFETY: Same synchronous handle and valid stack struct invariants as above.
    #[allow(unsafe_code)]
    let status = unsafe {
        NtSetInformationFile(
            file_handle.as_raw_handle(),
            &raw mut fallback_status,
            (&raw const basic).cast(),
            basic_len,
            FileDispositionInformation,
        )
    };
    if status == STATUS_SUCCESS {
        Ok(())
    } else {
        Err(ntstatus_to_io_error(status))
    }
}

fn is_ex_info_fallback_status(status: NTSTATUS) -> bool {
    matches!(
        status,
        STATUS_INVALID_PARAMETER | STATUS_NOT_SUPPORTED | STATUS_INVALID_INFO_CLASS
    )
}

fn write_utf16_at(buf: &mut AlignedBuf, offset: usize, utf16: &[u16]) -> io::Result<()> {
    let byte_len = utf16
        .len()
        .checked_mul(size_of::<u16>())
        .ok_or_else(|| io::Error::from(ErrorKind::InvalidInput))?;
    let end = offset
        .checked_add(byte_len)
        .ok_or_else(|| io::Error::from(ErrorKind::InvalidInput))?;
    let dest = buf
        .as_bytes_mut()
        .get_mut(offset..end)
        .ok_or_else(|| io::Error::from(ErrorKind::InvalidInput))?;
    let (slots, _) = dest.as_chunks_mut::<2>();
    for (slot, &unit) in slots.iter_mut().zip(utf16.iter()) {
        *slot = unit.to_ne_bytes();
    }
    Ok(())
}

fn read_ne_u32(bytes: &[u8], offset: usize) -> io::Result<u32> {
    let slice = bytes
        .get(offset..offset + 4)
        .ok_or_else(|| io::Error::from(ErrorKind::InvalidData))?;
    let array: [u8; 4] = slice
        .try_into()
        .map_err(|_| io::Error::from(ErrorKind::InvalidData))?;
    Ok(u32::from_ne_bytes(array))
}

/// Converts an NT `NTSTATUS` error into an `io::Error` preserving `ErrorKind`
/// mappings expected by `FileSecretStore` (`NotFound`, `AlreadyExists`,
/// `PermissionDenied`, `ERROR_SHARING_VIOLATION`, etc.).
pub(crate) fn ntstatus_to_io_error(status: NTSTATUS) -> io::Error {
    match status {
        STATUS_OBJECT_NAME_NOT_FOUND | STATUS_OBJECT_PATH_NOT_FOUND | STATUS_NO_SUCH_FILE => {
            io::Error::from(ErrorKind::NotFound)
        }
        STATUS_OBJECT_NAME_COLLISION => io::Error::from(ErrorKind::AlreadyExists),
        STATUS_ACCESS_DENIED | STATUS_DELETE_PENDING => {
            io::Error::from(ErrorKind::PermissionDenied)
        }
        STATUS_SHARING_VIOLATION => io::Error::from_raw_os_error(
            i32::try_from(ERROR_SHARING_VIOLATION).expect("ERROR_SHARING_VIOLATION fits in i32"),
        ),
        _ => {
            // SAFETY: `RtlNtStatusToDosError` is a pure status-code lookup in
            // ntdll.dll with no pointer or lifetime preconditions.
            #[allow(unsafe_code)]
            let dos_error = unsafe { RtlNtStatusToDosError(status) };
            if dos_error != 0
                && dos_error != ERROR_MR_MID_NOT_FOUND
                && let Ok(code) = i32::try_from(dos_error)
            {
                io::Error::from_raw_os_error(code)
            } else {
                let bits = u32::from_ne_bytes(status.to_ne_bytes());
                io::Error::other(format!("NTSTATUS 0x{bits:08x}"))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ntstatus_to_io_error_maps_known_and_unmapped_statuses() {
        for not_found in [
            STATUS_OBJECT_NAME_NOT_FOUND,
            STATUS_OBJECT_PATH_NOT_FOUND,
            STATUS_NO_SUCH_FILE,
        ] {
            assert_eq!(ntstatus_to_io_error(not_found).kind(), ErrorKind::NotFound);
        }
        assert_eq!(
            ntstatus_to_io_error(STATUS_OBJECT_NAME_COLLISION).kind(),
            ErrorKind::AlreadyExists
        );
        assert_eq!(
            ntstatus_to_io_error(STATUS_ACCESS_DENIED).kind(),
            ErrorKind::PermissionDenied
        );
        assert_eq!(
            ntstatus_to_io_error(STATUS_DELETE_PENDING).kind(),
            ErrorKind::PermissionDenied
        );
        assert_eq!(
            ntstatus_to_io_error(STATUS_SHARING_VIOLATION).raw_os_error(),
            i32::try_from(ERROR_SHARING_VIOLATION).ok()
        );

        let unmapped_bits: u32 = 0xCFFF_FFFF;
        let unmapped = NTSTATUS::from_ne_bytes(unmapped_bits.to_ne_bytes());
        let err = ntstatus_to_io_error(unmapped);
        assert_eq!(err.kind(), ErrorKind::Other);
        assert_eq!(err.raw_os_error(), None);
        assert!(
            err.to_string().contains("0xcfffffff"),
            "unexpected error string: {err}"
        );
    }
}
