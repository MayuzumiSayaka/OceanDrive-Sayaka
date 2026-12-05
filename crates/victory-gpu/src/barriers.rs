//! Enhanced Barrier translation (`ID3D12GraphicsCommandList7::Barrier`).
//!
//! Translates title `D3D12_BARRIER_GROUP` entries onto host enhanced barriers:
//! - Skips no-op barriers where `SyncBefore == NONE || SyncAfter == NONE`
//!   (unless performing a texture layout transition).
//! - Lowers active buffer barriers into `D3D12_GLOBAL_BARRIER` preserving all
//!   four `(SyncBefore, SyncAfter, AccessBefore, AccessAfter)` fields so
//!   shadow/heap/streamed piece backings stay synchronized uniformly.
//! - Maps active texture barriers directly onto resolved host `ID3D12Resource`s.
//! - Provides a compact [`Wait`] helper for internal layer synchronization.

use windows::Win32::Graphics::Direct3D12::{
    D3D12_BARRIER_ACCESS, D3D12_BARRIER_ACCESS_COPY_DEST, D3D12_BARRIER_ACCESS_COPY_SOURCE,
    D3D12_BARRIER_ACCESS_SHADER_RESOURCE, D3D12_BARRIER_ACCESS_UNORDERED_ACCESS,
    D3D12_BARRIER_GROUP, D3D12_BARRIER_GROUP_0, D3D12_BARRIER_LAYOUT,
    D3D12_BARRIER_SUBRESOURCE_RANGE, D3D12_BARRIER_SYNC, D3D12_BARRIER_SYNC_ALL_SHADING,
    D3D12_BARRIER_SYNC_COPY, D3D12_BARRIER_SYNC_NONE, D3D12_BARRIER_TYPE_GLOBAL,
    D3D12_BARRIER_TYPE_TEXTURE, D3D12_GLOBAL_BARRIER, D3D12_TEXTURE_BARRIER,
    D3D12_TEXTURE_BARRIER_FLAGS, ID3D12GraphicsCommandList7, ID3D12Resource,
};

/// Compact descriptor for a layer-internal global enhanced barrier.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Wait {
    pub sync_before: D3D12_BARRIER_SYNC,
    pub sync_after: D3D12_BARRIER_SYNC,
    pub access_before: D3D12_BARRIER_ACCESS,
    pub access_after: D3D12_BARRIER_ACCESS,
}

impl Wait {
    pub const COPY_TO_SHADER: Self = Self {
        sync_before: D3D12_BARRIER_SYNC_COPY,
        sync_after: D3D12_BARRIER_SYNC_ALL_SHADING,
        access_before: D3D12_BARRIER_ACCESS_COPY_DEST,
        access_after: D3D12_BARRIER_ACCESS_SHADER_RESOURCE,
    };

    pub const SHADER_TO_COPY: Self = Self {
        sync_before: D3D12_BARRIER_SYNC_ALL_SHADING,
        sync_after: D3D12_BARRIER_SYNC_COPY,
        access_before: D3D12_BARRIER_ACCESS_UNORDERED_ACCESS,
        access_after: D3D12_BARRIER_ACCESS_COPY_SOURCE,
    };

    pub const UAV: Self = Self {
        sync_before: D3D12_BARRIER_SYNC_ALL_SHADING,
        sync_after: D3D12_BARRIER_SYNC_ALL_SHADING,
        access_before: D3D12_BARRIER_ACCESS_UNORDERED_ACCESS,
        access_after: D3D12_BARRIER_ACCESS_UNORDERED_ACCESS,
    };

    #[inline]
    pub fn as_global(self) -> D3D12_GLOBAL_BARRIER {
        D3D12_GLOBAL_BARRIER {
            SyncBefore: self.sync_before,
            SyncAfter: self.sync_after,
            AccessBefore: self.access_before,
            AccessAfter: self.access_after,
        }
    }

    pub fn emit(self, list: &ID3D12GraphicsCommandList7) {
        if is_noop(self.sync_before, self.sync_after, false) {
            return;
        }
        let global = self.as_global();
        let group = D3D12_BARRIER_GROUP {
            Type: D3D12_BARRIER_TYPE_GLOBAL,
            NumBarriers: 1,
            Anonymous: D3D12_BARRIER_GROUP_0 {
                pGlobalBarriers: &global,
            },
        };
        // SAFETY: `global` outlives the synchronous `Barrier` call on `list`.
        unsafe { list.Barrier(&[group]) };
    }
}

#[inline]
pub fn is_noop(sync_before: D3D12_BARRIER_SYNC, sync_after: D3D12_BARRIER_SYNC, layout_change: bool) -> bool {
    !layout_change && (sync_before == D3D12_BARRIER_SYNC_NONE || sync_after == D3D12_BARRIER_SYNC_NONE)
}

/// Pure representation of an incoming title buffer barrier for unit-testable lowering.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BufferBarrierInput {
    pub sync_before: D3D12_BARRIER_SYNC,
    pub sync_after: D3D12_BARRIER_SYNC,
    pub access_before: D3D12_BARRIER_ACCESS,
    pub access_after: D3D12_BARRIER_ACCESS,
}

/// Pure representation of an incoming title texture barrier.
#[derive(Clone, Debug)]
pub struct TextureBarrierInput {
    pub sync_before: D3D12_BARRIER_SYNC,
    pub sync_after: D3D12_BARRIER_SYNC,
    pub access_before: D3D12_BARRIER_ACCESS,
    pub access_after: D3D12_BARRIER_ACCESS,
    pub layout_before: D3D12_BARRIER_LAYOUT,
    pub layout_after: D3D12_BARRIER_LAYOUT,
    pub resource: Option<ID3D12Resource>,
    pub subresources: D3D12_BARRIER_SUBRESOURCE_RANGE,
    pub flags: D3D12_TEXTURE_BARRIER_FLAGS,
}

#[derive(Default)]
pub struct TranslatedBarriers {
    pub globals: Vec<D3D12_GLOBAL_BARRIER>,
    pub textures: Vec<D3D12_TEXTURE_BARRIER>,
}

impl TranslatedBarriers {
    pub fn push_global(
        &mut self,
        sync_before: D3D12_BARRIER_SYNC,
        sync_after: D3D12_BARRIER_SYNC,
        access_before: D3D12_BARRIER_ACCESS,
        access_after: D3D12_BARRIER_ACCESS,
    ) {
        if is_noop(sync_before, sync_after, false) {
            return;
        }
        self.globals.push(D3D12_GLOBAL_BARRIER {
            SyncBefore: sync_before,
            SyncAfter: sync_after,
            AccessBefore: access_before,
            AccessAfter: access_after,
        });
    }

    pub fn push_buffer_as_global(&mut self, b: BufferBarrierInput) {
        self.push_global(b.sync_before, b.sync_after, b.access_before, b.access_after);
    }

    pub fn push_texture(&mut self, t: TextureBarrierInput) {
        let layout_change = t.layout_before != t.layout_after;
        if is_noop(t.sync_before, t.sync_after, layout_change) {
            return;
        }
        let Some(res) = t.resource else {
            return;
        };
        self.textures.push(D3D12_TEXTURE_BARRIER {
            SyncBefore: t.sync_before,
            SyncAfter: t.sync_after,
            AccessBefore: t.access_before,
            AccessAfter: t.access_after,
            LayoutBefore: t.layout_before,
            LayoutAfter: t.layout_after,
            pResource: std::mem::ManuallyDrop::new(Some(res)),
            Subresources: t.subresources,
            Flags: t.flags,
        });
    }

    pub fn emit(mut self, list: &ID3D12GraphicsCommandList7) {
        let mut groups = [D3D12_BARRIER_GROUP::default(); 2];
        let mut count = 0usize;
        if !self.globals.is_empty() {
            groups[count] = D3D12_BARRIER_GROUP {
                Type: D3D12_BARRIER_TYPE_GLOBAL,
                NumBarriers: self.globals.len() as u32,
                Anonymous: D3D12_BARRIER_GROUP_0 {
                    pGlobalBarriers: self.globals.as_ptr(),
                },
            };
            count += 1;
        }
        if !self.textures.is_empty() {
            groups[count] = D3D12_BARRIER_GROUP {
                Type: D3D12_BARRIER_TYPE_TEXTURE,
                NumBarriers: self.textures.len() as u32,
                Anonymous: D3D12_BARRIER_GROUP_0 {
                    pTextureBarriers: self.textures.as_ptr(),
                },
            };
            count += 1;
        }
        if count > 0 {
            // SAFETY: `self.globals` and `self.textures` remain alive for the duration of `Barrier`.
            unsafe { list.Barrier(&groups[..count]) };
        }
        for tb in &mut self.textures {
            // SAFETY: COM pointers inside `D3D12_TEXTURE_BARRIER` were wrapped in `ManuallyDrop`.
            unsafe { std::mem::ManuallyDrop::drop(&mut tb.pResource) };
        }
    }
}

#[cfg(test)]
mod tests {
    use windows::Win32::Graphics::Direct3D12::{
        D3D12_BARRIER_ACCESS_COMMON, D3D12_BARRIER_ACCESS_COPY_DEST,
        D3D12_BARRIER_ACCESS_SHADER_RESOURCE, D3D12_BARRIER_ACCESS_UNORDERED_ACCESS,
        D3D12_BARRIER_LAYOUT_COMMON, D3D12_BARRIER_LAYOUT_RENDER_TARGET,
        D3D12_BARRIER_SYNC_COMPUTE_SHADING, D3D12_BARRIER_SYNC_COPY, D3D12_BARRIER_SYNC_NONE,
    };

    use super::*;

    #[test]
    fn drops_noop_barriers_without_layout_change() {
        let mut out = TranslatedBarriers::default();
        out.push_global(
            D3D12_BARRIER_SYNC_NONE,
            D3D12_BARRIER_SYNC_COMPUTE_SHADING,
            D3D12_BARRIER_ACCESS_COMMON,
            D3D12_BARRIER_ACCESS_SHADER_RESOURCE,
        );
        out.push_global(
            D3D12_BARRIER_SYNC_COMPUTE_SHADING,
            D3D12_BARRIER_SYNC_NONE,
            D3D12_BARRIER_ACCESS_UNORDERED_ACCESS,
            D3D12_BARRIER_ACCESS_COMMON,
        );
        assert!(out.globals.is_empty());

        assert!(is_noop(D3D12_BARRIER_SYNC_NONE, D3D12_BARRIER_SYNC_COPY, false));
        assert!(!is_noop(
            D3D12_BARRIER_SYNC_NONE,
            D3D12_BARRIER_SYNC_COPY,
            D3D12_BARRIER_LAYOUT_COMMON != D3D12_BARRIER_LAYOUT_RENDER_TARGET
        ));
    }

    #[test]
    fn converts_buffer_barriers_to_global_preserving_sync_and_access() {
        let mut out = TranslatedBarriers::default();
        out.push_buffer_as_global(BufferBarrierInput {
            sync_before: D3D12_BARRIER_SYNC_COPY,
            sync_after: D3D12_BARRIER_SYNC_COMPUTE_SHADING,
            access_before: D3D12_BARRIER_ACCESS_COPY_DEST,
            access_after: D3D12_BARRIER_ACCESS_SHADER_RESOURCE,
        });
        assert_eq!(out.globals.len(), 1);
        assert_eq!(out.globals[0].SyncBefore, D3D12_BARRIER_SYNC_COPY);
        assert_eq!(out.globals[0].SyncAfter, D3D12_BARRIER_SYNC_COMPUTE_SHADING);
        assert_eq!(out.globals[0].AccessBefore, D3D12_BARRIER_ACCESS_COPY_DEST);
        assert_eq!(out.globals[0].AccessAfter, D3D12_BARRIER_ACCESS_SHADER_RESOURCE);
    }
}
