// Native NGX Frame Warp. Parameter contract adapted from chasmlol's MIT-licensed
// reflex2-framewarp-reshade/src/latewarp.cpp (see FRAMEWARP-LICENSE.txt).
use super::*;
use crate::dlss::{self, Map, NGX, succeeded};
use std::ffi::{CString, c_void};
use std::ptr::null_mut;

pub(super) static POSE: OnceLock<fn() -> Option<[i64; 3]>> = OnceLock::new();
pub(super) static LOOK: OnceLock<fn(Option<[i64; 3]>) -> Option<[f32; 2]>> = OnceLock::new();
pub(super) static CURRENT: Mutex<Option<Inputs>> = Mutex::new(None);
static NEXT: Mutex<Option<Arc<Session>>> = Mutex::new(None);
static SESSION: Mutex<Option<Arc<Session>>> = Mutex::new(None);
static FAILED_WARP: AtomicBool = AtomicBool::new(false);
static SERIAL: AtomicU32 = AtomicU32::new(0);

pub(super) fn snapshot_pose() -> Option<[i64; 3]> {
    POSE.get().and_then(|f| f())
}

pub(super) fn available() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        std::env::var("VICTORY_FRAME_WARP").as_deref() != Ok("0")
            && std::env::var("VICTORY_REFLEX_WARP").as_deref() != Ok("0")
    })
        && !FAILED_WARP.load(Relaxed)
        && LOOK.get().is_some()
        && NGX.get().is_some()
}
pub(super) fn begin() {
    held(&NEXT).take();
}
pub(super) fn handoff(s: Option<Arc<Session>>) {
    *held(&NEXT) = s;
}

pub(super) struct Session {
    size: [u32; 2],
    format: DXGI_FORMAT,
    params: usize,
    handle: usize,
    pub(super) output: ID3D12Resource,
    input: Mutex<Option<ID3D12Resource>>,
}
impl Session {
    /// Lazily allocates a typed copy surface only when the present source
    /// format differs from the swapchain format (e.g. typeless).
    fn input_surface(&self) -> Option<ID3D12Resource> {
        let mut slot = held(&self.input);
        if let Some(tex) = slot.as_ref() {
            return Some(tex.clone());
        }
        let tex = surface(self.size, self.format, INPUT_REST)?;
        *slot = Some(tex.clone());
        Some(tex)
    }
}
impl Drop for Session {
    fn drop(&mut self) {
        if let Some(ngx) = NGX.get() {
            let _guard = dlss::lock();
            // SAFETY: command lists retain the session through their GPU fence.
            unsafe {
                (ngx.release)(self.handle as _);
                (ngx.destroy)(self.params as _);
            }
        }
    }
}
fn refused(what: &str, result: u32) {
    FAILED_WARP.store(true, Relaxed);
    tracing::warn!(
        what,
        result = format_args!("{result:#x}"),
        "Frame Warp: using original picture for this run"
    );
}
fn surface(
    size: [u32; 2],
    format: DXGI_FORMAT,
    state: D3D12_RESOURCE_STATES,
) -> Option<ID3D12Resource> {
    texture(
        &D3D12_RESOURCE_DESC {
            Dimension: D3D12_RESOURCE_DIMENSION_TEXTURE2D,
            Width: size[0].into(),
            Height: size[1],
            DepthOrArraySize: 1,
            MipLevels: 1,
            Format: format,
            SampleDesc: DXGI_SAMPLE_DESC {
                Count: 1,
                Quality: 0,
            },
            Flags: D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS,
            ..Default::default()
        },
        state,
    )
}
fn session(
    list: &ID3D12GraphicsCommandList,
    size: [u32; 2],
    format: DXGI_FORMAT,
) -> Option<Arc<Session>> {
    let mut slot = held(&SESSION);
    if let Some(s) = slot
        .as_ref()
        .filter(|s| s.size == size && s.format == format)
    {
        return Some(s.clone());
    }
    let ngx = NGX.get()?;
    let output = surface(size, format, PICTURE_REST)?;
    let mut params = null_mut();
    let mut handle = null_mut();
    {
        let _lock = dlss::lock();
        // SAFETY: NGX initialized on Ocean's device; both out pointers live through the call.
        unsafe {
            let rc = (ngx.allocate)(&mut params);
            if !succeeded(rc) || params.is_null() {
                refused("allocate", rc);
                return None;
            }
            let map = Map {
                params,
                layout: ngx.layout,
            };
            map.set_u32(c"Latewarp.Output.Width", size[0]);
            map.set_u32(c"Latewarp.Output.Height", size[1]);
            let rc = (ngx.create)(list.as_raw(), 15, params, &mut handle);
            if !succeeded(rc) || handle.is_null() {
                (ngx.destroy)(params);
                refused("create", rc);
                return None;
            }
        }
    }
    tracing::info!(?size, format = format.0, "Frame Warp: NGX 15 created");
    let made = Arc::new(Session {
        size,
        format,
        input: Mutex::new(None),
        output,
        params: params as usize,
        handle: handle as usize,
    });
    *slot = Some(made.clone());
    Some(made)
}

// Camera-local rotations. Positive x turns right; positive pitch looks up.
// Never translate the camera, predict from velocity, or replace gameplay input.
fn target(view: &View, delta: [f32; 2], fg: bool) -> Option<[[f32; 4]; 4]> {
    let [x, y] = delta;
    if !(x.is_finite() && y.is_finite()) || (x == 0. && y == 0.) {
        return None;
    }
    let radius = x.hypot(y);
    let scale = ((if fg { 0.012 } else { 0.035 }) / radius).min(1.) as f64;
    let (a, b) = (f64::from(x) * scale).sin_cos();
    let (c, d) = (f64::from(y) * scale).sin_cos();
    // Row-vector world-to-view, postmultiply by inverse of new basis.
    let turn = [
        [b, -a * c, -a * d, 0.],
        [0., d, -c, 0.],
        [a, b * c, b * d, 0.],
        [0., 0., 0., 1.],
    ];
    Some(single(&mul(&view.from_world, &turn)))
}
fn rect(map: &Map, slot: usize, [width, height]: [u32; 2]) {
    static KEYS: OnceLock<[[CString; 4]; 7]> = OnceLock::new();
    let names = KEYS.get_or_init(|| {
        [
            "HudlessColor",
            "Output",
            "Backbuffer",
            "UIColorAlpha",
            "Depth",
            "NoWarpMask",
            "MV",
        ]
        .map(|k| {
            ["Base.X", "Base.Y", "Width", "Height"]
                .map(|f| CString::new(format!("Latewarp.{k}.Subrect.{f}")).unwrap())
        })
    });
    for (name, v) in names[slot].iter().zip([0, 0, width, height]) {
        map.set_u32(name, v);
    }
}
#[allow(clippy::too_many_arguments)]
fn evaluate(
    s: &Session,
    list: &ID3D12GraphicsCommandList,
    color: &ID3D12Resource,
    depth: &ID3D12Resource,
    vectors: Option<(&ID3D12Resource, [u32; 2])>,
    render: [u32; 2],
    inverted: bool,
    view: &View,
    late: [[f32; 4]; 4],
) -> bool {
    let ngx = NGX.get().unwrap();
    let _guard = dlss::lock();
    let map = Map {
        params: s.params as _,
        layout: ngx.layout,
    };
    let projection = single(&view.to_clip);
    let rendered = single(&view.from_world);
    for name in [
        c"Latewarp.Backbuffer",
        c"Latewarp.UIColorAlpha",
        c"Latewarp.NoWarpMask",
    ] {
        map.set_resource(name, null_mut());
    }
    map.set_resource(c"Latewarp.HudlessColor", color.as_raw());
    map.set_resource(c"Depth", depth.as_raw());
    map.set_resource(c"Output", s.output.as_raw());
    for name in 0..4 {
        rect(&map, name, s.size)
    }
    rect(&map, 4, render);
    rect(&map, 5, [0, 0]);
    if let Some((mv, mv_size)) = vectors {
        map.set_resource(c"MotionVectors", mv.as_raw());
        rect(&map, 6, mv_size);
    } else {
        map.set_resource(c"MotionVectors", null_mut());
        rect(&map, 6, [0, 0]);
    }
    map.set_pointer(c"Latewarp.MatrixBuffer", std::ptr::null());
    for (key, m) in [
        (c"Latewarp.WorldToViewMatrix", &late),
        (c"Latewarp.ViewToClipMatrix", &projection),
        (c"Latewarp.PrevRenderedWorldToViewMatrix", &rendered),
        (c"Latewarp.PrevRenderedViewToClipMatrix", &projection),
    ] {
        map.set_pointer(key, m.as_ptr().cast());
    }
    map.set_u32(c"Latewarp.DepthInverted", u32::from(inverted));
    map.set_u32(c"Latewarp.EvalFlags", 0);
    map.set_u32(c"Latewarp.UsePremultiplyUIAlpha", 0);
    map.set_u32(c"Latewarp.IsRenderedFrame", 0);
    map.set_u32(
        c"Latewarp.FrameID",
        SERIAL.fetch_add(1, Relaxed).wrapping_add(1),
    );
    // SAFETY: serialized access, all resources held by the submitting list.
    unsafe {
        list.ResourceBarrier(&[transition(
            &s.output,
            PICTURE_REST,
            D3D12_RESOURCE_STATE_UNORDERED_ACCESS,
        )]);
        let rc = (ngx.evaluate)(
            list.as_raw(),
            s.handle as *const c_void,
            map.params,
            std::ptr::null(),
        );
        list.ResourceBarrier(&[transition(
            &s.output,
            D3D12_RESOURCE_STATE_UNORDERED_ACCESS,
            PICTURE_REST,
        )]);
        if !succeeded(rc) {
            refused("evaluate", rc);
            return false;
        }
    }
    true
}

fn motion_vectors(inputs: &Inputs) -> Option<(&ID3D12Resource, [u32; 2])> {
    let (w, h, _) = inputs.copies.made_for[1];
    let [mw, mh] = inputs.vectors_size;
    (mw > 0 && mh > 0 && u64::from(mw) <= w && mh <= h).then_some((&inputs.copies.vectors, [mw, mh]))
}

fn max_warp_px(fg: bool) -> f32 {
    if fg {
        // Pre-DLSS-G warp moves color ahead of engine vectors; keep conservative.
        return 4.0;
    }
    static MAX_PX: OnceLock<f32> = OnceLock::new();
    *MAX_PX.get_or_init(|| {
        std::env::var("VICTORY_FRAME_WARP_MAX_PX")
            .ok()
            .and_then(|v| v.trim().parse::<f32>().ok())
            .filter(|v| v.is_finite())
            .map_or(16.0, |v| v.clamp(1.0, 64.0))
    })
}

fn sample(inputs: &Inputs, view: &View, fg: bool, height: u32) -> Option<[[f32; 4]; 4]> {
    if !available() || inputs.reset || crate::overlay::shown() {
        return None;
    }
    let (w, h, _) = inputs.copies.made_for[0];
    if inputs.render[0] == 0
        || inputs.render[1] == 0
        || inputs.render[0] as u64 > w
        || inputs.render[1] > h
    {
        return None;
    }
    let delta = bounded_look(LOOK.get()?(inputs.look_pose)?, view.fov as f32, height, fg)?;
    target(view, delta, fg)
}

// Limit late rotation to a bounded display-pixel shift at the center.
fn bounded_look(mut delta: [f32; 2], fov: f32, height: u32, fg: bool) -> Option<[f32; 2]> {
    if height == 0 || !(0.0..std::f32::consts::PI).contains(&fov) {
        return None;
    }
    let limit = ((fov * 0.5).tan() * (2.0 * max_warp_px(fg)) / height as f32).atan();
    let length = delta[0].hypot(delta[1]);
    if !length.is_finite() || length == 0.0 {
        return None;
    }
    if length > limit {
        delta = delta.map(|v| v * (limit / length));
    }
    Some(delta)
}

// Pre-interpolation warp changes colour without changing the engine vectors.
// Only use it after a sustained run of healthy real and interpolated frames.
#[derive(Default)]
struct Pace {
    good: u32,
    slow: u32,
    last: Option<Instant>,
    checked: Option<Instant>,
    low_memory: bool,
}
impl Pace {
    fn ready(&mut self, reset: bool, generated: bool, elapsed: Duration) -> bool {
        if reset || !generated || elapsed >= Duration::from_millis(100) {
            self.good = 0;
            self.slow = 0;
        } else if elapsed > Duration::from_millis(40) {
            self.slow += 1;
            if self.good < 30 || self.slow >= 4 {
                self.good = 0;
            }
        } else {
            self.slow = 0;
            self.good = self.good.saturating_add(1);
        }
        self.good >= 30 && !self.low_memory
    }
}
static GENERATED_OK: AtomicBool = AtomicBool::new(false);
pub(super) fn generated(ok: bool) {
    GENERATED_OK.store(ok, Relaxed);
}
fn memory_reserve(size: [u32; 2]) -> u64 {
    // Allow room for the surfaces, NGX scratch and scene streaming.
    (u64::from(size[0]) * u64::from(size[1]))
        .saturating_mul(32)
        .saturating_add(256 << 20)
}
fn enough_memory(budget: u64, used: u64, size: [u32; 2]) -> bool {
    budget.saturating_sub(used) >= memory_reserve(size)
}
fn memory_recovered(budget: u64, used: u64, size: [u32; 2]) -> bool {
    budget.saturating_sub(used) >= memory_reserve(size).saturating_add(128 << 20)
}
pub(super) fn stable(host: &Host, reset: bool, size: [u32; 2]) -> bool {
    static PACE: OnceLock<Mutex<Pace>> = OnceLock::new();
    let mut pace = held(PACE.get_or_init(|| Mutex::new(Pace::default())));
    if !available() {
        return false;
    }
    let now = Instant::now();
    if pace.low_memory {
        if pace
            .checked
            .is_none_or(|t| now.saturating_duration_since(t) >= Duration::from_secs(5))
        {
            pace.checked = Some(now);
            if let Some([budget, used, _, _]) = host.video_memory()
                && (budget == 0 || memory_recovered(budget, used, size))
            {
                pace.low_memory = false;
                pace.good = 0;
                pace.slow = 0;
                pace.last = Some(now);
                tracing::info!(
                    budget_mb = budget >> 20,
                    used_mb = used >> 20,
                    "Frame Warp: VRAM pressure cleared; resuming before DLSS-G"
                );
            }
        }
        return false;
    }
    let elapsed = pace
        .last
        .replace(now)
        .map_or(Duration::MAX, |last| now.saturating_duration_since(last));
    let active = pace.good >= 30;
    let ready = pace.ready(reset, GENERATED_OK.swap(false, Relaxed), elapsed);
    if active && !ready {
        tracing::info!("Frame Warp: paused for camera reset or uneven frame pacing");
    }
    if pace
        .checked
        .is_none_or(|t| now.saturating_duration_since(t) >= Duration::from_secs(1))
        || (ready && !active)
    {
        pace.checked = Some(now);
        if let Some([budget, used, _, _]) = host.video_memory()
            && budget != 0
            && !enough_memory(budget, used, size)
        {
            pace.low_memory = true;
            tracing::warn!(
                budget_mb = budget >> 20,
                used_mb = used >> 20,
                "Frame Warp: paused before DLSS-G due to VRAM pressure (will retry when headroom returns)"
            );
            // In-flight submissions keep their own references until retirement.
            held(&SESSION).take();
            return false;
        }
    }
    ready
}
pub(super) fn record(
    list: &ID3D12GraphicsCommandList,
    color: &ID3D12Resource,
    rest: D3D12_RESOURCE_STATES,
    inputs: &Inputs,
    view: &View,
    size: [u32; 2],
    format: DXGI_FORMAT,
    fg: bool,
) -> Option<Arc<Session>> {
    let late = sample(inputs, view, fg, size[1])?;
    let s = session(list, size, format)?;
    // SAFETY: captured HUD-less plane, restored before tagging it for Streamline.
    unsafe { list.ResourceBarrier(&[transition(color, rest, INPUT_REST)]) }
    let ok = evaluate(
        &s,
        list,
        color,
        &inputs.copies.depth,
        motion_vectors(inputs),
        inputs.render,
        inputs.depth_inverted,
        view,
        late,
    );
    unsafe { list.ResourceBarrier(&[transition(color, INPUT_REST, rest)]) }
    if !ok {
        return None;
    }
    static FIRST: AtomicBool = AtomicBool::new(true);
    if FIRST.swap(false, Relaxed) {
        tracing::info!("Frame Warp: recorded on base picture before DLSS-G");
    }
    Some(s)
}

pub(crate) fn present(
    copy: &HostList,
    shown: &crate::resource::HostTexture,
    format: DXGI_FORMAT,
    plain: bool,
) -> Option<ID3D12Resource> {
    let inputs = held(&CURRENT).take();
    if let Some(s) = held(&NEXT).take() {
        let output = s.output.clone();
        copy.hold(Box::new(s));
        return Some(output);
    }
    if plain || generated_each() != 0 {
        return None;
    }
    let inputs = inputs?;
    let view = View::of(inputs.camera.as_ref()?, &inputs)?;
    // SAFETY: live present source.
    let desc = unsafe { shown.texture.GetDesc() };
    if desc.MipLevels != 1 || desc.DepthOrArraySize != 1 || desc.SampleDesc.Count != 1 {
        return None;
    }
    let list = &copy.list;
    let late = sample(&inputs, &view, false, desc.Height)?;
    let s = session(list, [desc.Width as u32, desc.Height], format)?;
    copy.hold(Box::new((inputs.copies.clone(), s.clone())));
    copy.keep(&shown.texture);
    let mv = motion_vectors(&inputs);
    if desc.Format == format {
        // Same typed format as swapchain: read `shown.texture` directly under
        // shader-resource layout, avoiding a full-resolution copy.
        let (read, unread) = crate::barriers::bracket(shown, crate::barriers::ACCESS_SHADER_RESOURCE);
        crate::barriers::record_textures(list, &read);
        let ok = evaluate(
            &s,
            list,
            &shown.texture,
            &inputs.copies.depth,
            mv,
            inputs.render,
            inputs.depth_inverted,
            &view,
            late,
        );
        crate::barriers::record_textures(list, &unread);
        if !ok {
            return None;
        }
    } else {
        let input = s.input_surface()?;
        let (read, unread) = crate::barriers::bracket(shown, crate::barriers::ACCESS_COPY_SOURCE);
        crate::barriers::record_textures(list, &read);
        // SAFETY: typed copy in the swap chain's format family, same dimensions.
        unsafe {
            list.ResourceBarrier(&[transition(
                &input,
                INPUT_REST,
                D3D12_RESOURCE_STATE_COPY_DEST,
            )]);
            list.CopyResource(&input, &shown.texture);
            list.ResourceBarrier(&[transition(
                &input,
                D3D12_RESOURCE_STATE_COPY_DEST,
                INPUT_REST,
            )]);
        }
        crate::barriers::record_textures(list, &unread);
        if !evaluate(
            &s,
            list,
            &input,
            &inputs.copies.depth,
            mv,
            inputs.render,
            inputs.depth_inverted,
            &view,
            late,
        ) {
            return None;
        }
    }
    static FIRST: AtomicBool = AtomicBool::new(true);
    if FIRST.swap(false, Relaxed) {
        tracing::info!("Frame Warp: recorded before interface composition");
    }
    Some(s.output.clone())
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows::Win32::Graphics::Dxgi::Common::*;
    fn view() -> View {
        let id = std::array::from_fn(|i| std::array::from_fn(|j| if i == j { 1. } else { 0. }));
        let clip = [
            [0.9, 0., 0., 0.],
            [0., 1.6, 0., 0.],
            [0., 0., 0.0001, -1.],
            [0., 0., 0.10001, 0.],
        ];
        View {
            to_world: id,
            from_world: id,
            to_clip: clip,
            from_clip: id,
            near: 0.1,
            far: 1000.,
            fov: 1.117,
            aspect: 16. / 9.,
        }
    }
    #[test]
    fn after_load_and_generator_stall() {
        let mut p = Pace::default();
        let dt = Duration::from_millis(16);
        for _ in 0..29 {
            assert!(!p.ready(false, true, dt));
        }
        assert!(p.ready(false, true, dt));
        assert!(!p.ready(true, true, dt));
        for _ in 0..30 {
            p.ready(false, true, dt);
        }
        assert!(!p.ready(false, false, dt));
        for _ in 0..30 {
            p.ready(false, true, dt);
        }
        // 33 ms (~30 FPS RT Ultra) stays healthy; 45 ms (>40 ms) trips after 4 frames.
        for _ in 0..4 {
            assert!(p.ready(false, true, Duration::from_millis(33)));
        }
        for _ in 0..4 {
            p.ready(false, true, Duration::from_millis(45));
        }
        assert!(!p.ready(false, true, dt));
        assert!(!p.ready(false, true, Duration::from_secs(2)));
    }
    #[test]
    fn loaded_save_budget() {
        assert!(!enough_memory(11012 << 20, 11281 << 20, [3840, 2160]));
        assert!(!enough_memory(11012 << 20, 10900 << 20, [3840, 2160]));
        assert!(enough_memory(11012 << 20, 9800 << 20, [3840, 2160]));
        // Hysteresis requires +128 MiB extra headroom before resuming.
        let reserve = memory_reserve([2560, 1440]);
        assert!(enough_memory(reserve + (64 << 20), 0, [2560, 1440]));
        assert!(!memory_recovered(reserve + (64 << 20), 0, [2560, 1440]));
        assert!(memory_recovered(reserve + (128 << 20), 0, [2560, 1440]));
    }
    #[test]
    fn limit_look_at_display_size() {
        for (fg, expected) in [(false, max_warp_px(false)), (true, 4.0)] {
            for h in [720, 1080, 1440, 2160] {
                let [x, y] = bounded_look([0.3, -0.4], 1.117, h, fg).unwrap();
                let shift = x.hypot(y).tan() * h as f32 / (2.0 * (1.117_f32 * 0.5).tan());
                assert!((shift - expected).abs() < 0.001 && x > 0. && y < 0.);
            }
        }
        assert!(bounded_look([1., 0.], 1., 0, false).is_none());
        assert!(bounded_look([f32::NAN, 0.], 1., 1440, false).is_none());
        assert_eq!(bounded_look([0.0001, 0.], 1., 1440, false), Some([0.0001, 0.]));
    }
    #[test]
    fn no_warp_on_idle_or_invalid() {
        assert!(target(&view(), [0., 0.], false).is_none());
        assert!(target(&view(), [f32::NAN, 0.], true).is_none());
    }
    #[test]
    fn right_and_up_move_the_old_center_left_and_down() {
        let m = target(&view(), [0.3, 0.2], true).unwrap();
        assert!(m[2][0] > 0. && m[2][1] > 0. && m[2][0].hypot(m[2][1]) <= 0.01201);
        for r in &m[..3] {
            assert!((r.iter().map(|x| x * x).sum::<f32>() - 1.).abs() < 1e-5);
        }
    }
    #[test]
    #[ignore = "requires NVIDIA NGX and the signed Frame Warp model"]
    fn native_warp() {
        println!("{}", dlss::prepare().unwrap());
        let host = crate::host::host().unwrap();
        let size = [2560, 1440];
        let render = [1712, 960];
        let list = host.new_list().unwrap();
        let depth = surface(render, DXGI_FORMAT_R32_FLOAT, INPUT_REST).unwrap();
        let mv = surface(render, DXGI_FORMAT_R16G16_FLOAT, INPUT_REST).unwrap();
        let s = session(&list.list, size, DXGI_FORMAT_R8G8B8A8_UNORM).expect("NGX 15 create");
        let input = s.input_surface().expect("input surface");
        use windows::Win32::Graphics::Direct3D12::*;
        // Synthetic half-black, half-white picture, constant reversed depth, and zero motion vectors.
        // SAFETY: footprints come from the device and the list owns all uploads through its fence.
        unsafe {
            for (resource, kind) in [(&input, 0u8), (&depth, 1u8), (&mv, 2u8)] {
                let desc = resource.GetDesc();
                let mut foot = D3D12_PLACED_SUBRESOURCE_FOOTPRINT::default();
                let mut bytes = 0;
                host.device.GetCopyableFootprints(
                    &desc,
                    0,
                    1,
                    0,
                    Some(&mut foot),
                    None,
                    None,
                    Some(&mut bytes),
                );
                let (buffer, data) = list.upload(host, bytes).unwrap();
                for y in 0..desc.Height as usize {
                    let row = data.add(y * foot.Footprint.RowPitch as usize).cast::<u32>();
                    for x in 0..desc.Width as usize {
                        row.add(x).write(match kind {
                            2 => 0,
                            1 => 0.5f32.to_bits(),
                            _ if x < 1280 => 0xff000000,
                            _ => 0xffffffff,
                        });
                    }
                }
                let from = D3D12_TEXTURE_COPY_LOCATION {
                    pResource: std::mem::transmute_copy(&buffer),
                    Type: D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT,
                    Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 {
                        PlacedFootprint: foot,
                    },
                };
                let to = D3D12_TEXTURE_COPY_LOCATION {
                    pResource: std::mem::transmute_copy(resource),
                    Type: D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX,
                    Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 {
                        SubresourceIndex: 0,
                    },
                };
                list.list.ResourceBarrier(&[transition(
                    resource,
                    INPUT_REST,
                    D3D12_RESOURCE_STATE_COPY_DEST,
                )]);
                list.list.CopyTextureRegion(&to, 0, 0, 0, &from, None);
                list.list.ResourceBarrier(&[transition(
                    resource,
                    D3D12_RESOURCE_STATE_COPY_DEST,
                    INPUT_REST,
                )]);
            }
        }
        let v = view();
        let late = target(&v, [0.009, 0.0], true).unwrap();
        assert!(
            evaluate(&s, &list.list, &input, &depth, Some((&mv, render)), render, true, &v, late),
            "NGX 15 evaluation with MotionVectors"
        );
        let (read, foot) = crate::capture::read_back(&host.device, &list.list, &s.output).unwrap();
        list.close();
        // SAFETY: keep every referenced resource alive until completion, then inspect one readback row.
        unsafe {
            let fence: ID3D12Fence = host.device.CreateFence(0, D3D12_FENCE_FLAG_NONE).unwrap();
            host.run_own(&list.list, &fence, 1).unwrap();
            let start = Instant::now();
            while fence.GetCompletedValue() == 0 {
                assert!(start.elapsed() < Duration::from_secs(30));
                std::thread::sleep(Duration::from_millis(2));
            }
            assert_eq!(fence.GetCompletedValue(), 1);
            let mut data = null_mut();
            read.Map(0, None, Some(&mut data)).unwrap();
            let row = data
                .cast::<u8>()
                .add(720 * foot.Footprint.RowPitch as usize);
            let edge = (1200usize..1360).find(|x| *row.add(4 * x) > 127);
            read.Unmap(0, None);
            println!("Frame Warp GPU edge from 1280 to {edge:?}, predicted 1270");
            assert!(matches!(edge, Some(1267..=1273)));
        }
        list.release();
        println!("Frame Warp create and evaluate recorded");
    }
}
