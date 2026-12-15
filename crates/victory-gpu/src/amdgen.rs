//! The generation of an AMD card, by its PCI device id rather than by what its driver offers.
//!
//! The RX 6000 workarounds (`VICTORY_HEAP_FIRST_LANE`, `VICTORY_HEAP_NONUNIFORM`) follow the
//! card's PCI device id rather than a driver property alone: an RX 9070 XT with an older driver
//! (Adrenalin 26.3.1, 32.0.23033.1002) offers no byte offset views either, so relying on
//! `D3D12_OPTIONS22` alone would misclassify it as RDNA 2. The id ranges below are AMD's discrete
//! Navi chips; an id outside them (an integrated GPU or unknown card) keeps the driver rule.

/// An AMD card generation the device id names.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum AmdGen {
    /// RX 5000 (Navi 10, 12, 14).
    Rdna1,
    /// RX 6000 (Navi 21, 22, 23, 24).
    Rdna2,
    /// RX 7000 (Navi 31, 32, 33).
    Rdna3,
    /// RX 9000 (Navi 48, 44).
    Rdna4,
}

impl AmdGen {
    /// The name for the log.
    pub(crate) fn name(self) -> &'static str {
        match self {
            AmdGen::Rdna1 => "RDNA 1 (RX 5000)",
            AmdGen::Rdna2 => "RDNA 2 (RX 6000)",
            AmdGen::Rdna3 => "RDNA 3 (RX 7000)",
            AmdGen::Rdna4 => "RDNA 4 (RX 9000)",
        }
    }
}

/// The generation of the discrete AMD card with PCI device id `device_id`, if the table knows it.
pub(crate) fn generation(device_id: u32) -> Option<AmdGen> {
    match device_id {
        // Navi 10 (0x731f: RX 5700 XT), Navi 14 (0x7340s: RX 5500), Navi 12 (0x7360).
        0x7310..=0x737f => Some(AmdGen::Rdna1),
        // Navi 21 (0x73bf: RX 6800, 6800 XT, 6900 XT; 0x73a5: RX 6950 XT), Navi 22 (0x73df:
        // RX 6700 XT, 6750 XT), Navi 23 (0x73ff, 0x73ef: RX 6600, 6600 XT, 6650 XT), Navi 24
        // (0x743f: RX 6400, 6500 XT).
        0x73a0..=0x73ff | 0x7420..=0x743f => Some(AmdGen::Rdna2),
        // Navi 31 (0x744c: RX 7900 XTX, XT, GRE), Navi 32 (0x747e: RX 7700 XT, 7800 XT),
        // Navi 33 (0x7480: RX 7600, 7600 XT).
        0x7440..=0x749f => Some(AmdGen::Rdna3),
        // Navi 48 (0x7550: RX 9070, 9070 XT), Navi 44 (0x7590: RX 9060 XT).
        0x7500..=0x75ff => Some(AmdGen::Rdna4),
        _ => None,
    }
}

/// Whether the RX 6000 workarounds go on: by the generation where the table knows the card, else
/// (an unknown id, RDNA 1) by the driver rule, no byte offset views.
pub(crate) fn rdna2_workarounds(generation: Option<AmdGen>, byte_offset_views: bool) -> bool {
    match generation {
        Some(AmdGen::Rdna2) => true,
        Some(AmdGen::Rdna3 | AmdGen::Rdna4) => false,
        Some(AmdGen::Rdna1) | None => !byte_offset_views,
    }
}

/// Whether the driver is older than those tested with RX 7000 / RX 9000: a card whose driver
/// offers no byte offset views.
pub(crate) fn driver_too_old(generation: Option<AmdGen>, byte_offset_views: bool) -> bool {
    matches!(generation, Some(AmdGen::Rdna3 | AmdGen::Rdna4)) && !byte_offset_views
}

use std::sync::OnceLock;

/// The car-glass pixel shader gated on RX 9000 / unrecognized Radeon GPUs.
pub(crate) const CAR_GLASS_SHADER: &str = "b37565055f2f7d3b";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum CarGlassMode {
    Auto,
    On,
    Off,
}

impl CarGlassMode {
    pub(crate) fn parse(raw: Option<&str>) -> Self {
        match raw.map(str::trim).map(str::to_ascii_lowercase).as_deref() {
            Some("1" | "on" | "true" | "yes") => Self::On,
            Some("0" | "off" | "false" | "no") => Self::Off,
            _ => Self::Auto,
        }
    }
}

/// Car-glass shader (`b37565055f2f7d3b`) gating: allowed on non-AMD cards and
/// verified RX 6000 (`Rdna2`) / RX 7000 (`Rdna3`), disabled by default on RX 9000
/// (`Rdna4`) and unrecognized AMD adapters unless `VICTORY_AMD_CAR_GLASS=on`.
pub(crate) fn car_glass_allowed(is_amd: bool, generation: Option<AmdGen>, mode: CarGlassMode) -> bool {
    match mode {
        CarGlassMode::On => true,
        CarGlassMode::Off => false,
        CarGlassMode::Auto => !is_amd || matches!(generation, Some(AmdGen::Rdna2 | AmdGen::Rdna3)),
    }
}

pub(crate) fn car_glass_allowed_for_host() -> bool {
    static ALLOWED: OnceLock<bool> = OnceLock::new();
    *ALLOWED.get_or_init(|| {
        let mode = CarGlassMode::parse(std::env::var("VICTORY_AMD_CAR_GLASS").ok().as_deref());
        let ids = crate::host::host().and_then(|h| h.adapter_ids());
        let is_amd = ids.is_some_and(|(v, _)| v == 0x1002);
        let amd_gen = ids.filter(|_| is_amd).and_then(|(_, d)| generation(d));
        let allowed = car_glass_allowed(is_amd, amd_gen, mode);
        if is_amd && !allowed {
            tracing::info!(
                shader = CAR_GLASS_SHADER,
                generation = ?amd_gen,
                "AMD: car-glass shader disabled on this Radeon generation (VICTORY_AMD_CAR_GLASS=on forces)"
            );
        }
        allowed
    })
}

/// Radeon texture remap synchronization policy (`VICTORY_AMD_REMAP_SYNC`):
/// defaults ON for AMD Radeon adapters, OFF otherwise (`=0` opt-out, `=1` force on).
pub(crate) fn remap_sync_enabled_for(is_amd: bool, raw: Option<&str>) -> bool {
    match raw.map(str::trim).map(str::to_ascii_lowercase).as_deref() {
        Some("0" | "false" | "off" | "no") => false,
        Some("1" | "true" | "on" | "yes") => true,
        _ => is_amd,
    }
}

pub(crate) fn remap_sync_active() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        let is_amd = crate::host::host()
            .and_then(|h| h.adapter_ids())
            .is_some_and(|(v, _)| v == 0x1002);
        let on = remap_sync_enabled_for(is_amd, std::env::var("VICTORY_AMD_REMAP_SYNC").ok().as_deref());
        if on {
            tracing::info!("AMD: synchronized texture remap enabled (VICTORY_AMD_REMAP_SYNC)");
        }
        on
    })
}

/// The user-mode driver version `IDXGIAdapter::CheckInterfaceSupport` gives, as Windows writes
/// it (32.0.32029.2010).
pub(crate) fn driver_version(umd: i64) -> String {
    let v = umd as u64;
    format!(
        "{}.{}.{}.{}",
        v >> 48,
        (v >> 32) & 0xffff,
        (v >> 16) & 0xffff,
        v & 0xffff
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn generation_by_device_id() {
        assert_eq!(generation(0x7550), Some(AmdGen::Rdna4)); // RX 9070 XT
        assert_eq!(generation(0x7590), Some(AmdGen::Rdna4)); // RX 9060 XT
        assert_eq!(generation(0x744c), Some(AmdGen::Rdna3)); // RX 7900 XTX
        assert_eq!(generation(0x747e), Some(AmdGen::Rdna3)); // RX 7800 XT
        assert_eq!(generation(0x7480), Some(AmdGen::Rdna3)); // RX 7600
        assert_eq!(generation(0x73bf), Some(AmdGen::Rdna2)); // RX 6800 XT, 6900 XT
        assert_eq!(generation(0x73a5), Some(AmdGen::Rdna2)); // RX 6950 XT
        assert_eq!(generation(0x73df), Some(AmdGen::Rdna2)); // RX 6700 XT, 6750 XT
        assert_eq!(generation(0x73ff), Some(AmdGen::Rdna2)); // RX 6600 XT
        assert_eq!(generation(0x73ef), Some(AmdGen::Rdna2)); // RX 6650 XT
        assert_eq!(generation(0x743f), Some(AmdGen::Rdna2)); // RX 6500 XT
        assert_eq!(generation(0x731f), Some(AmdGen::Rdna1)); // RX 5700 XT
        assert_eq!(generation(0x15bf), None); // Radeon 780M
        assert_eq!(generation(0x164e), None); // Ryzen 7000 desktop graphics
        assert_eq!(generation(0x7380), None);
        assert_eq!(generation(0x0000), None);
    }

    #[test]
    fn rdna2_workarounds_by_card_then_driver() {
        assert!(!rdna2_workarounds(Some(AmdGen::Rdna4), false));
        assert!(!rdna2_workarounds(Some(AmdGen::Rdna4), true));
        assert!(!rdna2_workarounds(Some(AmdGen::Rdna3), false));
        assert!(rdna2_workarounds(Some(AmdGen::Rdna2), false));
        assert!(rdna2_workarounds(Some(AmdGen::Rdna2), true));
        assert!(rdna2_workarounds(None, false));
        assert!(!rdna2_workarounds(None, true));
        assert!(rdna2_workarounds(Some(AmdGen::Rdna1), false));
    }

    #[test]
    fn car_glass_gating_respects_radeon_generation_and_overrides() {
        assert!(car_glass_allowed(false, None, CarGlassMode::Auto));
        assert!(car_glass_allowed(true, Some(AmdGen::Rdna2), CarGlassMode::Auto));
        assert!(car_glass_allowed(true, Some(AmdGen::Rdna3), CarGlassMode::Auto));
        assert!(!car_glass_allowed(true, Some(AmdGen::Rdna4), CarGlassMode::Auto));
        assert!(!car_glass_allowed(true, Some(AmdGen::Rdna1), CarGlassMode::Auto));
        assert!(!car_glass_allowed(true, None, CarGlassMode::Auto));

        assert!(car_glass_allowed(true, Some(AmdGen::Rdna4), CarGlassMode::parse(Some("on"))));
        assert!(car_glass_allowed(true, None, CarGlassMode::parse(Some("1"))));
        assert!(!car_glass_allowed(true, Some(AmdGen::Rdna2), CarGlassMode::parse(Some("off"))));
        assert!(!car_glass_allowed(false, None, CarGlassMode::parse(Some("0"))));
    }

    #[test]
    fn remap_sync_defaults_to_amd_and_honors_overrides() {
        assert!(!remap_sync_enabled_for(false, None));
        assert!(remap_sync_enabled_for(true, None));
        assert!(!remap_sync_enabled_for(true, Some("0")));
        assert!(!remap_sync_enabled_for(true, Some("off")));
        assert!(remap_sync_enabled_for(false, Some("1")));
        assert!(remap_sync_enabled_for(false, Some("on")));
    }

    #[test]
    fn old_driver_warned_on_rx7000_and_rx9000_only() {
        assert!(driver_too_old(Some(AmdGen::Rdna4), false));
        assert!(driver_too_old(Some(AmdGen::Rdna3), false));
        assert!(!driver_too_old(Some(AmdGen::Rdna4), true));
        assert!(!driver_too_old(Some(AmdGen::Rdna2), false));
        assert!(!driver_too_old(None, false));
    }

    #[test]
    fn driver_version_as_windows_writes_it() {
        let v = |a: u64, b: u64, c: u64, d: u64| (a << 48 | b << 32 | c << 16 | d) as i64;
        assert_eq!(driver_version(v(32, 0, 32029, 2010)), "32.0.32029.2010");
        assert_eq!(driver_version(v(32, 0, 23033, 1002)), "32.0.23033.1002");
        assert_eq!(driver_version(v(32, 0, 21045, 29003)), "32.0.21045.29003");
    }
}
