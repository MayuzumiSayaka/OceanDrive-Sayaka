    #[test]
    fn replacement_texture_copies_get_independent_uploads() {
        let mut recording = super::Deferred::default();
        assert!(recording.first_texture_upload(11, 2));
        assert!(!recording.first_texture_upload(11, 2));
        assert!(!recording.first_texture_upload(11, 5));
        assert!(recording.first_texture_upload(11, 0));
        assert!(!recording.first_texture_upload(11, 4));
        assert!(recording.first_texture_upload(12, 0));
        assert!(!recording.first_texture_upload(12, 3));
        let mut reset = super::Deferred::default();
        assert!(reset.first_texture_upload(11, 0));
    }

    use super::Batch;
    use crate::shadow::Shadow;
    use std::sync::Arc;
    use windows_sys::Win32::System::Memory::{
        CreateFileMappingW, FILE_MAP_WRITE, MEM_COMMIT, MEM_RESERVE, MapViewOfFile, PAGE_READWRITE,
        VirtualAlloc,
    };

    const PAGE: usize = 64 << 10;
    const MEM_WRITE_WATCH: u32 = 0x20_0000;

    #[test]
    fn recommitted_private_memory_expires_only_its_old_refresh_coverage() {
        let _one = one_submission();
        use windows_sys::Win32::System::Memory::{MEM_DECOMMIT, VirtualFree};
        for len in [8192, PAGE] {
            let source = title(len, false);
            let steady = title(PAGE, false);
            let target = memory(len);
            let shadow = Shadow::unbacked(source as u64, target, len as u64, false);
            let steady_copy = Shadow::unbacked(steady as u64, memory(PAGE), PAGE as u64, false);
            crate::watch::title_memory_committed(source, len);
            unsafe {
                std::ptr::write_bytes(source as *mut u8, 7, len);
                std::ptr::write_bytes(steady as *mut u8, 9, PAGE);
            }
            assert_eq!(shadow.update(source, len), len);
            assert_eq!(steady_copy.update(steady, PAGE), PAGE);
            crate::watch::ask_once(&[(source, source + len), (steady, steady + PAGE)]);
            if len == PAGE {
                assert!(crate::watch::asked(source, source + len).is_some());
            }
            assert!(crate::watch::asked(steady, steady + PAGE).is_some());
            crate::watch::title_memory_freed(source, len);
            assert_ne!(unsafe { VirtualFree(source as *mut _, len, MEM_DECOMMIT) }, 0);
            assert_eq!(unsafe {
                VirtualAlloc(source as *const _, len, MEM_COMMIT, PAGE_READWRITE)
            } as usize, source);
            crate::watch::title_memory_committed(source, len);
            assert!(crate::watch::asked(source, source + len).is_none());
            assert!(crate::watch::asked(steady, steady + PAGE).is_some());
            assert_eq!(shadow.update(source, len), len);
            assert!(unsafe { std::slice::from_raw_parts(target, len) }.iter().all(|&byte| byte == 0));
            assert_eq!(steady_copy.update(steady, PAGE), 0);
            // Native reads can report newly faulted zero pages as writes.
            // Finish that observation before measuring a later single store.
            let _ = shadow.update(source, len);
            assert_eq!(shadow.update(source, len), 0);
            unsafe { ((source + 123) as *mut u8).write_volatile(37) };
            assert_eq!(shadow.update(source, len), 4096);
            assert_eq!(unsafe { *target.add(123) }, 37);
            crate::watch::ask_once_end();
        }
    }

    #[test]
    fn small_private_buffers_refresh_only_the_written_native_pages() {
        let _one = one_submission();
        const NATIVE_PAGE: usize = 4096;
        const LEN: usize = 2 * NATIVE_PAGE;
        let source = title(LEN, false);
        let target = memory(LEN);
        let other_target = memory(LEN);
        let shadow = Shadow::unbacked(source as u64, target, LEN as u64, false);
        let other = Shadow::unbacked(source as u64, other_target, LEN as u64, false);
        // SAFETY: source and targets belong to this test and outlive the copies.
        unsafe { std::ptr::write_bytes(source as *mut u8, 7, LEN) };
        assert_eq!(other.update(source, LEN), LEN);
        assert_eq!(shadow.update(source, NATIVE_PAGE), NATIVE_PAGE);
        assert_eq!(shadow.update(source, NATIVE_PAGE), 0);
        unsafe { ((source + NATIVE_PAGE + 9) as *mut u8).write_volatile(13) };
        assert_eq!(shadow.update(source, NATIVE_PAGE), 0);
        assert_eq!(shadow.update(source + NATIVE_PAGE, NATIVE_PAGE), NATIVE_PAGE);
        assert_eq!(unsafe { *target.add(NATIVE_PAGE + 9) }, 13);
        assert_eq!(other.update(source, LEN), NATIVE_PAGE);
        assert_eq!(unsafe { *other_target.add(NATIVE_PAGE + 9) }, 13);
        unsafe { ((source + 9) as *mut u8).write_volatile(19) };
        assert_eq!(shadow.update(source, NATIVE_PAGE), NATIVE_PAGE);
        assert_eq!(other.update(source, LEN), NATIVE_PAGE);
        assert_eq!(unsafe { *target.add(9) }, 19);
        assert_eq!(unsafe { *other_target.add(9) }, 19);
        assert_eq!(shadow.update(source, NATIVE_PAGE), 0);
        assert_eq!(other.update(source, LEN), 0);
        assert_eq!(shadow.update(source, LEN), 0);

        // Updating a few bytes cannot cover a different write in the same
        // native page, even when older ranges touch the new refresh.
        unsafe {
            ((source + 9) as *mut u8).write_volatile(31);
            ((source + 256) as *mut u8).write_volatile(47);
        }
        assert_eq!(shadow.update(source, 128), 128);
        assert_eq!(shadow.update(source + 128, 128), 128);
        assert_eq!(shadow.update(source, LEN), NATIVE_PAGE);
        assert_eq!(unsafe { *target.add(256) }, 47);
        assert_eq!(shadow.update(source, LEN), 0);
    }

    #[test]
    fn disjoint_write_watch_preserves_gaps_in_flight() {
        let _one = one_submission();
        const LEN: usize = 16 * 1024 * 1024;
        let source = title(LEN, false);
        let shadow = Shadow::unbacked(source as u64, memory(LEN), LEN as u64, true);
        let end = source + LEN;
        let middle = source + LEN / 2;
        let reads = [(source, source + PAGE), (end - PAGE, end)];
        let mut batch = Batch::default();
        let mut last = (0, 0);
        for range in reads {
            let index = batch.include_span(&shadow, range, &mut last);
            batch.include_watch_span(index, &[range]);
        }
        // SAFETY: each address is in this test's write-watched allocation.
        unsafe {
            (source as *mut u8).write_volatile(1);
            (middle as *mut u8).write_volatile(2);
            ((end - PAGE) as *mut u8).write_volatile(3);
        }
        batch.watch_ranges(true);
        assert_eq!(batch.ranges, reads);
        crate::watch::ask_once(&batch.ranges);
        for (from, to) in reads {
            let (_, written) = crate::watch::asked(from, to).unwrap();
            assert_eq!(written[0].0, from / PAGE);
        }
        assert!(crate::watch::asked(middle, middle + PAGE).is_none());
        crate::watch::ask_once_end();

        shadow.writing(middle, PAGE);
        batch.watch_ranges(true);
        assert_eq!(batch.ranges, [(source, end)]);
        crate::watch::ask_once(&batch.ranges);
        let (_, written) = crate::watch::asked(middle, middle + PAGE).unwrap();
        assert_eq!(written[0].0, middle / PAGE);
        crate::watch::ask_once_end();
        shadow.copy_back_done(&[(middle, middle + PAGE)]);
    }

    #[test]
    fn batched_refresh_prefilter_keeps_changed_and_uncopied_ranges() {
        let _one = one_submission();
        const PAGES: usize = 2048;
        let source = title(PAGES * PAGE, false);
        let target = memory(PAGES * PAGE);
        let shadow = Shadow::unbacked(source as u64, target, (PAGES * PAGE) as u64, false);
        // SAFETY: both allocations belong to this test.
        unsafe { std::ptr::write_bytes(source as *mut u8, 7, PAGES * PAGE) };
        assert_eq!(shadow.update(source, (PAGES - 1) * PAGE), (PAGES - 1) * PAGE);
        let changed = source + 15 * PAGE;
        // SAFETY: within the write-watched title allocation.
        unsafe { (changed as *mut u8).write_volatile(13) };
        crate::watch::ask_once(&[(source, source + PAGES * PAGE)]);
        let ranges = (0..PAGES).map(|page| {
            let at = source + page * PAGE;
            (shadow.clone(), at, at + PAGE)
        }).collect::<Vec<_>>();
        let mut scalar = ranges.clone();
        let mut admitted = ranges.clone();
        let mut batched = ranges;
        let _ = Batch::prefilter_fresh(&mut scalar, false);
        let _ = Batch::prefilter_fresh(&mut batched, true);
        let offsets = |spans: &[(Arc<Shadow>, usize, usize)]| spans.iter().map(|r| r.1 - source).collect::<Vec<_>>();
        assert_eq!(offsets(&scalar), [15 * PAGE, (PAGES - 1) * PAGE]);
        assert_eq!(offsets(&batched), offsets(&scalar));
        assert!(Batch::admit_refreshes(&mut admitted));
        assert_eq!(offsets(&admitted), offsets(&scalar));
        for (_, from, to) in batched {
            shadow.update(from, to - from);
        }
        crate::watch::ask_once_end();
        // SAFETY: tested offsets are inside the writable host copy.
        assert_eq!(unsafe { [target.add(15 * PAGE).read(), target.add((PAGES - 1) * PAGE).read()] }, [13, 7]);
    }

    #[test]
    fn admission_leaves_the_whole_wave_intact_when_a_source_is_unclassified() {
        let _one = one_submission();
        let source = title(2 * PAGE, false);
        let known = Shadow::unbacked(source as u64, memory(PAGE), PAGE as u64, false);
        let unknown = Shadow::unbacked((source + PAGE) as u64, memory(PAGE), PAGE as u64, false);
        known.update(source, PAGE);
        crate::watch::ask_once(&[(source, source + 2 * PAGE)]);
        let mut spans = vec![(known.clone(), source, source + PAGE),
            (unknown.clone(), source + PAGE, source + 2 * PAGE)];
        assert!(!Batch::admit_refreshes(&mut spans));
        assert_eq!(spans.len(), 2, "a preceding tentative proof must not remove a job");
        assert!(Arc::ptr_eq(&spans[0].0, &known));
        assert!(Arc::ptr_eq(&spans[1].0, &unknown));
        crate::watch::ask_once_end();
    }

    #[test]
    #[ignore = "CPU benchmark"]
    fn bench_refresh_prefilter() {
        let _one = one_submission();
        const PAGES: usize = 128;
        const RUNS: usize = 500;
        let source = title(PAGES * PAGE, false);
        let target = memory(PAGES * PAGE);
        let shadow = Shadow::unbacked(source as u64, target, (PAGES * PAGE) as u64, false);
        // SAFETY: this test exclusively owns the write-watched allocation.
        unsafe { std::ptr::write_bytes(source as *mut u8, 7, PAGES * PAGE) };
        assert_eq!(shadow.update(source, PAGES * PAGE), PAGES * PAGE);
        for page in (0..PAGES).step_by(8) {
            // SAFETY: the page begins within the allocation.
            unsafe { ((source + page * PAGE) as *mut u8).write_volatile(13) };
        }
        crate::watch::ask_once(&[(source, source + PAGES * PAGE)]);
        let original = (0..PAGES).map(|page| {
            let start = source + page * PAGE;
            (shadow.clone(), start, start + PAGE)
        }).collect::<Vec<_>>();
        let mut pending = Vec::with_capacity(PAGES);
        let mut samples: [Vec<f64>; 2] = Default::default();
        for trial in 0..8 {
            for batched in [trial % 2 == 1, trial % 2 == 0] {
                let mut elapsed = std::time::Duration::ZERO;
                for _ in 0..RUNS {
                    pending.extend(original.iter().cloned());
                    let start = std::time::Instant::now();
                    let _ = Batch::prefilter_fresh(&mut pending, batched);
                    elapsed += start.elapsed();
                    assert_eq!(pending.len(), PAGES / 8);
                    pending.clear();
                }
                samples[usize::from(batched)].push(elapsed.as_secs_f64() * 1e6 / RUNS as f64);
            }
        }
        crate::watch::ask_once_end();
        let [scalar, batched] = samples.map(|mut times| {
            times.sort_by(f64::total_cmp);
            (times[3] + times[4]) / 2.0
        });
        println!("{PAGES} ranges per batch, {RUNS} batches per sample: scalar {scalar:.2} us, batched {batched:.2} us");
    }

    #[test]
    fn disjoint_front_worker_refreshes_only_scheduled_ranges() {
        let _one = one_submission();
        let source = title(5 * PAGE, false);
        let target = memory(5 * PAGE);
        let shadow = Shadow::unbacked(source as u64, target, (5 * PAGE) as u64, false);
        let mut ranges = super::RefreshRanges::default();
        ranges.insert(source, source + PAGE, true);
        ranges.insert(source + 4 * PAGE, source + 5 * PAGE, true);
        // SAFETY: independent writable allocations owned by this test.
        unsafe {
            std::ptr::write_bytes(source as *mut u8, 7, 5 * PAGE);
            std::ptr::write_bytes(target, 0, 5 * PAGE);
        }
        Batch::update_spans(Vec::new(), Vec::new(), false, vec![(shadow.clone(), ranges)], Vec::new());
        // SAFETY: the workers are done and the test owns the copy.
        let first_bytes = || unsafe { [target.read(), target.add(2 * PAGE).read(), target.add(4 * PAGE).read()] };
        assert_eq!(first_bytes(), [7, 0, 7]);
        assert_eq!(shadow.update(source + 2 * PAGE, PAGE), PAGE);
        assert_eq!(first_bytes(), [7, 7, 7]);
    }

    /// Title memory for the tests (never given back: copies of it stay in
    /// the guards): write-watched, or a view of a section.
    fn title(len: usize, view: bool) -> usize {
        // SAFETY: plain allocations.
        let at = unsafe {
            if view {
                let section =
                    CreateFileMappingW(-1isize as _, std::ptr::null(), PAGE_READWRITE, 0, len as u32, std::ptr::null());
                let at = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, len).Value as usize;
                // As the runtime tells of it.
                crate::title_memory_section(section as usize, len as u64, true);
                crate::title_memory_remapped(at, len);
                crate::title_memory_view(at, len, section as usize, 0);
                at
            } else {
                VirtualAlloc(std::ptr::null(), len, MEM_RESERVE | MEM_COMMIT | MEM_WRITE_WATCH, PAGE_READWRITE) as usize
            }
        };
        assert_ne!(at, 0);
        at
    }

    /// Title memory of `blocks` pages in a placeholder, one view to a page,
    /// and every fourth page not there: as a title that streams has it.
    fn with_holes(blocks: usize) -> usize {
        use windows_sys::Win32::System::Memory::{
            MEM_PRESERVE_PLACEHOLDER, MEM_RELEASE, MEM_REPLACE_PLACEHOLDER, MEM_RESERVE_PLACEHOLDER, MapViewOfFile3, PAGE_NOACCESS,
            VirtualAlloc2, VirtualFree,
        };
        use windows_sys::Win32::System::Threading::GetCurrentProcess;
        // SAFETY: a placeholder and a section of our own.
        unsafe {
            let at = VirtualAlloc2(
                GetCurrentProcess(),
                std::ptr::null(),
                blocks * PAGE,
                MEM_RESERVE | MEM_RESERVE_PLACEHOLDER,
                PAGE_NOACCESS,
                std::ptr::null_mut(),
                0,
            ) as usize;
            assert_ne!(at, 0);
            let len = blocks * PAGE;
            let section =
                CreateFileMappingW(-1isize as _, std::ptr::null(), PAGE_READWRITE, (len >> 32) as u32, len as u32, std::ptr::null());
            for block in (0..blocks).filter(|b| b % 4 != 3) {
                let to = at + block * PAGE;
                VirtualFree(to as *mut _, PAGE, MEM_RELEASE | MEM_PRESERVE_PLACEHOLDER);
                let view = MapViewOfFile3(
                    section,
                    GetCurrentProcess(),
                    to as *const _,
                    (block * PAGE) as u64,
                    PAGE,
                    MEM_REPLACE_PLACEHOLDER,
                    PAGE_READWRITE,
                    std::ptr::null_mut(),
                    0,
                );
                assert_eq!(view.Value as usize, to);
                crate::title_memory_remapped(to, PAGE);
            }
            at
        }
    }

    fn memory(len: usize) -> *mut u8 {
        // SAFETY: a plain allocation.
        unsafe { VirtualAlloc(std::ptr::null(), len, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE).cast() }
    }

    struct Random(u64);

    impl Random {
        fn below(&mut self, n: usize) -> usize {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            (self.0 >> 11) as usize % n
        }
    }

    /// One submission's asking at a time in this test process, as in the
    /// layer (one thread prepares them): taken by [`submission`] and by the
    /// tests that ask as a submission does themselves. (Without it, one
    /// test's asking ended another's while a third thread of that one was
    /// refreshing: 4 of 40 runs of these tests with `watch::`'s left a copy
    /// behind, with every hold of pages, 1 of 40 holding all memory; none
    /// in 60 of the test alone.)
    fn one_submission() -> std::sync::MutexGuard<'static, ()> {
        static ONE: std::sync::Mutex<()> = std::sync::Mutex::new(());
        ONE.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Prepares as a submission does: one asking for all the ranges, the
    /// refreshes in several flushes, the asking's end.
    fn submission(ranges: &[(Arc<Shadow>, usize, usize)], flushes: usize) {
        let _one = one_submission();
        let asked: Vec<(usize, usize)> = ranges.iter().filter(|r| !r.0.unwatched()).map(|r| (r.1, r.1 + r.2)).collect();
        crate::watch::ask_once(&asked);
        let mut batch = Batch::default();
        for part in ranges.chunks(ranges.len().div_ceil(flushes).max(1)) {
            for (shadow, at, len) in part {
                batch.add(shadow, *at, *len);
            }
            batch.flush();
        }
        crate::watch::ask_once_end();
    }

    #[test]
    fn shared_copy_orders_texture_snapshot_and_completion_by_alias() {
        use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
        use windows_sys::Win32::System::Memory::{CreateFileMappingW, FILE_MAP_WRITE, MapViewOfFile, UnmapViewOfFile};
        let list = super::host().expect("Direct3D 12 device").new_list().unwrap();
        let desc = [3u32, 0, 0, 0, 64, 0, 64, 0x1_0001, 98, 1, 0, 0x105, 0, 0];
        // SAFETY: both views and textures are owned through preparation.
        unsafe {
            let section = CreateFileMappingW(
                INVALID_HANDLE_VALUE, std::ptr::null(), PAGE_READWRITE, 0, (2 * PAGE) as u32, std::ptr::null(),
            );
            assert!(!section.is_null());
            let target = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, 2 * PAGE);
            let alias = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, 2 * PAGE);
            assert!(!target.Value.is_null() && !alias.Value.is_null());
            let (dst, other) = (target.Value as usize, alias.Value as usize);
            {
                let _changing = crate::watch::title_memory_remapping();
                crate::inplace::title_memory_view(dst, 2 * PAGE, section as usize, 0);
                crate::inplace::title_memory_view(other, 2 * PAGE, section as usize, 0);
            }
            (dst as *mut u8).write_volatile(7);
            ((dst + PAGE) as *mut u8).write_volatile(13);
            let first = crate::resource::texture_at(other as u64, &desc).unwrap();
            let next = crate::resource::texture_at((other + PAGE) as u64, &desc).unwrap();
            crate::texture::upload_from(&list, first, 0);
            crate::texture::upload_from(&list, next, 0);
            let replacement = 31u8;
            list.defer_copy(dst as *mut u8, &replacement, 1);
            let mut batch = Batch::default();
            list.run_deferred(&mut batch, &[], |_| false);
            assert_eq!((other as *const u8).read_volatile(), 31);
            let has_held = |resource| crate::resource::made_copy(resource).unwrap().holds.lock().unwrap().is_some();
            if !crate::texture::prelude_uploads() {
                assert!(has_held(first));
                assert!(!crate::texture::unchanged(first, 0));
                assert_eq!(has_held(next), !super::wide_textures());
            } else {
                list.prelude_uploads(&mut batch);
            }
            batch.flush();
            assert!(has_held(next));
            assert!(crate::texture::unchanged(next, 0));
            crate::texture::unstage(first);
            crate::texture::unstage(next);
            crate::object::release(first);
            crate::object::release(next);
            crate::watch::title_memory_unmapping(dst, 2 * PAGE);
            crate::watch::title_memory_unmapping(other, 2 * PAGE);
            assert_ne!(UnmapViewOfFile(target), 0);
            assert_ne!(UnmapViewOfFile(alias), 0);
            CloseHandle(section);
        }
    }

    #[test]
    fn shared_copy_flushes_only_reads_overlapping_current_aliases() {
        use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
        use windows_sys::Win32::System::Memory::{CreateFileMappingW, FILE_MAP_WRITE, MapViewOfFile, UnmapViewOfFile};
        // SAFETY: both views are live for the duration of the submission.
        unsafe {
            let section = CreateFileMappingW(
                INVALID_HANDLE_VALUE, std::ptr::null(), PAGE_READWRITE, 0, PAGE as u32, std::ptr::null(),
            );
            assert!(!section.is_null());
            let target = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, PAGE);
            let alias = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, PAGE);
            assert!(!target.Value.is_null() && !alias.Value.is_null());
            let (dst, other) = (target.Value as usize, alias.Value as usize);
            {
                let _changing = crate::watch::title_memory_remapping();
                crate::inplace::title_memory_view(dst, PAGE, section as usize, 0);
                crate::inplace::title_memory_view(other, PAGE, section as usize, 0);
            }
            (dst as *mut u8).write_volatile(7);
            ((dst + 32) as *mut u8).write_volatile(13);
            let mut first = [0u8; 16];
            let mut next = [0u8; 16];
            let a = Shadow::unbacked(other as u64, first.as_mut_ptr(), 16, false);
            let b = Shadow::unbacked((other + 32) as u64, next.as_mut_ptr(), 16, false);
            let mut batch = Batch::default();
            batch.add(&a, other, 16);
            batch.add(&b, other + 32, 16);
            let replacement = 31u8;
            {
                let _changing = crate::watch::title_memory_remapping();
                assert!(!batch.copy_shared_title(dst, &replacement as *const u8 as usize, 1));
            }
            assert_eq!((first[0], next[0]), (0, 0));
            assert!(batch.copy_shared_title(dst, &replacement as *const u8 as usize, 1));
            assert_eq!((first[0], next[0]), (7, 0));
            assert_eq!((other as *const u8).read_volatile(), 31);
            batch.flush();
            assert_eq!((first[0], next[0]), (7, 13));
            crate::watch::title_memory_unmapping(dst, PAGE);
            crate::watch::title_memory_unmapping(other, PAGE);
            assert_ne!(UnmapViewOfFile(target), 0);
            assert_ne!(UnmapViewOfFile(alias), 0);
            CloseHandle(section);
        }
    }

    #[test]
    fn shared_writes_drain_new_aliases_after_remaps_without_flushing_disjoint_reads() {
        use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
        use windows_sys::Win32::System::Memory::{
            CreateFileMappingW, FILE_MAP_WRITE, MapViewOfFile, MapViewOfFileEx, UnmapViewOfFile,
        };
        for (remap_destination, operation) in [(false, 0), (true, 0), (false, 1), (true, 1), (false, 2), (true, 2)] {
            // SAFETY: the fixture owns both sections and all three views
            // until every queued read and ordered copy has completed.
            unsafe {
                let section = || CreateFileMappingW(
                    INVALID_HANDLE_VALUE, std::ptr::null(), PAGE_READWRITE, 0, PAGE as u32, std::ptr::null(),
                );
                let first = section();
                let second = section();
                assert!(!first.is_null() && !second.is_null());
                let mut target = MapViewOfFile(first, FILE_MAP_WRITE, 0, 0, PAGE);
                let old = MapViewOfFile(first, FILE_MAP_WRITE, 0, 0, PAGE);
                let mut next = MapViewOfFile(second, FILE_MAP_WRITE, 0, 0, PAGE);
                let (dst, before, after) = (target.Value as usize, old.Value as usize, next.Value as usize);
                assert!(dst != 0 && before != 0 && after != 0);
                {
                    let _changing = crate::watch::title_memory_remapping();
                    for (at, section) in [(dst, first), (before, first), (after, second)] {
                        crate::watch::title_memory_remapped(at, PAGE);
                        crate::inplace::title_memory_view(at, PAGE, section as usize, 0);
                    }
                }
                (dst as *mut u8).write_volatile(7);
                ((before + 32) as *mut u8).write_volatile(23);
                (after as *mut u8).write_volatile(13);
                let mut a = [0u8; 16];
                let mut b = [0u8; 16];
                let mut c = [0u8; 16];
                let old_read = Shadow::unbacked(before as u64, a.as_mut_ptr(), a.len() as u64, false);
                let new_read = Shadow::unbacked(after as u64, b.as_mut_ptr(), b.len() as u64, false);
                let disjoint = Shadow::unbacked((before + 32) as u64, c.as_mut_ptr(), c.len() as u64, false);
                let mut batch = Batch::default();
                batch.add(&old_read, before, a.len());
                batch.add(&new_read, after, b.len());
                batch.add(&disjoint, before + 32, c.len());
                let mut drains = 0;
                let replacement = 31u8;
                let mut drain = |batch: &mut Batch, written: &[(usize, usize)]| {
                    batch.flush_written_textures(written);
                    batch.flush_written_reads(written);
                    drains += 1;
                    if drains == 1 {
                        let address = if remap_destination { dst } else { after };
                        let view = if remap_destination { target } else { next };
                        let _changing = crate::watch::title_memory_remapping();
                        crate::watch::title_memory_unmapping(address, PAGE);
                        assert_ne!(UnmapViewOfFile(view), 0);
                        let mapped = MapViewOfFileEx(second, FILE_MAP_WRITE, 0, 0, PAGE, address as *const _);
                        assert_eq!(mapped.Value as usize, address);
                        crate::watch::title_memory_remapped(address, PAGE);
                        crate::inplace::title_memory_view(address, PAGE, second as usize, 0);
                        if remap_destination { target = mapped } else { next = mapped }
                    }
                };
                let source = &replacement as *const u8 as usize;
                let copied = match operation {
                    0 => batch.copy_shared_title_with(dst, source, 1, &mut drain),
                    1 => batch.move_title_with(dst, source, 1, |batch, written| {
                        drain(batch, written.expect("registered destination"));
                    }),
                    _ => batch.copy_native_title_with(dst, source, 1, |batch, written| {
                        drain(batch, written.expect("registered destination"));
                    }),
                };
                assert!(copied);
                assert_eq!(drains, if remap_destination { 2 } else { 1 });
                assert_eq!((a[0], b[0], c[0]), (7, if remap_destination { 13 } else { 0 }, 0));
                assert_eq!(batch.refreshes.len(), if remap_destination { 1 } else { 2 });
                assert_eq!((before as *const u8).read_volatile(), if remap_destination { 7 } else { 31 });
                assert_eq!((after as *const u8).read_volatile(), if remap_destination { 31 } else { 13 });
                batch.flush();
                assert_eq!((a[0], b[0], c[0]), (7, 13, 23));
                let replacement = 47u8;
                assert!(batch.copy_shared_title(dst, &replacement as *const u8 as usize, 1));
                assert_eq!((dst as *const u8).read_volatile(), 47);
                for view in [target, old, next] {
                    crate::watch::title_memory_unmapping(view.Value as usize, PAGE);
                    assert_ne!(UnmapViewOfFile(view), 0);
                }
                CloseHandle(first);
                CloseHandle(second);
            }
        }
    }

    #[test]
    fn native_title_writes_keep_alias_refreshes_from_rearming_the_destination() {
        use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
        use windows_sys::Win32::System::Memory::*;
        // SAFETY: the fixture owns both views through the ordered write.
        unsafe {
            let section = CreateFileMappingW(INVALID_HANDLE_VALUE, std::ptr::null(), PAGE_READWRITE, 0, PAGE as u32, std::ptr::null());
            assert!(!section.is_null());
            crate::inplace::title_memory_section(section as usize, PAGE as u64, true);
            let a = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, PAGE);
            let b = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, PAGE);
            let (dst, alias) = (a.Value as usize, b.Value as usize);
            assert_ne!(dst, 0);
            assert_ne!(alias, 0);
            for address in [dst, alias] {
                crate::watch::title_memory_remapped(address, PAGE);
                crate::inplace::title_memory_view(address, PAGE, section as usize, 0);
            }
            (dst as *mut u8).write_bytes(7, PAGE);
            let mut bytes = [0u8; 16];
            let shadow = Shadow::unbacked(alias as u64, bytes.as_mut_ptr(), bytes.len() as u64, false);
            shadow.update(alias, bytes.len());
            assert_eq!(bytes, [7; 16]);
            let replacement = 31u8;
            let mut batch = Batch::default();
            assert!(batch.write_title_with(dst, &replacement as *const u8 as usize, 1, |_, _| panic!("no queued work"), || {
                // A texture/buffer reader can run after opening but before
                // the copy. It must not make the kernel destination RO.
                shadow.update(alias, bytes.len());
                assert!(crate::texture::Fingerprint::revision(alias as u64, bytes.len() as u64).is_none(), "in-flight native writes cannot publish a clean alias proof");
                super::read_kernel(&replacement, dst as *mut u8, 1)
            }));
            shadow.update(alias, bytes.len());
            assert_eq!(bytes[0], 31);
            assert_eq!(shadow.update(alias, bytes.len()), 0);
            for view in [a, b] {
                crate::watch::title_memory_unmapping(view.Value as usize, PAGE);
                assert_ne!(UnmapViewOfFile(view), 0);
            }
            crate::inplace::title_memory_section_gone(section as usize);
            CloseHandle(section);
        }
    }

    #[test]
    fn owned_private_copies_do_not_wait_for_unrelated_remapping() {
        use std::sync::mpsc;
        use std::time::Duration;
        let _one = one_submission();
        let source = crate::watch::allocate_private_watched(PAGE, PAGE).unwrap();
        let destination = crate::watch::allocate_private_watched(PAGE, PAGE).unwrap();
        let (src, dst) = (source.as_ptr() as usize, destination.as_ptr() as usize);
        unsafe { source.as_ptr().write_bytes(37, PAGE); }
        let (ready, acquired) = mpsc::channel();
        let (release, released) = mpsc::channel();
        let writer = std::thread::spawn(move || {
            let _mapping = crate::watch::title_memory_remapping();
            ready.send(()).unwrap();
            released.recv_timeout(Duration::from_secs(5)).unwrap();
        });
        acquired.recv_timeout(Duration::from_secs(2)).unwrap();
        let (done, completed) = mpsc::channel();
        let copy = std::thread::spawn(move || {
            let mut batch = Batch::default();
            let copied = batch.copy_native_title_with(dst, src, PAGE, |_, _| panic!("no pending reads"));
            let bytes = unsafe { std::slice::from_raw_parts(dst as *const u8, PAGE) };
            done.send(copied && bytes.iter().all(|&byte| byte == 37)).unwrap();
        });
        let result = completed.recv_timeout(Duration::from_secs(1));
        release.send(()).unwrap();
        writer.join().unwrap();
        copy.join().unwrap();
        unsafe {
            crate::watch::free_private_watched(source);
            crate::watch::free_private_watched(destination);
        }
        assert_eq!(result.ok(), Some(true), "owned copies must complete while an unrelated mapping writer still holds its lock");
    }

    #[test]
    fn borrowed_title_copies_do_not_wait_for_unrelated_remapping() {
        use std::sync::mpsc;
        use std::time::Duration;
        let _one = one_submission();
        crate::watch::test_books::books();
        let destination = crate::watch::allocate_private_watched(PAGE, PAGE).unwrap();
        let dst = destination.as_ptr() as usize;
        let (ready, acquired) = mpsc::channel();
        let (release, released) = mpsc::channel();
        let writer = std::thread::spawn(move || {
            let _mapping = crate::watch::title_memory_remapping();
            ready.send(()).unwrap();
            released.recv_timeout(Duration::from_secs(5)).unwrap();
        });
        acquired.recv_timeout(Duration::from_secs(2)).unwrap();
        let (done, completed) = mpsc::channel();
        let copy = std::thread::spawn(move || {
            let source = [vec![19u8; PAGE / 2], vec![43u8; PAGE / 2]];
            crate::watch::test_books::IN_BOOKS.lock().unwrap().extend([
                (0x4000_0000, PAGE / 2, source[0].as_ptr() as usize),
                (0x4000_0000 + PAGE / 2, PAGE / 2, source[1].as_ptr() as usize),
            ]);
            let mut batch = Batch::default();
            let copied = batch.copy_native_title_with(dst, 0x4000_0000, PAGE,
                |_, _| panic!("no pending reads"));
            let bytes = unsafe { std::slice::from_raw_parts(dst as *const u8, PAGE) };
            done.send(copied && bytes[..PAGE / 2].iter().all(|&b| b == 19)
                && bytes[PAGE / 2..].iter().all(|&b| b == 43)).unwrap();
            crate::watch::test_books::IN_BOOKS.lock().unwrap().retain(|&(base, _, _)|
                !(0x4000_0000..0x4000_0000 + PAGE).contains(&base));
        });
        let result = completed.recv_timeout(Duration::from_secs(1));
        release.send(()).unwrap();
        writer.join().unwrap();
        copy.join().unwrap();
        unsafe { crate::watch::free_private_watched(destination); }
        assert_eq!(result.ok(), Some(true), "retained source windows do not require the global mapping lease");
    }

    #[test]
    fn borrowed_title_sources_are_selected_after_readers_drain() {
        let _one = one_submission();
        use std::cell::Cell;
        let destination = crate::watch::allocate_private_watched(PAGE, PAGE).unwrap();
        let dst = destination.as_ptr() as usize;
        unsafe { destination.as_ptr().write_bytes(7, PAGE); destination.as_ptr().add(32).write_bytes(13, 16); }
        let mut before = [0u8; 16];
        let mut unrelated = [0u8; 16];
        let a = Shadow::unbacked(dst as u64, before.as_mut_ptr(), 16, false);
        let b = Shadow::unbacked((dst + 32) as u64, unrelated.as_mut_ptr(), 16, false);
        let mut batch = Batch::default();
        batch.add(&a, dst, 16);
        batch.add(&b, dst + 32, 16);
        let current_source = Cell::new(19u8);
        let mut drains = 0;
        let result = batch.copy_borrowed_title_with(dst, 0x4000_0000, 16, &mut |batch, writes| {
            let writes = writes.unwrap();
            batch.flush_written_textures(writes);
            batch.flush_written_reads(writes);
            current_source.set(43);
            drains += 1;
        }, |_, _, visit| {
            let source = [current_source.get(); 16];
            visit(&[&source]);
            true
        });
        assert_eq!(result, Some(true));
        assert_eq!(drains, 1);
        assert_eq!(before, [7; 16], "queued reads see the destination before it is overwritten");
        assert_eq!(unrelated, [0; 16], "unrelated queued reads stay pending");
        assert_eq!(unsafe { std::slice::from_raw_parts(dst as *const u8, 16) }, [43; 16]);
        batch.flush();
        assert_eq!(unrelated, [13; 16]);
        unsafe { crate::watch::free_private_watched(destination); }
    }

    #[test]
    fn unsuccessful_source_borrow_preserves_destination_and_refresh_proof() {
        let _one = one_submission();
        let destination = crate::watch::allocate_private_watched(PAGE, PAGE).unwrap();
        let dst = destination.as_ptr() as usize;
        unsafe { destination.as_ptr().write_bytes(29, PAGE); }
        let mut bytes = [0u8; 16];
        let shadow = Shadow::unbacked(dst as u64, bytes.as_mut_ptr(), 16, false);
        shadow.update(dst, 16);
        let mut batch = Batch::default();
        assert_eq!(batch.copy_borrowed_title_with(dst, 0x4000_0000, 16,
            &mut |_, _| panic!("no pending reads"), |_, _, _| false), None);
        assert_eq!(shadow.update(dst, 16), 0, "a failed borrow did not publish a destination write");
        assert_eq!(bytes, [29; 16]);
        unsafe { crate::watch::free_private_watched(destination); }
    }

    #[test]
    fn borrowed_title_copy_holds_destination_through_owner_release() {
        let _one = one_submission();
        let destination = crate::watch::allocate_private_watched(PAGE, PAGE).unwrap();
        let dst = destination.as_ptr() as usize;
        let mut batch = Batch::default();
        let source = [61u8; 16];
        assert_eq!(batch.copy_borrowed_title_with(dst, 0x4000_0000, 16,
            &mut |_, _| panic!("no pending reads"), |_, _, visit| {
                unsafe { crate::watch::free_private_watched(destination); }
                visit(&[&source]);
                assert_eq!(unsafe { std::slice::from_raw_parts(dst as *const u8, 16) }, source);
                true
            }), Some(true));
        // The copy's retained owner released the reservation on return.
    }

    #[test]
    fn borrowed_title_copy_reports_unwritable_destination_without_faulting() {
        let _one = one_submission();
        use windows_sys::Win32::System::Memory::{VirtualProtect, PAGE_READONLY, PAGE_READWRITE};
        let destination = crate::watch::allocate_private_watched(PAGE, PAGE).unwrap();
        let dst = destination.as_ptr() as usize;
        unsafe { destination.as_ptr().write_bytes(29, PAGE); }
        let mut previous = 0;
        assert_ne!(unsafe { VirtualProtect(destination.as_ptr().cast(), PAGE, PAGE_READONLY, &mut previous) }, 0);
        let mut batch = Batch::default();
        let source = [61u8; 16];
        let result = batch.copy_borrowed_title_with(dst, 0x4000_0000, 16,
            &mut |_, _| panic!("no pending reads"), |_, _, visit| { visit(&[&source]); true });
        assert_eq!(result, Some(false));
        assert_eq!(unsafe { destination.as_ptr().read() }, 29);
        assert_ne!(unsafe { VirtualProtect(destination.as_ptr().cast(), PAGE, PAGE_READWRITE, &mut previous) }, 0);
        unsafe { crate::watch::free_private_watched(destination); }
    }

    #[test]
    fn failed_source_borrow_retains_destination_through_native_fallback() {
        let _one = one_submission();
        crate::watch::test_books::books();
        let destination = crate::watch::allocate_private_watched(PAGE, PAGE).unwrap();
        let dst = destination.as_ptr() as usize;
        unsafe { destination.as_ptr().write_bytes(7, PAGE); }
        let source = [61u8; 16];
        let src = source.as_ptr() as usize;
        // The cheap classifier can be positive for a range whose retained
        // borrow is unavailable; the actual bytes remain ordinary native data.
        crate::watch::test_books::IN_BOOKS.lock().unwrap().push((src, 16, 0));
        let mut before = [0u8; 16];
        let shadow = Shadow::unbacked(dst as u64, before.as_mut_ptr(), 16, false);
        let mut batch = Batch::default();
        batch.add(&shadow, dst, 16);
        let mut drains = 0;
        let copied = batch.copy_native_title_with(dst, src, 16, |batch, writes| {
            batch.flush_written_reads(writes.unwrap());
            drains += 1;
            unsafe { crate::watch::free_private_watched(destination); }
        });
        crate::watch::test_books::IN_BOOKS.lock().unwrap().retain(|&(base, _, _)| base != src);
        assert!(copied, "the borrow attempt must retain the destination through its native fallback");
        assert_eq!(drains, 1);
        assert_eq!(before, [7; 16]);
        // Both the title's and the copy's ownership have now ended.
    }

    #[test]
    fn native_writes_use_sources_after_draining_and_pin_owned_sources() {
        use windows_sys::Win32::System::Memory::*;
        for (action, copy_bytes) in (0..3).flat_map(|action| [(action, false), (action, true)]) {
            // SAFETY: the fixture owns every native and private reservation;
            // it never directly reads the source after decommit or release.
            unsafe {
                let target = crate::watch::allocate_private_watched(PAGE, PAGE).unwrap();
                let dst = target.as_ptr() as usize;
                target.as_ptr().write_bytes(7, PAGE);
                target.as_ptr().add(32).write(13);
                let mut owned = (action == 2).then(|| crate::watch::allocate_private_watched(PAGE, PAGE).unwrap());
                let src = owned.map_or_else(
                    || VirtualAlloc(std::ptr::null(), PAGE, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE) as usize,
                    |block| block.as_ptr() as usize,
                );
                assert_ne!(src, 0);
                (src as *mut u8).write_bytes(31, PAGE);
                let mut before = [0u8; 16];
                let mut disjoint = [0u8; 16];
                let a = Shadow::unbacked(dst as u64, before.as_mut_ptr(), before.len() as u64, false);
                let b = Shadow::unbacked((dst + 32) as u64, disjoint.as_mut_ptr(), disjoint.len() as u64, false);
                let mut batch = Batch::default();
                batch.add(&a, dst, before.len());
                batch.add(&b, dst + 32, disjoint.len());
                let mut drains = 0;
                let mut drain = |batch: &mut Batch, written: Option<&[(usize, usize)]>| {
                    let written = written.expect("owned destination");
                    batch.flush_written_textures(written);
                    batch.flush_written_reads(written);
                    drains += 1;
                    if action == 2 {
                        crate::watch::free_private_watched(owned.take().unwrap());
                    } else {
                        let _changing = crate::watch::title_memory_remapping();
                        assert_ne!(VirtualFree(src as *mut _, PAGE, MEM_DECOMMIT), 0);
                        crate::watch::title_memory_freed(src, PAGE);
                        if action == 1 {
                            assert_eq!(VirtualAlloc(src as *const _, PAGE, MEM_COMMIT, PAGE_READWRITE) as usize, src);
                            (src as *mut u8).write_bytes(41, PAGE);
                            crate::watch::title_memory_committed(src, PAGE);
                        }
                    }
                };
                let moved = if copy_bytes {
                    batch.copy_native_title_with(dst, src, 8, &mut drain)
                } else {
                    batch.move_title_with(dst, src, 8, &mut drain)
                };
                assert_eq!(drains, 1);
                assert_eq!(moved, action != 0);
                assert_eq!(before, [7; 16]);
                assert_eq!(disjoint, [0; 16]);
                assert_eq!(target.as_ptr().read(), if copy_bytes && action == 0 { 0 } else { [7, 41, 31][action] });
                assert_eq!(target.as_ptr().add(8).read(), 7);
                batch.flush();
                assert_eq!(disjoint[0], 13);
                if action != 2 {
                    crate::watch::title_memory_freed(src, PAGE);
                    assert_ne!(VirtualFree(src as *mut _, 0, MEM_RELEASE), 0);
                } else {
                    assert!(crate::watch::hold_private_watched(src, PAGE).is_none());
                }
                crate::watch::free_private_watched(target);
            }
        }
    }

    #[test]
    fn fallback_title_copies_zero_source_holes_and_leave_missing_destinations_alone() {
        use windows_sys::Win32::System::Memory::*;
        // SAFETY: the fixture owns both reservations, and only reads pages
        // which remain committed. The kernel handles the intentional holes.
        unsafe {
            let src = VirtualAlloc(std::ptr::null(), 2 * PAGE, MEM_RESERVE, PAGE_READWRITE).cast::<u8>();
            assert!(!src.is_null());
            assert_eq!(VirtualAlloc(src.cast(), PAGE, MEM_COMMIT, PAGE_READWRITE).cast::<u8>(), src);
            src.write_bytes(31, PAGE);
            let target = crate::watch::allocate_private_watched(2 * PAGE, PAGE).unwrap();
            let dst = target.as_ptr();
            dst.write_bytes(7, 2 * PAGE);
            let mut batch = Batch::default();
            assert!(!batch.copy_title(dst as usize, src as usize, 2 * PAGE));
            assert!(std::slice::from_raw_parts(dst, PAGE).iter().all(|&b| b == 31));
            assert!(std::slice::from_raw_parts(dst.add(PAGE), PAGE).iter().all(|&b| b == 0));
            {
                let _changing = crate::watch::title_memory_remapping();
                crate::watch::title_memory_freed(dst as usize + PAGE, PAGE);
                assert_ne!(VirtualFree(dst.add(PAGE).cast(), PAGE, MEM_DECOMMIT), 0);
            }
            dst.write_bytes(7, PAGE);
            assert!(!batch.copy_title(dst as usize, src as usize, 2 * PAGE));
            // A failed bulk kernel read may have copied a prefix. Do not
            // zero-fill a destination whose remaining pages are absent.
            assert!(std::slice::from_raw_parts(dst, PAGE).iter().all(|&b| b == 7 || b == 31));
            assert!(batch.copy_title(0, 0, 0));
            crate::watch::free_private_watched(target);
            crate::watch::title_memory_freed(src as usize, 2 * PAGE);
            assert_ne!(VirtualFree(src.cast(), 0, MEM_RELEASE), 0);
        }
    }

    #[test]
    fn recorded_moves_preserve_overlap_and_skip_unreadable_native_sources() {
        use windows_sys::Win32::System::Memory::*;
        let list = super::host().unwrap().new_list().unwrap();
        let memory = crate::watch::allocate_private_watched(PAGE, PAGE).unwrap();
        let at = memory.as_ptr() as usize;
        let mut expected: Vec<u8> = (0..64).collect();
        // SAFETY: the private reservation is owned through all queued moves.
        unsafe { std::ptr::copy_nonoverlapping(expected.as_ptr(), memory.as_ptr(), expected.len()) };
        list.defer_move(at + 5, at, 24);
        expected.copy_within(0..24, 5);
        list.defer_move(at, at + 3, 31);
        expected.copy_within(3..34, 0);
        let mut batch = Batch::default();
        list.run_deferred(&mut batch, &[], |_| false);
        batch.flush();
        assert_eq!(unsafe { std::slice::from_raw_parts(memory.as_ptr(), expected.len()) }, expected);
        let missing = unsafe { VirtualAlloc(std::ptr::null(), PAGE, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE) };
        assert!(!missing.is_null());
        for protection in [PAGE_NOACCESS, PAGE_READWRITE | PAGE_GUARD] {
            let mut old = 0;
            assert_ne!(unsafe { VirtualProtect(missing, PAGE, protection, &mut old) }, 0);
            assert!(!crate::texture::native_committed(missing.cast(), 1));
            // The kernel's failed probe consumes PAGE_GUARD. Re-arm it
            // before testing the independent move operation.
            assert_ne!(unsafe { VirtualProtect(missing, PAGE, protection, &mut old) }, 0);
            assert!(!batch.move_title(at, missing as usize, 1));
            assert_eq!(unsafe { memory.as_ptr().read() }, expected[0]);
        }
        assert!(batch.move_title(0, 0, 0));
        unsafe {
            assert_ne!(VirtualFree(missing, 0, MEM_RELEASE), 0);
            crate::watch::free_private_watched(memory);
        }
    }

    #[test]
    fn a_buffer_first_seen_before_registration_recovers_write_tracking() {
        use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
        use windows_sys::Win32::System::Memory::*;
        // SAFETY: the section and view outlive all buffer refreshes.
        unsafe {
            let section = CreateFileMappingW(INVALID_HANDLE_VALUE, std::ptr::null(), PAGE_READWRITE, 0, PAGE as u32, std::ptr::null());
            assert!(!section.is_null());
            let view = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, PAGE);
            let at = view.Value as usize;
            assert_ne!(at, 0);
            crate::watch::title_memory_remapped(at, PAGE);
            (at as *mut u8).write_bytes(7, PAGE);
            let mut bytes = [0u8; 16];
            let shadow = Shadow::unbacked(at as u64, bytes.as_mut_ptr(), bytes.len() as u64, false);
            assert_eq!(shadow.update(at, bytes.len()), bytes.len());
            assert_eq!(shadow.update(at, bytes.len()), bytes.len());
            assert_eq!(bytes, [7; 16]);
            // Complete the producer's registration after an early sample.
            crate::inplace::title_memory_view(at, PAGE, section as usize, 0);
            shadow.update(at, bytes.len());
            assert_eq!(shadow.update(at, bytes.len()), 0, "registered backing must stop copying unchanged bytes");
            (at as *mut u8).write_volatile(31);
            shadow.update(at, bytes.len());
            assert_eq!(bytes[0], 31);
            assert_eq!(shadow.update(at, bytes.len()), 0);
            crate::watch::title_memory_unmapping(at, PAGE);
            assert_ne!(UnmapViewOfFile(view), 0);
            CloseHandle(section);
        }
    }

    #[test]
    fn unregistered_sibling_cpu_writes_do_not_reuse_clean_buffer_proofs() {
        use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
        use windows_sys::Win32::System::Memory::*;
        // SAFETY: both raw mappings stay live through both refreshes. The
        // sibling is deliberately outside the runtime alias table.
        unsafe {
            let section = CreateFileMappingW(
                INVALID_HANDLE_VALUE, std::ptr::null(), PAGE_READWRITE, 0, PAGE as u32, std::ptr::null(),
            );
            assert!(!section.is_null());
            let a = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, PAGE);
            let b = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, PAGE);
            let (writer, source) = (a.Value as usize, b.Value as usize);
            assert_ne!(writer, 0);
            assert_ne!(source, 0);
            crate::inplace::views_gone(writer, PAGE);
            crate::inplace::views_gone(source, PAGE);
            (writer as *mut u8).write_bytes(7, PAGE);
            let mut out = [0u8; 16];
            let shadow = Shadow::unbacked(source as u64, out.as_mut_ptr(), out.len() as u64, false);
            shadow.update(source, out.len());
            assert_eq!(out[0], 7);
            (writer as *mut u8).write_volatile(31);
            shadow.update(source, out.len());
            assert_eq!(out[0], 31, "a sibling CPU store must reach the next buffer refresh");
            for view in [a, b] {
                crate::watch::title_memory_unmapping(view.Value as usize, PAGE);
                assert_ne!(UnmapViewOfFile(view), 0);
            }
            CloseHandle(section);
        }
    }

    #[test]
    fn writes_to_unregistered_aliases_expire_prior_refresh_coverage() {
        for copy_bytes in [false, true] {
            use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
            use windows_sys::Win32::System::Memory::*;
            // SAFETY: both views and the section are owned through the move
            // and its following refresh. No runtime alias registration is made.
            unsafe {
                let section = CreateFileMappingW(
                    INVALID_HANDLE_VALUE, std::ptr::null(), PAGE_READWRITE, 0, PAGE as u32, std::ptr::null(),
                );
                assert!(!section.is_null());
                let a = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, PAGE);
                let b = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, PAGE);
                let (dst, alias) = (a.Value as usize, b.Value as usize);
                assert_ne!(dst, 0);
                assert_ne!(alias, 0);
                crate::inplace::views_gone(dst, PAGE);
                crate::inplace::views_gone(alias, PAGE);
                (dst as *mut u8).write_bytes(7, PAGE);
                let mut out = [0u8; 16];
                let shadow = Shadow::unbacked(alias as u64, out.as_mut_ptr(), out.len() as u64, false);
                shadow.update(alias, out.len());
                assert_eq!(out[0], 7);
                let key = Arc::as_ptr(&shadow) as usize;
                let mut batch = Batch::default();
                batch.ahead.insert(key, super::RefreshRanges::One((alias, alias + out.len())));
                batch.declared.insert((key, alias, alias + out.len()));
                let replacement = 31u8;
                let src = &replacement as *const u8 as usize;
                assert!(if copy_bytes { batch.copy_title(dst, src, 1) } else { batch.move_title(dst, src, 1) });
                assert!(!batch.covers(key, alias, alias + out.len()));
                assert!(batch.declared.is_empty());
                batch.add(&shadow, alias, out.len());
                batch.flush();
                assert_eq!(out[0], 31);
                assert!(out[1..].iter().all(|&b| b == 7));
                for view in [a, b] {
                    crate::watch::title_memory_unmapping(view.Value as usize, PAGE);
                    assert_ne!(UnmapViewOfFile(view), 0);
                }
                CloseHandle(section);
            }
        }
    }

    #[test]
    fn moves_in_native_private_reservations_preserve_disjoint_reads_and_coverage() {
        use windows_sys::Win32::System::Memory::*;
        // SAFETY: the fixture publishes the same private reservation fact
        // as the native allocation hooks, and releases it before freeing.
        unsafe {
            let at = VirtualAlloc(std::ptr::null(), PAGE, MEM_RESERVE | MEM_COMMIT | 0x20_0000, PAGE_READWRITE).cast::<u8>();
            assert!(!at.is_null());
            crate::watch::title_memory_private_reserved(at as usize, PAGE);
            crate::watch::title_memory_committed(at as usize, PAGE);
            at.write_bytes(7, PAGE);
            let mut disjoint = [0u8; 16];
            let shadow = Shadow::unbacked(at as u64 + 32, disjoint.as_mut_ptr(), disjoint.len() as u64, false);
            let mut batch = Batch::default();
            batch.add(&shadow, at as usize + 32, disjoint.len());
            batch.ahead.insert(17, super::RefreshRanges::One((at as usize + 64, at as usize + 80)));
            let replacement = 31u8;
            assert!(batch.move_title(at as usize, &replacement as *const u8 as usize, 1));
            assert_eq!(at.read(), 31);
            assert_eq!(disjoint, [0; 16]);
            assert_eq!(batch.refreshes.len(), 1);
            assert!(batch.covers(17, at as usize + 64, at as usize + 80));
            batch.flush();
            assert_eq!(disjoint, [7; 16]);
            crate::watch::title_memory_private_released(at as usize);
            assert!(!crate::watch::native_private(at as usize, PAGE));
            crate::watch::title_memory_freed(at as usize, PAGE);
            assert_ne!(VirtualFree(at.cast(), 0, MEM_RELEASE), 0);
        }
    }

    #[test]
    fn private_write_flushes_only_overlapping_pending_buffer_reads() {
        let source = crate::watch::allocate_private_watched(2 * PAGE, PAGE).unwrap();
        let at = source.as_ptr() as usize;
        let mut left = [0u8; 16];
        let mut right = [0u8; 16];
        let x = Shadow::unbacked(at as u64, left.as_mut_ptr(), left.len() as u64, false);
        let y = Shadow::unbacked((at + PAGE) as u64, right.as_mut_ptr(), right.len() as u64, false);
        // SAFETY: both stores go to live private title memory.
        unsafe {
            (at as *mut u8).write_volatile(7);
            ((at + PAGE) as *mut u8).write_volatile(13);
        }
        let mut batch = Batch::default();
        batch.add(&x, at, 16);
        batch.add(&y, at + PAGE, 16);
        let replacement = 31u8;
        assert!(batch.copy_title(at, &replacement as *const u8 as usize, 1));
        assert_eq!((left[0], right[0]), (7, 0));
        assert_eq!(batch.refreshes.len(), 1);
        assert_eq!(batch.index.get(&(std::sync::Arc::as_ptr(&y) as usize)), Some(&0));

        batch.flush_one(&y);
        assert_eq!((left[0], right[0]), (7, 13));
        batch.add(&x, at, 16);
        batch.flush();
        assert_eq!(left[0], 31);
        // SAFETY: free the owned reservation after the pending reads ran.
        unsafe { crate::watch::free_private_watched(source) };
    }

    /// Whatever is written where, by the title or by us, and whichever
    /// copies (of both kinds of memory, over one another, none on a page
    /// line) are refreshed in which ranges: a refreshed range holds what
    /// title memory holds.
    #[test]
    fn refreshed_ranges_hold_title_memory() {
        // SAFETY (all blocks): title memory and copies of the test's own,
        // written by this thread and, in `Batch::flush`, by the threads that
        // refresh, which are done when it returns.
        let mut random = Random(0x1234_5678_9ABC_DEF1);
        const LEN: usize = 24 * PAGE;
        let regions = [title(LEN, false), title(LEN, true)];
        let mut copies = Vec::new();
        for &region in &regions {
            for (from, to) in [(0, LEN), (100, LEN - 5000), (3 * PAGE + 777, 9 * PAGE + 10), (8 * PAGE, 8 * PAGE + 300), (PAGE, 20 * PAGE)] {
                let data = memory(to - from);
                copies.push((Shadow::unbacked((region + from) as u64, data, (to - from) as u64, false), data));
            }
        }
        let byte = |at: usize| unsafe { (at as *const u8).read_volatile() };
        for round in 0..600 {
            for _ in 0..random.below(4) {
                let at = regions[random.below(2)] + random.below(LEN - 64);
                let n = 1 + random.below(60);
                if random.below(3) == 0 {
                    // What shaders wrote.
                    let was: Vec<u8> = (0..n).map(|i| byte(at + i)).collect();
                    let now: Vec<u8> = was.iter().map(|b| if random.below(2) == 0 { *b } else { random.below(256) as u8 }).collect();
                    Shadow::put(at, &was, &now);
                    assert!(now.iter().enumerate().all(|(i, &b)| byte(at + i) == b), "not put");
                    continue;
                }
                for i in 0..n {
                    unsafe { ((at + i) as *mut u8).write_volatile(random.below(256) as u8) };
                }
            }
            let mut ranges = Vec::new();
            for (shadow, _) in &copies {
                if random.below(3) == 0 {
                    continue;
                }
                let (start, len) = shadow.span();
                let (start, len) = (start as usize, len as usize);
                // Often the range of the time before, as a list's is.
                let from = if random.below(2) == 0 { 0 } else { random.below(len) };
                let n = if random.below(2) == 0 { len - from } else { 1 + random.below(len - from) };
                ranges.push((shadow.clone(), start + from, n));
            }
            if ranges.is_empty() {
                continue;
            }
            let flushes = 1 + random.below(3);
            submission(&ranges, flushes);
            for (shadow, at, n) in &ranges {
                let data = copies.iter().find(|c| Arc::ptr_eq(&c.0, shadow)).unwrap().1;
                let start = shadow.span().0 as usize;
                let same = unsafe {
                    std::slice::from_raw_parts(*at as *const u8, *n) == std::slice::from_raw_parts(data.add(at - start), *n)
                };
                assert!(same, "round {round}: {at:#x}+{n:#x} of a copy at {start:#x}; first byte {}", byte(*at));
            }
        }
    }

    /// A submission's asking beside other threads' askings, as the heaps'
    /// thread and the helpers' texture refreshes ask while one is prepared:
    /// copies of the same title memory refreshed by a submission on one
    /// thread and one range at a time on another, while a third asks about
    /// other memory without end. Whatever was written before a round, every
    /// copy holds what title memory holds after it (an asking that forgot
    /// pages another had not yet noted would leave one of them behind).
    #[test]
    fn askings_of_other_threads_beside_a_submission() {
        const LEN: usize = 32 * PAGE;
        let mut random = Random(0x2468_1357_ACE0_BDF9);
        let regions = [title(LEN, false), title(LEN, true)];
        let elsewhere = title(LEN, false);
        // SAFETY: the test's own memory.
        unsafe {
            for r in regions.into_iter().chain([elsewhere]) {
                std::ptr::write_bytes(r as *mut u8, 1, LEN);
            }
        }
        // The submission's copies, and the other thread's over the same
        // memory, cut elsewhere.
        let cut = |spans: &[(usize, usize)]| -> Vec<(Arc<Shadow>, *mut u8, usize, usize)> {
            regions
                .iter()
                .flat_map(|&region| {
                    spans.iter().map(move |&(from, to)| {
                        let data = memory(to - from);
                        (Shadow::unbacked((region + from) as u64, data, (to - from) as u64, false), data, region + from, to - from)
                    })
                })
                .collect()
        };
        let ours = cut(&(0..8).map(|i| (i * 4 * PAGE, (i + 1) * 4 * PAGE)).collect::<Vec<_>>());
        let theirs = cut(&[(100, 6 * PAGE + 9), (6 * PAGE + 9, 19 * PAGE), (19 * PAGE, LEN - 3), (3 * PAGE, 4 * PAGE + 1)]);
        let ranges: Vec<(Arc<Shadow>, usize, usize)> = ours.iter().map(|c| (c.0.clone(), c.2, c.3)).collect();
        let same = |c: &(Arc<Shadow>, *mut u8, usize, usize)| unsafe {
            std::slice::from_raw_parts(c.2 as *const u8, c.3) == std::slice::from_raw_parts(c.1, c.3)
        };
        let stop = std::sync::atomic::AtomicBool::new(false);
        // Told to stop however the rounds end (a failed one too: the scope
        // would wait for it without end).
        struct Stop<'a>(&'a std::sync::atomic::AtomicBool);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.store(true, std::sync::atomic::Ordering::Relaxed);
            }
        }
        const ROUNDS: usize = 300;
        // (Raw pointers are the test's own memory, used by one thread at a time.)
        struct Sent<T>(T);
        unsafe impl<T> Send for Sent<T> {}
        unsafe impl<T> Sync for Sent<T> {}
        let theirs = Sent(theirs);
        std::thread::scope(|s| {
            // Without end, about memory no copy here holds.
            s.spawn(|| {
                let mut n = 0usize;
                while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                    let at = elsewhere + (n * 7 % 31) * PAGE;
                    // SAFETY: the test's own memory.
                    unsafe { (at as *mut u8).write_volatile(n as u8) };
                    let _ = crate::watch::writes(at, at + PAGE, false);
                    n += 1;
                }
            });
            let _stop = Stop(&stop);
            for round in 0..ROUNDS {
                for _ in 0..1 + random.below(8) {
                    let at = regions[random.below(2)] + random.below(LEN - 64);
                    for i in 0..1 + random.below(60) {
                        // SAFETY: the test's own memory.
                        unsafe { ((at + i) as *mut u8).write_volatile(random.below(256) as u8) };
                    }
                }
                // One range at a time on another thread, beside the submission.
                std::thread::scope(|s| {
                    let theirs = &theirs;
                    s.spawn(move || {
                        for c in &theirs.0 {
                            c.0.update(c.2, c.3);
                        }
                    });
                    submission(&ranges, 1 + random.below(3));
                });
                for c in &ours {
                    assert!(same(c), "round {round}: a copy the submission refreshed at {:#x}+{:#x} differs", c.2, c.3);
                }
                for c in &theirs.0 {
                    assert!(same(c), "round {round}: a copy refreshed beside it at {:#x}+{:#x} differs", c.2, c.3);
                }
            }
        });
    }

    /// A copy in the card's memory, with the card's side and the sends to it
    /// played by the test.
    struct Carded {
        shadow: Arc<Shadow>,
        data: usize,
        start: usize,
        len: usize,
        /// The last send, the last send every fetch to come is behind, and
        /// the card's bytes: the queue's order is the order it is locked in.
        card: std::sync::Mutex<(u64, u64, Vec<u8>)>,
        /// Whether a flight that writes it has not landed.
        flying: std::sync::atomic::AtomicBool,
        /// The dword of each eight its shaders write.
        class: usize,
    }

    impl Carded {
        fn new(start: usize, len: usize, class: usize) -> Carded {
            let data = memory(len);
            Carded {
                shadow: Shadow::unbacked(start as u64, data, len as u64, true),
                data: data as usize,
                start,
                len,
                card: std::sync::Mutex::new((0, 0, vec![0; len])),
                flying: std::sync::atomic::AtomicBool::new(false),
                class,
            }
        }

        /// What changed on the CPU's side goes up.
        fn send(&self) {
            let mut card = self.card.lock().unwrap();
            card.0 += 1;
            let (number, merged) = (card.0, card.1);
            for (a, b) in self.shadow.send_up(number, merged) {
                // SAFETY: the copy's bytes; nothing writes those that are to
                // go up.
                unsafe { std::ptr::copy_nonoverlapping((self.data + a) as *const u8, card.2[a..b].as_mut_ptr(), b - a) };
            }
        }
    }

    /// Everything at once: the title writes its memory on two threads, the
    /// submitting thread puts its bytes in under shader writes
    /// (`Shadow::merge_under_writes`), refreshes copies that overlap (two in
    /// the card's memory, one not), sends up what changed and declares what
    /// the next flight's shaders write, and what flights wrote is landed
    /// meanwhile (`crate::land`, beside the guards). When all of it stands
    /// still and the copies are refreshed once more, each of them, and the
    /// card's side of those that have one, hold what title memory holds, and
    /// title memory what was written last.
    ///
    /// Into the first copy shaders write besides through a view nobody
    /// declared, words the title does not write: nothing that goes up ever
    /// puts an older value over those.
    ///
    /// (It fails in the first rounds if `landed_beside` notes nothing, or
    /// only takes the block out of the guards' clean ones and leaves its bit,
    /// or if a fault leaves the bit; in some thousand rounds,
    /// `VICTORY_TEST_ROUNDS`, if what is landed is noted before it is in.)
    #[test]
    fn landings_title_writes_and_light_refreshes_at_once() {
        use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
        assert!(crate::safecopy::on());
        const LEN: usize = 24 * PAGE;
        let rounds: usize = std::env::var("VICTORY_TEST_ROUNDS").ok().and_then(|v| v.parse().ok()).unwrap_or(120);
        let region = title(LEN, true);
        let dword = |at: usize| unsafe { &*((region + at) as *const AtomicU32) };
        let carded = [Carded::new(region, LEN, 3), Carded::new(region + 4 * PAGE + 1000, LEN - 6 * PAGE - 4, 5)];
        let plain = {
            let (start, len) = (region + 700, LEN - 9000);
            let data = memory(len);
            (Shadow::unbacked(start as u64, data, len as u64, false), start, len, data as usize)
        };
        // What was last written so, by offset.
        let mut undeclared = std::collections::HashMap::new();
        let exact = std::env::var_os("VICTORY_SEND_CHANGED").is_some_and(|v| v != "0");
        let stop = AtomicBool::new(false);
        // Also when an assertion fails on one of the threads.
        struct Stop<'a>(&'a AtomicBool);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.store(true, Ordering::Relaxed);
            }
        }
        // Held shared by who writes title memory, alone while it is looked at.
        let still = std::sync::RwLock::new(());
        let (fly, flights) = std::sync::mpsc::channel::<(usize, Vec<(usize, usize)>, u32)>();
        std::thread::scope(|s| {
            for t in 0..2usize {
                let (stop, still) = (&stop, &still);
                s.spawn(move || {
                    let mut random = Random(0x7777_1234_0000_0001 + t as u64 * 0x1111);
                    let mut value = 0u32;
                    while !stop.load(Ordering::Relaxed) {
                        {
                            let _moving = still.read().unwrap();
                            for _ in 0..3 {
                                value += 1;
                                // Of each eight dwords, one a thread.
                                let at = random.below(LEN / 32) * 32 + 4 * (1 + t);
                                dword(at).store(value, Ordering::Relaxed);
                            }
                        }
                        std::thread::sleep(std::time::Duration::from_micros(20));
                    }
                });
            }
            // Lands flights.
            {
                let (carded, stop) = (&carded, &stop);
                s.spawn(move || {
                    let _stop = Stop(stop);
                    while let Ok((which, ranges, value)) = flights.recv() {
                        let c = &carded[which];
                        // Fetched: the card's bytes, behind every send so far.
                        let (after, now) = {
                            let card = c.card.lock().unwrap();
                            (card.0, card.2.clone())
                        };
                        // By piece: 64 KiB of title memory.
                        let mut pieces = Vec::new();
                        for &(from, to) in &ranges {
                            let mut at = from;
                            while at < to {
                                let next = ((c.start + at) / PAGE * PAGE + PAGE - c.start).min(to);
                                pieces.push((at, next, now.as_ptr() as usize + at));
                                at = next;
                            }
                        }
                        let parts: Vec<_> = pieces.chunks(3).collect();
                        crate::land::each(parts.len(), &|i| {
                            let mut notes = crate::land::Notes::default();
                            // SAFETY: the bytes of `now`; each piece once.
                            unsafe { c.shadow.land_card(parts[i], after, &mut notes) };
                            notes.flush();
                        });
                        for &(from, to) in &ranges {
                            for at in (from..to).filter(|at| (c.start - region + at) % 32 == 4 * c.class) {
                                // (The next fetch may have brought more.)
                                assert!(dword(c.start - region + at).load(Ordering::Relaxed) >= value, "not landed");
                            }
                        }
                        let done: Vec<_> = ranges.iter().map(|&(a, b)| (c.start + a, c.start + b)).collect();
                        c.shadow.copy_back_done(&done);
                        c.card.lock().unwrap().1 = after;
                        c.flying.store(false, Ordering::Release);
                    }
                });
            }
            let _stop = Stop(&stop);
            let mut random = Random(0xABCD_EF01_2345_6789);
            let check = |round: usize, random: &mut Random, quiet: bool| {
                for c in &carded {
                    if c.shadow.writes_pending() {
                        let mut runs = usize::MAX;
                        assert!(!c.shadow.merge_under_writes(c.start, c.len, &mut runs), "round {round}");
                    }
                }
                let mut ranges = Vec::new();
                for (shadow, start, len) in
                    carded.iter().map(|c| (&c.shadow, c.start, c.len)).chain([(&plain.0, plain.1, plain.2)])
                {
                    // All of it, or a part; often the same part.
                    let (from, n) = match random.below(3) {
                        _ if quiet => (0, len),
                        0 => (0, len),
                        1 => (len / 3 / 4 * 4, len / 2 / 4 * 4),
                        _ => {
                            let from = random.below(len / 4) * 4;
                            (from, (4 + random.below((len - from) / 4) * 4).min(len - from))
                        }
                    };
                    ranges.push((shadow.clone(), start + from, n));
                }
                submission(&ranges, 1 + random.below(3));
                carded.iter().for_each(Carded::send);
            };
            let mut value = 1u32;
            for round in 0..rounds {
                check(round, &mut random, false);
                if exact {
                    let c = &carded[0];
                    let mut card = c.card.lock().unwrap();
                    for _ in 0..40 {
                        value += 1;
                        let at = random.below(LEN / 32) * 32 + 4 * 6;
                        card.2[at..at + 4].copy_from_slice(&value.to_le_bytes());
                        undeclared.insert(at, value);
                    }
                }
                // The flight of this submission: its shaders' writes.
                for (which, c) in carded.iter().enumerate() {
                    if c.flying.swap(true, Ordering::Acquire) {
                        continue;
                    }
                    value += 1;
                    let mut ranges: Vec<(usize, usize)> = Vec::new();
                    let first = random.below(6) * PAGE / 2;
                    for k in 0..2 {
                        let from = first + k * 9 * PAGE + 4 * random.below(9000);
                        let to = (from + 4 * (1 + random.below(7 * PAGE / 4))).min(c.len);
                        if from < to {
                            ranges.push((from, to));
                        }
                    }
                    for &(from, to) in &ranges {
                        c.shadow.writing(c.start + from, to - from);
                    }
                    {
                        let mut card = c.card.lock().unwrap();
                        for &(from, to) in &ranges {
                            for at in (from..to).filter(|at| (c.start - region + at) % 32 == 4 * c.class) {
                                card.2[at..at + 4].copy_from_slice(&value.to_le_bytes());
                            }
                        }
                    }
                    fly.send((which, ranges, value)).unwrap();
                }
                if round % 20 != 19 {
                    continue;
                }
                // Still: no flight in the air, no title write.
                let _still = still.write().unwrap();
                while carded.iter().any(|c| c.flying.load(Ordering::Acquire)) {
                    assert!(!stop.load(Ordering::Relaxed), "the landing thread failed");
                    std::thread::yield_now();
                }
                check(round, &mut random, true);
                // SAFETY: the test's own memory, written by nobody now.
                let bytes = |at: usize, len: usize| unsafe { std::slice::from_raw_parts(at as *const u8, len) };
                let first = |a: &[u8], b: &[u8]| a.iter().zip(b).position(|(x, y)| x != y);
                for c in &carded {
                    let (held, there) = (bytes(c.data, c.len), bytes(c.start, c.len));
                    assert_eq!(first(held, there), None, "round {round}: a card copy's CPU side (class {})", c.class);
                    let card = c.card.lock().unwrap();
                    let mut side = card.2.clone();
                    if c.class == carded[0].class {
                        // (They may have been landed meanwhile, by a flight
                        // that declared their range, and may not.)
                        for (&at, &value) in &undeclared {
                            let on_card = u32::from_le_bytes(side[at..at + 4].try_into().unwrap());
                            assert_eq!(on_card, value, "round {round}: an older value at {at:#x}");
                            side[at..at + 4].copy_from_slice(&there[at..at + 4]);
                        }
                    }
                    assert_eq!(first(&side, there), None, "round {round}: a card copy's card side (class {})", c.class);
                }
                assert_eq!(first(bytes(plain.3, plain.2), bytes(plain.1, plain.2)), None, "round {round}: the other copy");
            }
            drop(fly);
        });
    }

    /// The title's bytes put in under shader writes, for a copy of 174 MB
    /// whose shader writes were declared as 40 ranges that overlap, with 12
    /// pages written since. Run with `--ignored --nocapture`, and with
    /// `VICTORY_LIGHT_REFRESH=0` for the way it was.
    #[test]
    #[ignore]
    fn bytes_under_overlapping_ranges() {
        const BIG: usize = 174 << 20;
        let big = title(BIG, true);
        // SAFETY (both): the test's own memory.
        unsafe { std::ptr::write_bytes(big as *mut u8, 1, BIG) };
        let copy = Shadow::unbacked(big as u64, memory(BIG), BIG as u64, true);
        copy.update(big, BIG);
        copy.take_dirty();
        for i in 0..40 {
            copy.writing(big + i * 5920, BIG - i * 5920);
        }
        let mut best = f64::MAX;
        for round in 0..30 {
            for i in 0..12 {
                unsafe { ((big + (i * 211 + round) % 2700 * PAGE + 64) as *mut u8).write_volatile(round as u8) };
            }
            let started = std::time::Instant::now();
            let mut runs = usize::MAX;
            assert!(!copy.merge_under_writes(big, BIG, &mut runs));
            best = best.min(started.elapsed().as_secs_f64() * 1e3);
            copy.take_dirty();
        }
        println!("VICTORY_LIGHT_REFRESH {}: best {best:.3} ms", crate::watch::light());
    }

    /// A range nothing wrote is known to be as it was, at its ends too, and
    /// is so no more once something wrote it.
    #[test]
    fn unchanged_ranges_are_known() {
        for view in [false, true] {
            let region = title(8 * PAGE, view);
            // (A page read for the first time counts as written.)
            // SAFETY: the test's own memory.
            unsafe { std::ptr::write_bytes(region as *mut u8, 1, 8 * PAGE) };
            let data = memory(8 * PAGE);
            let copy = Shadow::unbacked(region as u64, data, (8 * PAGE) as u64, false);
            // Ends in the middle of pages.
            let (at, len) = (region + 500, 5 * PAGE);
            let look = |expected: bool, what: &str| {
                let _one = one_submission();
                // The submission's one asking, which takes two ranges. (Again
                // if a submission of another test ended it.)
                let mut known = false;
                for _ in 0..100 {
                    crate::watch::ask_once(&[(at, at + len), (region + 7 * PAGE, region + 8 * PAGE)]);
                    known = copy.nothing_new(at, len);
                    if known || !expected {
                        break;
                    }
                }
                assert_eq!(known, expected, "view {view}: {what}");
                let copied = copy.update(at, len);
                crate::watch::ask_once_end();
                copied
            };
            assert_eq!(look(false, "never taken"), len);
            assert_eq!(look(true, "taken"), 0);
            assert_eq!(look(true, "taken"), 0);
            // SAFETY: the test's own memory.
            unsafe { ((region + 600) as *mut u8).write_volatile(1) };
            // (The kernel names the 4 KiB, the guards only the block.)
            assert_eq!(look(false, "written at its end"), if view { PAGE } else { 4096 } - 500);
            assert_eq!(look(true, "taken again"), 0);
            // Outside the range, on its last page.
            // SAFETY: as above.
            unsafe { ((region + 5 * PAGE + 600) as *mut u8).write_volatile(1) };
            assert_eq!(look(false, "written on its last page"), 500);
            // A longer range was never taken whole.
            assert!(!copy.nothing_new(region, 6 * PAGE));
        }
    }

    /// Of a copy in the card's memory only the dwords title memory changed go
    /// up, and none beside them, not even between two in 64 bytes; a page
    /// never taken goes up whole.
    #[test]
    fn only_what_differs_goes_up() {
        let region = title(4 * PAGE, true);
        let data = memory(4 * PAGE);
        let copy = Shadow::unbacked(region as u64, data, (4 * PAGE) as u64, true);
        copy.update(region, 4 * PAGE);
        assert_eq!(copy.take_dirty(), [(0, 4 * PAGE)], "all of it, though zeros are no change");
        // What the relay does: shader writes into title memory, and into the
        // CPU's side.
        crate::watch::landing(region + PAGE + 640, 64);
        // SAFETY: the test's own memory.
        unsafe {
            std::ptr::write_bytes((region + PAGE + 640) as *mut u8, 7, 64);
            std::ptr::write_bytes(data.add(PAGE + 640), 7, 64);
        }
        copy.update(region, 4 * PAGE);
        let again = copy.take_dirty();
        // SAFETY: as above.
        unsafe {
            ((region + 2 * PAGE + 129) as *mut u8).write_volatile(9);
            ((region + 2 * PAGE + 136) as *mut u32).write_volatile(9);
            ((region + 2 * PAGE + 140) as *mut u32).write_volatile(9);
            // The value that was there.
            ((region + 2 * PAGE + 132) as *mut u32).write_volatile(0);
        }
        copy.update(region, 4 * PAGE);
        let written = copy.take_dirty();
        if std::env::var_os("VICTORY_SEND_CHANGED").is_some_and(|v| v != "0") {
            assert_eq!(again, []);
            assert_eq!(written, [(2 * PAGE + 128, 2 * PAGE + 132), (2 * PAGE + 136, 2 * PAGE + 144)]);
        } else {
            assert_eq!(again, [(PAGE, 2 * PAGE)]);
            assert_eq!(written, [(2 * PAGE, 3 * PAGE)]);
        }
        // SAFETY: as above.
        assert_eq!(unsafe { data.add(2 * PAGE + 129).read() }, 9);
    }

    /// The refreshes of a frame as run record-1 had them: 30 submissions, the
    /// first with a copy for each of 4,400 ranges, the others with 60 and a
    /// big copy that 55 landed pieces and 9 title writes opened, while a
    /// thread lands what shaders wrote. Run with `--ignored --nocapture`,
    /// and with `VICTORY_LIGHT_REFRESH=0` for the way it was.
    #[test]
    #[ignore]
    fn frame_of_refreshes() {
        let mut random = Random(0x9876_5432_1234_5671);
        const EACH: usize = 224 << 10;
        const BIG: usize = 174 << 20;
        let watched = title(3000 * EACH, false);
        // `VICTORY_BENCH_HOLES=0`: views without holes.
        let holes = std::env::var_os("VICTORY_BENCH_HOLES").is_none_or(|v| v != "0");
        let views = if holes { with_holes(1400 * EACH / PAGE) } else { title(1400 * EACH, true) };
        let there = |at: usize| !holes || (at - views) / PAGE % 4 != 3;
        let big = title(BIG, true);
        // SAFETY: the test's own memory.
        unsafe {
            std::ptr::write_bytes(watched as *mut u8, 1, 3000 * EACH);
            for at in (views..views + 1400 * EACH).step_by(PAGE).filter(|&at| there(at)) {
                std::ptr::write_bytes(at as *mut u8, 1, PAGE);
            }
            std::ptr::write_bytes(big as *mut u8, 1, BIG);
        }
        let mut small = Vec::new();
        for i in 0..4400 {
            let (start, at) = if i < 3000 { (watched, i * EACH) } else { (views, (i - 3000) * EACH) };
            let data = memory(EACH);
            // The range views read, not all of the copy.
            small.push((Shadow::unbacked((start + at) as u64, data, EACH as u64, false), start + at + 4000, EACH - 9000));
        }
        let heap = (Shadow::unbacked(big as u64, memory(BIG), BIG as u64, true), big, BIG);
        // The same memory, as another copy: what is landed is landed through
        // it, and the refreshes are of the first.
        let lands = Shadow::unbacked(big as u64, memory(BIG), BIG as u64, true);
        let (mut best, mut asking) = ([f64::MAX; 2], [0f64; 2]);
        let (mut sum, mut landing) = (0.0, 0.0);
        const FRAMES: usize = 12;
        for frame in 0..FRAMES {
            let mut took = [0f64; 2];
            for i in 0..30 {
                // The title's writes, and the relay's beside the submission.
                for _ in 0..9 {
                    let at = views + random.below(1400 * EACH / 8) * 8;
                    if there(at) {
                        // SAFETY: the test's own memory.
                        unsafe { (at as *mut u64).write_volatile(frame as u64) };
                    }
                }
                for _ in 0..60 {
                    let at = watched + random.below(3000 * EACH / 8) * 8;
                    // SAFETY: the test's own memory.
                    unsafe { (at as *mut u64).write_volatile(frame as u64) };
                }
                let first = random.below(BIG / PAGE - 60);
                let lands = lands.clone();
                let land = std::thread::spawn(move || {
                    let now = vec![frame as u8 ^ i as u8 ^ 0x55; PAGE];
                    let started = std::time::Instant::now();
                    for pieces in (first..first + 55).collect::<Vec<_>>().chunks(4) {
                        let pieces: Vec<_> =
                            pieces.iter().map(|p| (p * PAGE + 8, (p + 1) * PAGE - 8, now.as_ptr() as usize)).collect();
                        let mut notes = crate::land::Notes::default();
                        // SAFETY: the bytes of `now`; nothing else lands here.
                        unsafe { lands.land_card(&pieces, 0, &mut notes) };
                        notes.flush();
                    }
                    started.elapsed().as_secs_f64() * 1e3
                });
                let ranges: Vec<(Arc<Shadow>, usize, usize)> = if i == 0 {
                    small.iter().cloned().chain([heap.clone()]).collect()
                } else {
                    (0..60).map(|_| small[random.below(4400)].clone()).chain([heap.clone()]).collect()
                };
                let started = std::time::Instant::now();
                submission(&ranges, 3);
                took[usize::from(i != 0)] += started.elapsed().as_secs_f64() * 1e3;
                let put = land.join().unwrap();
                if frame >= 2 {
                    landing += put;
                }
                heap.0.take_dirty();
            }
            if frame >= 2 {
                sum += took[0] + took[1];
                for k in 0..2 {
                    best[k] = best[k].min(took[k]);
                    asking[k] += took[k];
                }
            }
        }
        println!(
            "VICTORY_LIGHT_REFRESH {}: a frame's refreshes {:.2} ms in the mean; the submission of all copies {:.2} (best {:.2}), the 29 \
             others {:.2} (best {:.2}); the landing thread's puts {:.2}",
            crate::watch::light(),
            sum / (FRAMES - 2) as f64,
            asking[0] / (FRAMES - 2) as f64,
            best[0],
            asking[1] / (FRAMES - 2) as f64,
            best[1],
            landing / (FRAMES - 2) as f64,
        );
        #[cfg(feature = "diagnostics")]
        println!("per frame, as `crate::watch::asks`: {:?}", crate::watch::asks().map(|n| n / FRAMES as u64));
    }
