//! Read-only tables backed by immutable Windows files.

use std::fs::{File, OpenOptions};
use std::io;
use std::os::windows::fs::OpenOptionsExt;
use std::os::windows::io::AsRawHandle;
use std::path::Path;
use std::sync::Arc;

use windows_sys::Win32::Foundation::CloseHandle;
use windows_sys::Win32::Storage::FileSystem::FILE_SHARE_READ;
use windows_sys::Win32::System::Memory::{
    CreateFileMappingW, FILE_MAP_READ, MEMORY_MAPPED_VIEW_ADDRESS, MapViewOfFile, PAGE_READONLY, UnmapViewOfFile,
};

pub(crate) fn open(path: &Path) -> io::Result<File> {
    OpenOptions::new().read(true).share_mode(FILE_SHARE_READ).open(path)
}

pub(crate) struct Map {
    view: MEMORY_MAPPED_VIEW_ADDRESS,
    len: usize,
    _file: File,
}

// SAFETY: the mapped view and retained file handle permit only reads. The
// file was opened without write or delete sharing and outlives the view.
unsafe impl Send for Map {}
unsafe impl Sync for Map {}

impl Map {
    pub(crate) fn new(file: File, len: usize) -> io::Result<Arc<Self>> {
        // SAFETY: the caller owns a pinned, nonempty file of this length.
        let view = unsafe {
            let handle = CreateFileMappingW(file.as_raw_handle(), std::ptr::null(), PAGE_READONLY, 0, 0, std::ptr::null());
            if handle.is_null() { return Err(io::Error::last_os_error()); }
            let view = MapViewOfFile(handle, FILE_MAP_READ, 0, 0, len);
            let error = view.Value.is_null().then(io::Error::last_os_error);
            CloseHandle(handle);
            if let Some(error) = error { return Err(error); }
            view
        };
        Ok(Arc::new(Self { view, len, _file: file }))
    }

    pub(crate) fn bytes(&self) -> &[u8] {
        // SAFETY: the read-only view spans len initialized bytes and remains
        // live through this borrow.
        unsafe { std::slice::from_raw_parts(self.view.Value.cast::<u8>(), self.len) }
    }

    /// Safety: every bit pattern in the format's initialized bytes must be
    /// valid for T. The file representation and T must agree on field layout.
    pub(crate) unsafe fn table<T>(self: &Arc<Self>, offset: usize, count: usize) -> Option<Table<T>> {
        let end = count.checked_mul(std::mem::size_of::<T>())?.checked_add(offset)?;
        if end > self.len || !(self.view.Value as usize + offset).is_multiple_of(std::mem::align_of::<T>()) {
            return None;
        }
        Some(Table::Mapped(Records { owner: self.clone(), offset, count, element: std::marker::PhantomData }))
    }
}

impl Drop for Map {
    fn drop(&mut self) {
        // SAFETY: the last table released the mapping's live view.
        unsafe { UnmapViewOfFile(self.view) };
    }
}

pub(crate) enum Table<T> {
    Owned(Vec<T>),
    Mapped(Records<T>),
}

pub(crate) struct Records<T> {
    owner: Arc<Map>,
    offset: usize,
    count: usize,
    element: std::marker::PhantomData<T>,
}

impl<T> std::ops::Deref for Table<T> {
    type Target = [T];

    fn deref(&self) -> &[T] {
        match self {
            Self::Owned(records) => records,
            // SAFETY: Map::table established the bounds, alignment and type.
            Self::Mapped(records) => unsafe {
                let data = records.owner.view.Value.cast::<u8>().add(records.offset).cast::<T>();
                std::slice::from_raw_parts(data, records.count)
            },
        }
    }
}
