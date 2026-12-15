//! Samplers as the host describes them, from the console's sampler
//! description (`CreateSamplerX`), which names the hardware's sampler
//! fields. (Immediate samplers in shader code come decoded with the
//! translation.)

use std::sync::atomic::{AtomicBool, Ordering::Relaxed};
use std::sync::OnceLock;

use windows::Win32::Graphics::Direct3D12::*;

#[derive(Debug, Clone, Copy, PartialEq)]
enum MipBiasMode {
    Auto,
    Off,
    Fixed(f32),
}

fn parse_mip_bias_mode(val: Option<&str>) -> MipBiasMode {
    let Some(raw) = val else {
        return MipBiasMode::Auto;
    };
    let v = raw.trim();
    if v.is_empty() || v.eq_ignore_ascii_case("auto") || v.eq_ignore_ascii_case("default") {
        return MipBiasMode::Auto;
    }
    if matches!(v.to_ascii_lowercase().as_str(), "0" | "off" | "false" | "none") {
        return MipBiasMode::Off;
    }
    match v.parse::<f32>() {
        Ok(b) if b.is_finite() => MipBiasMode::Fixed(b.clamp(-2.0, 0.0)),
        _ => MipBiasMode::Auto,
    }
}

fn mip_bias_mode() -> MipBiasMode {
    static MODE: OnceLock<MipBiasMode> = OnceLock::new();
    *MODE.get_or_init(|| parse_mip_bias_mode(std::env::var("VICTORY_DLSS_MIP_BIAS").ok().as_deref()))
}

fn dlss_mip_bias_for(
    mode: MipBiasMode,
    original_bias: f32,
    address_u: u32,
    address_v: u32,
    max_lod: f32,
    active_dlss_scale: Option<f32>,
) -> Option<f32> {
    const WRAP: u32 = 1; // D3D12_TEXTURE_ADDRESS_MODE_WRAP
    if original_bias < -0.05 || address_u != WRAP || address_v != WRAP || max_lod <= 1.0 {
        return None;
    }
    let scale = active_dlss_scale.filter(|&s| s.is_finite() && (0.1..0.99).contains(&s))?;
    match mode {
        MipBiasMode::Auto => Some(scale.log2().clamp(-1.0, 0.0)),
        MipBiasMode::Fixed(b) => Some(b),
        MipBiasMode::Off => None,
    }
}

/// The fields both forms share.
#[derive(Debug, Clone, Copy, PartialEq)]
struct Fields {
    /// Point 0, bilinear 1, anisotropic point 2, anisotropic bilinear 3.
    mag: u32,
    min: u32,
    /// None 0, point 1, linear 2.
    mip: u32,
    /// Plain 0, minimum 1, maximum 2.
    mode: u32,
    /// Host address modes.
    address: [u32; 3],
    anisotropy: u32,
    /// Host comparison function.
    compare: u32,
    min_lod: f32,
    max_lod: f32,
    bias: f32,
    border: [f32; 4],
}

impl Fields {
    fn host(&self) -> D3D12_SAMPLER_DESC {
        let linear = |f: u32| u32::from(f == 1 || f == 3);
        let aniso = self.mag >= 2 || self.min >= 2;
        // The console compares when the instruction says so, with the
        // sampler's function; the host needs a comparison sampler for that.
        // A sampler given a real test (less ... greater-or-equal) is one;
        // never, always and none are plain samplers.
        const LESS: u32 = 2;
        const GREATER_EQUAL: u32 = 7;
        let compares = (LESS..=GREATER_EQUAL).contains(&self.compare);
        let reduction = match self.mode {
            1 => 2,
            2 => 3,
            _ => u32::from(compares),
        };
        let filter = if aniso {
            0x55
        } else {
            linear(self.min) << 4 | linear(self.mag) << 2 | u32::from(self.mip == 2)
        };
        let bias = if aniso
            && !compares
            && self.mip == 2
            && let Some(dlss_bias) = dlss_mip_bias_for(
                mip_bias_mode(),
                self.bias,
                self.address[0],
                self.address[1],
                self.max_lod,
                crate::dlss::active_scale(),
            )
        {
            static SAID: AtomicBool = AtomicBool::new(false);
            if !SAID.swap(true, Relaxed) {
                tracing::info!(
                    original_bias = self.bias,
                    dlss_bias,
                    anisotropy = self.anisotropy,
                    "DLSS: applying negative mip LOD bias to wrapping world samplers"
                );
            }
            dlss_bias
        } else {
            self.bias
        };
        D3D12_SAMPLER_DESC {
            Filter: D3D12_FILTER((reduction << 7 | filter) as i32),
            AddressU: D3D12_TEXTURE_ADDRESS_MODE(self.address[0] as i32),
            AddressV: D3D12_TEXTURE_ADDRESS_MODE(self.address[1] as i32),
            AddressW: D3D12_TEXTURE_ADDRESS_MODE(self.address[2] as i32),
            MipLODBias: bias,
            MaxAnisotropy: if aniso { self.anisotropy.clamp(1, 16) } else { 1 },
            ComparisonFunc: D3D12_COMPARISON_FUNC(self.compare.max(1) as i32),
            BorderColor: self.border,
            MinLOD: self.min_lod,
            // Without a mip filter the console samples mip 0 only.
            MaxLOD: if self.mip == 0 {
                self.min_lod
            } else {
                self.max_lod
            },
        }
    }
}

/// The console's sampler description (27 words): flags, magnification,
/// minification, mip and depth filters, filter mode, three address modes,
/// minimum and maximum LOD, LOD bias, secondary bias, anisotropy, its bias
/// and threshold, comparison, border color, then tuning words.
pub(crate) fn console(words: &[u32; 27]) -> D3D12_SAMPLER_DESC {
    let f = |i: usize| f32::from_bits(words[i]);
    Fields {
        mag: words[1],
        min: words[2],
        mip: words[3],
        mode: words[5],
        address: [words[6], words[7], words[8]],
        min_lod: f(9),
        max_lod: f(10),
        bias: f(11),
        anisotropy: words[13],
        compare: words[16],
        border: [f(17), f(18), f(19), f(20)],
    }
    .host()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dlss_mip_bias_respects_mode_wrap_and_existing_negative_bias() {
        const WRAP: u32 = 1;
        const CLAMP: u32 = 3;

        // Balanced (0.58) on WRAP world sampler -> log2(0.58) ≈ -0.7859
        let auto = dlss_mip_bias_for(MipBiasMode::Auto, 0.0, WRAP, WRAP, 12.0, Some(0.58)).expect("auto bias");
        assert!((auto - 0.58f32.log2()).abs() < 1e-4);

        // Conservative [-1.0, 0.0] clamp for aggressive scale (0.333 -> log2 ≈ -1.585 -> -1.0)
        assert_eq!(dlss_mip_bias_for(MipBiasMode::Auto, 0.0, WRAP, WRAP, 12.0, Some(0.333)), Some(-1.0));

        // CLAMP or single-mip samplers must never be biased
        assert_eq!(dlss_mip_bias_for(MipBiasMode::Auto, 0.0, CLAMP, CLAMP, 12.0, Some(0.58)), None);
        assert_eq!(dlss_mip_bias_for(MipBiasMode::Auto, 0.0, WRAP, CLAMP, 12.0, Some(0.58)), None);
        assert_eq!(dlss_mip_bias_for(MipBiasMode::Auto, 0.0, WRAP, WRAP, 1.0, Some(0.58)), None);

        // Fixed mode
        assert_eq!(dlss_mip_bias_for(MipBiasMode::Fixed(-0.75), 0.0, WRAP, WRAP, 12.0, Some(0.67)), Some(-0.75));

        // Off mode
        assert_eq!(dlss_mip_bias_for(MipBiasMode::Off, 0.0, WRAP, WRAP, 12.0, Some(0.58)), None);

        // Existing negative bias guard (never double-bias)
        assert_eq!(dlss_mip_bias_for(MipBiasMode::Auto, -0.5, WRAP, WRAP, 12.0, Some(0.58)), None);

        // Native / DLAA scale (>= 0.99)
        assert_eq!(dlss_mip_bias_for(MipBiasMode::Auto, 0.0, WRAP, WRAP, 12.0, Some(1.0)), None);
        assert_eq!(dlss_mip_bias_for(MipBiasMode::Auto, 0.0, WRAP, WRAP, 12.0, None), None);
    }
}
