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
        "global" => words.extend([
            0x7E02_0280, // v_mov_b32 v1, 0
            0xDC38_8000, 0x040A_0001, // global_load_dwordx4 v[4:7], v1, s[10:11]
        ]),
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
