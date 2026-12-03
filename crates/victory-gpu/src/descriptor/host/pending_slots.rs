//! Grace-period descriptor work, with one bit per slot for each pending frame.

use std::collections::BTreeMap;

struct SlotBatch {
    words: Vec<u64>,
    occupied: Vec<u32>,
}

impl SlotBatch {
    fn new(count: u32) -> Self {
        Self { words: vec![0; (count as usize).div_ceil(64)], occupied: Vec::new() }
    }

    fn insert_bits(&mut self, word: usize, bits: u64) -> u64 {
        let old = self.words[word];
        if old == 0 {
            self.occupied.push(word as u32);
        }
        self.words[word] = old | bits;
        (old & bits).count_ones() as u64
    }

    fn merge(&mut self, other: &mut Self) -> u64 {
        let mut repeated = 0;
        for word in other.occupied.drain(..).map(|word| word as usize) {
            let bits = std::mem::take(&mut other.words[word]);
            repeated += self.insert_bits(word, bits);
        }
        repeated
    }

    fn drain(&mut self, output: &mut Vec<u32>) {
        // Preserve slot order without sorting an entry for every slot.
        self.occupied.sort_unstable();
        for word in self.occupied.drain(..).map(|word| word as usize) {
            let mut bits = std::mem::take(&mut self.words[word]);
            while bits != 0 {
                output.push((word * 64) as u32 + bits.trailing_zeros());
                bits &= bits - 1;
            }
        }
    }
}

#[derive(Default)]
pub(super) struct PendingSlots {
    frames: BTreeMap<u64, SlotBatch>,
    spare: Option<SlotBatch>,
}

impl PendingSlots {
    /// One ticket per slot per frame. A later frame still earns its own
    /// grace period if the earlier attempt is left to a draw's table.
    pub(super) fn note(&mut self, frame: u64, count: u32, slots: &[u32]) -> u64 {
        let Self { frames, spare } = self;
        let batch = frames.entry(frame)
            .or_insert_with(|| spare.take().unwrap_or_else(|| SlotBatch::new(count)));
        let mut repeated = 0;
        for &slot in slots {
            repeated += batch.insert_bits(slot as usize / 64, 1 << (slot % 64));
        }
        repeated
    }

    /// Observe every expired slot once. The caller rereads the current
    /// descriptor, so tickets due in this same pass can share that read.
    pub(super) fn take(&mut self, through: u64, output: &mut Vec<u32>) -> u64 {
        if self.frames.first_key_value().is_none_or(|(&frame, _)| frame > through) { return 0; }
        let (_, mut due) = self.frames.pop_first().unwrap();
        let mut repeated = 0;
        while self.frames.first_key_value().is_some_and(|(&frame, _)| frame <= through) {
            let (_, mut batch) = self.frames.pop_first().unwrap();
            repeated += due.merge(&mut batch);
        }
        due.drain(output);
        self.spare = Some(due);
        repeated
    }
}
