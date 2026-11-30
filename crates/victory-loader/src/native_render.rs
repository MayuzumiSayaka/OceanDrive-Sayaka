//! Windows replacements for the two inline graphics-table calls in the
//! supported Series executable's graphics-state flush.

use std::io;

use windows_sys::Win32::System::Diagnostics::Debug::FlushInstructionCache;
use windows_sys::Win32::System::Memory::{PAGE_EXECUTE_READWRITE, VirtualProtect};
use windows_sys::Win32::System::Threading::GetCurrentProcess;

const FIRST: usize = 0x321ec;
const SECOND: usize = 0x3222a;
const FIRST_XBOX: [u8; 26] = [
    0x48, 0x8b, 0x4f, 0x18, 0x48, 0x3b, 0x4f, 0x30, 0x72, 0x4c, 0x4c, 0x8b, 0x0f,
    0x48, 0x89, 0xf9, 0x4d, 0x89, 0xe8, 0x41, 0xff, 0x91, 0x20, 0x01, 0x00, 0x00,
];
const SECOND_XBOX: [u8; 22] = [
    0x48, 0x8b, 0x47, 0x18, 0x48, 0x3b, 0x47, 0x30, 0x72, 0x63, 0x48, 0x8b, 0x07,
    0x48, 0x89, 0xf9, 0xff, 0x90, 0x20, 0x01, 0x00, 0x00,
];

/// Install calls with the same Windows x64 argument and stack layout. The
/// command list is in RDI and the root slot in EDX. The first site still
/// has its handle in R13, while the second has it in R8.
///
/// # Safety
/// The caller checked the original image hash and owns the mapped image
/// before any of its code runs. `target` is a live Windows x64 entry point
/// accepting the command list, slot and handle.
pub unsafe fn install_graphics_tables(base: usize, size: usize, target: usize) -> io::Result<()> {
    const END: usize = SECOND + SECOND_XBOX.len();
    if size < END || target == 0 {
        return Err(io::Error::other("invalid native graphics-table patch target"));
    }
    let first = (base + FIRST) as *mut u8;
    let second = (base + SECOND) as *mut u8;
    // SAFETY: both sites are within the verified mapped image.
    let matches = unsafe {
        std::slice::from_raw_parts(first, FIRST_XBOX.len()) == FIRST_XBOX
            && std::slice::from_raw_parts(second, SECOND_XBOX.len()) == SECOND_XBOX
    };
    if !matches {
        return Err(io::Error::other("unexpected graphics-table call instructions"));
    }

    let mut call = [0x48, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xd0]; // mov rax, target; call rax
    call[2..10].copy_from_slice(&(target as u64).to_le_bytes());
    let mut patch_first = [0x90; FIRST_XBOX.len()];
    patch_first[..6].copy_from_slice(&[0x48, 0x89, 0xf9, 0x4d, 0x89, 0xe8]); // rcx = rdi; r8 = r13
    patch_first[6..6 + call.len()].copy_from_slice(&call);
    let mut patch_second = [0x90; SECOND_XBOX.len()];
    patch_second[..3].copy_from_slice(&[0x48, 0x89, 0xf9]); // rcx = rdi
    patch_second[3..3 + call.len()].copy_from_slice(&call);

    // Both call sites occupy the same page. No title thread is running.
    let len = END - FIRST;
    let mut old = 0;
    // SAFETY: the whole range lies in the executable section checked above.
    unsafe {
        if VirtualProtect(first.cast(), len, PAGE_EXECUTE_READWRITE, &mut old) == 0 {
            return Err(io::Error::last_os_error());
        }
        std::ptr::copy_nonoverlapping(patch_first.as_ptr(), first, patch_first.len());
        std::ptr::copy_nonoverlapping(patch_second.as_ptr(), second, patch_second.len());
        if VirtualProtect(first.cast(), len, old, &mut old) == 0
            || FlushInstructionCache(GetCurrentProcess(), first.cast(), len) == 0
        {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

/// Redirect the two sampled single-record draws. Both use the same
/// signature, resource and offset as the original calls, with no counter.
///
/// # Safety
/// As for [`install_graphics_tables`]. The entry point accepts a command
/// list, signature, argument resource and byte offset in that order.
pub unsafe fn install_indirect_draws(base: usize, size: usize, target: usize) -> io::Result<()> {
    const FIRST_DRAW: usize = 0x4e33f74;
    const SECOND_DRAW: usize = 0x555e95b;
    const FIRST_CODE: &[u8] = &[
        0x4c, 0x8b, 0x17, 0xc5, 0xf9, 0xef, 0xc0, 0x01, 0xf0, 0x48, 0x89, 0xf9,
        0x41, 0xb8, 0x01, 0x00, 0x00, 0x00, 0xc5, 0xfa, 0x7f, 0x44, 0x24, 0x28,
        0x48, 0x89, 0x44, 0x24, 0x20, 0x41, 0xff, 0x92, 0xe8, 0x01, 0x00, 0x00,
    ];
    const SECOND_CODE: &[u8] = &[
        0x48, 0x8b, 0x07, 0xc5, 0xf9, 0xef, 0xc0, 0x48, 0x89, 0xf9,
        0x41, 0xb8, 0x01, 0x00, 0x00, 0x00, 0xc5, 0xfa, 0x7f, 0x44, 0x24, 0x28,
        0x48, 0x89, 0x74, 0x24, 0x20, 0xff, 0x90, 0xe8, 0x01, 0x00, 0x00,
    ];
    // RCX = list, RDX = signature (already set), R8 = resource,
    // R9 = offset (zero-extended EAX at the first site, RSI at the second).
    const FIRST_ARGS: &[u8] = &[0x01, 0xf0, 0x48, 0x89, 0xf9, 0x4d, 0x89, 0xc8, 0x49, 0x89, 0xc1];
    const SECOND_ARGS: &[u8] = &[0x48, 0x89, 0xf9, 0x4d, 0x89, 0xc8, 0x49, 0x89, 0xf1];
    let sites = [(FIRST_DRAW, FIRST_CODE, FIRST_ARGS), (SECOND_DRAW, SECOND_CODE, SECOND_ARGS)];
    if target == 0 {
        return Err(io::Error::other("invalid native indirect draw target"));
    }
    for (rva, original, _) in sites {
        // SAFETY: regions are checked against the mapped image size before reading.
        if rva + original.len() > size
            || unsafe { std::slice::from_raw_parts((base + rva) as *const u8, original.len()) } != original
        {
            return Err(io::Error::other("unexpected indirect draw call instructions"));
        }
    }
    let mut call = [0x48, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xd0];
    call[2..10].copy_from_slice(&(target as u64).to_le_bytes());
    for (rva, original, args) in sites {
        let at = (base + rva) as *mut u8;
        let len = original.len();
        let mut old = 0;
        // SAFETY: the checked site begins and ends on instruction boundaries.
        // No thread can run it until the caller has completed installation.
        unsafe {
            if VirtualProtect(at.cast(), len, PAGE_EXECUTE_READWRITE, &mut old) == 0 {
                return Err(io::Error::last_os_error());
            }
            std::ptr::write_bytes(at, 0x90, len);
            std::ptr::copy_nonoverlapping(args.as_ptr(), at, args.len());
            std::ptr::copy_nonoverlapping(call.as_ptr(), at.add(args.len()), call.len());
            if VirtualProtect(at.cast(), len, old, &mut old) == 0
                || FlushInstructionCache(GetCurrentProcess(), at.cast(), len) == 0
            {
                return Err(io::Error::last_os_error());
            }
        }
    }
    Ok(())
}
