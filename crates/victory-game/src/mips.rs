//! Streamed texture mip memory-naming hooks integrated with host VRAM budgeting (`cardmem`).

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MipBudgetAction {
    AllowAll,
    TrimColdMips,
    HoldLargestMips,
}

/// Decide mip streaming policy from live local VRAM figures `(usage, target, budget)`.
#[inline]
pub fn mip_policy(usage: u64, target: u64, budget: u64) -> MipBudgetAction {
    if budget == 0 {
        return MipBudgetAction::AllowAll;
    }
    if usage > budget {
        MipBudgetAction::HoldLargestMips
    } else if target > 0 && usage > target {
        MipBudgetAction::TrimColdMips
    } else {
        MipBudgetAction::AllowAll
    }
}

/// Cap requested finest mip level when VRAM exceeds soft target or hard budget.
#[inline]
pub fn clamp_top_mip(requested_mip: u32, mip_count: u32, policy: MipBudgetAction) -> u32 {
    if mip_count <= 1 {
        return 0;
    }
    let min_mip = match policy {
        MipBudgetAction::AllowAll => 0,
        MipBudgetAction::TrimColdMips => 1,
        MipBudgetAction::HoldLargestMips => 2.min(mip_count - 1),
    };
    requested_mip.max(min_mip).min(mip_count - 1)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mip_policy_tightens_above_target_and_budget() {
        assert_eq!(mip_policy(4 << 30, 7 << 30, 8 << 30), MipBudgetAction::AllowAll);
        assert_eq!(mip_policy((7 << 30) + 1, 7 << 30, 8 << 30), MipBudgetAction::TrimColdMips);
        assert_eq!(mip_policy((8 << 30) + 1, 7 << 30, 8 << 30), MipBudgetAction::HoldLargestMips);
        assert_eq!(clamp_top_mip(0, 8, MipBudgetAction::AllowAll), 0);
        assert_eq!(clamp_top_mip(0, 8, MipBudgetAction::TrimColdMips), 1);
        assert_eq!(clamp_top_mip(0, 8, MipBudgetAction::HoldLargestMips), 2);
    }
}
