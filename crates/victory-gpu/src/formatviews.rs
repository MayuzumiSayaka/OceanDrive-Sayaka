//! Castable texture format pairs (`CreateCommittedResource3` / relaxed format casting).
//!
//! Avoids maintaining separate alias textures and emitting host `CopyResource`
//! passes when compute shaders pack `R9G9B9E5_SHAREDEXP` data into `R32_UINT`
//! textures and graphics/compute passes read them as `R9G9B9E5_SHAREDEXP`.

use windows::Win32::Graphics::Direct3D12::{
    D3D12_BARRIER_LAYOUT, D3D12_BARRIER_LAYOUT_COMMON, D3D12_BARRIER_LAYOUT_UNORDERED_ACCESS,
    D3D12_CLEAR_VALUE, D3D12_FEATURE_D3D12_OPTIONS12, D3D12_FEATURE_DATA_D3D12_OPTIONS12,
    D3D12_HEAP_FLAGS, D3D12_HEAP_PROPERTIES, D3D12_MIP_REGION, D3D12_RESOURCE_DESC,
    D3D12_RESOURCE_DESC1, D3D12_RESOURCE_STATES, D3D12_RESOURCE_STATE_UNORDERED_ACCESS,
    ID3D12Device, ID3D12Device10, ID3D12ProtectedResourceSession, ID3D12Resource,
};
use windows::Win32::Graphics::Dxgi::Common::{
    DXGI_FORMAT, DXGI_FORMAT_R32_UINT, DXGI_FORMAT_R9G9B9E5_SHAREDEXP,
};
use windows::core::Interface;

pub const CASTABLE_PAIRS: &[(DXGI_FORMAT, DXGI_FORMAT)] =
    &[(DXGI_FORMAT_R32_UINT, DXGI_FORMAT_R9G9B9E5_SHAREDEXP)];

const R32_R9G9B9E5_CASTABLE: [DXGI_FORMAT; 2] =
    [DXGI_FORMAT_R32_UINT, DXGI_FORMAT_R9G9B9E5_SHAREDEXP];

#[inline]
pub fn castable_for(format: DXGI_FORMAT) -> Option<&'static [DXGI_FORMAT]> {
    if format == CASTABLE_PAIRS[0].0 {
        Some(&R32_R9G9B9E5_CASTABLE)
    } else {
        None
    }
}

#[inline]
pub fn is_castable_pair(own: DXGI_FORMAT, view: DXGI_FORMAT) -> bool {
    CASTABLE_PAIRS
        .iter()
        .any(|&(a, b)| (own == a && view == b) || (own == b && view == a))
}

#[inline]
pub fn supports_castable_views(device: &ID3D12Device) -> bool {
    if device.cast::<ID3D12Device10>().is_err() {
        return false;
    }
    let mut o12 = D3D12_FEATURE_DATA_D3D12_OPTIONS12::default();
    // SAFETY: plain feature support query on `device`.
    let ok = unsafe {
        device.CheckFeatureSupport(
            D3D12_FEATURE_D3D12_OPTIONS12,
            (&raw mut o12).cast(),
            size_of::<D3D12_FEATURE_DATA_D3D12_OPTIONS12>() as u32,
        )
    };
    ok.is_ok() && o12.RelaxedFormatCastingSupported.as_bool()
}

#[inline]
fn initial_layout_for(state: D3D12_RESOURCE_STATES) -> D3D12_BARRIER_LAYOUT {
    if state == D3D12_RESOURCE_STATE_UNORDERED_ACCESS {
        D3D12_BARRIER_LAYOUT_UNORDERED_ACCESS
    } else {
        D3D12_BARRIER_LAYOUT_COMMON
    }
}

/// Create a committed texture with `pCastableFormats` via `ID3D12Device10::CreateCommittedResource3`
/// when its format is in [`CASTABLE_PAIRS`] and relaxed format casting is supported.
pub fn create_committed_castable(
    device: &ID3D12Device,
    heap: &D3D12_HEAP_PROPERTIES,
    heap_flags: D3D12_HEAP_FLAGS,
    desc: &D3D12_RESOURCE_DESC,
    state: D3D12_RESOURCE_STATES,
    clear_value: Option<*const D3D12_CLEAR_VALUE>,
) -> windows::core::Result<Option<ID3D12Resource>> {
    let Some(formats) = castable_for(desc.Format) else {
        return Ok(None);
    };
    if !supports_castable_views(device) {
        return Ok(None);
    }
    let Ok(device10) = device.cast::<ID3D12Device10>() else {
        return Ok(None);
    };
    let desc1 = D3D12_RESOURCE_DESC1 {
        Dimension: desc.Dimension,
        Alignment: desc.Alignment,
        Width: desc.Width,
        Height: desc.Height,
        DepthOrArraySize: desc.DepthOrArraySize,
        MipLevels: desc.MipLevels,
        Format: desc.Format,
        SampleDesc: desc.SampleDesc,
        Layout: desc.Layout,
        Flags: desc.Flags,
        SamplerFeedbackMipRegion: D3D12_MIP_REGION::default(),
    };
    let mut resource: Option<ID3D12Resource> = None;
    // SAFETY: valid device10, stack structs outlive the synchronous call.
    unsafe {
        device10.CreateCommittedResource3(
            heap,
            heap_flags,
            &desc1,
            initial_layout_for(state),
            clear_value,
            None::<&ID3D12ProtectedResourceSession>,
            Some(formats),
            &mut resource,
        )?;
    }
    Ok(resource)
}

/// Resolves a placed texture SRV in `view_format` onto its underlying castable
/// host texture when they share a [`CASTABLE_PAIRS`] entry.
pub fn cast_at(
    resource: crate::object::This,
    view_format: DXGI_FORMAT,
) -> Option<(crate::object::This, DXGI_FORMAT)> {
    let target = crate::resource::alias_of(resource)?;
    let host_tex = crate::resource::host_resource(target)?;
    // SAFETY: `host_tex` is a live `ID3D12Resource`.
    let own = unsafe { host_tex.GetDesc() }.Format;
    is_castable_pair(own, view_format).then_some((target, view_format))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recognizes_r32_uint_to_r9g9b9e5_pair() {
        let pair = castable_for(DXGI_FORMAT_R32_UINT).expect("castable formats");
        assert_eq!(pair, &[DXGI_FORMAT_R32_UINT, DXGI_FORMAT_R9G9B9E5_SHAREDEXP]);
        assert!(castable_for(DXGI_FORMAT_R9G9B9E5_SHAREDEXP).is_none());
        assert!(is_castable_pair(
            DXGI_FORMAT_R32_UINT,
            DXGI_FORMAT_R9G9B9E5_SHAREDEXP
        ));
    }
}
