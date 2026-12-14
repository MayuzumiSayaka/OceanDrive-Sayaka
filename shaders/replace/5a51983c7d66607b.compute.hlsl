// 5a51983c7d66607b, compute shader ([WaveSize(32)], [numthreads(32, 1, 1)]).
// Clean native SM 6.6 HLSL replacement:
// - Uses native [WaveSize(32)] and SV_GroupThreadID.x as wave lane index without Wave64 emulation.
// - Resolves all t252/t253 table/raw/CBV descriptors once outside loops.
// - Eliminates synthetic 4096-iteration loop guards, IEEE rcp classification selects, and Barrett 64-bit div-mod.
// - Coalesces raw buffer loads and factors shared SH, Brick clipmap trace, volumetric segment,
//   primary lighting, reflection probe, and diffuse/primary local-light passes into clean helpers.

static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;
static const uint MAX_ELEMENT      = 134217727u;

cbuffer UserData : register(b0, space0) {
    uint4 ud[2];
};

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);
SamplerState s2 : register(s2, space0);
SamplerState s3 : register(s3, space0);
SamplerComparisonState s4 : register(s4, space0);
SamplerState s5 : register(s5, space0);
SamplerState s6 : register(s6, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

struct RawView {
    ByteAddressBuffer buf;
    uint base;
};

uint table_word(uint tbl_base, uint off) {
    return table_lists.Load(((tbl_base + off) >> 5u) << 2u);
}

RawView resolve_cbv(uint tbl_base, uint off) {
    uint w = table_word(tbl_base, off);
    bool in_heap = (w >> 31u) != 0u;
    RawView v;
    v.buf  = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(w, NULL_SLOT)];
    v.base = in_heap ? (w << 4u) : 0u;
    return v;
}

RawView resolve_raw(uint tbl_base, uint off) {
    uint w = table_word(tbl_base, off);
    bool in_heap = (w >> 31u) != 0u;
    RawView v;
    v.buf  = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(w, NULL_SLOT)];
    v.base = in_heap ? (w << 4u) : view_shifts.Load(min(w, SHIFT_MASK) << 2u);
    return v;
}

uint raw_addr(RawView v, uint off) {
    uint at = v.base + off;
    return min(at < v.base ? off : at, MAX_BYTE);
}

uint   raw_load(RawView v, uint off)  { return v.buf.Load(raw_addr(v, off)); }
uint2  raw_load2(RawView v, uint off) { return v.buf.Load2(raw_addr(v, off)); }
uint3  raw_load3(RawView v, uint off) { return v.buf.Load3(raw_addr(v, off)); }
uint4  raw_load4(RawView v, uint off) { return v.buf.Load4(raw_addr(v, off)); }
float  raw_load_f(RawView v, uint off)  { return asfloat(raw_load(v, off)); }
float2 raw_load2_f(RawView v, uint off) { return asfloat(raw_load2(v, off)); }
float3 raw_load3_f(RawView v, uint off) { return asfloat(raw_load3(v, off)); }
float4 raw_load4_f(RawView v, uint off) { return asfloat(raw_load4(v, off)); }

Buffer<float4>         load_srv_buf(uint tbl_base, uint off)     { return ResourceDescriptorHeap[min(table_word(tbl_base, off), VIEW_TITLE_LIMIT)]; }
Buffer<uint4>          load_srv_ubuf(uint tbl_base, uint off)    { return ResourceDescriptorHeap[min(table_word(tbl_base, off), VIEW_TITLE_LIMIT)]; }
Texture1D<float4>      load_srv_t1d(uint tbl_base, uint off)     { return ResourceDescriptorHeap[min(table_word(tbl_base, off), VIEW_TITLE_LIMIT)]; }
Texture2D<float4>      load_srv_t2d(uint tbl_base, uint off)     { return ResourceDescriptorHeap[min(table_word(tbl_base, off), VIEW_TITLE_LIMIT)]; }
Texture2DArray<float4> load_srv_t2d_arr(uint tbl_base, uint off) { return ResourceDescriptorHeap[min(table_word(tbl_base, off), VIEW_TITLE_LIMIT)]; }
Texture3D<float4>      load_srv_t3d(uint tbl_base, uint off)     { return ResourceDescriptorHeap[min(table_word(tbl_base, off), VIEW_TITLE_LIMIT)]; }
TextureCube<float4>    load_srv_tcube(uint tbl_base, uint off)   { return ResourceDescriptorHeap[min(table_word(tbl_base, off), VIEW_TITLE_LIMIT)]; }
RWBuffer<float4>       load_uav_buf(uint tbl_base, uint off)     { return ResourceDescriptorHeap[min(table_word(tbl_base, off), VIEW_TITLE_LIMIT)]; }
RWBuffer<uint4>        load_uav_ubuf(uint tbl_base, uint off)    { return ResourceDescriptorHeap[min(table_word(tbl_base, off), VIEW_TITLE_LIMIT)]; }
RWByteAddressBuffer    load_uav_bab(uint slot)                   { return ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)]; }

float rcp_safe(float x) {
    float r = rcp(x);
    return isinf(r) ? abs(r) : r;
}

// Reproduces the exact L353..L409 hash advance (xorshift + LCG 24-bit) used in PRNG jitter.
uint prng_step(uint state) {
    uint s = (state >> 16u) ^ state;
    s = s * 0x915f77f5u; // -1856014347
    return s;
}

// Shirley-Chiu concentric octahedral direction decode (Phase 0 L535..L665).
// Input u = (u_447, u_445); matches (%556, %564, %575) world (x, y, z) ordering.
float3 oct_concentric_decode(float u_y447, float u_x445) {
    float ax = abs(u_y447);
    float ay = abs(u_x445);
    float diff = (1.0f - ax) - ay;
    float r = 1.0f - abs(diff);
    float phi = (r != 0.0f) ? (0.78539819f * ((ay - ax) / r + 1.0f)) : 0.0f;
    float phi_turn = phi * 0.15915494f;
    float phi_frac = abs(phi_turn - round(phi_turn));
    float sin_phi = (phi_frac == 0.5f) ? 0.0f : sin(phi);
    float cos_phi = (phi_frac == 0.25f) ? 0.0f : cos(phi);
    float scale = sqrt(2.0f - r * r) * r;
    float dx = (u_x445 < 0.0f) ? -abs(cos_phi) : abs(cos_phi);
    float dy = (u_y447 < 0.0f) ? -abs(sin_phi) : abs(sin_phi);
    float dz = (diff < 0.0f) ? -abs(1.0f - r * r) : abs(1.0f - r * r);
    return float3(dx * scale, dy * scale, dz);
}

// Polynomial octahedral direction-to-UV ([-1, 1]^2) shared across Brick1..5.
float2 encode_oct_poly(float3 dir) {
    float2 a = abs(dir.xy);
    float hi = max(a.x, a.y);
    float lo = min(a.x, a.y);
    float t = lo / (hi + 5.4210109e-20f);
    float p = mad(t, -0.0251391f, 0.04190388f);
    p = mad(p, t, 0.08817707f);
    p = mad(p, t, -0.2473337f);
    p = mad(p, t, 0.006157202f);
    p = mad(p, t, 0.6362265f);
    float ang = (a.x < a.y) ? mad(-p, t, 0.9999959f) : mad(p, t, 4.067585e-6f);
    float s = sqrt(max(0.0f, 1.0f - abs(dir.z)));
    float v0 = mad(-ang, s, s);
    float2 oct = (dir.z > 0.0f)
        ? float2(mad(-ang, s, 1.0f), 1.0f - v0)
        : float2(v0, ang * s);
    oct.x = (dir.x < 0.0f) ? -abs(oct.x) : abs(oct.x);
    oct.y = (dir.y < 0.0f) ? -abs(oct.y) : abs(oct.y);
    return oct;
}

// Evaluates 56-byte packed 9-band SH in RAW_t0_1024 for direction n = (nx, ny, nz).
// Packing at entry_idx * 56:
//   d0 (16B): [R0, G0, B0, Rx]
//   d1 (16B): [Ry, Gy, By, Gx] | [Rz, Gz, Bz, Bx]  (Wait: exact halfwords below!)
// Let us keep the exact verified halfword mapping from Brick2 L3426..L3513:
float3 eval_sh_56(RawView sh_buf, uint brick_idx, float3 n) {
    uint base = brick_idx * 56u;
    uint4 d0 = raw_load4(sh_buf, base);
    uint4 d1 = raw_load4(sh_buf, base + 16u);
    uint4 d2 = raw_load4(sh_buf, base + 32u);
    uint2 d3 = raw_load2(sh_buf, base + 48u);

    float c_dc  = 0.8862275f;
    float3 c1   = 1.0233277f * n; // c1.x=nx, c1.y=ny, c1.z=nz
    float c2_xz = (0.85808522f * n.x) * n.z;
    float c2_yz = (0.85808522f * n.y) * n.z;
    float c2_xy = (0.85808522f * n.x) * n.y;
    float c2_d  = 0.42904261f * (n.x * n.x - n.y * n.y);
    float c2_zz = mad(n.z * n.z, 0.7431249f, -0.2477083f);

    float3 rgb;
    rgb.r = f16tof32(d0.x) * c_dc;
    rgb.g = f16tof32(d0.x >> 16u) * c_dc;
    rgb.b = f16tof32(d0.y) * c_dc;

    rgb.r = mad(f16tof32(d0.y >> 16u), c1.x, rgb.r);
    rgb.r = mad(f16tof32(d0.z),        c1.y, rgb.r);
    rgb.g = mad(f16tof32(d0.z >> 16u), c1.y, rgb.g);
    rgb.b = mad(f16tof32(d0.w),        c1.y, rgb.b);
    rgb.g = mad(f16tof32(d0.w >> 16u), c1.x, rgb.g);
    rgb.r = mad(f16tof32(d1.x),        c1.z, rgb.r);
    rgb.g = mad(f16tof32(d1.x >> 16u), c1.z, rgb.g);
    rgb.b = mad(f16tof32(d1.y),        c1.z, rgb.b);
    rgb.b = mad(f16tof32(d1.y >> 16u), c1.x, rgb.b);

    rgb.r = mad(f16tof32(d1.z),        c2_xz, rgb.r);
    rgb.g = mad(f16tof32(d1.z >> 16u), c2_xz, rgb.g);
    rgb.b = mad(f16tof32(d1.w),        c2_xz, rgb.b);
    rgb.r = mad(f16tof32(d1.w >> 16u), c2_d,  rgb.r);

    rgb.r = mad(f16tof32(d2.x),        c2_yz, rgb.r);
    rgb.g = mad(f16tof32(d2.x >> 16u), c2_yz, rgb.g);
    rgb.b = mad(f16tof32(d2.y),        c2_yz, rgb.b);
    rgb.g = mad(f16tof32(d2.y >> 16u), c2_d,  rgb.g);
    rgb.r = mad(f16tof32(d2.z),        c2_xy, rgb.r);
    rgb.g = mad(f16tof32(d2.z >> 16u), c2_xy, rgb.g);
    rgb.b = mad(f16tof32(d2.w),        c2_xy, rgb.b);
    rgb.b = mad(f16tof32(d2.w >> 16u), c2_d,  rgb.b);

    rgb.r = mad(f16tof32(d3.x),        c2_zz, rgb.r);
    rgb.g = mad(f16tof32(d3.x >> 16u), c2_zz, rgb.g);
    rgb.b = mad(f16tof32(d3.y),        c2_zz, rgb.b);

    return max(0.0f, rgb);
}

// Evaluates 7-slice SH sky probe at world XY offset (TEX_ARR_t0_1664 + s2).
float3 eval_sh_sky_probe(
    Texture2DArray<float4> tex_sh, RawView r640, RawView r544,
    float2 pos_xy, float3 sh_dir
) {
    float3 st = raw_load3_f(r640, 1996u); // (.x, .y, .z=inv_scale)
    float scale = raw_load_f(r544, 8u);
    float2 uv = mad(st.z, pos_xy, st.xy);
    float4 sh0 = tex_sh.SampleLevel(s2, float3(uv, 0.0f), 0.0f);
    float4 sh1 = tex_sh.SampleLevel(s2, float3(uv, 1.0f), 0.0f);
    float4 sh2 = tex_sh.SampleLevel(s2, float3(uv, 2.0f), 0.0f);
    float4 sh3 = tex_sh.SampleLevel(s2, float3(uv, 3.0f), 0.0f);
    float4 sh4 = tex_sh.SampleLevel(s2, float3(uv, 4.0f), 0.0f);
    float4 sh5 = tex_sh.SampleLevel(s2, float3(uv, 5.0f), 0.0f);
    float4 sh6 = tex_sh.SampleLevel(s2, float3(uv, 6.0f), 0.0f);

    float3 c1 = 1.0233277f * sh_dir;
    float  c2_d  = 0.42904261f * (sh_dir.x * sh_dir.x - sh_dir.y * sh_dir.y);
    float  c2_xz = (0.85808522f * sh_dir.x) * sh_dir.z;
    float  c2_yz = (0.85808522f * sh_dir.y) * sh_dir.z;
    float  c2_xy = (0.85808522f * sh_dir.x) * sh_dir.y;
    float  c2_zz = mad(sh_dir.z * sh_dir.z, 0.7431249f, -0.2477083f);

    float3 col;
    col.r = mad(sh0.x, 0.8862275f, sh0.w * c1.x) + sh1.x * c1.y + sh2.x * c1.z + sh3.x * c2_xz + sh3.w * c2_d + sh4.x * c2_yz + sh5.x * c2_xy + sh6.x * c2_zz;
    col.g = mad(sh0.y, 0.8862275f, sh1.w * c1.x) + sh1.y * c1.y + sh2.y * c1.z + sh3.y * c2_xz + sh4.w * c2_d + sh4.y * c2_yz + sh5.y * c2_xy + sh6.y * c2_zz;
    col.b = mad(sh0.z, 0.8862275f, sh2.w * c1.x) + sh1.z * c1.y + sh2.z * c1.z + sh3.z * c2_xz + sh5.w * c2_d + sh4.z * c2_yz + sh5.z * c2_xy + sh6.z * c2_zz;
    return max(0.0f, col * scale);
}

// Evaluates underwater surface height clipping & absorption transmittance (Phase 0 L958..L1020 and Brick2 L2762..L2827).
float eval_water_absorption(
    RawView c3008, uint water_tex_slot, float2 world_xy, float world_z_rel
) {
    Texture2D<float4> hmap = ResourceDescriptorHeap[water_tex_slot];
    float4 t0 = raw_load4_f(c3008, 528u);
    float4 t1 = raw_load4_f(c3008, 544u);
    float2 uv = float2(mad(t0.x, world_xy.x, t1.x), mad(-world_xy.y, t0.y, 1.0f - t1.y));
    float sample_h = hmap.SampleLevel(s0, uv, 0.0f).x;
    float ext = raw_load_f(c3008, 2864u);
    float s = rcp_safe(ext) * 2.0f;
    return saturate(s * (world_z_rel - sample_h + ext));
}

// Samples bilinear depth visibility from brick probe atlas (t0+1984 or t0+2080) using TextureGather.
float sample_brick_depth_vis(
    Texture2D<float4> tex_depth, float2 tex_coord, float2 tex_scale, float dist_thresh, float2 oct_uv, out float4 gather_d
) {
    float2 px = mad(4.0f, oct_uv, tex_coord);
    gather_d = tex_depth.Gather(s1, px * tex_scale);
    float2 f = frac(mad(oct_uv, 4.0f, 3.5f));
    float4 vis4 = float4(
        (abs(gather_d.x) >= dist_thresh) ? 1.0f : 0.0f,
        (abs(gather_d.y) >= dist_thresh) ? 1.0f : 0.0f,
        (abs(gather_d.z) >= dist_thresh) ? 1.0f : 0.0f,
        (abs(gather_d.w) >= dist_thresh) ? 1.0f : 0.0f
    );
    float top = lerp(vis4.x, vis4.y, f.x);
    float bot = lerp(vis4.w, vis4.z, f.x);
    return max(0.0f, lerp(bot, top, f.y));
}

// Reproduces the exact 6-test 2x2x2 subcell corner selection (L1712..L1826, L3026..L3125, L5358..L5462).
uint3 choose_brick_subcell(float3 f, float3 rnd, float3 dir) {
    uint bx = (rnd.x < f.x) ? 1u : 0u;
    uint by = (rnd.y < f.y) ? 1u : 0u;
    uint bz = (rnd.z < f.z) ? 1u : 0u;
    float3 neg_dir = -dir;
    uint3 c = uint3(bx, by, bz);
    if (dot(float3(c) - f, neg_dir) > 0.0f) c = uint3(1u ^ bx, by, bz);
    if (dot(float3(c) - f, neg_dir) > 0.0f) c = uint3(bx, 1u ^ by, bz);
    if (dot(float3(c) - f, neg_dir) > 0.0f) c = uint3(bx, by, 1u ^ bz);
    if (dot(float3(c) - f, neg_dir) > 0.0f) c = uint3(1u ^ bx, 1u ^ by, bz);
    if (dot(float3(c) - f, neg_dir) > 0.0f) c = uint3(1u ^ bx, by, 1u ^ bz);
    if (dot(float3(c) - f, neg_dir) > 0.0f) c = uint3(bx, 1u ^ by, 1u ^ bz);
    return c;
}

// Cascade A (Brick 1/2/4): inv_off at 1668, inv_xy at 1600 (.w of 1588), fwd_center at 1508, fwd_sxy at 1440 (.w of 1428).
// Cascade B (Brick 3/5):   inv_off at 1588, inv_z at 1680 (.w of 1668), fwd_center at 1428, fwd_sz at 1520 (.w of 1508).
float3 pos_to_clipmap_ndc(RawView r640, uint mip, float3 pos, bool cascade_b) {
    float4 inv0 = raw_load4_f(r640, 1588u + (mip << 4u));
    float4 inv1 = raw_load4_f(r640, 1668u + (mip << 4u));
    float3 off_s = cascade_b ? inv0.xyz : inv1.xyz;
    float  inv_xy = inv0.w;
    float  inv_z  = inv1.w;
    return float3(mad(pos.xy, inv_xy, off_s.xy), mad(pos.z, inv_z, off_s.z));
}

float3 clipmap_cell_to_pos(RawView r640, uint mip, float3 cell_u, bool cascade_b) {
    float4 fwd0 = raw_load4_f(r640, 1428u + (mip << 4u));
    float4 fwd1 = raw_load4_f(r640, 1508u + (mip << 4u));
    float3 ctr  = cascade_b ? fwd0.xyz : fwd1.xyz;
    return float3(mad(fwd0.w, cell_u.xy, ctr.xy), mad(fwd1.w, cell_u.z, ctr.z));
}

float max3_f(float3 v) { return max(max(v.x, v.y), v.z); }

float sample_brick_depth_lerped(
    Texture2D<float4> tex_depth, float2 tex_coord, float2 tex_scale,
    float max_d, float dist_thresh, float2 oct_uv
) {
    float2 px = mad(4.0f, oct_uv, tex_coord);
    float4 g = min(abs(tex_depth.Gather(s1, px * tex_scale)), max_d);
    float2 f = frac(mad(oct_uv, 4.0f, 3.5f));
    float bot = lerp(g.w, g.z, f.x);
    float top = lerp(g.x, g.y, f.x);
    return (lerp(bot, top, f.y) >= dist_thresh) ? 1.0f : 0.0f;
}

float refine_brick_weight(float w, uint corner_cell, uint hit_cell, bool valid_hit_mat, bool mask_8191, bool mask_8190, float raw_w) {
    if (corner_cell != 0u && corner_cell != 8189u) {
        w = valid_hit_mat ? w : 0.0f;
    } else {
        w = valid_hit_mat ? 0.0f : w;
    }
    if (!mask_8191) {
        w = (corner_cell == hit_cell) ? w : 0.0f;
        if (mask_8190) w = raw_w;
    }
    if (w < 0.2f) w = 25.0f * (w * w * w);
    return w;
}

float3 encode_oct_cell_dir(float3 v) {
    // Sign/orientation used by all 5 probe gather lookups: (-vx, -vy, +vz) normalized.
    return normalize(float3(-v.x, -v.y, v.z));
}

bool find_clipmap_mip(
    RawView r640, float3 world_pos, uint start_mip, uint num_mips, bool cascade_b,
    out uint out_mip, out float3 out_ndc
) {
    uint mip = start_mip;
    float3 ndc = float3(0.0f, 0.0f, 0.0f);
    for (uint i = start_mip; i < num_mips; ++i) {
        ndc = pos_to_clipmap_ndc(r640, i, world_pos, cascade_b);
        mip = i;
        if (all(abs(ndc) < 1.0f)) {
            out_mip = mip;
            out_ndc = ndc;
            return true;
        }
    }
    out_mip = mip;
    out_ndc = ndc;
    return false;
}

void brick_resolve_hit(
    RawView r640, RawView r544, RawView c1_576,
    Texture2D<float4> tex_emissive, Texture2D<float4> tex_depth, Buffer<float4> buf_cell,
    float3 hit_world, float3 ray_dir, uint3 dim_xy_z, uint start_mip, uint prng_seed,
    uint hit_cell, bool mask_8191, bool mask_8190, bool flag_1302, bool valid_hit_mat,
    out float3 out_rad, out float3 out_pos, out float3 out_dir, out uint out_cell,
    out uint out_mip_plus1, out float3 out_f, out float3 out_rnd
) {
    float3 dim_f = float3(dim_xy_z.x, dim_xy_z.x, dim_xy_z.y);
    float2 inv_dim = float2(rcp(float(dim_xy_z.x)), rcp(float(dim_xy_z.y)));
    float off_s = raw_load_f(r640, 1000u);
    float3 off_pos = mad(off_s, ray_dir, hit_world);
    uint num_mips = raw_load(r640, 1840u);

    uint s0 = prng_step(prng_seed);
    float3 rnd;
    uint sx = (s0 & 0xffffffu) * 0x915f77f5u; // fallback hash below
    uint r_a = (asuint(ray_dir.x) & 0xffffffu) * 12616645u + 1013904223u;
    uint r_b = (asuint(ray_dir.y) & 0xffffffu) * 12616645u + 1013904223u;
    uint r_c = (asuint(ray_dir.z) & 0xffffffu) * 12616645u + 1013904223u;
    uint p0 = ((r_b & 0xffffffu) * (r_c & 0xffffffu)) + r_a;
    uint p1 = ((p0 & 0xffffffu) * (r_c & 0xffffffu)) + r_b;
    uint p2 = ((p0 & 0xffffffu) * (p1 & 0xffffffu)) + r_c;
    p0 ^= (p0 >> 12u); p1 ^= (p1 >> 12u); p2 ^= (p2 >> 12u);
    uint q0 = ((p1 & 0xffffffu) * (p2 & 0xffffffu)) + p0;
    uint q1 = ((q0 & 0xffffffu) * (p2 & 0xffffffu)) + p1;
    uint q2 = ((q0 & 0xffffffu) * (q1 & 0xffffffu)) + p2;
    rnd = float3(q0 & 0xffffffu, q1 & 0xffffffu, q2 & 0xffffffu) * 5.9604645e-08f;
    out_rnd = rnd;

    float roughness = raw_load4_f(c1_576, 32u).y;
    uint mip = start_mip;
    float3 ndc = float3(0.0f, 0.0f, 0.0f);
    find_clipmap_mip(r640, off_pos, start_mip, num_mips, false, mip, ndc);

    float3 grid = mad(dim_f, mad(ndc, 0.5f, 0.5f), -0.5f);
    float3 grid_p = max(0.0f, grid);
    float3 f = min(frac(grid_p), 0.99999994f);
    out_f = f;
    out_mip_plus1 = mip + 1u;

    uint3 base_c = uint3(int3(floor(grid_p)));
    uint3 c0 = choose_brick_subcell(f, rnd, ray_dir);
    out_cell = hit_cell;
    out_pos  = hit_world;
    out_dir  = ray_dir;
    out_rad  = float3(0.0f, 0.0f, 0.0f);

    if (mip == num_mips - 1u && max3_f(abs(ndc)) >= 1.0f) return;

    float2 tex_scale = raw_load2_f(r640, 1748u);
    float  r544_s    = raw_load_f(r544, 8u);
    float2 dir_oct_base = mad(encode_oct_poly(ray_dir), 4.0f, 4.0f);

    float3 acc_rad = float3(0.0f, 0.0f, 0.0f);
    float  acc_w   = 0.0f;
    float3 hit_p_best = float3(0.0f, 0.0f, 0.0f);
    float3 hit_d_best = float3(0.0f, 0.0f, 0.0f);
    uint   cell_best  = 0u;
    uint   w_flag_best = 0u;

    for (uint corner = 0u; corner < 8u; ++corner) {
        uint3 cc = (corner == 0u) ? c0 : uint3((corner >> 2u) & 1u, (corner >> 1u) & 1u, corner & 1u);
        if (corner != 0u && all(cc == c0)) continue;

        int3 ic = clamp(int3(base_c) + int3(cc), int3(0, 0, 0), int3(dim_xy_z.x - 1u, dim_xy_z.x - 1u, dim_xy_z.y - 1u));
        uint idx = ((mip * dim_xy_z.x + uint(ic.x)) * dim_xy_z.x + uint(ic.y)) * dim_xy_z.y + uint(ic.z);
        uint word = asuint(buf_cell[idx].x);
        if (word == 0xffffffffu || ((word >> 29u) & 1u) != 0u) {
            if (corner == 0u && acc_w > 0.01f) break;
            continue;
        }

        float3 cu = mad(float3(ic) + 0.5f, float3(inv_dim.x, inv_dim.x, inv_dim.y), 0.0f);
        cu = mad(cu, 2.0f, -1.0f);
        float3 probe_p = clipmap_cell_to_pos(r640, mip, cu, false);
        float3 d_off = probe_p - off_pos;
        float3 d_hit = probe_p - hit_world;
        float  dist  = length(d_off);
        float3 d_dir = encode_oct_cell_dir(d_off);
        float2 oct   = encode_oct_poly(d_dir);

        uint tx = word & 127u;
        uint ty = (word >> 7u) & 1023u;
        uint c_mat = (word >> 17u) & 4095u;
        bool use_cell_mat = ((word >> 29u) & 4u) == 0u;
        uint eff_mat = use_cell_mat ? c_mat : 8189u;

        float2 tile_xy = float2(float(tx * 10u + 1u), float(ty * 10u + 1u));
        float2 em_uv = (tile_xy + dir_oct_base) * tex_scale;
        float3 em = tex_emissive.SampleLevel(s1, em_uv, 0.0f).xyz;
        float4 g_unused;
        float vis = sample_brick_depth_vis(tex_depth, tile_xy + 4.0f, tex_scale, dist, oct, g_unused);

        float cos_w = max(0.0f, dot(normalize(d_hit), ray_dir));
        float w_raw = vis * cos_w;
        float w = w_raw;
        if (!mask_8191) {
            // Brick 1: water absorption select (0.0 if cell valid, 1.0 if 0/8189)
            uint cw = eff_mat;
            if (cw != 0u && cw != 8189u) w = 0.0f;
            else w = w_raw;
            if (cw == hit_cell && eff_mat != 8189u) w = w_raw;
            if (mask_8190) w = w_raw;
            if (w < 0.2f && (cw == 0u || cw == 8189u || mask_8190)) w = 25.0f * (w * w * w);
        } else {
            if (w < 0.2f) w = 25.0f * (w * w * w);
        }

        acc_rad = em * r544_s;
        acc_w   = w;
        hit_p_best = probe_p;
        hit_d_best = d_hit;
        cell_best  = eff_mat;
        w_flag_best = (eff_mat != 0u) ? 1u : 0u;
        if (acc_w >= 0.01f) break;
    }

    if (acc_w > 0.01f) {
        out_rad = acc_rad;
        out_pos = hit_p_best;
        out_dir = hit_d_best;
        out_cell = cell_best;
        out_mip_plus1 = w_flag_best;
    } else {
        out_mip_plus1 = 0u;
    }
}

// Shared SH+Gather probe tracer for Brick 2 (plus optional sky probe fallback)
// and Brick 4 (N-offset start, -N SH, sky fallback skipped).
void eval_brick_gi_probes(
    RawView r640, RawView r544, RawView r1024,
    Texture2D<float4> tex_depth, Texture2D<float4> tex_emissive,
    Buffer<float4> buf_cell, Texture2DArray<float4> tex_sky_probe,
    float3 start_pos, float3 test_pos, float3 sh_dir,
    float3 sky_probe_pos, float3 sky_probe_dir,
    uint3 dim_xy_z, uint start_mip, uint hit_cell,
    bool mask_8191, bool mask_8190, bool valid_hit_mat,
    bool use_cell_mat_test, bool is_brick4, bool allow_sky_fallback,
    float water_att, float3 rnd,
    out float3 out_rad, out float3 out_em, out float out_max_ndc
) {
    float3 dim_f = float3(dim_xy_z.x, dim_xy_z.x, dim_xy_z.y);
    float2 inv_dim = float2(rcp(float(dim_xy_z.x)), rcp(float(dim_xy_z.y)));
    uint num_mips = raw_load(r640, 1840u);
    float2 tex_scale = raw_load2_f(r640, 1748u);
    float r544_s = raw_load_f(r544, 8u);

    uint mip = start_mip;
    float3 ndc = float3(0.0f, 0.0f, 0.0f);
    find_clipmap_mip(r640, start_pos, start_mip, num_mips, false, mip, ndc);

    float3 grid = mad(dim_f, mad(ndc, 0.5f, 0.5f), -0.5f);
    float3 grid_p = max(0.0f, grid);
    float3 f = min(frac(grid_p), 0.99999994f);
    uint3 base_c = uint3(int3(floor(grid_p)));
    uint3 c0 = choose_brick_subcell(f, rnd, sh_dir);
    float max_ndc = (mip == num_mips - 1u) ? max3_f(abs(ndc)) : 0.0f;
    out_max_ndc = max_ndc;

    out_rad = float3(0.0f, 0.0f, 0.0f);
    out_em  = float3(0.0f, 0.0f, 0.0f);
    if (max_ndc >= 1.0f) return;

    float3 acc_sqrt = float3(0.0f, 0.0f, 0.0f);
    float3 acc_em   = float3(0.0f, 0.0f, 0.0f);
    float  acc_w    = 0.0f;
    float3 sh_eval_dir = is_brick4 ? -sh_dir : sh_dir;

    for (uint corner = 0u; corner < 8u; ++corner) {
        uint3 cc = (corner == 0u) ? c0 : uint3((corner >> 2u) & 1u, (corner >> 1u) & 1u, corner & 1u);
        if (corner != 0u && all(cc == c0)) continue;

        int3 ic = clamp(int3(base_c) + int3(cc), int3(0, 0, 0), int3(dim_xy_z.x - 1u, dim_xy_z.x - 1u, dim_xy_z.y - 1u));
        uint idx = ((mip * dim_xy_z.x + uint(ic.x)) * dim_xy_z.x + uint(ic.y)) * dim_xy_z.y + uint(ic.z);
        uint word = asuint(buf_cell[idx].x);
        if (word == 0xffffffffu || ((word >> 29u) & 1u) != 0u) continue;

        uint probe_idx = word & 131071u;
        float3 cu = mad(mad(float3(ic) + 0.5f, float3(inv_dim.x, inv_dim.x, inv_dim.y), 0.0f), 2.0f, -1.0f);
        float3 probe_p = clipmap_cell_to_pos(r640, mip, cu, false);
        float3 d_vec = probe_p - test_pos;
        float  dist  = length(d_vec);
        float3 oct_d = encode_oct_cell_dir(d_vec);
        float2 oct   = encode_oct_poly(oct_d);

        uint tx = word & 127u;
        uint ty = (word >> 7u) & 1023u;
        uint c_mat = (word >> 17u) & 4095u;
        bool use_c = ((word >> 29u) & 4u) == 0u;
        uint eff_mat = use_c ? c_mat : 8189u;

        float4 fwd0 = raw_load4_f(r640, 1428u + (mip << 4u));
        float max_d = 3.4641016f * fwd0.w * inv_dim.x;
        float2 tile_xy = float2(float(tx * 10u + 1u), float(ty * 10u + 1u));
        float vis = sample_brick_depth_lerped(tex_depth, tile_xy + 4.0f, tex_scale, max_d, dist, oct);

        float3 sh_lin = eval_sh_56(r1024, probe_idx, sh_eval_dir);
        float3 sh_sq  = sqrt(sh_lin * r544_s);
        float3 em = float3(0.0f, 0.0f, 0.0f);
        if (!is_brick4) {
            float2 oct_sh = mad(encode_oct_poly(sh_dir), 4.0f, 4.0f);
            em = tex_emissive.SampleLevel(s1, (tile_xy + oct_sh) * tex_scale, 0.0f).xyz * r544_s;
        }

        float cos_w = max(0.0f, dot(normalize(d_vec), sh_dir));
        float w_raw = vis * cos_w;
        float w = w_raw;
        if (use_cell_mat_test) {
            uint cw = eff_mat;
            if (!mask_8191) {
                if (cw != 0u && cw != 8189u) w = valid_hit_mat ? w_raw : 0.0f;
                else w = valid_hit_mat ? 0.0f : w_raw;
                if (cw == hit_cell && use_c) w = w_raw;
                if (mask_8190) w = w_raw;
            }
        }
        if (w < 0.2f) w = 25.0f * (w * w * w);

        if (w > 0.0f && acc_w <= 0.01f) {
            acc_sqrt = sh_sq;
            acc_em   = em;
            acc_w    = w;
        }
        if (acc_w >= 0.01f) break;
    }

    if (acc_w > 0.01f) {
        out_rad = acc_sqrt * acc_sqrt;
        out_em  = acc_em;
    }
    if (!is_brick4 && allow_sky_fallback) {
        float fade = saturate(20.0f * (max_ndc - 0.95f));
        if (fade > 0.0f) {
            float3 sky_rad = eval_sh_sky_probe(tex_sky_probe, r640, r544, sky_probe_pos.xy, sky_probe_dir);
            sky_rad *= (valid_hit_mat ? 0.0f : water_att);
            out_rad = lerp(out_rad, sky_rad, fade);
        }
    }
}

// Shared scalar AO probe tracer for Brick 3 and Brick 5 (Cascade B).
float eval_brick_ao_probes(
    RawView r640,
    Texture2D<float4> tex_depth_ao, Buffer<float4> buf_cell, Buffer<float4> buf_ao,
    float3 start_pos, float3 test_pos, float3 dir,
    uint3 dim_xy_z, uint start_mip, uint hit_cell,
    bool mask_8191, bool mask_8190, bool valid_hit_mat, bool is_brick5,
    float water_att, float3 rnd
) {
    float3 dim_f = float3(dim_xy_z.x, dim_xy_z.x, dim_xy_z.y);
    float2 inv_dim = float2(rcp(float(dim_xy_z.x)), rcp(float(dim_xy_z.y)));
    uint num_mips = raw_load(r640, 1840u);
    float2 tex_scale = raw_load2_f(r640, 1748u);

    uint mip = start_mip;
    float3 ndc = float3(0.0f, 0.0f, 0.0f);
    find_clipmap_mip(r640, start_pos, start_mip, num_mips, true, mip, ndc);

    float3 grid = mad(dim_f, mad(ndc, 0.5f, 0.5f), -0.5f);
    float3 grid_p = max(0.0f, grid);
    float3 f = min(frac(grid_p), 0.99999994f);
    uint3 base_c = uint3(int3(floor(grid_p)));
    uint3 c0 = choose_brick_subcell(f, rnd, dir);
    float max_ndc = (mip == num_mips - 1u) ? max3_f(abs(ndc)) : 0.0f;

    float out_ao = 0.0f;
    if (max_ndc < 1.0f) {
        float acc_ao = 0.0f;
        float acc_w  = 0.0f;
        for (uint corner = 0u; corner < 8u; ++corner) {
            uint3 cc = (corner == 0u) ? c0 : uint3((corner >> 2u) & 1u, (corner >> 1u) & 1u, corner & 1u);
            if (corner != 0u && all(cc == c0)) continue;

            int3 ic = clamp(int3(base_c) + int3(cc), int3(0, 0, 0), int3(dim_xy_z.x - 1u, dim_xy_z.x - 1u, dim_xy_z.y - 1u));
            uint idx = ((mip * dim_xy_z.x + uint(ic.x)) * dim_xy_z.x + uint(ic.y)) * dim_xy_z.y + uint(ic.z);
            uint word = asuint(buf_cell[idx].x);
            float ao_v = buf_ao[idx].x;
            if (word == 0xffffffffu || ((word >> 29u) & 1u) != 0u) {
                if (corner == 0u && ao_v > 0.0f && ao_v < 1.0f) {
                    acc_ao = ao_v; acc_w = 1.0f;
                }
                continue;
            }

            uint tx = word & 127u;
            uint ty = (word >> 7u) & 1023u;
            uint c_mat = (word >> 17u) & 4095u;
            bool use_c = ((word >> 29u) & 4u) == 0u;
            uint eff_mat = use_c ? c_mat : 8189u;

            float3 cu = mad(float3(ic) + 0.5f, float3(inv_dim.x, inv_dim.x, inv_dim.y), 0.0f);
            cu = mad(cu, 2.0f, -1.0f);
            float3 probe_p = clipmap_cell_to_pos(r640, mip, cu, true);
            float3 d_vec = probe_p - test_pos;
            float  dist  = length(d_vec);
            float3 oct_d = encode_oct_cell_dir(d_vec);
            float2 oct   = encode_oct_poly(oct_d);

            float4 fwd0 = raw_load4_f(r640, 1428u + (mip << 4u));
            float max_d = 3.4641016f * fwd0.w * inv_dim.x;
            float2 tile_xy = float2(float(tx * 10u + 1u), float(ty * 10u + 1u));
            float vis = sample_brick_depth_lerped(tex_depth_ao, tile_xy + 4.0f, tex_scale, max_d, dist, oct);
            float cos_w = max(0.0f, dot(normalize(d_vec), dir));
            float w_raw = vis * cos_w;
            float w = w_raw;
            if (!mask_8191) {
                uint cw = eff_mat;
                if (cw != 0u && cw != 8189u) w = valid_hit_mat ? w_raw : 0.0f;
                else w = valid_hit_mat ? 0.0f : w_raw;
                if (cw == hit_cell && use_c) w = w_raw;
                if (mask_8190) w = w_raw;
            }
            if (w < 0.2f) w = 25.0f * (w * w * w);
            if (acc_w <= 0.01f && w > 0.0f) {
                acc_ao = ao_v; acc_w = w;
            }
            if (acc_w >= 0.01f) break;
        }
        if (acc_w > 0.01f) {
            out_ao = acc_ao * water_att;
        }
    }

    if (out_ao == 0.0f && max_ndc > 1.0f) {
        if (!is_brick5 || hit_cell != 8189u) {
            out_ao = saturate(20.0f * (max_ndc - 0.95f)) * water_att;
        }
    }
    return out_ao;
}

struct GiCellInfo {
    int  cell;
    uint word0;
    uint hdr0;
    uint hdr1;
    bool has_lights;
};

// Shared 3D light/sky-visibility clipmap cell lookup (Primary1, Lights1..4).
GiCellInfo gi_cell_lookup(float3 world_pos, RawView raw_640, Buffer<uint4> buf_992, bool active_mask) {
    GiCellInfo res;
    res.cell = -1;
    res.word0 = 0u;
    res.hdr0 = 0u;
    res.hdr1 = 0u;
    res.has_lights = false;

    float3 clip_ctr = raw_load3_f(raw_640, 1756u);
    float3 clip_prm = raw_load3_f(raw_640, 1784u); // .x = scale_base, .z = inv_half
    float3 d = world_pos - clip_ctr;
    float max_d = max(abs(d.x), max(abs(d.y), abs(d.z)));
    uint lvl = (uint)log2(max_d * clip_prm.z);
    if (lvl < 6u) {
        float cell_span = (0.03125f * clip_prm.x) * float(1u << (lvl & 31u));
        float3 uvw = mad(d / cell_span, 0.5f, 0.5f);
        int dim = asint(raw_load(raw_640, 1772u));
        uint ud_dim = (uint)dim;
        uint3 ijk = (uint3)(float(dim) * uvw);
        uint c = ((lvl * ud_dim + ijk.x) * ud_dim + ijk.y) * ud_dim + ijk.z;
        res.cell = (int)c;
        uint w0 = buf_992[active_mask ? (c << 3u) : 0xffffffffu].x;
        if (active_mask) {
            res.word0 = w0;
            res.hdr0 = w0 & 0xffffff00u;
            res.hdr1 = w0 & 0xffu;
            res.has_lights = ((w0 & 0xffffff7fu) != 0u);
        }
    }
    return res;
}

// Evaluates cloud shadow attenuation and sun/sky ambient directional colors
// (CBV_t0_3008[1840/1856/1792/1808] + CBV_t0_3072 + TEX_t0_2112/1504/2720/1408).
void eval_cloud_sun_atm(
    float3 cam_rel_pos,
    RawView cbv_3008, RawView cbv_3072,
    Texture2D<float4> tex_2112, Texture2D<float4> tex_1504,
    Texture2D<float4> tex_2720, Texture2D<float4> tex_1408,
    out float3 out_sun, out float3 out_amb, out uint out_flags)
{
    float4 c1840 = raw_load4_f(cbv_3008, 1840u);
    float3 c1856 = raw_load3_f(cbv_3008, 1856u);
    out_flags = asuint(c1840.w);

    float3 sun_c = c1840.xyz;
    float3 amb_c = c1856;
    if ((out_flags & 8u) != 0u) {
        float4 b0 = raw_load4_f(cbv_3072, 0u);
        float4 b1 = raw_load4_f(cbv_3072, 16u);
        float2 uv0 = float2((cam_rel_pos.x - b1.x) / b1.z, mad(-(cam_rel_pos.y - b1.y), 1.0f / b1.w, 1.0f));
        float2 uv1 = float2((cam_rel_pos.x - b0.x) / b0.z, mad(-(cam_rel_pos.y - b0.y), 1.0f / b0.w, 1.0f));
        float4 s0_a = tex_2112.SampleLevel(s2, uv0, 0.0f);
        float4 s1_a = tex_1504.SampleLevel(s2, uv1, 0.0f);
        float4 s0_b = tex_2720.SampleLevel(s2, uv0, 0.0f);
        float4 s1_b = tex_1408.SampleLevel(s2, uv1, 0.0f);
        float2 edge = saturate(abs(float2(mad(-0.5f, b1.z, cam_rel_pos.x) - b1.x,
                                          mad(-0.5f, b1.w, cam_rel_pos.y) - b1.y)) / (0.5f * b1.zw));
        float t = saturate(5.0000005f * (max(edge.x, edge.y) - 0.8f));
        t = t * t * mad(-2.0f, t, 3.0f);
        float4 ba = lerp(s0_a, s1_a, t);
        float4 bb = lerp(s0_b, s1_b, t);
        sun_c = ba.xyz * ba.w;
        amb_c = bb.xyz * bb.w;
    }
    if ((out_flags & 40u) == 40u) {
        sun_c *= c1840.xyz;
        amb_c *= c1856;
    }
    if ((out_flags & 16u) != 0u) {
        float4 b_s = raw_load4_f(cbv_3008, 1792u);
        float3 b_a = raw_load3_f(cbv_3008, 1808u);
        sun_c = lerp(sun_c, b_s.xyz, b_s.w);
        amb_c = lerp(amb_c, b_a, b_s.w);
    }
    out_sun = sun_c;
    out_amb = amb_c;
}

// Cloud-height transmission scalar at world_pos (shared across Primary 1/2/3).
float eval_sun_cloud_layer(float3 world_pos, RawView cbv_512, RawView raw_640, Texture2D<float4> tex_2144) {
    float4 p = raw_load4_f(cbv_512, 528u);
    float4 q = raw_load4_f(cbv_512, 544u);
    float4 r = raw_load4_f(cbv_512, 560u);
    float2 r640 = raw_load2_f(raw_640, 580u);
    float3 uvw = float3(
        dot(p.xyz, world_pos) + p.w,
        dot(q.xyz, world_pos) + q.w,
        dot(r.xyz, world_pos) + r.w
    );
    float2 ndc = mad(uvw.xy, 2.0f, -1.0f);
    float fade = 1.0f;
    float exp_term = 0.0f;
    if (abs(ndc.x) <= 1.0f && abs(ndc.y) <= 1.0f) {
        float3 ct = tex_2144.SampleLevel(s2, uvw.xy, 1.0f).xyz;
        exp_term = exp2(-1.442695f * min(ct.z, max(0.0f, mad(ct.y, uvw.z, -ct.x))));
        fade = saturate(10.0f * (max(abs(ndc.x), abs(ndc.y)) - 0.9f));
    }
    float cld = saturate(exp_term + r640.y);
    return mad(r640.x - cld, fade, cld);
}

// Primary directional sun + CSM + cloud shadow + transmittance (Primary 1, BB %7293..8568).
void eval_primary_csm(
    float3 world_pos, float3 cam_rel_pos, float3 normal, float3 view_dir,
    float3 surf_albedo, float sun_bias_scale, float diff_scale, float trans_sss, float3 rough_exp,
    uint mat_type, bool has_sss, bool no_env_map, bool valid_hit_mat, bool sky_hit,
    float water_trans_dist, float water_att, float3 gi_fade, float ao2, float ao4,
    uint hdr_flags,
    RawView cbv_512, RawView cbv_32, RawView cbv_3008, RawView cbv_3072,
    RawView raw_640, RawView raw_736, RawView raw_832, RawView raw_1152, RawView raw_192,
    Buffer<uint4> buf_992,
    Texture2D<float4> tex_2144, Texture2D<float4> tex_1824, Texture2D<float4> tex_1440,
    Texture2D<float4> tex_1696, Texture1D<float4> tex1d_2656, Texture2D<float4> tex_1920,
    Texture2D<float4> tex_2112, Texture2D<float4> tex_1504,
    Texture2D<float4> tex_2720, Texture2D<float4> tex_1408,
    out float3 out_rad, out float3 out_sun, out float3 out_amb, out float out_amb_fade,
    out uint out_atm_flags, out GiCellInfo out_cell, out bool out_sky_vis, out bool out_sky_occ)
{
    eval_cloud_sun_atm(cam_rel_pos, cbv_3008, cbv_3072, tex_2112, tex_1504, tex_2720, tex_1408,
                       out_sun, out_amb, out_atm_flags);

    out_rad = float3(0.0f, 0.0f, 0.0f);
    float3 sun_dir = raw_load3_f(cbv_32, 272u);
    out_cell = gi_cell_lookup(world_pos, raw_640, buf_992, valid_hit_mat);
    bool sky_vis_flag = (out_cell.cell < 0) || (((out_cell.word0 >> 7u) & 1u) == 1u) || no_env_map;
    bool sky_occ_blk = (out_cell.cell >= 0) && ((out_cell.word0 & 0xffffff7fu) != 0u) && valid_hit_mat;
    out_sky_vis = sky_vis_flag;
    out_sky_occ = sky_occ_blk;

    float3 csm_trans = float3(1.0f, 1.0f, 1.0f);
    float  csm_vis   = 1.0f;

    if (sky_vis_flag) {
        bool flip_norm = (trans_sss > 0.0f) && (dot(sun_dir, normal) > 0.0f) && valid_hit_mat;
        float sky_gi_term = flip_norm ? ao4 : ao2;
        float cloud_top = eval_sun_cloud_layer(world_pos, cbv_512, raw_640, tex_2144);
        uint csm_en = raw_load(cbv_512, 60u);

        float sun_shadow = sky_gi_term;
        if (csm_en != 0u) {
            bool skip_csm = ((raw_load(raw_736, 1804u) & 32u) == 0u) && valid_hit_mat;
            if ((hdr_flags & (1u << 28u)) != 0u && valid_hit_mat) skip_csm = true;

            if (!skip_csm) {
                float3 eff_n = flip_norm ? -normal : normal;
                float view_dist = length(cam_rel_pos);
                float half_texel_pad = 0.5f - raw_load_f(cbv_512, 376u) * 0.5f;
                float cam_bias = saturate(0.25f * view_dist) * sun_bias_scale;
                float3 wp_b = mad(-cam_bias, sun_dir, mad(cam_bias, eff_n, world_pos));

                bool has_vx = false;
                bool use_vx = false;
                if (!flip_norm) {
                    uint h_idx = (raw_load(raw_1152, 12u) >> 16u);
                    uint v_word = raw_load(raw_192, (h_idx << 5u) | 24u);
                    has_vx = ((v_word >> 20u) & 1u) != 0u;
                    use_vx = (v_word & 0x300000u) == 0x200000u;
                }

                float4 m0 = raw_load4_f(cbv_512, 0u);
                float4 m1 = raw_load4_f(cbv_512, 16u);
                float4 m2 = raw_load4_f(cbv_512, 32u);
                float3 sp0 = wp_b.x * m0.xyz + wp_b.y * m1.xyz + wp_b.z * m2.xyz;

                float4 r144 = raw_load4_f(cbv_512, 144u);
                float4 r160 = raw_load4_f(cbv_512, 160u);
                float4 r176 = raw_load4_f(cbv_512, 176u);
                float4 r192 = raw_load4_f(cbv_512, 192u);
                float4 r208 = raw_load4_f(cbv_512, 208u);
                float4 r224 = raw_load4_f(cbv_512, 224u);
                float4 r240 = raw_load4_f(cbv_512, 240u);
                float4 r256 = raw_load4_f(cbv_512, 256u);

                float3 c0 = mad(sp0, float3(r144.x, r144.y, r144.z), float3(r208.x, r208.y, r208.z));
                float3 c1 = mad(sp0, float3(r160.x, r160.y, r160.z), float3(r224.x, r224.y, r224.z));
                float3 c2 = mad(sp0, float3(r176.x, r176.y, r176.z), float3(r240.x, r240.y, r240.z));
                float3 c3 = mad(sp0, float3(r192.x, r192.y, r192.z), float3(r256.x, r256.y, r256.z));

                uint cmask = 8u;
                if (max(abs(c0.x), abs(c0.y)) < half_texel_pad) {
                    cmask = (raw_load(raw_736, 1324u) == 0x3f800000u) ? 9u : 8u;
                }
                if (max(abs(c1.x), abs(c1.y)) < half_texel_pad && valid_hit_mat) cmask |= 2u;
                if (max(abs(c2.x), abs(c2.y)) < half_texel_pad && valid_hit_mat) cmask |= 4u;

                float4 c640 = raw_load4_f(cbv_512, 640u);
                if (c640.w != 0.0f) {
                    float4 r592 = raw_load4_f(cbv_512, 592u);
                    float4 r608 = raw_load4_f(cbv_512, 608u);
                    float4 r624 = raw_load4_f(cbv_512, 624u);
                    float3 cp = wp_b.x * float3(r624.x, r624.z, r624.w)
                              + wp_b.y * float3(r608.x, r608.z, r608.w)
                              + wp_b.z * float3(r592.x, r592.z, r592.w)
                              + c640.xzw;
                    float cp_y = wp_b.x * r624.y + wp_b.y * r608.y + wp_b.z * r592.y + c640.y;
                    if (abs(cp.x) < cp.z && cp_y >= 0.0f && abs(cp_y) < cp.z && valid_hit_mat) {
                        cmask = 8u;
                    }
                }

                uint cas = firstbitlow(cmask);
                float3 p_cas = (cas == 1u) ? c1 : ((cas == 2u) ? c2 : ((cas == 3u) ? c3 : c0));
                float2 uv_csm = float2(0.5f + p_cas.x, 0.25f * (float(cas) + 0.5f + p_cas.y));

                bool in_last_cas = (float(cas) == float(csm_en) - 1.0f) && valid_hit_mat;
                float edge_m = (cas == 1u) ? max(abs(c1.x), abs(c1.y))
                             : ((cas == 2u) ? max(abs(c2.x), abs(c2.y))
                             : ((cas == 3u) ? max(abs(c3.x), abs(c3.y))
                                            : max(abs(c0.x), abs(c0.y))));
                uint cas_edge_flag = (in_last_cas && edge_m > 0.5f) ? 1u : 0u;

                float4 d272 = raw_load4_f(cbv_512, 272u);
                float4 d288 = raw_load4_f(cbv_512, 288u);
                float4 d304 = raw_load4_f(cbv_512, 304u);
                float s_d272 = (cas == 1u) ? d272.y : ((cas == 2u) ? d272.z : ((cas == 3u) ? d272.w : d272.x));
                float s_d288 = (cas == 1u) ? d288.y : ((cas == 2u) ? d288.z : ((cas == 3u) ? d288.w : d288.x));
                float s_d304 = (cas == 1u) ? d304.y : ((cas == 2u) ? d304.z : ((cas == 3u) ? d304.w : d304.x));

                bool no_scale_bias = no_env_map ? (!valid_hit_mat) : sky_hit;
                if (!no_scale_bias) {
                    float4 s320 = raw_load4_f(cbv_512, 320u);
                    float r_s = (cas == 1u) ? s320.y : ((cas == 2u) ? s320.z : ((cas == 3u) ? s320.w : s320.x));
                    s_d272 *= r_s;
                    s_d288 *= r_s;
                }
                if (flip_norm) {
                    s_d272 *= 0.25f;
                    s_d288 *= 0.25f;
                }

                float NdotL = dot(sun_dir, normal);
                float inv_res = 1.0f / raw_load_f(cbv_512, 336u);
                float min_z_term = min(mad(s_d288, saturate(NdotL + 1.0f) * inv_res, s_d272), s_d304);
                bool use_slope = (cas == 0u) && use_vx && valid_hit_mat && (NdotL > 0.0f);
                float slope = 1.0f - abs(NdotL);
                float bias_scale = use_slope ? mad(slope, 7.0f, 2.25f) : 0.25f;
                float tex_off = use_slope ? (mad(7.0f, slope, 2.0f) * s_d272) : s_d272;
                float cmp_z = mad(-min_z_term, bias_scale, p_cas.z - tex_off);

                float tap_d = tex_1824.SampleLevel(s3, uv_csm, 0.0f).x;
                float sh_cmp = tex_1440.SampleCmpLevelZero(s4, uv_csm, cmp_z);
                if (tap_d < cmp_z) {
                    csm_trans = tex_1696.SampleLevel(s2, uv_csm, 0.0f).xyz;
                }
                if (has_vx) {
                    float smooth = saturate(5.0f * NdotL);
                    sh_cmp *= saturate(mad(-smooth * smooth, mad(-2.0f, smooth, 3.0f), 1.0f));
                }

                if (cas_edge_flag != 0u) {
                    sun_shadow = sky_gi_term;
                } else {
                    float extra_blk = (cas == 3u) ? float(raw_load(cbv_512, 456u) & 1u) : 0.0f;
                    float far_w = min(1.0f, mad((view_dist > 16.0f && valid_hit_mat) ? 1.0f : 0.0f,
                                                sky_hit ? 1.0f : 0.0f,
                                                (extra_blk != 0.0f && valid_hit_mat) ? 1.0f : 0.0f));
                    sun_shadow = min(sh_cmp, mad(far_w, sky_gi_term - sh_cmp, sh_cmp));
                }
            }
        }

        float combined = cloud_top * water_att * sun_shadow;
        if ((hdr_flags & 2048u) != 0u) {
            if ((raw_load(raw_736, 1804u) & 64u) != 0u) {
                csm_vis = (((hdr_flags >> 7u) & 1u) != 0u && valid_hit_mat)
                        ? combined : (combined * (sky_hit ? 0.0f : 1.0f));
            } else {
                csm_vis = 0.0f;
            }
        }
        // Else when (hdr_flags & 2048u) == 0u, BB %7999 branches straight to %8041->%8044 where %8048 = 0.0f:
        else {
            csm_vis = 0.0f;
        }
    } else {
        csm_vis = 1.0f;
    }

    float amb_att = raw_load_f(raw_640, 1788u) * gi_fade.x; // raw_640[1784].y * gi_fade.x
    out_amb_fade = (sky_occ_blk && valid_hit_mat && ((hdr_flags & 2u) != 0u)) ? amb_att : 0.0f;

    float r640_1808 = raw_load_f(raw_640, 1808u);
    float vis_final = (sky_vis_flag && valid_hit_mat) ? (csm_vis * r640_1808) : 0.0f;

    if (vis_final > 0.0f) {
        float3 s_dir_32 = raw_load3_f(cbv_32, 288u);
        float4 c316 = raw_load4_f(cbv_32, 316u);
        float2 c332 = raw_load2_f(cbv_32, 332u);
        float dist_cam = length(cam_rel_pos);
        float3 atm_t = tex1d_2656.SampleLevel(s2, exp2(0.25f * log2(0.00012500001f * dist_cam)), 0.0f).xyz;
        float r832_180 = raw_load_f(raw_832, 180u);

        float neg_ndot = -dot(s_dir_32, normal);
        float s_ndot = (neg_ndot < 0.0f) ? -sqrt(abs(neg_ndot)) : sqrt(abs(neg_ndot));
        float2 lut = tex_1920.SampleLevel(s2, float2(mad(s_ndot, 0.5f, 0.5f), 1.0f), 0.0f).xy;

        float sky_f = sky_hit ? 1.0f : 0.0f;
        float3 sss_gain = mad(float3(c316.w, c332.x, c332.y) - 1.0f, sky_f, 1.0f);
        float3 dir_col = csm_trans * vis_final * r832_180 * surf_albedo * c316.xyz * atm_t * sss_gain;

        if (water_trans_dist > 0.0f && any(dir_col > 0.0f)) {
            float clamp_z = clamp(-s_dir_32.z, 0.0001f, 1.0f);
            float fres = mad(pow(1.0f - clamp_z, 5.0f), -0.98f, 0.98f);
            float w_d = max(0.0f, water_trans_dist / max(0.0001f, -s_dir_32.z));
            dir_col *= exp2(-1.442695f * rough_exp * w_d) * fres;
        }

        bool use_sss_spec = (mat_type == 16u) && valid_hit_mat && (trans_sss > 0.0f);
        float brdf_w = mad(use_sss_spec ? (0.31830987f * diff_scale) : 0.31830987f, lut.x,
                           (use_sss_spec ? (0.95492953f * trans_sss) : 0.0f) * lut.y);
        out_rad = dir_col * brdf_w;
    }
}

// Evaluates convex clip-plane attenuation for local cluster lights (L8790..9647).
float eval_convex_planes(uint light_off, float3 l2p, uint w24, RawView raw_800) {
    if ((w24 & 0x1000000u) == 0u) return 1.0f;
    uint w60 = raw_load(raw_800, light_off + 60u);
    if (w60 <= 16777215u) return 1.0f;
    uint p_cnt = w60 >> 24u;

    float4 p0 = raw_load4_f(raw_800, light_off + 160u);
    float att = saturate(p0.w - dot(l2p, p0.xyz));
    att *= att;
    for (uint i = 1u; i < p_cnt; ++i) {
        uint po = light_off + 160u + (i << 5u);
        float4 pi = raw_load4_f(raw_800, po);
        float d = saturate(pi.w - dot(l2p, pi.xyz));
        att *= (d * d);
    }
    bool inv_p = ((w24 >> 27u) & 1u) == 1u;
    return inv_p ? (1.0f - att) : att;
}

// Shared local light intensity & cell-hull attenuation (BB %8790..9648).
float eval_light_falloff_core(
    uint lo, uint w16, uint w24, uint w44, float3 l2p, float min_r2,
    uint hit_cell, uint l_cell, bool valid_hit_mat, bool sky_hit,
    bool mask_8190, bool mask_8189, bool not_valid_hit,
    float falloff_scale_17, bool is_interior_sky_mode, RawView raw_800, RawView raw_0
) {
    float inv_sky_f = 1.0f - (sky_hit ? 1.0f : 0.0f);
    float inten_w16 = f16tof32((w16 >> 17u) & 32736u);
    float rad_fade = saturate(f16tof32(w44 & 0xffffu) / min_r2);

    bool bit20 = ((w24 >> 20u) & 1u) != 0u;
    bool bit21 = ((w24 >> 21u) & 1u) != 0u;

    // 1. Primary hit hull (%8790..9136) when !mask_8190 (hit_cell != 8190):
    float hull0 = 0.0f;
    if (!mask_8190) {
        float w0 = (bit20 && !mask_8189) ? (valid_hit_mat ? 1.0f : 0.0f) : 1.0f;
        if (bit21) w0 *= inv_sky_f;
        hull0 = inten_w16 * (w0 * eval_convex_planes(lo, l2p, w24, raw_800)) * rad_fade;
    }

    if (hit_cell == 8190u) return hull0;

    bool has_lcell = (l_cell != 0u);
    bool diff_cell = (l_cell != hit_cell);
    bool not_8191  = (l_cell != 8191u);
    bool not_8189  = (l_cell != 8189u);
    bool match_case = has_lcell ? !diff_cell : !diff_cell;
    bool in_cell = (not_8191 && not_8189) ? match_case : false;

    if (!in_cell && diff_cell) {
        // %9150..9222 portal shadow check
        uint sh_idx = (w16 >> 9u) & 511u;
        bool portal_skip = true;
        if (sh_idx != 511u && ((w16 & 1u) == 0u)) {
            uint w96 = raw_load(raw_800, lo + 96u);
            if (float(w96 >> 24u) * 0.0039215689f > 0.99f) {
                uint s_hdr = raw_load(raw_0, sh_idx * 136u);
                portal_skip = ((s_hdr >> 7u) & 1u) == 0u;
            }
        }
        if (!portal_skip) return 0.0f;

        bool g20 = (l_cell != 0u) ? (diff_cell && !mask_8189)
                                  : (diff_cell && !mask_8189 && valid_hit_mat);
        float w1 = (bit20 && g20) ? (valid_hit_mat ? 1.0f : 0.0f) : 1.0f;
        if (bit21 && g20) w1 *= inv_sky_f;
        return inten_w16 * (w1 * eval_convex_planes(lo, l2p, w24, raw_800)) * rad_fade;
    }

    // %9434 -> %9440 fallback outer hull
    bool need_outer = has_lcell ? diff_cell : (diff_cell && !mask_8189);
    if (!need_outer || !(not_8191 && not_8189)) return hull0;

    float w2 = (bit20 && !mask_8189) ? (valid_hit_mat ? 1.0f : 0.0f) : 1.0f;
    if (bit21 && !mask_8189) w2 *= inv_sky_f;
    return inten_w16 * (w2 * eval_convex_planes(lo, l2p, w24, raw_800)) * rad_fade;
}

// Evaluates local light 2D or Cubemap Array shadow (BB %9672..9993).
float eval_local_shadow(
    uint sh_idx, uint light_off, float3 wp_rel, float3 n_world, float3 l_dir, bool trans_flag,
    RawView raw_800, RawView raw_0, RawView raw_640
) {
    uint s_off = sh_idx * 136u;
    uint sh_hdr = raw_load(raw_0, s_off);
    bool use_slope = (dot(n_world, l_dir) <= 0.0f) && trans_flag;
    float bias_step = use_slope ? 0.075f : 0.0f;
    float3 sh_bias_p = wp_rel + raw_load3_f(raw_640, 220u);

    float4 r48 = raw_load4_f(raw_0, s_off + 48u);
    float4 r16 = raw_load4_f(raw_0, s_off + 16u);
    float4 r32 = raw_load4_f(raw_0, s_off + 32u);
    float3 r92 = raw_load3_f(raw_0, s_off + 92u);
    uint   slot = raw_load(raw_0, s_off + 4u);

    float3 d = sh_bias_p + r48.yzw;
    float sh_v = 1.0f;
    if ((sh_hdr & 3u) == 3u) {
        float inv_w = 1.0f / (d.y * r32.w + d.x * r32.z + d.z * r48.x);
        float2 uv = float2(
            mad(inv_w * (d.y * r16.y + d.x * r16.x + d.z * r16.z), -0.5f, 0.5f),
            mad(inv_w * (d.y * r16.w + d.x * r32.x + d.z * r32.y),  0.5f, 0.5f)
        );
        float cmp_z = mad(r92.x, length(d) - bias_step, -r92.z);
        Texture2D<float4> sh_tex = ResourceDescriptorHeap[slot];
        sh_v = sh_tex.SampleCmpLevelZero(s4, uv, cmp_z);
    } else {
        float3 q = float3(
            d.y * r16.y + d.x * r16.x + d.z * r16.z,
            d.y * r32.x + d.x * r16.w + d.z * r32.y,
            d.y * r32.w + d.x * r32.z + d.z * r48.x
        );
        float dist_d = length(d);
        float3 ldir = -q / dist_d;
        float3 ad = abs(ldir);
        bool z_maj = (ad.z >= ad.x && ad.z >= ad.y);
        bool y_maj = (ad.y >= ad.x);
        float ma = z_maj ? ldir.z : (y_maj ? ldir.y : ldir.x);
        float inv_2a = 1.0f / abs(2.0f * ma);
        uint face = z_maj ? (ldir.z < 0.0f ? 5u : 4u)
                  : (y_maj ? (ldir.y < 0.0f ? 3u : 2u)
                           : (ldir.x < 0.0f ? 1u : 0u));
        float u_axis = z_maj ? (ldir.z < 0.0f ? -ldir.x : ldir.x) : (y_maj ? ldir.x : -ldir.z);
        float v_axis = z_maj ? -ldir.y : (y_maj ? (ldir.y < 0.0f ? -ldir.z : ldir.z) : -ldir.y);
        float2 uv = float2(mad(inv_2a, v_axis, 0.5f), mad(inv_2a, u_axis, 0.5f));
        uint slice = face >> ((sh_hdr >> 6u) & 1u);
        float cmp_z = mad(r92.x, dist_d - bias_step, -r92.z);
        Texture2DArray<float4> sh_arr = ResourceDescriptorHeap[slot];
        sh_v = sh_arr.SampleCmpLevelZero(s4, float3(uv, float(slice)), cmp_z);
    }

    uint w96 = raw_load(raw_800, light_off + 96u);
    float sh_soft = float(w96 >> 24u);
    return mad((sh_v - 1.0f) * 0.0039215689f, sh_soft, 1.0f);
}

// Fast polynomial acos(-x) = PI - acos(x) approximation (Rect Area light Girard solid angle L10621..10726).
float rect_edge_dihedral(float d) {
    float ad = abs(d);
    float p = mad(mad(mad(mad(-0.004360132f, ad, 0.01946747f), ad, -0.04513027f), ad, 0.08797309f), ad, -0.2145329f);
    p = mad(p, ad, 1.570796f) * sqrt(max(0.0f, 1.0f - ad));
    return (d < 0.0f) ? p : (3.141593f - p);
}

// Direct local cluster lighting pass (Lights 1, BB %8568..11410).
float3 eval_lights_pbr(
    GiCellInfo gi_cell,
    float3 world_pos, float3 normal, float3 view_dir,
    float3 amb_col, float3 sun_col, float amb_fade, float2 spec_brdf_in,
    float rough_sss, float diff_scale, float trans_sss, float3 rough_exp,
    float water_trans_dist, float water_att, uint mat_type,
    bool has_sss, bool sky_hit, bool no_env_map, bool valid_hit_mat,
    RawView raw_800, RawView raw_864, RawView raw_640, RawView raw_0,
    Buffer<uint4> buf_992, Texture2D<float4> tex_1920
) {
    bool mask_8190 = (gi_cell.cell == 8190);
    bool mask_8189 = (gi_cell.cell == 8189);
    if (!gi_cell.has_lights && gi_cell.cell < 0) return float3(0.0f, 0.0f, 0.0f);
    if (gi_cell.cell < 0) return float3(0.0f, 0.0f, 0.0f);

    bool use_sss_mat = (mat_type == 16u) && valid_hit_mat;
    bool has_sss_l   = use_sss_mat && (trans_sss > 0.0f);
    float k_sss_coef = has_sss_l ? (0.95492953f * trans_sss) : 0.0f;
    float k_dif_coef = has_sss_l ? (0.31830987f * diff_scale) : 0.31830987f;

    float min_r2 = max(0.0001f, 4.9999999e-5f * rough_sss);
    float r_q = 0.25f * rough_sss;
    bool water_f = (water_trans_dist > 0.0f);
    float3 total_rad = float3(0.0f, 0.0f, 0.0f);

    for (uint g = 0u; g < 8u; ++g) {
        uint mask = 0u;
        if (g == 0u) {
            mask = gi_cell.hdr0;
        } else if (((gi_cell.hdr1 >> ((g - 1u) & 31u)) & 1u) != 0u) {
            mask = buf_992[(uint)gi_cell.cell * 8u + g].x;
        }

        uint wave_m = WaveActiveBitOr(mask);
        uint base_idx = (g << 5u) - 8u;
        while (wave_m != 0u) {
            uint b = WaveReadLaneFirst(firstbitlow(wave_m));
            uint b_bit = 1u << (b & 31u);
            wave_m ^= b_bit;
            if ((mask & b_bit) == 0u) continue;

            uint lo = (base_idx + b) << 9u;
            float3 l_pos  = raw_load3_f(raw_800, lo);
            uint   w12    = raw_load(raw_800, lo + 12u);
            uint   w16    = raw_load(raw_800, lo + 16u);
            uint4  w20_32 = raw_load4(raw_800, lo + 20u); // +20, +24, +28, +32
            uint   w20    = w20_32.x;
            uint   w24    = w20_32.y;
            uint   w28    = w20_32.z;
            uint   w32    = w20_32.w;
            uint3  w36_44 = raw_load3(raw_800, lo + 36u); // +36, +40, +44

            if ((w24 & 0x20000u) != 0u) continue;
            uint2 w104 = raw_load2(raw_800, lo + 104u);
            if ((w104.y & 1u) != 0u) continue;

            float3 d = l_pos - world_pos;
            float dist2 = dot(d, d);
            float dist  = sqrt(dist2);
            float3 L = d * rsqrt(dist2);

            float3 b0 = normalize(float3(f16tof32(w20), f16tof32(w20 >> 16u), f16tof32(w24)));
            float3 b1 = normalize(float3(f16tof32(w32), f16tof32(w32 >> 16u), f16tof32(w36_44.x)));
            float3 b2 = cross(b1, b0);

            uint l_cell = w104.x >> 16u;
            float base_falloff = eval_light_falloff_core(
                lo, w16, w24, w36_44.z, d, min_r2,
                (uint)gi_cell.cell, l_cell, valid_hit_mat, sky_hit,
                mask_8190, mask_8189, no_env_map, 0.0f, false, raw_800, raw_0);

            if (base_falloff == 0.0f) continue;

            uint sh_idx = (w16 >> 9u) & 511u;
            float sh_v = 1.0f;
            if (sh_idx != 511u) {
                sh_v = eval_local_shadow(sh_idx, lo, world_pos, normal, L,
                                         (dot(normal, L) <= 0.0f) && has_sss, raw_800, raw_0, raw_640);
            }
            uint2 w96_100 = raw_load2(raw_800, lo + 96u);
            float sh_w = mad((sh_v - 1.0f) * 0.0039215689f, float(w96_100.x >> 24u), 1.0f);
            float falloff = base_falloff * sh_w;
            if (falloff == 0.0f) continue;

            uint4 w48 = raw_load4(raw_800, lo + 48u);
            uint4 w80 = raw_load4(raw_800, lo + 80u);
            uint  w64 = raw_load(raw_800, lo + 64u);
            uint  w68 = raw_load(raw_800, lo + 68u);
            uint  w76 = raw_load(raw_800, lo + 76u);
            uint3 w112 = raw_load3(raw_800, lo + 112u);

            bool has_cookie1 = (w48.x & 0xffffffu) != 0u;
            bool has_cookie2 = (w76 & 0xffffffu) != 0u;
            uint ltype = w80.w >> 30u; // w92 >> 30u

            float3 c1_col = float3(1.0f, 1.0f, 1.0f);
            float3 c2_col = float3(1.0f, 1.0f, 1.0f);
            float3 surf_to_l = L;
            float diff_t = 0.0f, spec_t = 0.0f;
            float eff_dist2 = dist2, eff_spec_z = L.z;

            if (ltype == 1u) {
                // Spot / Cone light (L9826..10019)
                float off_s = 0.0039215689f * float(w64 >> 24u);
                float spot_proj = -dot(d, b0);
                float3 d_src  = mad(off_s, b0, d);
                float3 d_back = mad(-off_s, b0, -d);
                float d_src2  = dot(d_src, d_src);
                float r2_rad  = f16tof32(w36_44.z); r2_rad *= r2_rad;
                float a_fac   = r2_rad / (r2_rad + r_q + d_src2);
                float a_term  = asfloat(w80.z) * a_fac;
                float s_nd = (dot(view_dir, L) < 0.0f) ? -sqrt(abs(dot(view_dir, L))) : sqrt(abs(dot(view_dir, L)));
                float rough_g = sqrt(saturate(mad(0.01010101f, rsqrt(a_fac), -0.01010101f)));
                float2 lut = tex_1920.SampleLevel(s2, float2(mad(s_nd, 0.5f, 0.5f), rough_g), 0.0f).xy;

                float d_atten = saturate(mad(dist2, f16tof32(w48.w), asfloat(w48.z)));
                float inv_d_sq = f16tof32(w12) * dist2;
                float dist_w = saturate(1.0f - inv_d_sq * inv_d_sq);

                float2 k68 = float2(f16tof32(w68), f16tof32(w68 >> 16u));
                float cone_u = saturate(mad(f16tof32(w80.w), max(0.0f, spot_proj - f16tof32(w80.w >> 16u)), 0.0f));
                float cone_s = cone_u * cone_u * mad(-2.0f, cone_u, 3.0f);
                float cone_d = saturate(mad(cone_s, k68.x - k68.y, k68.y) * length(d_back));
                float cone_fade = saturate(mad(-(cone_d * cone_d), mad(-2.0f, cone_d, 3.0f), 1.0f));

                float l_spot = saturate(dot(-b0, L));
                float sa = saturate(mad(l_spot, f16tof32(w28), f16tof32(w28 >> 16u)));
                float sa2 = sa * sa, sa4 = sa2 * sa2;
                float spot_curve = mad(sa4, mad(-sa, sa, 3.0f - sa2), mad(sa, -sa, sa));

                float base_w = a_term * (dist_w * dist_w * falloff * d_atten * sa * spot_curve * cone_fade);
                diff_t = base_w * lut.y;
                spec_t = base_w * lut.x;
                eff_dist2 = d_src2;

                if (has_cookie1) {
                    float pz_exact = 1.0f / (f16tof32(w112.x >> 16u) * dot(b0, d));
                    float c_scale = f16tof32(w36_44.y);
                    float2 cuv1 = float2(
                        mad(0.5f * f16tof32(w112.x),        (c_scale * dot(b2, d)) * pz_exact, 0.5f),
                        mad(-0.5f * f16tof32(w112.x >> 16u), (c_scale * dot(b1, d)) * pz_exact, 0.5f)
                    );
                    Texture2D<float4> ct1 = ResourceDescriptorHeap[w48.x & 0xffffffu];
                    c1_col = ct1.SampleLevel(s0, cuv1, 0.0f).xyz;
                }
                if (has_cookie2) {
                    float inv_w = 1.0f / (1.0f + max(-1.0f, -dot(d, b0) - off_s));
                    float mip_c = float((w16 >> 18u) & 15u) * saturate(f16tof32(w80.x) * (-dot(d, b0) - off_s));
                    float2 cuv2 = float2(
                        mad(f16tof32(w112.z >> 16u) * dot(-b2, d_src), inv_w, f16tof32(w112.z)),
                        mad(-f16tof32(w112.y >> 16u) * dot(-b1, d_src), inv_w, f16tof32(w112.z >> 16u))
                    );
                    Texture2D<float4> ct2 = ResourceDescriptorHeap[w76 & 0xffffffu];
                    c2_col = ct2.SampleLevel(s1, cuv2, mip_c).xyz;
                }
            } else if (ltype == 0u || ltype == 2u) {
                // Point / Sphere (0) or Capsule (2) light (L10023..10338)
                float3 d_l = d;
                float3 diff_vec = d;
                float3 cube_dir = float3(dot(b1, -L), dot(-L, b0), dot(b2, -L));
                float d2_l = dist2;
                float3 l_vec = L;
                if (ltype == 2u) {
                    float half_len = f16tof32(w36_44.z >> 16u);
                    float3 p0 = l_pos - half_len * b0;
                    float3 seg = (2.0f * half_len) * b0;
                    float t = saturate(dot(world_pos - p0, seg) / dot(seg, seg));
                    float3 cp = mad(t, seg, p0);
                    d_l = cp - world_pos;
                    d2_l = dot(d_l, d_l);
                    l_vec = d_l * rsqrt(d2_l);
                    float off_s = 0.0039215689f * float(w48.x >> 24u);
                    diff_vec = mad(off_s, l_pos - cp, d_l);
                } else {
                    float off_s = 0.0039215689f * float(w48.x >> 24u);
                    diff_vec = d_l;
                }
                eff_dist2 = d2_l;
                eff_spec_z = l_vec.z;

                float r2 = f16tof32(w36_44.z); r2 *= r2;
                float a_fac = r2 / (d2_l + r_q);
                float a_term = asfloat(w80.z) * a_fac;
                float nv = dot(view_dir, l_vec);
                float s_nd = (nv < 0.0f) ? -sqrt(abs(nv)) : sqrt(abs(nv));
                float rough_g = sqrt(saturate(mad(0.01010101f, rsqrt(a_fac), -0.01010101f)));
                float2 lut = tex_1920.SampleLevel(s2, float2(mad(s_nd, 0.5f, 0.5f), rough_g), 0.0f).xy;

                float d_atten = saturate(mad(d2_l, f16tof32(w48.w), asfloat(w48.z)));
                float inv_d_sq = f16tof32(w12) * d2_l;
                float dist_w = saturate(1.0f - inv_d_sq * inv_d_sq);
                float base_w = a_term * (dist_w * dist_w * falloff * d_atten);
                diff_t = base_w * lut.y;
                spec_t = base_w * lut.x;

                float3 cd = float3(
                    dot(b1, diff_vec),
                    dot(b0, diff_vec),
                    dot(b2, diff_vec)
                );
                if (has_cookie1) {
                    TextureCube<float4> tc1 = ResourceDescriptorHeap[w48.x & 0xffffffu];
                    c1_col = tc1.SampleLevel(s2, float3(cd.z, -cd.y, -cd.x), 0.0f).xyz;
                }
                if (has_cookie2) {
                    TextureCube<float4> tc2 = ResourceDescriptorHeap[w76 & 0xffffffu];
                    c2_col = tc2.SampleLevel(s5, float3(cd.z, -cd.y, -cd.x), 40.0f * f16tof32(w36_44.z)).xyz;
                }
            } else {
                // Rect Area Light (L10413..10821)
                float side_dot = -dot(d, b0);
                if (side_dot < 0.0f) {
                    float hw = f16tof32(w36_44.z & 0xffffu);
                    float hh = f16tof32(w36_44.z >> 16u);
                    float3 q_center = l_pos - world_pos; // same as d
                    float sx = (-dot(b1, q_center) >= 0.0f) ? hw : -hw;
                    float sy = (-dot(b2, q_center) >= 0.0f) ? hh : -hh;

                    // 4 corners in world space relative to hit point:
                    float3 c0 = mad(hw,  b1, mad(hh,  b2, q_center));
                    float3 c1 = mad(-hw, b1, mad(hh,  b2, q_center));
                    float3 c2 = mad(-hw, b1, mad(-hh, b2, q_center));
                    float3 c3 = mad(hw,  b1, mad(-hh, b2, q_center));
                    float3 u0 = normalize(c0), u1 = normalize(c1), u2 = normalize(c2), u3 = normalize(c3);

                    float3 n01 = normalize(cross(u0, u1));
                    float3 n12 = normalize(cross(u1, u2));
                    float3 n23 = normalize(cross(u2, u3));
                    float3 n30 = normalize(cross(u3, u0));

                    float solid = max(0.0f,
                        -6.2831855f
                        + rect_edge_dihedral(dot(n01, n12))
                        + rect_edge_dihedral(dot(n12, n23))
                        + rect_edge_dihedral(dot(n23, n30))
                        + rect_edge_dihedral(dot(n30, n01)));

                    float diff_f = saturate(dot(view_dir, u0)) + saturate(dot(view_dir, u1))
                                 + saturate(dot(view_dir, u2)) + saturate(dot(view_dir, u3))
                                 + 4.0f * saturate(dot(view_dir, L));
                    float neg_f  = saturate(-dot(view_dir, u0)) + saturate(-dot(view_dir, u1))
                                 + saturate(-dot(view_dir, u2)) + saturate(-dot(view_dir, u3));

                    float a_term = asfloat(w80.z);
                    float d_atten = saturate(mad(dist2, f16tof32(w48.w), asfloat(w48.z)));
                    float inv_d_sq = f16tof32(w12) * dist2;
                    float dist_w = saturate(1.0f - inv_d_sq * inv_d_sq);

                    float base_w = a_term * (dist_w * dist_w * falloff * d_atten) * solid;
                    diff_t = base_w * 0.039788734f * diff_f;
                    spec_t = base_w * 0.079577468f * neg_f;

                    if (has_cookie1) {
                        float3 pr = float3(dot(b1, q_center), dot(b2, q_center), 1.0f - dot(d, b0));
                        float inv_p = 0.5f / pr.z;
                        float2 cuv1 = float2(mad(pr.y * f16tof32(w36_44.y), inv_p, 0.5f),
                                             mad(-pr.x * f16tof32(w80.x >> 16u), inv_p, 0.5f));
                        Texture2D<float4> ct1 = ResourceDescriptorHeap[w48.x & 0xffffffu];
                        c1_col = ct1.SampleLevel(s2, cuv1, 0.0f).xyz;
                    }
                    if (has_cookie2) {
                        float inv_p = 1.0f / (1.0f - dot(d, b0));
                        float mip_c = float((w16 >> 18u) & 15u) * saturate(-0.5f * dot(d, b0) * (f16tof32(w80.x >> 16u) + f16tof32(w80.x)));
                        float2 cuv2 = float2(mad(f16tof32(w112.z >> 16u) * dot(b2, q_center), inv_p, f16tof32(w112.z)),
                                             mad(-f16tof32(w112.y >> 16u) * dot(b1, q_center), inv_p, f16tof32(w112.z >> 16u)));
                        Texture2D<float4> ct2 = ResourceDescriptorHeap[w76 & 0xffffffu];
                        c2_col = ct2.SampleLevel(s1, cuv2, mip_c).xyz;
                    }
                }
            }

            // Combine cookie colors + light palette + Fresnel/water + diffuse & SSS BRDF (L10832..11071)
            float ck2_blend = 0.0039215689f * float((w80.y >> 9u) & 255u);
            float3 ck2_eff = mad(ck2_blend, c2_col - 1.0f, 1.0f);
            float4 pal = raw_load4_f(raw_864, (w16 & 511u) << 4u);
            float3 pal_rgb = pal.xyz * pal.w;

            float3 w_c1 = c1_col * ck2_eff;
            if ((w64 & 0xffffffu) != 0u) {
                float tint_a = saturate(mad(f16tof32(w48.y), eff_dist2, asfloat(w96_100.y)));
                float3 t_rgb = float3(float(w64 & 255u), float((w64 >> 8u) & 255u), float((w64 >> 16u) & 255u));
                float3 t_mod = saturate(mad(0.0039215689f, t_rgb, 1.0f - w_c1.y));
                w_c1 = lerp(w_c1 * t_mod, w_c1, tint_a);
            }

            if (diff_t != 0.0f || spec_t != 0.0f) {
                bool l_caust = ((w24 >> 18u) & 1u) == 1u;
                float3 fin_c = w_c1 * pal_rgb;
                float3 w_rgb = (l_caust || water_f)
                             ? exp2(-1.442695f * rough_exp * (water_f ? clamp(water_trans_dist / max(0.0001f, eff_spec_z), 0.1f, dist) : dist))
                             : float3(1.0f, 1.0f, 1.0f);
                if (has_sss_l || !l_caust) {
                    float nz = max(0.0f, (l_caust ? -1.0f : 1.0f) * eff_spec_z);
                    float fw = (has_sss_l && !l_caust) ? mad(pow(1.0f - nz, 5.0f), -0.98f, 0.98f) : (nz * nz * nz);
                    w_rgb *= fw;
                }
                float f_s = (0.0039215689f * spec_t) * float((w48.w >> 16u) & 255u);
                total_rad += fin_c * w_rgb * mad(k_dif_coef, diff_t, k_sss_coef * f_s);
            }
        }
    }
    return total_rad;
}

// Clustered decal pass (BB %11412..12027) preserving WaveReadLaneAt quad finite differences for SampleGrad.
float3 eval_clustered_decals(
    float3 world_pos, float3 cam_pos, float3 normal, float3 view_dir,
    float rough_sss, float diff_scale, float trans_sss, float amb_fade,
    uint mat_type, bool valid_hit_mat, bool sky_hit, uint hit_cell,
    RawView raw_736, RawView raw_448, RawView raw_128,
    Texture2DArray<float4> tex_384, Texture2D<float4> tex_1920,
    Texture2D<float4> tex_2400, Texture2D<float4> tex_1728,
    uint lane_id
) {
    if (((raw_load(raw_736, 1804u) >> 4u) & 1u) != 1u || !valid_hit_mat) {
        return float3(0.0f, 0.0f, 0.0f);
    }

    int3 c_off = int3(floor(float2(-0.0625f, -0.0625f) * cam_pos.xy), 0);
    float2 rel_xy = (world_pos.xy - 8.0f) - cam_pos.xy - float2(c_off.xy) * 16.0f;
    int3 ci = int3(int(round(0.0625f * rel_xy.x)) + 15,
                   int(round(0.0625f * rel_xy.y)) + 15,
                   int(round(0.0625f * world_pos.z)) + 1);
    if (any(ci < 0) || ci.x >= 30 || ci.y >= 30 || ci.z >= 15) return float3(0.0f, 0.0f, 0.0f);

    uint cl_off = uint((ci.z * 900 + ci.y * 30 + ci.x) * 20);
    uint cnt = raw_load(raw_448, cl_off + 16u);
    if (cnt == 0u) return float3(0.0f, 0.0f, 0.0f);

    int best_id = -1;
    float best_w = 0.0f;
    float best_fade = 0.0f;
    for (uint i = 0u; i < cnt; ++i) {
        uint word = raw_load(raw_448, cl_off + ((i << 1u) & 0xfffffffcu));
        uint did = (word >> ((i & 1u) * 16u)) & 2047u;
        uint doff = did * 92u;
        float4 d0 = raw_load4_f(raw_128, doff);
        float3 d1 = raw_load3_f(raw_128, doff + 16u);
        float4 d2 = raw_load4_f(raw_128, doff + 44u);
        float4 d3 = raw_load4_f(raw_128, doff + 64u);

        float3 dv = d0.xyz - world_pos;
        float dv2 = dot(dv, dv);
        float3 d_dir = dv * rsqrt(dv2);
        float s = saturate((saturate(dot(-d1, d_dir)) - d2.x) * d2.z);
        float s2 = s * s;
        float sc = mad(s2 * s2, mad(-s, s, 3.0f - s2), mad(s, -s, s));
        float dist_f = saturate(1.0f - dv2 / (abs(d0.w) * abs(d0.w)));
        float clip_w = any(d3.xyz != 0.0f) ? pow(saturate(d3.w - dot(dv, d3.xyz)), 2.0f) : 1.0f;

        float w = (dist_f * dist_f) * s * sc * clip_w;
        if (w * d2.w > best_w) {
            best_w = w * d2.w;
            best_id = int(did);
            best_fade = w;
        }
    }
    if (best_id < 0 || best_fade == 0.0f) return float3(0.0f, 0.0f, 0.0f);

    uint doff = uint(best_id) * 92u;
    float2 q_uv = raw_load2_f(raw_128, doff + 84u);
    if (all(q_uv == 0.0f)) return float3(0.0f, 0.0f, 0.0f);

    float3 d0 = raw_load3_f(raw_128, doff);
    uint d28  = raw_load(raw_128, doff + 28u);
    float d56 = raw_load_f(raw_128, doff + 56u);
    uint d80  = raw_load(raw_128, doff + 80u);

    float3 dv = d0 - world_pos;
    float dv2 = dot(dv, dv);
    float3 ld = dv * rsqrt(dv2);
    float min_r = max(1e-5f, min(5.0f, rough_sss));
    float min_r2 = min_r * min_r;
    float a_fac = min_r2 / (min_r2 + rough_sss + dv2);
    float nv = dot(view_dir, ld);
    float s_nd = (nv < 0.0f) ? -sqrt(abs(nv)) : sqrt(abs(nv));
    float rough_g = sqrt(saturate(mad(0.01010101f, rsqrt(a_fac), -0.01010101f)));
    float2 lut = tex_1920.SampleLevel(s2, float2(mad(s_nd, 0.5f, 0.5f), rough_g), 0.0f).xy;

    float base_w = (best_fade / min_r2) * a_fac;
    float3 dec_col = float3(
        0.0039215689f * float(d80 & 255u),
        0.0039215689f * float((d80 >> 8u) & 255u),
        0.0039215689f * float((d80 >> 16u) & 255u)
    );

    if ((d28 & 255u) != 255u) {
        float3 b0 = raw_load3_f(raw_128, doff + 16u);
        float4 b1 = raw_load4_f(raw_128, doff + 32u);
        float  b2s = raw_load_f(raw_128, doff + 48u);
        float3 b2 = cross(b1.xyz, b0);
        float pz = 1.0f / (dot(ld, b0) * b2s);
        float2 p_uv = float2(
            mad(dot(ld, b2) * b1.w * pz, 0.5f, 0.5f),
            mad(dot(ld, b1.xyz) * b1.w * pz, -0.5f, 0.5f)
        );
        dec_col *= tex_384.SampleLevel(s2, float3(p_uv, float(d28 & 255u)), 0.0f).xyz;
    }

    // Quad-finite-difference SampleGrad matching WaveReadLaneAt (L11568..11600):
    uint qbase = lane_id & 0xfffffffcu;
    float2 u0 = float2(WaveReadLaneAt(q_uv.x, qbase),      WaveReadLaneAt(q_uv.y, qbase));
    float2 u1 = float2(WaveReadLaneAt(q_uv.x, qbase | 1u), WaveReadLaneAt(q_uv.y, qbase | 1u));
    float2 u2 = float2(WaveReadLaneAt(q_uv.x, qbase | 2u), WaveReadLaneAt(q_uv.y, qbase | 2u));
    float2 dx = u1 - u0;
    float2 dy = u2 - u0;
    float3 dtex = tex_2400.SampleGrad(s6, q_uv, dx, dy).xyz;
    float  dalpha = tex_1728.SampleGrad(s6, q_uv, dx, dy).x;
    dec_col *= dtex * dalpha;

    bool use_sss = (mat_type == 16u) && !valid_hit_mat && (trans_sss > 0.0f);
    float l_w = mad(use_sss ? (0.31830987f * diff_scale) : 0.31830987f, lut.x,
                    (use_sss ? (0.95492953f * trans_sss) : 0.0f) * lut.y);
    return (dec_col * (d56 * amb_fade)) * (base_w * l_w);
}

// Underwater caustic fog at hit surface prior to SkyGI1 (BB %12040..12239).
void eval_underwater_caustics_fog(
    float3 cam_rel_pos, float3 hit_world, float2 cam_xy, float3 view_dir, float3 gi_fade,
    uint hit_cell, bool valid_hit_mat,
    RawView raw_640, RawView raw_736, RawView cbv_3008, Texture2D<float4> tex_2240,
    inout float3 io_rad
) {
    float4 c1896 = raw_load4_f(raw_640, 1896u);
    float  c1864 = raw_load_f(raw_640, 1864u);
    float3 c2016 = raw_load3_f(raw_640, 2016u);
    float dist = length(cam_rel_pos);
    float att_w = saturate(mad(dist, c1896.x, c1896.y)) * saturate(mad(dist, c1896.z, c1896.w));
    io_rad += c2016 * (att_w * (valid_hit_mat ? 1.0f : 0.0f));

    if (hit_cell != 0u || c1864 <= 0.0f) return;

    float4 c2224 = raw_load4_f(cbv_3008, 2224u);
    float4 c2256 = raw_load4_f(cbv_3008, 2256u);
    float3 c2880 = raw_load4_f(cbv_3008, 2880u).yzw;
    float  c1868 = raw_load_f(raw_640, 1868u);
    float2 c1888 = raw_load2_f(raw_640, 1888u);
    float3 c1276 = raw_load3_f(raw_736, 1276u);

    float3 caus = tex_2240.SampleLevel(s0, mad(c2224.zw, hit_world.xy, c2224.xy), 0.0f).xyz;
    float s_z = saturate(view_dir.z);
    float depth_f = s_z * exp2(c1868 * log2(saturate(mad(hit_world.z, c1888.x, c1888.y))));
    float fade_f = 1.0f;
    if (c2256.z != -1.0f) {
        float t = saturate((c2256.z * length(hit_world.xy - c2256.xy) - c2256.w) / (1.0f - c2256.w));
        fade_f = mad(t * t, mad(-2.0f, t, 3.0f), 0.0001f);
    }
    float3 water_c = mad(caus, c1864 * att_w, c2880);
    io_rad += water_c * gi_fade * c1276 * (depth_f * fade_f);
}

// Volumetric fog cluster integration over 2 tiles x 32 slots (BB %12975..13352).
void eval_volumetric_fog_cluster(
    float3 ray_pt, float3 ray_step, float3 ray_end_offset, uint3 fog_dim,
    float2 vfog_c, Buffer<float4> buf_384, RawView cbv_2976, Texture3D<uint4> tex_2016,
    inout float3 io_scatter, inout float3 io_trans, inout float3 io_cloud_t
) {
    // 2 Z-slices at base fog voxel
    uint base_z = min(uint(ray_pt.z), fog_dim.z - 1u) * 2u;
    uint fx = min(uint(ray_pt.x), fog_dim.x - 1u);
    uint fy = min(uint(ray_pt.y), fog_dim.y - 1u);

    for (uint s = 0u; s < 2u; ++s) {
        uint word = tex_2016.Load(int4(fx, fy, base_z + s, 0)).x;
        uint wave_w = WaveActiveBitOr(word);
        while (wave_w != 0u) {
            uint bit = WaveReadLaneFirst(firstbitlow(wave_w));
            wave_w ^= (1u << (bit & 31u));
            uint idx = (s << 5u) + bit;

            float3 b_col = buf_384[(idx << 1u) | 1u].xyz;
            uint o9 = idx * 9u + 1443u;
            uint b0 = o9 << 4u;
            float3 pos_f = float3(raw_load_f(cbv_2976, b0), raw_load_f(cbv_2976, b0 + 4u), raw_load_f(cbv_2976, b0 + 8u));
            uint m_h = raw_load(cbv_2976, b0 + 16u);
            uint m_w = raw_load(cbv_2976, b0 + 24u);
            uint f_hdr = raw_load(cbv_2976, b0 + 28u);

            uint b5 = (idx * 9u + 1448u) << 4u;
            float3 r0 = float3(raw_load_f(cbv_2976, b5), raw_load_f(cbv_2976, b5 + 4u), raw_load_f(cbv_2976, b5 + 8u));
            float3 r1 = float3(raw_load_f(cbv_2976, b5 + 16u), raw_load_f(cbv_2976, b5 + 20u), raw_load_f(cbv_2976, b5 + 24u));
            float3 r2 = float3(raw_load_f(cbv_2976, b5 + 32u), raw_load_f(cbv_2976, b5 + 36u), raw_load_f(cbv_2976, b5 + 40u));
            float3 rp = float3(raw_load_f(cbv_2976, b5 + 48u), raw_load_f(cbv_2976, b5 + 52u), raw_load_f(cbv_2976, b5 + 56u));
            float4 rad_w = raw_load_f(cbv_2976, b5 + 60u).xxxx; // +60
            uint w_d = raw_load(cbv_2976, ((idx * 9u + 1447u) << 4u) + 12u);

            float3 d = ray_end_offset - pos_f;
            float3 q = float3(dot(r0, d), dot(r1, d), dot(r2, d));
            // Quadratic ray/box projective map (L14765..14783)
            float qa = (rp.z != 0.0f) ? rp.z : 9.9999997e-5f;
            float qb = mad(-rp.z, q.y, mad(rp.y, q.x, 1.0f));
            float t_f = (sqrt(max(0.0f, mad(4.0f * q.y, qa, qb * qb))) - qb) / (2.0f * qa);
            float u_x = q.x / mad(t_f, rp.z, 1.0f);
            float v_z = q.z / mad(rp.x, u_x, mad(t_f, rad_w.x, 1.0f));
            float inside = (((f_hdr >> 2u) & 1u) == 1u)
                         ? ((abs(v_z) < 1.0f && abs(t_f) < 1.0f && abs(u_x) < 1.0f) ? 1.0f : 0.0f)
                         : ((length(float3(t_f, u_x, v_z)) < 1.0f) ? 1.0f : 0.0f);
            float f_a = inside * 0.0039215689f * float(w_d & 255u);
            if ((f_hdr & 3u) != 0u) {
                io_scatter += b_col * f_a;
                io_trans *= (1.0f - f_a);
            }
        }
    }
}

// Evaluates one SkyGI aerial/cloud/volumetric segment [t_a .. t_b] (shared across SkyGI 1/2/3).
void eval_aerial_segment(
    float3 ray_orig, float3 ray_dir, float2 cam_xy, float t_a, float t_b,
    float sun_phase, float4 p_atm, float3 earth_ctr, float earth_r, float earth_r_inv,
    float inv_scale_h, float ray_mie_blend, float water_clip, float cld_fade,
    RawView cbv_512, RawView cbv_3008, RawView cbv_2944, RawView cbv_2976,
    RawView raw_640, RawView raw_544, RawView raw_736, RawView raw_832,
    Texture2D<float4> tex_1632, Texture2D<float4> tex_1472, Texture2D<float4> tex_1600,
    Texture2D<float4> tex_2144, Texture1D<float4> tex1d_2656,
    Texture2DArray<float4> tex_1568, Texture2DArray<float4> tex_1664,
    Texture3D<uint4> tex_2016, Buffer<float4> buf_384,
    inout float3 io_rad, inout float3 io_trans
) {
    float seg_len = t_b - t_a;
    float t_mid = mad(0.5f, seg_len, t_a);
    float3 p_mid = mad(t_mid, ray_dir, ray_orig);
    float3 p_rel = float3(p_mid.xy - cam_xy, p_mid.z + earth_ctr.z);
    float h = length(p_rel) - earth_ctr.z;

    float u_atm = exp2(0.5f * log2(saturate(0.00025f * h)));
    float3 a_ray = tex_1632.SampleLevel(s2, float2(u_atm, 0.375f), 0.0f).xyz;
    float3 a_abs = tex_1632.SampleLevel(s2, float2(u_atm, 0.125f), 0.0f).xyz;
    float3 a_mie = tex_1632.SampleLevel(s2, float2(u_atm, 0.625f), 0.0f).xyz;

    float3 r816  = raw_load3_f(cbv_3008, 816u);
    float3 r800  = raw_load3_f(cbv_3008, 800u);

    float ext_scale = saturate(ray_mie_blend);
    float3 tr_ext = (a_ray + a_abs + a_mie) * ext_scale;

    uint fog_dim_n = raw_load(cbv_2976, 23072u);
    float3 fog_scatter = float3(0.0f, 0.0f, 0.0f);
    float3 cld_t = float3(1.0f, 1.0f, 1.0f);
    if (fog_dim_n > 0u) {
        float half_r = max(1e-4f, 0.5f * raw_load_f(cbv_2976, 23076u));
        float3 uvw = saturate(mad((p_mid - ray_orig) / half_r, 0.5f, 0.5f)) * float(fog_dim_n);
        eval_volumetric_fog_cluster(
            uvw, ray_dir * seg_len, p_mid - ray_orig,
            uint3(fog_dim_n, fog_dim_n, fog_dim_n), float2(0.0f, 0.0f),
            buf_384, cbv_2976, tex_2016, fog_scatter, io_trans, cld_t);
    }

    // Cloud height layer + sky probe SH scattering (L14282..15358)
    float3 sc_col = a_ray + fog_scatter;
    if (h < raw_load_f(raw_736, 1756u)) {
        float c_top = eval_sun_cloud_layer(p_mid, cbv_512, raw_640, tex_2144);
        float4 t1472 = tex_1472.SampleLevel(s0, mad(raw_load2_f(cbv_3008, 528u), p_mid.xy, raw_load2_f(cbv_3008, 544u)), 0.0f);
        float3 t1600 = tex_1600.SampleLevel(s0, float2(saturate(h * inv_scale_h), 0.5f), 0.0f).xyz;
        float3 atm1d = tex1d_2656.SampleLevel(s2, exp2(0.25f * log2(0.00012500001f * h)), 0.0f).xyz;
        float2 sh_uv = mad(raw_load_f(raw_640, 1996u + 8u), ray_dir.xy, raw_load2_f(raw_640, 1996u));
        float3 t1568 = tex_1568.SampleLevel(s2, float3(sh_uv, 0.0f), 0.0f).xyz;
        float3 h_sh = eval_sh_sky_probe(tex_1664, raw_640, raw_544, ray_orig.xy, ray_dir);
        float cld_att = c_top * r800.x * t1472.w;
        sc_col = mad(r816 * atm1d, cld_att, mad(t1600 * t1568, h_sh * cld_fade, sc_col));
    }

    // Integrate optical depth over segment length:
    float3 exp_ext = exp2(-1.442695f * seg_len * tr_ext);
    float3 inv_ext = 1.0f / max(1e-6f, tr_ext);
    io_rad += io_trans * ((1.0f - exp_ext) * inv_ext * sc_col);
    io_trans *= exp_ext;
}

// Shared SkyGI + volumetric fog + aerial perspective + env cubemap fallback (SkyGI 1/2/3).
float3 eval_sky_gi_and_fog(
    float3 ray_orig, float3 ray_dir, float ray_dist, float2 cam_xy,
    float water_trans_dist, float water_att, uint hdr_flags, bool valid_hit_mat, bool sky_hit,
    RawView cbv_512, RawView cbv_3008, RawView cbv_2944, RawView cbv_2976,
    RawView raw_640, RawView raw_544, RawView raw_736, RawView raw_832, RawView raw_256,
    Texture2D<float4> tex_1632, Texture2D<float4> tex_1472, Texture2D<float4> tex_1600,
    Texture2D<float4> tex_2144, Texture1D<float4> tex1d_2656,
    Texture2DArray<float4> tex_1568, Texture2DArray<float4> tex_1664,
    Texture3D<uint4> tex_2016, Buffer<float4> buf_384,
    TextureCube<float4> tex_2272, TextureCube<float4> tex_2624,
    out float3 out_trans
) {
    out_trans = float3(1.0f, 1.0f, 1.0f);
    if ((hdr_flags & 32u) == 0u) return float3(0.0f, 0.0f, 0.0f);

    float4 r2928 = raw_load4_f(cbv_3008, 2928u);
    float dist_fade = saturate(mad(ray_dist, r2928.x, r2928.y)) * saturate(mad(length(ray_orig), r2928.z, r2928.w));
    if (dist_fade == 0.0f) return float3(0.0f, 0.0f, 0.0f);

    float4 r2320 = raw_load4_f(cbv_3008, 2320u);
    float3 r992  = raw_load3_f(cbv_3008, 992u);
    float4 p32   = raw_load4_f(cbv_2944, 32u);
    float  t0    = 0.0f;
    float  t1    = min(ray_dist, raw_load_f(cbv_3008, 2048u + 8u));
    float3 rad   = float3(0.0f, 0.0f, 0.0f);
    float3 trans = float3(1.0f, 1.0f, 1.0f);

    if (t1 > t0) {
        float3 c_ctr = raw_load3_f(cbv_2944, 224u);
        float  s_b   = min(t1, t0 + 200.0f);
        eval_aerial_segment(ray_orig, ray_dir, cam_xy, t0, s_b, 0.0f, p32, c_ctr, r2320.z, r992.z,
                            1.0f, 1.0f, r2320.w, dist_fade,
                            cbv_512, cbv_3008, cbv_2944, cbv_2976, raw_640, raw_544, raw_736, raw_832,
                            tex_1632, tex_1472, tex_1600, tex_2144, tex1d_2656, tex_1568, tex_1664, tex_2016, buf_384,
                            rad, trans);
        if (t1 > t0 + 200.0f) {
            eval_aerial_segment(ray_orig, ray_dir, cam_xy, t0 + 200.0f, t1, 0.0f, p32, c_ctr, r2320.z, r992.z,
                                1.0f, 1.0f, r2320.w, dist_fade,
                                cbv_512, cbv_3008, cbv_2944, cbv_2976, raw_640, raw_544, raw_736, raw_832,
                                tex_1632, tex_1472, tex_1600, tex_2144, tex1d_2656, tex_1568, tex_1664, tex_2016, buf_384,
                                rad, trans);
        }
    }

    rad *= dist_fade;
    trans = mad(trans - 1.0f, dist_fade, 1.0f);

    float2 env_fade = raw_load2_f(cbv_3008, 2576u);
    float env_gain = max(0.05f, saturate(mad(ray_dist, env_fade.x, env_fade.y)));
    rad *= env_gain;
    trans *= env_gain;

    float max_env_d = abs(raw_load_f(cbv_3008, 2160u));
    if (length(ray_orig) < max_env_d && any(trans > 0.0f)) {
        float3 env0 = tex_2272.SampleLevel(s2, float3(ray_dir.x, ray_dir.y, ray_dir.z), 0.0f).xyz;
        float3 env1 = tex_2624.SampleLevel(s2, float3(ray_dir.x, ray_dir.y, ray_dir.z), 0.0f).xyz;
        float env_s = raw_load_f(raw_544, 8u);
        rad = mad(env0 * env_s, trans, env1 * env_s * rad);
    }

    out_trans = trans;
    return rad;
}

// Simplified primary directional sun (Primary 2 & 3, NO CSM) shared cleanly across Stage 2 & Stage 3.
float3 eval_primary_sky_sun(
    float3 world_pos, float3 cam_rel_pos, float3 normal, float3 surf_albedo,
    float water_att, bool sky_vis_flag, bool valid_hit_mat, bool sky_hit,
    RawView cbv_512, RawView cbv_32, RawView cbv_3008, RawView cbv_3072,
    RawView raw_640, RawView raw_736, RawView raw_832,
    Texture2D<float4> tex_2144, Texture1D<float4> tex1d_2656, Texture2D<float4> tex_1920,
    Texture2D<float4> tex_2112, Texture2D<float4> tex_1504,
    Texture2D<float4> tex_2720, Texture2D<float4> tex_1408,
    out float3 out_sun, out float3 out_amb
) {
    uint atm_f;
    eval_cloud_sun_atm(cam_rel_pos, cbv_3008, cbv_3072, tex_2112, tex_1504, tex_2720, tex_1408,
                       out_sun, out_amb, atm_f);
    if (!sky_vis_flag || !valid_hit_mat) return float3(0.0f, 0.0f, 0.0f);

    float cld = eval_sun_cloud_layer(world_pos, cbv_512, raw_640, tex_2144);
    float3 s_dir = raw_load3_f(cbv_32, 288u);
    float4 c316 = raw_load4_f(cbv_32, 316u);
    float2 c332 = raw_load2_f(cbv_32, 332u);
    float3 atm_t = tex1d_2656.SampleLevel(s2, exp2(0.25f * log2(0.00012500001f * length(cam_rel_pos))), 0.0f).xyz;
    float neg_ndot = -dot(s_dir, normal);
    float s_ndot = (neg_ndot < 0.0f) ? -sqrt(abs(neg_ndot)) : sqrt(abs(neg_ndot));
    float2 lut = tex_1920.SampleLevel(s2, float2(mad(s_ndot, 0.5f, 0.5f), 1.0f), 0.0f).xy;
    float sky_f = sky_hit ? 1.0f : 0.0f;
    float3 sss_gain = mad(float3(c316.w, c332.x, c332.y) - 1.0f, sky_f, 1.0f);
    return (cld * water_att * raw_load_f(raw_640, 1808u) * raw_load_f(raw_832, 180u))
         * surf_albedo * c316.xyz * atm_t * sss_gain * (0.31830987f * lut.x);
}

// Diffuse-only local light loop (Lights 2 / Lights 3 / Lights 4, Stage 2 & Stage 3).
float3 eval_lights_diffuse(
    GiCellInfo gi_cell,
    float3 world_pos, float3 normal, float3 view_dir, float rough_sss,
    bool has_sss, bool sky_hit, bool no_env_map, bool valid_hit_mat,
    RawView raw_800, RawView raw_864, RawView raw_640, RawView raw_0,
    Buffer<uint4> buf_992, Texture2D<float4> tex_1920
) {
    if (gi_cell.cell < 0 || !gi_cell.has_lights) return float3(0.0f, 0.0f, 0.0f);
    bool mask_8190 = (gi_cell.cell == 8190);
    bool mask_8189 = (gi_cell.cell == 8189);
    float min_r2 = max(0.0001f, 4.9999999e-5f * rough_sss);
    float r_q = 0.25f * rough_sss;
    float3 rad = float3(0.0f, 0.0f, 0.0f);

    for (uint g = 0u; g < 8u; ++g) {
        uint mask = (g == 0u) ? gi_cell.hdr0
                  : ((((gi_cell.hdr1 >> ((g - 1u) & 31u)) & 1u) != 0u) ? buf_992[(uint)gi_cell.cell * 8u + g].x : 0u);
        uint wave_m = WaveActiveBitOr(mask);
        uint base_idx = (g << 5u) - 8u;
        while (wave_m != 0u) {
            uint b = WaveReadLaneFirst(firstbitlow(wave_m));
            uint b_bit = 1u << (b & 31u);
            wave_m ^= b_bit;
            if ((mask & b_bit) == 0u) continue;

            uint lo = (base_idx + b) << 9u;
            float3 l_pos = raw_load3_f(raw_800, lo);
            uint   w12   = raw_load(raw_800, lo + 12u);
            uint   w16   = raw_load(raw_800, lo + 16u);
            uint   w24   = raw_load(raw_800, lo + 24u);
            uint   w44   = raw_load(raw_800, lo + 44u);
            if ((w24 & 0x20000u) != 0u) continue;
            uint2 w104 = raw_load2(raw_800, lo + 104u);
            if ((w104.y & 1u) != 0u) continue;

            float3 d = l_pos - world_pos;
            float dist2 = dot(d, d);
            float3 L = d * rsqrt(dist2);
            float falloff = eval_light_falloff_core(
                lo, w16, w24, w44, d, min_r2,
                (uint)gi_cell.cell, w104.x >> 16u, valid_hit_mat, sky_hit,
                mask_8190, mask_8189, no_env_map, 0.0f, false, raw_800, raw_0);
            if (falloff == 0.0f) continue;

            uint sh_idx = (w16 >> 9u) & 511u;
            float sh_v = 1.0f;
            if (sh_idx != 511u) {
                sh_v = eval_local_shadow(sh_idx, lo, world_pos, normal, L,
                                         (dot(normal, L) <= 0.0f) && has_sss, raw_800, raw_0, raw_640);
            }
            uint w96 = raw_load(raw_800, lo + 96u);
            falloff *= mad((sh_v - 1.0f) * 0.0039215689f, float(w96 >> 24u), 1.0f);
            if (falloff == 0.0f) continue;

            float4 w48 = raw_load4(raw_800, lo + 48u);
            float4 w80 = raw_load4(raw_800, lo + 80u);
            float r2 = f16tof32(w44); r2 *= r2;
            float a_fac = r2 / (dist2 + r_q);
            float nv = dot(view_dir, L);
            float s_nd = (nv < 0.0f) ? -sqrt(abs(nv)) : sqrt(abs(nv));
            float rough_g = sqrt(saturate(mad(0.01010101f, rsqrt(a_fac), -0.01010101f)));
            float lut_y = tex_1920.SampleLevel(s2, float2(mad(s_nd, 0.5f, 0.5f), rough_g), 0.0f).y;

            float d_atten = saturate(mad(dist2, f16tof32(w48.w), asfloat(w48.z)));
            float inv_d_sq = f16tof32(w12) * dist2;
            float dist_w = saturate(1.0f - inv_d_sq * inv_d_sq);
            float4 pal = raw_load4_f(raw_864, (w16 & 511u) << 4u);
            rad += (pal.xyz * pal.w) * (asfloat(w80.z) * a_fac * dist_w * dist_w * falloff * d_atten * lut_y * 0.31830987f);
        }
    }
    return rad;
}

// Stage 3 shared water normal-map ripple bilinear probe + reflection cubemap blend (BB %21605..21934 & %26700..27091).
void eval_water_ripple_cube(
    float3 refl_dir, float2 sample_xy, float fade_r,
    RawView cbv_3008, RawView raw_544,
    Texture2D<float4> tex_2176, TextureCube<float4> tex_2880,
    inout float3 io_rad
) {
    float3 rcol = float3(0.0f, 0.0f, 0.0f);
    uint tex_w = raw_load(cbv_3008, 2768u + 12u);
    float tile_sz = raw_load_f(cbv_3008, 2784u);
    float w_f = float(tex_w);
    float w_lim = tile_sz * mad(1.0f / w_f, 0.5f, 1.0f);

    if (all(abs(sample_xy) <= w_lim) && tex_w > 0u) {
        float2 gx = mad(w_f, mad(sample_xy, 1.0f / tile_sz, 1.0f), -0.5f);
        float2 fx = min(frac(gx), 0.99999994f);
        int2 ix0 = ((int2(floor(gx)) % int(tex_w)) + int(tex_w)) % int(tex_w);
        int2 ix1 = (ix0 + 1) % int(tex_w);
        float2 inv_w = float2(1.0f / w_f, 1.0f / w_f);
        float2 p0 = (float2(ix0) + 0.5f) * inv_w;
        float2 p1 = (float2(ix1) + 0.5f) * inv_w;

        float3 s00 = tex_2176.SampleLevel(s2, float2(p0.x, p0.y), 0.0f).xyz;
        float3 s10 = tex_2176.SampleLevel(s2, float2(p1.x, p0.y), 0.0f).xyz;
        float3 s01 = tex_2176.SampleLevel(s2, float2(p0.x, p1.y), 0.0f).xyz;
        float3 s11 = tex_2176.SampleLevel(s2, float2(p1.x, p1.y), 0.0f).xyz;

        float3 top = lerp(s00, s10, fx.x);
        float3 bot = lerp(s01, s11, fx.x);
        rcol = lerp(top, bot, fx.y) * raw_load_f(raw_544, 8u) * fade_r;
    }

    if (fade_r < 1.0f || all(rcol == 0.0f)) {
        float3 env_c = tex_2880.SampleLevel(s2, refl_dir, 0.0f).xyz * raw_load_f(raw_544, 8u);
        rcol = mad(env_c, 1.0f - fade_r, rcol);
    }
    io_rad = rcol;
}

[WaveSize(32)]
[numthreads(32, 1, 1)]
void main(uint3 gid : SV_GroupID, uint lane_id : SV_GroupThreadID)
{
    uint t0_base = ud[1].x;
    uint t1_base = ud[1].y;
    uint global_tid = ((gid.x + ud[1].w) << 5u) + lane_id;

    RWBuffer<uint4> uav_480_buf = load_uav_ubuf(t1_base, 480u);
    if (global_tid >= uav_480_buf[19].x) return;

    Buffer<uint4> buf_t1_0   = load_srv_ubuf(t1_base, 0u);
    RawView       cbv_t1_576 = resolve_cbv(t1_base, 576u);
    Buffer<uint4> buf_t0_704 = load_srv_ubuf(t0_base, 704u);
    Buffer<uint4> buf_t0_64  = load_srv_ubuf(t0_base, 64u);

    uint2 pix_packed = buf_t1_0[global_tid].xy;
    uint  idx0 = pix_packed.x;
    uint  idx1 = pix_packed.y;

    uint stride_w = raw_load4(cbv_t1_576, 16u).y;
    uint3 c_576_80 = raw_load3(cbv_t1_576, 80u);
    int  flags_104 = int(c_576_80.y);
    uint frame_id  = c_576_80.z;

    uint val_704 = buf_t0_704[idx0].x;
    uint val_64  = buf_t0_64[idx1].x;
    if (val_704 == 0xffffffffu || val_64 == 0xffffffffu || flags_104 < 0 || (((val_704 | val_64) & 0x20000000u) != 0u)) {
        return;
    }

    uint idx0_mod = idx0 % stride_w;
    uint idx0_div = idx0 / stride_w;
    uint idx1_mod = idx1 % stride_w;
    uint tile_x   = val_64 & 127u;
    uint tile_y   = (val_64 >> 7u) & 1023u;
    uint2 px_coord = uint2(idx0_mod + (tile_x * 10u + 1u), idx1_mod + (tile_y * 10u + 1u));
    uint low_17_0 = val_704 & 131071u;
    uint low_17_1 = val_64  & 131071u;

    RawView raw_640    = resolve_raw(t0_base, 640u);
    RawView cbv_t1_544 = resolve_cbv(t1_base, 544u);
    RawView raw_544    = resolve_raw(t0_base, 544u);

    float4 cb1_576_0 = raw_load4_f(cbv_t1_576, 0u);
    float3 cam_pos   = raw_load3_f(cbv_t1_544, 192u + ((idx1 / stride_w) << 4u));
    uint2  dim_xy_z  = raw_load2(raw_640, 1420u);
    float  clip_sxy  = raw_load_f(raw_640, 1440u + ((idx1 / stride_w) << 4u));
    float4 clip_ctr  = raw_load4_f(raw_640, 1508u + ((idx1 / stride_w) << 4u));

    uint dim_xy = dim_xy_z.x;
    uint dim_z  = dim_xy_z.y;
    uint dim_slice = dim_xy * dim_z;
    uint cz = idx1_mod / dim_slice;
    uint cy = (idx1_mod / dim_z) % dim_xy;
    uint cx = idx1_mod % dim_z;

    // Sample world coordinate & view-jitter oct direction (L438..735)
    float3 sample_w = mad(float3(clip_sxy, clip_sxy, clip_ctr.w),
                          mad(float3((float(cz) + 0.5f) / float(dim_xy),
                                     (float(cy) + 0.5f) / float(dim_xy),
                                     (float(cx) + 0.5f) / float(dim_z)), 2.0f, -1.0f),
                          clip_ctr.xyz) - 0.25f;

    // 4-round frame hash + oct concentric ray jitter matching Phase 0 (L349..735):
    uint h0 = (low_17_0 * 0x915f77f5u) + (((frame_id * 0x915f77f5u + 1013904223u) * 0x915f77f5u)) + 1013904223u;
    uint h1 = prng_step(h0);
    uint h2 = prng_step(h1);
    float3 jit = oct_concentric_decode(
        float(h1 & 0xffffu) * 1.5258789e-5f,
        float(h2 & 0xffffu) * 1.5258789e-5f);
    float3 r_dir = normalize(mad(jit, 1e-4f, sample_w - cam_pos));

    // Load packed pixel record from BUF_t1_224 (6 words per pixel-probe entry)
    Buffer<uint4> buf_t1_224 = load_srv_ubuf(t1_base, 224u);
    uint p224_base = 6u * ((low_17_1 << 6u) | ((val_704 & 0x1ffe0000u) >> 12u)); // 6 * pix_idx
    uint w0 = buf_t1_224[p224_base + 0u].x;
    uint w1 = buf_t1_224[p224_base + 1u].x;
    uint w2 = buf_t1_224[p224_base + 2u].x;
    uint w3 = buf_t1_224[p224_base + 3u].x;
    uint w4 = buf_t1_224[p224_base + 4u].x;
    uint w5 = buf_t1_224[p224_base + 5u].x;

    bool is_surface_hit = (w0 & 1u) != 0u;
    uint packed_norm = (w3 << 24u) | (w2 << 16u) | (w1 << 8u) | w0;
    float3 normal = float3(
        f16tof32((packed_norm >> 7u)  & 32736u),
        f16tof32((packed_norm >> 17u) & 32736u),
        f16tof32((w1 << 3u)           & 32736u)
    );
    if (!is_surface_hit) {
        Texture2D<float4> tex_t1_288 = load_srv_t2d(t1_base, 288u);
        float4 t288 = tex_t1_288.Load(int3(px_coord, 0));
        normal = normalize(mad(float3(t288.x, t288.y, 0.0f), 2.0f, -1.0f));
    }

    uint hit_cell = (w4 & 63u) | ((w5 << 6u) & 8128u);
    bool has_sss  = ((w4 >> 6u) & 1u) == 1u;
    bool valid_hit_mat = (hit_cell != 0u) && (hit_cell != 8189u);
    bool mask_8190 = (hit_cell == 8190u);

    if (is_surface_hit && all(normal == 0.0f)) {
        // Early-exit contrast path (%758 -> %27210)
        return;
    }

    float hit_t = length(sample_w - cam_pos);
    float rough_sss = max(0.0f, raw_load_f(raw_544, 8u) * float((packed_norm >> 17u) & 31u));
    float water_trans_dist = 0.0f;
    float water_att = 1.0f;

    // Shared descriptors resolved once per wave
    RawView cbv_512   = resolve_cbv(t1_base, 512u);
    RawView cbv_32    = resolve_cbv(t1_base, 32u);
    RawView cbv_3008  = resolve_cbv(t0_base, 3008u);
    RawView cbv_3072  = resolve_cbv(t0_base, 3072u);
    RawView cbv_2944  = resolve_cbv(t0_base, 2944u);
    RawView cbv_2976  = resolve_cbv(t0_base, 2976u);
    RawView raw_736   = resolve_raw(t0_base, 736u);
    RawView raw_832   = resolve_raw(t0_base, 832u);
    RawView raw_1152  = resolve_raw(t0_base, 1152u);
    RawView raw_192   = resolve_raw(t0_base, 192u);
    RawView raw_1024  = resolve_raw(t0_base, 1024u);
    RawView raw_800   = resolve_raw(t0_base, 800u);
    RawView raw_864   = resolve_raw(t0_base, 864u);
    RawView raw_0     = resolve_raw(t0_base, 0u);
    RawView raw_448   = resolve_raw(t0_base, 448u);
    RawView raw_128   = resolve_raw(t0_base, 128u);
    RawView raw_256   = resolve_raw(t1_base, 256u);

    Buffer<uint4>          buf_992  = load_srv_ubuf(t0_base, 992u);
    Buffer<float4>         buf_cell_b = load_srv_buf(t1_base, 192u);
    Buffer<float4>         buf_cell_a = load_srv_buf(t1_base, 352u);
    Buffer<float4>         buf_ao   = load_srv_buf(t1_base, 480u);
    Buffer<float4>         buf_384  = load_srv_buf(t0_base, 384u);
    Texture2D<float4>      tex_1984 = load_srv_t2d(t0_base, 1984u);
    Texture2D<float4>      tex_2080 = load_srv_t2d(t0_base, 2080u);
    Texture2D<float4>      tex_2304 = load_srv_t2d(t0_base, 2304u);
    Texture2D<float4>      tex_2144 = load_srv_t2d(t0_base, 2144u);
    Texture2D<float4>      tex_1824 = load_srv_t2d(t0_base, 1824u);
    Texture2D<float4>      tex_1440 = load_srv_t2d(t0_base, 1440u);
    Texture2D<float4>      tex_1696 = load_srv_t2d(t0_base, 1696u);
    Texture1D<float4>      tex_2656 = load_srv_t1d(t0_base, 2656u);
    Texture2D<float4>      tex_1920 = load_srv_t2d(t0_base, 1920u);
    Texture2D<float4>      tex_2112 = load_srv_t2d(t0_base, 2112u);
    Texture2D<float4>      tex_1504 = load_srv_t2d(t0_base, 1504u);
    Texture2D<float4>      tex_2720 = load_srv_t2d(t0_base, 2720u);
    Texture2D<float4>      tex_1408 = load_srv_t2d(t0_base, 1408u);
    Texture2DArray<float4> tex_384  = load_srv_t2d_arr(t1_base, 384u);
    Texture2D<float4>      tex_2400 = load_srv_t2d(t0_base, 2400u);
    Texture2D<float4>      tex_1728 = load_srv_t2d(t0_base, 1728u);
    Texture2D<float4>      tex_2240 = load_srv_t2d(t0_base, 2240u);
    Texture2D<float4>      tex_1632 = load_srv_t2d(t0_base, 1632u);
    Texture2D<float4>      tex_1472 = load_srv_t2d(t0_base, 1472u);
    Texture2D<float4>      tex_1600 = load_srv_t2d(t0_base, 1600u);
    Texture2DArray<float4> tex_1568 = load_srv_t2d_arr(t0_base, 1568u);
    Texture2DArray<float4> tex_1664 = load_srv_t2d_arr(t0_base, 1664u);
    Texture3D<uint4>       tex_2016 = ResourceDescriptorHeap[min(table_word(t0_base, 2016u), VIEW_TITLE_LIMIT)];
    TextureCube<float4>    tex_2272 = load_srv_tcube(t0_base, 2272u);
    TextureCube<float4>    tex_2624 = load_srv_tcube(t0_base, 2624u);
    TextureCube<float4>    tex_2880 = load_srv_tcube(t0_base, 2880u);
    Texture2D<float4>      tex_2176 = load_srv_t2d(t0_base, 2176u);
    Texture2D<float4>      tex_1312 = load_srv_t2d(t0_base, 1312u);

    Texture2D<float4>      tex_1216 = load_srv_t2d(t0_base, 1216u);
    Texture2D<float4>      tex_2560 = load_srv_t2d(t0_base, 2560u);

    uint water_h_slot = raw_load(raw_640, 2028u);
    if (water_h_slot != 0u) {
        water_att = eval_water_absorption(cbv_3008, water_h_slot, sample_w.xy - cam_pos.xy, sample_w.z - cam_pos.z);
    }

    float3 final_rad = float3(0.0f, 0.0f, 0.0f);

    if (is_surface_hit) {
        // Path A: Surface reflection + GI/AO probes + Stage 1 (CSM, Lights 1/2, Decals, Caustics, SkyGI 1) + Stage 2 (Refraction/Lights 3)
        float3 refl_dir = reflect(r_dir, normal);
        float3 b1_rad, b1_pos, b1_dir, b1_f, b1_rnd;
        uint b1_cell, b1_mip1;
        brick_resolve_hit(raw_640, raw_544, cbv_t1_576, tex_2304, tex_1984, buf_cell_b,
                          sample_w, refl_dir, uint3(dim_xy, dim_z, 0u), 0u, h0,
                          hit_cell, false, mask_8190, false, valid_hit_mat,
                          b1_rad, b1_pos, b1_dir, b1_cell, b1_mip1, b1_f, b1_rnd);

        float3 gi1_rad, gi1_em;
        float  gi1_max_ndc;
        eval_brick_gi_probes(raw_640, raw_544, raw_1024, tex_1984, tex_2304, buf_cell_b, tex_1664,
                             sample_w, b1_pos, normal, cam_pos, normal,
                             uint3(dim_xy, dim_z, 0u), 0u, hit_cell,
                             false, mask_8190, valid_hit_mat, true, false, true, water_att, b1_rnd,
                             gi1_rad, gi1_em, gi1_max_ndc);

        float ao2 = eval_brick_ao_probes(raw_640, tex_2080, buf_cell_a, buf_ao,
                                         sample_w, b1_pos, normal,
                                         uint3(dim_xy, dim_z, 0u), 0u, hit_cell,
                                         false, mask_8190, valid_hit_mat, true, water_att, b1_rnd);
        float ao4 = eval_brick_ao_probes(raw_640, tex_2080, buf_cell_a, buf_ao,
                                         b1_pos, sample_w, -normal,
                                         uint3(dim_xy, dim_z, 0u), 0u, b1_cell,
                                         false, (b1_cell == 8190u), valid_hit_mat, true, water_att, b1_rnd);

        // BB %6939..7138 exact surface/material fade decode (TEX_t0_1216 + TEX_t0_2560)
        float3 cam_rel = sample_w - cam_pos;
        float2 m_uv = mad(raw_load2_f(raw_736, 1756u + 4u), cam_rel.xy, raw_load2_f(raw_736, 1772u));
        float m1216 = tex_1216.SampleLevel(s2, m_uv, 0.0f).x;
        float m2560 = tex_2560.SampleLevel(s2, m_uv, 0.0f).x;
        float3 r640_1960 = raw_load3_f(raw_640, 1960u);
        float  r640_1960_w = raw_load_f(raw_640, 1972u);
        float3 r640_1976 = raw_load3_f(raw_640, 1976u);
        float  r640_1976_w = raw_load_f(raw_640, 1988u);
        float3 r640_1944 = raw_load3_f(raw_640, 1944u);
        float  dist_fade_w = max(0.0f, 1.0f - saturate(mad(r640_1944.x, length(sample_w), r640_1944.y)));
        float3 f_col_b = mad(float3(r640_1976.x, r640_1976.y, r640_1960_w - r640_1960.x), dist_fade_w, float3(r640_1960.y, r640_1960.z, r640_1960.x));
        float  f_2560  = saturate(mad(-r640_1944.z, m2560, cam_rel.z - m1216 - r640_1976_w) / r640_1944.z);
        float3 gi_fade = mad((1.0f - f_col_b) * f_2560 + (f_col_b - 1.0f), saturate(m2560 * r640_1976.z), 1.0f);
        float3 albedo_p = gi_fade;
        float  diff_s = 1.0f, trans_s = has_sss ? 0.5f : 0.0f;
        float3 r_exp = float3(0.0f, 0.0f, 0.0f);

        // Stage 1: Primary 1 -> Lights 1 -> Decals -> Underwater Caustic Fog -> SkyGI 1 -> Primary 2 / Lights 2
        float3 prim1_rad, p_sun, p_amb;
        float  p_amb_fade;
        uint   atm_flags;
        GiCellInfo c1_cell;
        bool   p_sky_vis, p_sky_occ;

        eval_primary_csm(sample_w, cam_rel, normal, r_dir,
                         albedo_p, cb1_576_0.w, diff_s, trans_s, r_exp, 0u, has_sss, false, valid_hit_mat, !valid_hit_mat,
                         water_trans_dist, water_att, gi_fade, ao2, ao4, uint(flags_104),
                         cbv_512, cbv_32, cbv_3008, cbv_3072, raw_640, raw_736, raw_832, raw_1152, raw_192, buf_992,
                         tex_2144, tex_1824, tex_1440, tex_1696, tex_2656, tex_1920, tex_2112, tex_1504, tex_2720, tex_1408,
                         prim1_rad, p_sun, p_amb, p_amb_fade, atm_flags, c1_cell, p_sky_vis, p_sky_occ);

        float3 l1_rad = eval_lights_pbr(
            c1_cell, sample_w, normal, r_dir, p_amb, p_sun, p_amb_fade, float2(0.0f, 0.0f),
            rough_sss, diff_s, trans_s, r_exp, water_trans_dist, water_att, 0u,
            has_sss, !valid_hit_mat, false, valid_hit_mat,
            raw_800, raw_864, raw_640, raw_0, buf_992, tex_1920);

        float3 dec_rad = eval_clustered_decals(
            sample_w, cam_pos, normal, r_dir, rough_sss, diff_s, trans_s, p_amb_fade,
            0u, valid_hit_mat, !valid_hit_mat, hit_cell,
            raw_736, raw_448, raw_128, tex_384, tex_1920, tex_2400, tex_1728, lane_id);

        float3 stage1_rad = prim1_rad + l1_rad + dec_rad + gi1_rad;
        eval_underwater_caustics_fog(cam_rel, sample_w, cam_pos.xy, r_dir, gi_fade,
                                     hit_cell, valid_hit_mat, raw_640, raw_736, cbv_3008, tex_2240, stage1_rad);

        float3 sky1_trans;
        float3 sky1_rad = eval_sky_gi_and_fog(
            sample_w, r_dir, hit_t, cam_pos.xy, water_trans_dist, water_att,
            uint(flags_104), valid_hit_mat, !valid_hit_mat,
            cbv_512, cbv_3008, cbv_2944, cbv_2976, raw_640, raw_544, raw_736, raw_832, raw_256,
            tex_1632, tex_1472, tex_1600, tex_2144, tex_2656, tex_1568, tex_1664, tex_2016, buf_384, tex_2272, tex_2624,
            sky1_trans);

        float3 s2_sun, s2_amb;
        float3 p2_rad = eval_primary_sky_sun(
            b1_pos, b1_pos - cam_pos, normal, albedo_p, water_att, p_sky_vis, valid_hit_mat, !valid_hit_mat,
            cbv_512, cbv_32, cbv_3008, cbv_3072, raw_640, raw_736, raw_832,
            tex_2144, tex_2656, tex_1920, tex_2112, tex_1504, tex_2720, tex_1408, s2_sun, s2_amb);

        GiCellInfo c2_cell = gi_cell_lookup(b1_pos, raw_640, buf_992, valid_hit_mat);
        float3 l2_rad = eval_lights_diffuse(
            c2_cell, b1_pos, normal, b1_dir, rough_sss, has_sss, !valid_hit_mat, false, valid_hit_mat,
            raw_800, raw_864, raw_640, raw_0, buf_992, tex_1920);

        stage1_rad = mad(stage1_rad + mad((p2_rad + l2_rad) * ao2, sky1_trans, sky1_rad), 1.0f, 0.0f);
        final_rad = stage1_rad;

        // Stage 2 (%16839..21289): Refraction / Water transmittance trace + SkyGI 2 + Lights 3 + Snell (1.15)
        if ((uint(flags_104) & 4194336u) != 0u && valid_hit_mat) {
            float3 s2_trans;
            float3 s2_rad = eval_sky_gi_and_fog(
                b1_pos, b1_dir, length(b1_pos - sample_w), cam_pos.xy, water_trans_dist, water_att,
                uint(flags_104), valid_hit_mat, !valid_hit_mat,
                cbv_512, cbv_3008, cbv_2944, cbv_2976, raw_640, raw_544, raw_736, raw_832, raw_256,
                tex_1632, tex_1472, tex_1600, tex_2144, tex_2656, tex_1568, tex_1664, tex_2016, buf_384, tex_2272, tex_2624,
                s2_trans);

            float3 s2b_sun, s2b_amb;
            float3 p2b_rad = eval_primary_sky_sun(
                b1_pos, b1_pos - cam_pos, normal, albedo_p, water_att, p_sky_vis, valid_hit_mat, !valid_hit_mat,
                cbv_512, cbv_32, cbv_3008, cbv_3072, raw_640, raw_736, raw_832,
                tex_2144, tex_2656, tex_1920, tex_2112, tex_1504, tex_2720, tex_1408, s2b_sun, s2b_amb);

            float3 l3_rad = eval_lights_diffuse(
                c2_cell, b1_pos, normal, b1_dir, rough_sss, has_sss, !valid_hit_mat, false, valid_hit_mat,
                raw_800, raw_864, raw_640, raw_0, buf_992, tex_1920);

            float cos_i = -r_dir.z;
            float sin2_t = 1.3225f * (1.0f - cos_i * cos_i);
            float f_w = mad(pow(1.0f - max(0.0001f, cos_i), 5.0f), -0.98f, 0.98f);
            float3 refr_col = mad(p2b_rad + l3_rad, s2_trans, s2_rad);
            if (sin2_t <= 1.0f) {
                final_rad = mad(refr_col, f_w, final_rad * (1.0f - f_w));
            }
        }
    } else {
        // Path B: Stage 3 (%21314..27138): Horizon plane + SkyGI 3 + Primary 3 + Lights 4 + Water ripple + Env Cube
        float3 cam_rel = sample_w - cam_pos;
        if (r_dir.z < 0.0f) {
            float t_p = max(0.0f, cam_rel.z) / (-r_dir.z);
            float2 p_uv = mad(raw_load2_f(raw_736, 1760u), cam_rel.xy + t_p * r_dir.xy, raw_load2_f(raw_736, 1772u));
            final_rad += tex_1312.SampleLevel(s2, p_uv, 0.0f).xyz * raw_load_f(raw_544, 8u);
        }

        float3 s3_trans;
        float3 s3_rad = eval_sky_gi_and_fog(
            sample_w, r_dir, 1000.0f, cam_pos.xy, water_trans_dist, water_att,
            uint(flags_104), valid_hit_mat, true,
            cbv_512, cbv_3008, cbv_2944, cbv_2976, raw_640, raw_544, raw_736, raw_832, raw_256,
            tex_1632, tex_1472, tex_1600, tex_2144, tex_2656, tex_1568, tex_1664, tex_2016, buf_384, tex_2272, tex_2624,
            s3_trans);

        float3 s3_sun, s3_amb;
        float3 p3_rad = eval_primary_sky_sun(
            sample_w, cam_rel, normal, float3(1.0f, 1.0f, 1.0f), water_att, true, valid_hit_mat, true,
            cbv_512, cbv_32, cbv_3008, cbv_3072, raw_640, raw_736, raw_832,
            tex_2144, tex_2656, tex_1920, tex_2112, tex_1504, tex_2720, tex_1408, s3_sun, s3_amb);

        GiCellInfo c3_cell = gi_cell_lookup(sample_w, raw_640, buf_992, valid_hit_mat);
        float3 l4_rad = eval_lights_diffuse(
            c3_cell, sample_w, normal, r_dir, rough_sss, has_sss, true, false, valid_hit_mat,
            raw_800, raw_864, raw_640, raw_0, buf_992, tex_1920);

        float3 sky_base = mad(p3_rad + l4_rad, s3_trans, s3_rad);
        float4 c328 = raw_load4_f(cbv_32, 328u);
        float  fade_r = saturate(0.02f * (length(cam_rel.xy) - 100.0f));
        float3 refl_dir = float3(r_dir.x, r_dir.y, -r_dir.z);
        float3 w_refl = float3(0.0f, 0.0f, 0.0f);
        eval_water_ripple_cube(refl_dir, cam_rel.xy, fade_r, cbv_3008, raw_544, tex_2176, tex_2880, w_refl);

        float nz_c = clamp(-r_dir.z, 0.0001f, 1.0f);
        float w_fres = mad(pow(1.0f - nz_c, 5.0f), 0.98f, 0.02f);
        final_rad += lerp(sky_base, w_refl * c328.xyz, w_fres);
    }

    // Tail: Luminance contrast check + Wave32 atomic compaction into UAV_t1_480_BAB / 448 / 416
    float cur_lum = mad(0.0721f, final_rad.z, mad(0.2125f, final_rad.x, 0.71539998f * final_rad.y));
    Texture2D<float4> tex_t1_320  = load_srv_t2d(t1_base, 320u);
    Texture2D<float4> tex_t0_1888 = load_srv_t2d(t0_base, 1888u);
    float3 ref_col = tex_t1_320.Load(int3(px_coord, 0)).xyz * raw_load_f(raw_544, 8u);
    float  exp_v   = tex_t0_1888.Load(int3(0, 0, 0)).x;
    float  ref_lum = mad(0.0721f, ref_col.z, mad(0.2125f, ref_col.x, 0.71539998f * ref_col.y));
    float  thresh  = raw_load4_f(cbv_t1_576, 528u).w;
    float  ratio   = (abs(cur_lum - ref_lum) * abs(exp_v)) / max(max(0.01f, cur_lum * exp_v), ref_lum * exp_v);
    bool   need_refine = (ratio >= thresh);

    if (need_refine) {
        uint wave_cnt = WaveActiveCountBits(true);
        uint lane_off = WavePrefixCountBits(true);
        uint base_out = 0u;
        if (WaveIsFirstLane()) {
            uint slot_480 = table_word(t1_base, 480u);
            RWByteAddressBuffer bab_480 = load_uav_bab(slot_480);
            uint bab_off = ((slot_480 >> 31u) != 0u) ? 72u : (72u + (slot_480 << 4u));
            bab_480.InterlockedAdd(bab_off, wave_cnt, base_out);
        }
        base_out = WaveReadLaneFirst(base_out);

        RWBuffer<uint4> uav_448 = load_uav_ubuf(t1_base, 448u);
        RWBuffer<uint4> uav_416 = load_uav_ubuf(t1_base, 416u);
        uint packed_idx = (idx0_mod & 0x0fffffffu) | ((idx0_div) << 29u);
        uav_448[base_out + lane_off] = uint4(packed_idx, low_17_0, packed_idx, packed_idx);
        uav_416[global_tid] = uint4(0xffffffffu, 0xffffffffu, 0xffffffffu, 0xffffffffu);
    }
}




