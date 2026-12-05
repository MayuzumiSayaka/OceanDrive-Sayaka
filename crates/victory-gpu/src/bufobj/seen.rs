//! Dirty-range tracking for upload-only buffer objects (`bufobj`).

/// Coalesced half-open `[start, end)` byte ranges dirtied since last flush.
#[derive(Debug, Default)]
pub struct SeenRanges {
    ranges: Vec<(u64, u64)>,
}

impl SeenRanges {
    #[inline]
    pub fn record(&mut self, start: u64, len: u64) {
        if len == 0 {
            return;
        }
        let end = start.saturating_add(len);
        self.ranges.push((start, end));
    }

    /// Returns merged, non-overlapping ascending `(start, end)` ranges and clears internal state.
    pub fn drain_merged(&mut self) -> Vec<(u64, u64)> {
        if self.ranges.is_empty() {
            return Vec::new();
        }
        self.ranges.sort_unstable_by_key(|&(s, e)| (s, e));
        let mut out: Vec<(u64, u64)> = Vec::with_capacity(self.ranges.len());
        for (s, e) in self.ranges.drain(..) {
            if let Some(last) = out.last_mut()
                && s <= last.1
            {
                last.1 = last.1.max(e);
            } else {
                out.push((s, e));
            }
        }
        out
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.ranges.is_empty()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn coalesces_overlapping_and_adjacent_ranges() {
        let mut seen = SeenRanges::default();
        seen.record(64, 64);
        seen.record(256, 32);
        seen.record(0, 64);
        seen.record(100, 40);
        seen.record(300, 0);
        assert_eq!(seen.drain_merged(), vec![(0, 140), (256, 288)]);
        assert!(seen.is_empty());
    }
}
