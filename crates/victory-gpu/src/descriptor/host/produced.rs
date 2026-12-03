//! Exact bytes already written and mirrored by descriptor API producers.
//! Overflow drops an acknowledgement, never a descriptor update: ordinary
//! write-watch comparison remains responsible for records not acknowledged.

const LIMIT: usize = 4096;

struct Write {
    index: u32,
    words: [u32; 3],
}

#[derive(Default)]
pub(super) struct Produced {
    pending: Vec<Write>,
    spare: Vec<Write>,
    issued: u64,
    dropped: u64,
}

impl Produced {
    /// The caller has mirrored the exact three words that identify the view.
    pub(super) fn note(&mut self, index: u32, words: [u32; 3]) {
        self.issued += 1;
        if self.pending.len() == LIMIT {
            self.dropped += 1;
            return;
        }
        self.pending.push(Write { index, words });
    }

    pub(super) fn take(&mut self) -> Batch {
        let writes = std::mem::replace(&mut self.pending, std::mem::take(&mut self.spare));
        let counts = [std::mem::take(&mut self.issued), writes.len() as u64, std::mem::take(&mut self.dropped)];
        Batch { writes, counts }
    }

    pub(super) fn recycle(&mut self, batch: Batch) { self.spare = batch.writes; }
}

pub(super) struct Batch {
    writes: Vec<Write>,
    counts: [u64; 3],
}

impl Batch {
    /// Apply outside the producer lock. The copied-snapshot lock gives one
    /// consumer; the two retained buffers are each capped at LIMIT records.
    pub(super) fn apply(&mut self, last: &mut [[u32; 3]]) -> [u64; 3] {
        for write in self.writes.drain(..) {
            last[write.index as usize] = write.words;
        }
        self.counts
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn producer_words_preserve_unknown_view_changes_for_the_raw_scan() {
        let mut last = [[0x41414141; 3]; 4];
        let mut produced = Produced::default();
        produced.note(1, [0x52525252; 3]);
        produced.note(3, [0x63636363; 3]);
        let mut batch = produced.take();
        assert_eq!(batch.apply(&mut last), [2, 2, 0]);
        produced.recycle(batch);
        assert_eq!(last, [[0x41414141; 3], [0x52525252; 3], [0x41414141; 3], [0x63636363; 3]]);
        let mut native = [0u8; 4 * 32];
        for (slot, words) in native.chunks_exact_mut(32).zip(last) {
            for (bytes, word) in slot.chunks_exact_mut(4).zip(words) { bytes.copy_from_slice(&word.to_le_bytes()); }
        }
        native[48] = 0x91;
        native[70] = 0x92;
        let mut changed = Vec::new();
        super::super::changed_records(&mut last, &native, 32, 0, &mut changed);
        assert_eq!(changed, [2]);
    }

    #[test]
    fn overflow_remains_bounded_and_unacknowledged_writes_are_detected() {
        let mut produced = Produced::default();
        for _ in 0..LIMIT { produced.note(0, [0x01010101; 3]); }
        produced.note(1, [0x02020202; 3]);
        let mut last = [[0; 3]; 2];
        let mut batch = produced.take();
        assert_eq!(batch.apply(&mut last), [LIMIT as u64 + 1, LIMIT as u64, 1]);
        produced.recycle(batch);
        assert!(produced.pending.is_empty());
        assert!(produced.pending.capacity() <= LIMIT && produced.spare.capacity() <= LIMIT);
        let mut native = [1u8; 32];
        native[16..].fill(2);
        let mut changed = Vec::new();
        super::super::changed_records(&mut last, &native, 16, 0, &mut changed);
        assert_eq!(changed, [1]);
    }

    #[test]
    fn producer_writes_during_a_scan_remain_for_the_next_batch() {
        let mut produced = Produced::default();
        let mut last = [[0; 3]; 1];
        produced.note(0, [1; 3]);
        let mut earlier = produced.take();
        produced.note(0, [2; 3]);
        assert_eq!(earlier.apply(&mut last), [1, 1, 0]);
        produced.recycle(earlier);
        let mut later = produced.take();
        assert_eq!(later.apply(&mut last), [1, 1, 0]);
        produced.recycle(later);
        assert_eq!(last, [[2; 3]]);
    }
}
