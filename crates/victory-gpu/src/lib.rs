//! D3D12.X on host D3D12.
//!
//! D3D12.X records commands from code inlined into the title, which writes
//! packets into the command list while its put pointer is below a limit and
//! calls the list's method otherwise. Our lists keep the limits at zero, so
//! every command arrives here as a call, to be run on host D3D12. The
//! title's GPU addresses are CPU addresses (console memory is unified).
//!
//! [`device`] is the device object titles create, [`dxgi`] its adapter side,
//! [`resource`] heaps and resources, [`fence`] fences, [`queue`] command
//! queues, [`list`] command allocators and lists, [`descriptor`]
//! descriptor heaps, [`root`] root signatures, [`query`] query heaps,
//! [`signature`] command signatures, [`pipeline`] pipeline states,
//! [`frame`] frame pacing, [`object`] what all console graphics objects
//! share, [`console`] which console model the title sees. Planned:
//! `present` (swap chain).

#[cfg(windows)]
mod ahead;
#[cfg(windows)]
pub mod allocators;
mod ambient;
#[cfg(windows)]
pub mod barriers;
#[cfg(windows)]
pub mod bufobj;
#[cfg(windows)]
pub mod byteviews;
#[cfg(all(windows, feature = "diagnostics"))]
mod capture;
#[cfg(windows)]
pub mod cardmem;
#[cfg(windows)]
mod compose;
pub mod console;
#[cfg(windows)]
pub mod copyback;
#[cfg(all(windows, feature = "diagnostics"))]
mod copystat;
#[cfg(windows)]
pub mod ffx;
#[cfg(windows)]
pub mod formatviews;
#[cfg(windows)]
pub mod fsr;
#[cfg(windows)]
pub mod fsrfg;
#[cfg(all(windows, feature = "diagnostics"))]
mod faultbook;
#[cfg(windows)]
mod cores;
#[cfg(windows)]
mod gpu_protection;
pub mod descriptor;
pub mod device;
#[cfg(windows)]
mod draw;
pub mod dxgi;
#[cfg(windows)]
mod external;
pub mod fence;
pub mod frame;
#[cfg(all(windows, feature = "diagnostics"))]
mod book;
#[cfg(windows)]
mod heap;
#[cfg(windows)]
mod heap_marks;
#[cfg(windows)]
mod host;
#[cfg(windows)]
mod indirect;
#[cfg(windows)]
mod inplace;
#[cfg(windows)]
mod port;
#[cfg(windows)]
mod land;
pub mod list;
#[cfg(windows)]
mod mapped_index;
pub mod object;
pub mod pipeline;
#[cfg(windows)]
mod picked;
#[cfg(windows)]
mod pool;
#[cfg(all(windows, feature = "diagnostics"))]
mod popwatch;
#[cfg(windows)]
mod primitive;
pub mod query;
pub mod queue;
#[cfg(all(windows, feature = "diagnostics"))]
pub mod replay;
#[cfg(windows)]
mod residency;
pub mod resource;
pub mod root;
#[cfg(windows)]
mod safecopy;
#[cfg(windows)]
mod sampler;
#[cfg(windows)]
pub mod shader_cache;
#[cfg(windows)]
mod memory;
#[cfg(windows)]
pub mod nvprofile;
#[cfg(windows)]
pub mod reflex;
#[cfg(windows)]
pub mod stream_retire;
#[cfg(windows)]
mod shadow;
#[cfg(windows)]
mod stall;
#[cfg(windows)]
mod shared;
#[cfg(windows)]
mod root_pages;
#[cfg(windows)]
mod tiles;
pub mod signature;
#[cfg(windows)]
pub mod streamline;
#[cfg(windows)]
mod streaming;
#[cfg(windows)]
pub use streaming::{GeometryArchiveRead, GeometryBacking, GeometryBinding, PackedGeometrySource, RawGeometryArchive, StreamRequestTiming, geometry_package_activity, geometry_request_available,
    install_geometry_capture, packed_geometry_source, prepare_converted_geometry, stream_bytes_ready, stream_geometry_source,
    verify_geometry_package_indexes,
    stream_mapped_bytes_ready, stream_timing_on};
mod switch;
#[cfg(all(windows, feature = "diagnostics"))]
mod ab;
#[cfg(windows)]
mod tdr;
#[cfg(windows)]
mod texture;
pub mod timeline;
#[cfg(windows)]
pub mod titlewrite;
#[cfg(windows)]
mod upload;
#[cfg(windows)]
mod watch;
#[cfg(windows)]
mod texback;

#[cfg(windows)]
pub use host::on_failure;

/// Whether `switch` is on now, if it is one of those `VICTORY_AB` turns on and
/// off while the title runs (`ab`).
#[cfg(all(windows, feature = "diagnostics"))]
pub fn switched(switch: &str) -> Option<bool> {
    ab::pick(switch)
}

/// What the frame is at (`copystat::phase`), for the sampling profiler.
#[cfg(all(windows, feature = "diagnostics"))]
pub fn frame_phase() -> u32 {
    copystat::phase()
}

/// Frames the title has begun (its frame waits that ended), for logs.
pub fn frames_begun() -> u64 {
    frame::current()
}

/// Title present index used in diagnostic frame captures.
#[cfg(feature = "diagnostics")]
pub fn frames_presented() -> u64 {
    queue::presented()
}
#[cfg(windows)]
pub use inplace::{title_memory_freeing, title_memory_section, title_memory_section_gone, title_memory_section_with_window, title_memory_view};
#[cfg(windows)]
pub use shadow::title_memory_write_combined;
#[cfg(windows)]
pub use gpu_protection::{title_memory_gpu_readonly, title_memory_gpu_writable};
#[cfg(windows)]
pub use fence::{StorageFence, resume_storage_fences};
#[cfg(windows)]
pub use texture::converted::provenance::{ConvertedSourcePart, DecodedTextureSource, decoded_texture_size_possible, decoded_texture_source, prepare_converted_textures, verify_texture_package_indexes};
#[cfg(windows)]
pub use texture::converted::{ConvertedTextureBacking, copy_converted_texture_rows, restore_converted_texture, restore_converted_texture_range};
#[cfg(windows)]
pub use texture::converted::{DeferredTextureBacking, PackedDestination, PackedTextureReader, PackedTextureSource, packed_texture_source};
#[cfg(windows)]
pub use texture::converted::provenance::{
    packed_texture_lookup_available, packed_texture_shape_available, packed_texture_shape_possible,
};
#[cfg(windows)]
pub use shared::{SectionWindow, SectionWindowLookup};
#[cfg(windows)]
pub use watch::{
    DeferredTextureSpan, Reading,
    KernelWrite, SoftViews, allocate_private_watched, free_private_watched, allocate_pooled_watched, allocate_pooled_watched_zeroed, free_pooled_watched, kernel_writing, soft_view_guards, title_memory_allocated, title_memory_committed, title_memory_freed, title_memory_made_real,
    after_title_memory_remapping, title_memory_reading, title_memory_protecting, title_memory_protected, title_memory_remapped, title_memory_remapping, title_memory_splitting, title_memory_unmapping,
    title_memory_written, title_memory_aliases_written, title_memory_private_reserved, title_memory_private_released, defer_private_free, use_lazy_views, use_soft_views, PrivateRange, retain_private_range, writing as kernel_will_write,
};
