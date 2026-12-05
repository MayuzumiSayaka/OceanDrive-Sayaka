//! Fence-tracked GPU->CPU texture copyback queue.

use std::collections::VecDeque;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PendingReadback {
    pub texture_key: usize,
    pub subresource: u32,
    pub submit_fence: u64,
}

#[derive(Default)]
pub struct ReadbackQueue {
    pending: VecDeque<PendingReadback>,
}

impl ReadbackQueue {
    pub fn push(&mut self, item: PendingReadback) {
        self.pending.push_back(item);
    }

    pub fn drain_ready(&mut self, completed_fence: u64) -> Vec<PendingReadback> {
        let mut ready = Vec::new();
        while let Some(front) = self.pending.front() {
            if front.submit_fence > completed_fence {
                break;
            }
            if let Some(item) = self.pending.pop_front() {
                ready.push(item);
            }
        }
        ready
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.pending.is_empty()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn drains_only_fences_at_or_below_completed() {
        let mut q = ReadbackQueue::default();
        q.push(PendingReadback {
            texture_key: 1,
            subresource: 0,
            submit_fence: 4,
        });
        q.push(PendingReadback {
            texture_key: 2,
            subresource: 0,
            submit_fence: 7,
        });
        assert!(q.drain_ready(3).is_empty());
        assert_eq!(q.drain_ready(5).len(), 1);
        assert_eq!(q.drain_ready(7).len(), 1);
        assert!(q.is_empty());
    }
}
