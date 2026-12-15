//! Dedicated submit-ahead worker thread (`VICTORY_SUBMIT_AHEAD=1`).
//!
//! Offloads `Host::execute_late` (which runs `Host::submit`: descriptor table
//! refresh, barrier folding, copy-queue uploads, `ExecuteCommandLists`, and
//! `Signal`) and subsequent fence signals off the title submission thread into a
//! strictly FIFO worker thread `"victory-submit-ahead"`.
//!
//! Synchronisation points (`PresentX`, synchronous `Host::execute`, shutdown) call
//! [`flush`] so all queued work has been submitted to D3D12 queues before
//! proceeding.

use std::collections::VecDeque;
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread::ThreadId;

use crate::fence::FenceRef;
use crate::list::Detached;

const MAX_PENDING: usize = 64;

pub(crate) fn parse_enabled(val: Option<&str>) -> bool {
    val.is_some_and(|v| {
        matches!(
            v.trim().to_ascii_lowercase().as_str(),
            "1" | "on" | "true" | "yes"
        )
    })
}

pub(crate) fn enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        let on = parse_enabled(std::env::var("VICTORY_SUBMIT_AHEAD").ok().as_deref());
        if on {
            tracing::info!("perf: dedicated submit-ahead worker enabled (VICTORY_SUBMIT_AHEAD=1)");
        }
        on
    })
}

enum WorkItem {
    Execute {
        lists: Vec<Detached>,
        order: Vec<usize>,
        queue: usize,
        after: [u64; 2],
    },
    Signal {
        fence: FenceRef,
        value: u64,
    },
    Barrier(Arc<(Mutex<bool>, Condvar)>),
}

// SAFETY: `Detached` and `FenceRef` are owned handles safe to transfer to the
// dedicated submit-ahead worker thread, which processes them one at a time.
unsafe impl Send for WorkItem {}

struct QueueState {
    items: VecDeque<WorkItem>,
    worker_id: Option<ThreadId>,
}

struct SubmitAhead {
    state: Mutex<QueueState>,
    has_work: Condvar,
    has_room: Condvar,
}

impl SubmitAhead {
    fn start() -> Arc<Self> {
        let shared = Arc::new(Self {
            state: Mutex::new(QueueState {
                items: VecDeque::with_capacity(MAX_PENDING),
                worker_id: None,
            }),
            has_work: Condvar::new(),
            has_room: Condvar::new(),
        });
        let worker_shared = Arc::clone(&shared);
        let handle = std::thread::Builder::new()
            .name("victory-submit-ahead".into())
            .spawn(move || Self::worker_loop(worker_shared))
            .expect("spawn victory-submit-ahead");
        let tid = handle.thread().id();
        let mut guard = shared.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.worker_id = Some(tid);
        drop(guard);
        shared
    }

    fn worker_loop(shared: Arc<Self>) {
        loop {
            let item = {
                let mut guard = shared.state.lock().unwrap_or_else(|e| e.into_inner());
                while guard.items.is_empty() {
                    guard = shared.has_work.wait(guard).unwrap_or_else(|e| e.into_inner());
                }
                let item = guard.items.pop_front().expect("checked non-empty");
                shared.has_room.notify_one();
                item
            };
            match item {
                WorkItem::Execute {
                    lists,
                    order,
                    queue,
                    after,
                } => {
                    if let Some(host) = crate::host::host() {
                        host.execute_late(lists, order, queue, after);
                    } else {
                        crate::list::recycle(lists, &order);
                    }
                }
                WorkItem::Signal { fence, value } => {
                    if !crate::host::late_signal(fence.addr(), value) {
                        let _ = crate::fence::signal(fence.as_this(), value);
                    }
                }
                WorkItem::Barrier(done) => {
                    let (lock, cv) = &*done;
                    let mut flag = lock.lock().unwrap_or_else(|e| e.into_inner());
                    *flag = true;
                    cv.notify_all();
                }
            }
        }
    }

    fn push(&self, item: WorkItem, wait_room: bool) {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if wait_room {
            while guard.items.len() >= MAX_PENDING {
                guard = self.has_room.wait(guard).unwrap_or_else(|e| e.into_inner());
            }
        }
        guard.items.push_back(item);
        self.has_work.notify_one();
    }

    fn flush(&self) {
        let caller = std::thread::current().id();
        let wait = {
            let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
            if guard.worker_id == Some(caller) || guard.items.is_empty() {
                return;
            }
            let done = Arc::new((Mutex::new(false), Condvar::new()));
            guard.items.push_back(WorkItem::Barrier(Arc::clone(&done)));
            self.has_work.notify_one();
            done
        };
        let (lock, cv) = &*wait;
        let mut flag = lock.lock().unwrap_or_else(|e| e.into_inner());
        while !*flag {
            flag = cv.wait(flag).unwrap_or_else(|e| e.into_inner());
        }
    }
}

static WORKER: OnceLock<Arc<SubmitAhead>> = OnceLock::new();

fn worker() -> &'static Arc<SubmitAhead> {
    WORKER.get_or_init(SubmitAhead::start)
}

/// Enqueues a detached late submission for strictly ordered execution.
pub(crate) fn enqueue_execute(
    lists: Vec<Detached>,
    order: Vec<usize>,
    queue: usize,
    after: [u64; 2],
) {
    worker().push(
        WorkItem::Execute {
            lists,
            order,
            queue,
            after,
        },
        true,
    );
}

/// Enqueues a fence signal behind all previously queued execute items.
pub(crate) fn enqueue_signal(fence: FenceRef, value: u64) {
    worker().push(WorkItem::Signal { fence, value }, false);
}

/// Blocks until every item already enqueued on the submit-ahead worker has run.
/// Safe no-op when disabled or when called from the worker thread itself.
pub(crate) fn flush() {
    if let Some(w) = WORKER.get() {
        w.flush();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Debug, PartialEq, Eq)]
    enum Op {
        Exec(u32),
        Sig(u32),
    }

    #[test]
    fn parse_enabled_variants() {
        assert!(!parse_enabled(None));
        assert!(!parse_enabled(Some("0")));
        assert!(!parse_enabled(Some("off")));
        assert!(!parse_enabled(Some("false")));
        assert!(parse_enabled(Some("1")));
        assert!(parse_enabled(Some("on")));
        assert!(parse_enabled(Some("TRUE")));
        assert!(parse_enabled(Some("yes")));
    }

    #[test]
    fn fifo_queue_and_barrier_preserve_strict_order() {
        // Test an isolated queue + barrier worker matching SubmitAhead semantics.
        enum LocalItem {
            Op(Op),
            Barrier(Arc<(Mutex<bool>, Condvar)>),
        }
        let q = Arc::new((Mutex::new(VecDeque::<LocalItem>::new()), Condvar::new()));
        let log = Arc::new(Mutex::new(Vec::<Op>::new()));
        let q_w = Arc::clone(&q);
        let log_w = Arc::clone(&log);
        let handle = std::thread::spawn(move || {
            loop {
                let item = {
                    let (m, cv) = &*q_w;
                    let mut g = m.lock().unwrap();
                    while g.is_empty() {
                        g = cv.wait(g).unwrap();
                    }
                    g.pop_front().unwrap()
                };
                match item {
                    LocalItem::Op(Op::Exec(u32::MAX)) => break,
                    LocalItem::Op(op) => log_w.lock().unwrap().push(op),
                    LocalItem::Barrier(done) => {
                        let (m, cv) = &*done;
                        *m.lock().unwrap() = true;
                        cv.notify_all();
                    }
                }
            }
        });

        let push = |item: LocalItem| {
            let (m, cv) = &*q;
            m.lock().unwrap().push_back(item);
            cv.notify_one();
        };
        for i in 0..20u32 {
            push(LocalItem::Op(Op::Exec(i)));
            push(LocalItem::Op(Op::Sig(i)));
        }
        let done = Arc::new((Mutex::new(false), Condvar::new()));
        push(LocalItem::Barrier(Arc::clone(&done)));
        {
            let (m, cv) = &*done;
            let mut g = m.lock().unwrap();
            while !*g {
                g = cv.wait(g).unwrap();
            }
        }
        push(LocalItem::Op(Op::Exec(u32::MAX)));
        handle.join().unwrap();

        let recorded = log.lock().unwrap();
        assert_eq!(recorded.len(), 40);
        for i in 0..20u32 {
            assert_eq!(recorded[i as usize * 2], Op::Exec(i));
            assert_eq!(recorded[i as usize * 2 + 1], Op::Sig(i));
        }
    }

    #[test]
    fn flush_is_noop_when_worker_unstarted() {
        flush();
    }
}
