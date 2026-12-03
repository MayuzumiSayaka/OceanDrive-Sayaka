//! Xbox DirectStorage error records and caller-owned duplicate event handles.
//! Layout: public DSTORAGE_ERROR_RECORD / dstorage_xs.h, x64 ABI.

use std::sync::Mutex;
use windows_sys::Win32::Foundation::{CloseHandle, DuplicateHandle, DUPLICATE_SAME_ACCESS};
use windows_sys::Win32::System::Threading::{CreateEventW, GetCurrentProcess, ResetEvent, SetEvent};

use super::{HRESULT, MEMORY_SOURCE, Request};

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct ReadError {
    options: u64,
    destination: usize,
    destination_size: u32,
    filename: [u16; 260],
    file_offset: u64,
    source: usize,
    source_size: u32,
    tag: u64,
    name: [u8; 64],
}

#[derive(Clone, Copy)]
pub(super) struct Failure {
    hr: HRESULT,
    details: ReadError,
}

impl Failure {
    pub(super) fn hr(&self) -> HRESULT { self.hr }

    pub(super) fn capture(request: &Request, hr: HRESULT, filename: Option<&str>) -> Self {
        // SAFETY: ReadError contains integers and arrays only. Addresses are
        // diagnostics, not references that outlive completion.
        let mut details: ReadError = unsafe { std::mem::zeroed() };
        details.options = request.options;
        details.destination = request.destination as usize;
        details.destination_size = request.destination_size;
        details.file_offset = request.offset;
        details.source_size = request.source_size;
        details.tag = request.tag;
        if request.options & MEMORY_SOURCE != 0 {
            details.source = request.source as usize;
        } else if let Some(name) = filename {
            for (to, word) in details.filename[..259].iter_mut().zip(name.encode_utf16()) { *to = word; }
        }
        if !request.name.is_null() {
            for (i, to) in details.name[..63].iter_mut().enumerate() {
                // SAFETY: the request name remains valid until completion;
                // stop at its terminator, retaining at most the ABI capacity.
                let byte = unsafe { request.name.add(i).read() } as u8;
                if byte == 0 { break; }
                *to = byte;
            }
        }
        Self { hr, details }
    }
}

/// The union's largest member is the read error. Signals in this runtime
/// publish a retained CPU fence value and have no fallible driver operation.
#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct Record {
    pub(super) failure_count: u32,
    reserved: u32,
    pub(super) hr: HRESULT,
    pub(super) command_type: i32,
    details: ReadError,
}

impl Record {
    fn empty() -> Self {
        // SAFETY: all fields admit zero; NONE is then set explicitly.
        let mut record: Self = unsafe { std::mem::zeroed() };
        record.command_type = -1;
        record
    }
}

#[derive(Default)]
struct State {
    count: u32,
    first: Option<Failure>,
    event: usize,
}

#[derive(Default)]
pub(super) struct Errors(Mutex<State>);

impl Errors {
    /// Called in enqueue order after earlier unfinished reads retire.
    pub(super) fn record(&self, failure: Failure) {
        let mut state = self.0.lock().unwrap_or_else(|e| e.into_inner());
        state.count = state.count.saturating_add(1);
        state.first.get_or_insert(failure);
        if state.event != 0 {
            // SAFETY: this object owns the original manual-reset event.
            unsafe { SetEvent(state.event as _) };
        }
    }

    pub(super) fn event(&self) -> *mut std::ffi::c_void {
        let mut state = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if state.event == 0 {
            // SAFETY: unnamed event with default security; protected by state.
            let event = unsafe { CreateEventW(std::ptr::null(), 1, i32::from(state.count != 0), std::ptr::null()) };
            if event.is_null() { return event; }
            state.event = event as usize;
        }
        let mut duplicate = std::ptr::null_mut();
        // SAFETY: duplicate an owned handle into this process. The caller
        // closes its duplicate without stealing the queue's original handle.
        let ok = unsafe {
            let process = GetCurrentProcess();
            DuplicateHandle(process, state.event as _, process, &mut duplicate, 0, 0, DUPLICATE_SAME_ACCESS)
        };
        if ok == 0 { std::ptr::null_mut() } else { duplicate }
    }

    pub(super) fn take(&self) -> Record {
        let mut state = self.0.lock().unwrap_or_else(|e| e.into_inner());
        let mut record = Record::empty();
        record.failure_count = std::mem::take(&mut state.count);
        if let Some(first) = state.first.take() {
            record.hr = first.hr;
            record.command_type = 0;
            record.details = first.details;
        }
        if state.event != 0 {
            // SAFETY: reset under the same lock used to publish errors, so a
            // racing new error cannot lose its notification.
            unsafe { ResetEvent(state.event as _) };
        }
        record
    }
}

impl Drop for Errors {
    fn drop(&mut self) {
        let event = self.0.get_mut().unwrap_or_else(|e| e.into_inner()).event;
        if event != 0 {
            // SAFETY: the last queue/lane owner releases only the original.
            unsafe { CloseHandle(event as _) };
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows_sys::Win32::Foundation::{WAIT_OBJECT_0, WAIT_TIMEOUT};
    use windows_sys::Win32::System::Threading::WaitForSingleObject;

    fn failure(hr: HRESULT) -> Failure {
        let request = Request { options: MEMORY_SOURCE, destination: std::ptr::null_mut(), page_offset: 0,
            destination_size: 16, source: std::ptr::null(), offset: 0, source_size: 8,
            intermediate_size: 0, tag: 17, name: c"synthetic request".as_ptr() };
        Failure::capture(&request, hr, None)
    }

    #[test]
    fn record_matches_the_documented_x64_field_offsets_and_capacities() {
        assert_eq!(std::mem::size_of::<ReadError>(), 640);
        assert_eq!(std::mem::offset_of!(ReadError, filename), 20);
        assert_eq!(std::mem::offset_of!(ReadError, file_offset), 544);
        assert_eq!(std::mem::offset_of!(ReadError, tag), 568);
        assert_eq!(std::mem::offset_of!(ReadError, name), 576);
        assert_eq!(std::mem::size_of::<Record>(), 656);
        assert_eq!(std::mem::offset_of!(Record, hr), 8);
        assert_eq!(std::mem::offset_of!(Record, details), 16);
    }

    #[test]
    fn duplicated_event_handles_preserve_notifications_and_record_reset() {
        let errors = Errors::default();
        let (first, second) = (errors.event(), errors.event());
        assert!(!first.is_null() && !second.is_null());
        errors.record(failure(-11));
        errors.record(failure(-22));
        // SAFETY: both duplicates are owned by this test.
        unsafe {
            assert_eq!(WaitForSingleObject(first, 0), WAIT_OBJECT_0);
            assert_eq!(WaitForSingleObject(second, 0), WAIT_OBJECT_0);
        }
        let record = errors.take();
        assert_eq!((record.failure_count, record.hr, record.command_type), (2, -11, 0));
        assert_eq!(record.details.tag, 17);
        assert_eq!(&record.details.name[..17], b"synthetic request");
        let empty = errors.take();
        assert_eq!((empty.failure_count, empty.command_type), (0, -1));
        unsafe {
            assert_eq!(WaitForSingleObject(second, 0), WAIT_TIMEOUT);
            CloseHandle(first);
        }
        errors.record(failure(-33));
        drop(errors);
        // Closing another duplicate and the queue's original cannot invalidate
        // the caller's remaining duplicate or consume the error notification.
        unsafe {
            assert_eq!(WaitForSingleObject(second, 0), WAIT_OBJECT_0);
            CloseHandle(second);
        }
    }

    #[test]
    fn observing_an_event_after_failure_still_observes_the_pending_error() {
        let errors = Errors::default();
        errors.record(failure(-7));
        let event = errors.event();
        assert!(!event.is_null());
        unsafe {
            assert_eq!(WaitForSingleObject(event, 0), WAIT_OBJECT_0);
            CloseHandle(event);
        }
    }
}
