//! 8-byte aligned heap buffer for variable-length Win32 and NT structures.

use std::mem::size_of;

/// Heap buffer guaranteed to be aligned to at least 8 bytes (`align_of::<u64>()`).
///
/// Win32/NT variable-length structures (`TOKEN_USER`, `TOKEN_OWNER`, `ACL`,
/// `SID`, `FILE_RENAME_INFORMATION`, `FILE_LINK_INFORMATION`,
/// `FILE_NAMES_INFORMATION`) require 4- or 8-byte alignment and must never be
/// cast from a `Vec<u8>`.
#[derive(Clone, Debug)]
pub(crate) struct AlignedBuf {
    words: Vec<u64>,
    byte_len: usize,
}

impl AlignedBuf {
    /// Allocates a zero-initialized, 8-byte aligned buffer of `byte_len` bytes.
    pub(crate) fn zeroed(byte_len: usize) -> Self {
        let word_count = byte_len.div_ceil(size_of::<u64>());
        Self {
            words: vec![0u64; word_count],
            byte_len,
        }
    }

    /// Allocates an 8-byte aligned buffer initialized with `bytes`.
    pub(crate) fn from_bytes(bytes: &[u8]) -> Self {
        let mut buf = Self::zeroed(bytes.len());
        buf.as_bytes_mut().copy_from_slice(bytes);
        buf
    }

    /// Returns the logical byte length of the buffer.
    pub(crate) fn byte_len(&self) -> usize {
        self.byte_len
    }

    /// Shrinks the logical byte length without reallocating.
    pub(crate) fn truncate(&mut self, new_len: usize) {
        assert!(new_len <= self.byte_len, "cannot grow buffer via truncate");
        self.byte_len = new_len;
    }

    /// Returns an 8-byte aligned const pointer to the start of the buffer.
    pub(crate) fn as_ptr(&self) -> *const u8 {
        self.words.as_ptr().cast()
    }

    /// Returns an 8-byte aligned mutable pointer to the start of the buffer.
    pub(crate) fn as_mut_ptr(&mut self) -> *mut u8 {
        self.words.as_mut_ptr().cast()
    }

    /// Returns a const pointer cast to `T`, statically asserting that
    /// `align_of::<T>() <= align_of::<u64>()` and checking `byte_len >= size_of::<T>()`.
    pub(crate) fn as_aligned_ptr<T>(&self) -> *const T {
        const {
            assert!(std::mem::align_of::<T>() <= std::mem::align_of::<u64>());
        }
        assert!(
            self.byte_len >= size_of::<T>(),
            "AlignedBuf too small for target type"
        );
        self.words.as_ptr().cast()
    }

    /// Returns a mutable pointer cast to `T`, statically asserting that
    /// `align_of::<T>() <= align_of::<u64>()` and checking `byte_len >= size_of::<T>()`.
    pub(crate) fn as_aligned_mut_ptr<T>(&mut self) -> *mut T {
        const {
            assert!(std::mem::align_of::<T>() <= std::mem::align_of::<u64>());
        }
        assert!(
            self.byte_len >= size_of::<T>(),
            "AlignedBuf too small for target type"
        );
        self.words.as_mut_ptr().cast()
    }

    /// Views the initialized logical prefix as a byte slice.
    pub(crate) fn as_bytes(&self) -> &[u8] {
        // SAFETY: `self.words` holds `self.words.len() * 8 >= self.byte_len`
        // initialized bytes (`u64` has no padding or uninitialized bytes) and
        // `u8` has alignment 1.
        #[allow(unsafe_code)]
        unsafe {
            std::slice::from_raw_parts(self.as_ptr(), self.byte_len)
        }
    }

    /// Views the initialized logical prefix as a mutable byte slice.
    pub(crate) fn as_bytes_mut(&mut self) -> &mut [u8] {
        // SAFETY: `self.words` holds `self.words.len() * 8 >= self.byte_len`
        // initialized bytes, we hold `&mut self` exclusively, and every byte
        // pattern written through `&mut [u8]` is a valid `u64` bit pattern.
        #[allow(unsafe_code)]
        unsafe {
            std::slice::from_raw_parts_mut(self.as_mut_ptr(), self.byte_len)
        }
    }
}
