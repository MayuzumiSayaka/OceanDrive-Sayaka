//! Execute the translated console instructions, including page and view ends.

use super::host::{Dispatch, Host, Root, Stride, View};
use super::{HostShader, HwStage, lower, validator};
use crate::native::{ComputeIo, NativeProgram, ResourceType, RootParam, RootType, StageIo, UsedResource};

fn shader(load: &str) -> HostShader {
    let mut words: Vec<u32> = vec![
        0xBE86_0304, // s_mov_b32 s6, s4 (output table)
        0xBE87_0380, // s_mov_b32 s7, 0
        0xF408_0503, 0xFA00_0000, // s_load_dwordx4 s[20:23], s[6:7], 0
        0x8801_FF0B, 0x0010_0000, // s_or_b32 s1, s11, 0x100000
        0xBE80_030A, // s_mov_b32 s0, s10
        0xBE82_03C1, // s_mov_b32 s2, -1
        0xBE83_03FF, 0x1101_4FAC, // s_mov_b32 s3, raw buffer format
    ];
    match load {
        "scalar" => {
            words.extend([0xF428_0400, 0x1000_0000]); // s_buffer_load_dwordx4 s[16:19], s[0:3], s8
            for k in 0..4 { words.push(0x7E00_0000 | (4 + k) << 17 | 1 << 9 | (16 + k)); }
        }
        "vector" => words.extend([0xE038_0000, 0x0800_0400]), // buffer_load_dwordx4 v[4:7], off, s[0:3], s8
        "ubyte" | "sbyte" | "ushort" | "sshort" | "mixed" => {
            let opcode = match load { "ubyte" | "mixed" => 8, "sbyte" => 9, "ushort" => 10, "sshort" => 11, _ => unreachable!() };
            for k in 0..4 {
                let opcode = if load == "mixed" && k % 2 == 0 { 12 } else { opcode };
                words.extend([0xE000_0000 | opcode << 18 | 4 * k, 0x0800_0000 | (4 + k) << 8]);
            }
        }
        "global" => words.extend([
            0x7E02_0280, // v_mov_b32 v1, 0
            0xDC38_8000, 0x040A_0001, // global_load_dwordx4 v[4:7], v1, s[10:11]
        ]),
        "global_ubyte" | "global_sbyte" | "global_ushort" | "global_sshort" => {
            let opcode = match load { "global_ubyte" => 8, "global_sbyte" => 9, "global_ushort" => 10, "global_sshort" => 11, _ => unreachable!() };
            words.push(0x7E02_0208); // v_mov_b32 v1, s8
            for k in 0..4 {
                words.extend([0xDC00_8000 | opcode << 18 | 4 * k, 0x000A_0001 | (4 + k) << 24]);
            }
        }
        _ => unreachable!(),
    }
    for k in 0..4 {
        words.extend([0xE070_0000 | (4 * k), 0x8005_0000 | (4 + k) << 8]);
    }
    words.push(0xBF81_0000);
    let param = |root, user_data, sgprs, slot| RootParam {
        root, table_offset_dwords: 0, sgprs, base_register: 0, user_data, slot,
    };
    let native = NativeProgram {
        stage: HwStage::Cs, wave64: false, vgprs: 8,
        layout: vec![param(RootType::Table, 4, 1, 1), param(RootType::Constants, 8, 1, 0),
            param(RootType::Descriptor, 10, 2, 2)],
        used: vec![
            UsedResource { kind: ResourceType::Uav, root: RootType::Table, table_offset_dwords: 0,
                lower_bound: 0, stride: 1, dwords: 4, user_data: 4, slot: 1 },
            UsedResource { kind: ResourceType::Srv, root: RootType::Descriptor, table_offset_dwords: 0,
                lower_bound: 0, stride: 1, dwords: 4, user_data: 10, slot: 2 },
        ],
        io: StageIo::Cs(ComputeIo { rsrc2: 12 << 1, threads: [1, 1, 1] }),
        code: words.iter().flat_map(|w| w.to_le_bytes()).collect(),
    };
    let p = crate::ir::build(&native.code, native.wave64, native.vgprs).unwrap();
    let st = crate::structure::structure(&p).unwrap();
    let res = crate::resource::track(&p, &native.layout, native.stage, Some(&st)).unwrap();
    let io = crate::io::raise(&p, &native).unwrap();
    let l = lower::lower(&lower::Parts { native: &native, p: &p, st: &st, io: &io, res: &res,
        rules: &super::by_hash::DEFAULT_RULES,
        inputs: Vec::new(), outputs: Vec::new(), prims: Vec::new(), mesh_stride: 0 }).unwrap();
    let mut dxil = l.dxil;
    let mut v = validator::Validator::load(validator::Validator::default_path().as_deref()).unwrap();
    v.validate(&mut dxil).unwrap();
    let cs = HostShader { stage: HwStage::Cs, dxil, user_data: l.user_data, samplers: l.samplers,
        static_samplers: Vec::new(), root_cbvs: l.root_cbvs, root_srvs: l.root_srvs,
        root_uavs: l.root_uavs, root_indexed_views: Vec::new() };
    assert!(cs.user_data.iter().any(|u| u.root == RootType::Other(super::USER_ROOT_PAGE_BIAS)));
    cs
}

#[test]
fn translated_narrow_root_reads_share_pages_and_keep_signed_and_boundary_semantics() {
    if !super::shared_root_pages() {
        eprintln!("run separately with VICTORY_SHARED_ROOT_PAGES=1");
        return;
    }
    let _one = super::valu_tests::ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let bytes: Vec<u8> = (0..131072).map(|k| (k * 73 + k / 65536 * 19 + 131) as u8).collect();
    let words = |data: &[u8]| data.chunks_exact(4).map(|p| u32::from_le_bytes(p.try_into().unwrap())).collect::<Vec<_>>();
    let first = words(&bytes[..65536]);
    let second = words(&bytes[65536..]);
    for load in ["ubyte", "sbyte", "ushort", "sshort", "mixed", "global_ubyte", "global_sbyte", "global_ushort", "global_sshort"] {
        let cs = shader(load);
        for (label, warp) in [("hardware", false), ("warp", true)] {
            let host = Host::new(warp).unwrap();
            let (root, pso) = host.compute_pipeline(&cs).unwrap();
            for (bias, len, page, linear) in [
                (65520u32, 65552u32, 1u32, false),
                (65535, 65552, 1, false), // unaligned root starts at a page's last byte
                (65520, 65552, 3, false), // missing second page
                (65520, 65535, 1, false), // partial final dword
                (65520, 65537, 1, false), // one byte in the second page
                (512, 529, 1, true),
                (513, 530, 1, true),
                (0, 0, 3, false),
            ] {
                let directory = [bias, len, 3, if linear { 0x8000_0001 } else { 2 }, 0, 0, page, 0];
                for offset in [0u32, 1, 2, 3, 12, 13, 14, 15, 16, 17, 31, 0xffff_fffc, 0xffff_ffff] {
                    if load == "mixed" && (offset % 4 != 0 || bias % 4 != 0) { continue; }
                    let mut ud = vec![0; cs.user_data_dwords() as usize];
                    for u in &cs.user_data {
                        ud[u.index as usize] = match u.root {
                            RootType::Table => 2 * 32,
                            RootType::Constants => offset,
                            RootType::Other(super::USER_ROOT_PAGE_BIAS) => bias,
                            _ => panic!("unexpected user data: {u:?}"),
                        };
                    }
                    let out = host.dispatch(&root, &pso, &Dispatch {
                        roots: vec![(0, Root::Constants(ud)), (1, Root::View { srv: true, data: directory.to_vec() })],
                        views: &[View::Buffer { data: &first, stride: Stride::Raw },
                            View::Buffer { data: &second, stride: Stride::Raw }, View::RawUav(4),
                            View::Buffer { data: &[0], stride: Stride::Raw }],
                        samplers: &[], groups: [1, 1, 1],
                    }).unwrap();
                    let expected = (0..4).map(|k| {
                        let off = offset.wrapping_add(k * 4);
                        let Some(at) = off.checked_add(bias) else { return 0 };
                        let width = if load == "mixed" && k % 2 == 0 { 4 } else if load.contains("short") { 2 } else { 1 };
                        if u64::from(at) + width as u64 > u64::from(len) { return 0; }
                        let mut value = 0;
                        for byte in 0..width {
                            let source = at as usize + byte;
                            let present = linear || source / 65536 == 0 || page == 1;
                            if present { value |= u32::from(bytes[source]) << (byte * 8); }
                        }
                        let kind = load.strip_prefix("global_").unwrap_or(load);
                        if kind.starts_with('s') { ((value << (32 - width * 8)) as i32 >> (32 - width * 8)) as u32 } else { value }
                    }).collect::<Vec<_>>();
                    assert_eq!(out[0], expected, "{load}/{label}, bias={bias}, len={len}, offset={offset:#x}, page={page}, linear={linear}");
                }
            }
        }
    }
}

#[test]
fn translated_root_reads_cross_pages_and_respect_view_bounds() {
    if !super::shared_root_pages() {
        eprintln!("run separately with VICTORY_SHARED_ROOT_PAGES=1");
        return;
    }
    let _one = super::valu_tests::ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let first: Vec<u32> = (0..16384).map(|k| 0x1000_0000 + k).collect();
    let second: Vec<u32> = (0..16384).map(|k| 0x2000_0000 + k).collect();
    for load in ["scalar", "vector", "global"] {
        let cs = shader(load);
        for (label, warp) in [("hardware", false), ("warp", true)] {
            let host = Host::new(warp).unwrap();
            let (root, pso) = host.compute_pipeline(&cs).unwrap();
            for (bias, directory) in [
                (65528, vec![65528, 65544, 3, 2, 0, 0, 1, 0]),
                (65528, vec![65528, 65544, 3, 2, 0, 0, 3, 0]),
                (512, vec![512, 528, 3, 0x8000_0001, 0, 0]),
            ] {
                for offset in [0u32, 4, 8, 12, 16, 0xffff_fffc] {
                    if load == "global" && offset != 0 { continue; }
                    let mut ud = vec![0; cs.user_data_dwords() as usize];
                    for u in &cs.user_data {
                        ud[u.index as usize] = match u.root {
                            RootType::Table => 2 * 32,
                            RootType::Constants => offset,
                            RootType::Other(super::USER_ROOT_PAGE_BIAS) => bias,
                            _ => panic!("unexpected user data: {u:?}"),
                        };
                    }
                    let out = host.dispatch(&root, &pso, &Dispatch {
                        roots: vec![(0, Root::Constants(ud)), (1, Root::View { srv: true, data: directory.clone() })],
                        views: &[View::Buffer { data: &first, stride: Stride::Raw },
                            View::Buffer { data: &second, stride: Stride::Raw }, View::RawUav(4),
                            View::Buffer { data: &[0], stride: Stride::Raw }],
                        samplers: &[], groups: [1, 1, 1],
                    }).unwrap();
                    let expected: Vec<_> = (0..4).map(|k| {
                        let off = offset.wrapping_add(k * 4);
                        let Some(total) = off.checked_add(bias) else { return 0 };
                        if u64::from(total) + 4 > u64::from(directory[1]) { return 0; }
                        if directory[3] >> 31 != 0 { return first[total as usize / 4]; }
                        let page = (total >> 16) as usize;
                        match directory[4 + page * 2] {
                            0 => first[(total & 65535) as usize / 4],
                            1 => second[(total & 65535) as usize / 4],
                            _ => 0,
                        }
                    }).collect();
                    assert_eq!(out[0], expected, "{load}/{label}, bias {bias}, offset {offset:#x}, directory {directory:?}");
                }
            }
            eprintln!("{load}/{label}: translated page reads passed");
        }
    }
}
