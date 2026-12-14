//! Relays the game's keyboard events through the active RAGE action table.
//! The event ABI, subscriber layout and action table offsets are adapted from
//! Vertex (GPL-3.0-or-later), proneonn/Vertex@2022b711c282a2283fb0f68c5744a7587db2243c,
//! crates/victory-loader/src/keyboard_events.rs.

mod title_bindings;

use std::ffi::c_void;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU16, Ordering::Relaxed};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime};
use windows_sys::Win32::System::{
    Diagnostics::Debug::{ReadProcessMemory, WriteProcessMemory},
    Threading::GetCurrentProcess,
};

const KEYBOARD_SLOT: usize = 0x9ab_14c8;
const PAD_SLOT: usize = 0x9ab_14d0;
const BUFFER_HANDLER: usize = 0x41c_94d0;
const ACTION_COUNT: usize = 0xab7_7bd4;
const ACTION_ARRAY: usize = 0xab7_7bd8;
const ACTION_SIZE: usize = 0x160;
const PLAY_ACTION: u32 = joaat("INPUT_MOVE_UP_ONLY");

static TITLE_MOD: AtomicBool = AtomicBool::new(false);
static READY: AtomicBool = AtomicBool::new(false);
static PAD_CONFIRM: AtomicBool = AtomicBool::new(true);
static WHEEL_KEYS: AtomicU16 = AtomicU16::new(u16::from_le_bytes([0x7e, 0x09]));
static CONFIRM_KEYS: AtomicU16 = AtomicU16::new(u16::from_le_bytes([0x0d, 0x20]));
static FOCUS_KEYS: [AtomicU16; 2] = [const { AtomicU16::new(0) }; 2];
static PHONE_KEYS: [AtomicU16; 6] = [const { AtomicU16::new(0) }; 6];
static FOOT_KEYS: [AtomicU16; 11] = [const { AtomicU16::new(0) }; 11];
static FOOT_ALT_MOVEMENT: [AtomicU16; 4] = [const { AtomicU16::new(0) }; 4];
static FOOT_KEYS_DOWN: AtomicBool = AtomicBool::new(false);
static RADIO_KEYS: AtomicU16 = AtomicU16::new(u16::from_le_bytes([b'Q', 0x25]));
static ITEM_WHEEL_KEYS: AtomicU16 = AtomicU16::new(u16::from_le_bytes([b'Q', b'V']));
static COVER_KEYS: AtomicU16 = AtomicU16::new(u16::from_le_bytes([b'Q', 0]));
static DUCK_KEYS: AtomicU16 = AtomicU16::new(u16::from_le_bytes([0x11, 0]));
static PHONE_BACK_KEYS: AtomicU16 = AtomicU16::new(u16::from_le_bytes([0x08, 0]));
static CONTEXT_KEYS: AtomicU16 = AtomicU16::new(u16::from_le_bytes([b'E', 0]));
static ENTER_KEYS: AtomicU16 = AtomicU16::new(u16::from_le_bytes([b'F', 0]));
static NATIVE_IN_VEHICLE: AtomicBool = AtomicBool::new(false);
static NATIVE_IN_BOAT: AtomicBool = AtomicBool::new(false);
static VEHICLE_KEYS: [AtomicU16; 4] = [const { AtomicU16::new(0) }; 4];
static VEHICLE_KEYS_DOWN: AtomicBool = AtomicBool::new(false);
static VEHICLE_ACTIVE: AtomicBool = AtomicBool::new(false);
/// Any vehicle: car, boat, bike, plane or helicopter.
static VEHICLE_ANY: AtomicBool = AtomicBool::new(false);
static FLY_ACTIVE: AtomicBool = AtomicBool::new(false);
static STATE: OnceLock<Mutex<State>> = OnceLock::new();

fn matches_vk(bound: u8, key: u8) -> bool {
    bound != 0
        && (bound == key
            || matches!(
                (bound, key),
                (0x10, 0xa0 | 0xa1) | (0x11, 0xa2 | 0xa3) | (0x12, 0xa4 | 0xa5)
            ))
}

fn pair_matches(atom: &AtomicU16, key: u8) -> bool {
    atom.load(Relaxed)
        .to_le_bytes()
        .into_iter()
        .any(|vk| matches_vk(vk, key))
}

pub fn ready() -> bool {
    READY.load(Relaxed)
}

pub fn title_mod() -> bool {
    TITLE_MOD.load(Relaxed)
}

/// The user selector reads the gamepad's A button directly. Use that path
/// until the relay has seen an active movement binding in play.
pub fn pad_confirm_key(vk: u8) -> bool {
    PAD_CONFIRM.load(Relaxed) && pair_matches(&CONFIRM_KEYS, vk)
}

/// The stock loadout opening action reads LB on the controller path.
pub fn pad_wheel_key(vk: u8) -> bool {
    TITLE_MOD.load(Relaxed) && pair_matches(&WHEEL_KEYS, vk)
}

/// The Radio keys (Q, Left by default): while driving they are sent as D-pad left only,
/// the way the controller does it, so the game sees one source and can tell a tap
/// (indicator) from a hold (radio wheel).
pub fn pad_radio_key(vk: u8) -> bool {
    TITLE_MOD.load(Relaxed) && pair_matches(&RADIO_KEYS, vk)
}

/// True while the game context is any vehicle (car, boat, bike, plane, or helicopter).
pub fn vehicle_active() -> bool {
    VEHICLE_ANY.load(Relaxed)
}

/// True while the game context is a plane or helicopter.
pub fn fly_active() -> bool {
    FLY_ACTIVE.load(Relaxed)
}

/// True when `vk` matches any configured forward/backward movement key.
pub fn is_forward_or_back_key(vk: u8) -> bool {
    pair_matches(&FOOT_KEYS[0], vk)
        || pair_matches(&FOOT_KEYS[1], vk)
        || pair_matches(&FOOT_ALT_MOVEMENT[0], vk)
        || pair_matches(&FOOT_ALT_MOVEMENT[1], vk)
}

/// Look behind and both focus-camera variants use the original right stick click.
pub fn pad_focus_key(vk: u8) -> bool {
    TITLE_MOD.load(Relaxed)
        && FOCUS_KEYS.iter().any(|keys| pair_matches(keys, vk))
}

/// The phone follows the stock D-pad. Keep this path available even if a
/// phone screen does not expose separate native keyboard actions.
pub fn pad_phone_keys(vk: u8) -> [bool; 4] {
    [
        pair_matches(&PHONE_KEYS[0], vk) || pair_matches(&PHONE_KEYS[4], vk),
        pair_matches(&PHONE_KEYS[1], vk) || pair_matches(&PHONE_KEYS[5], vk),
        pair_matches(&PHONE_KEYS[2], vk),
        pair_matches(&PHONE_KEYS[3], vk),
    ]
}

/// Console-only pad channels sampled from configured keyboard/mouse bindings.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct NativePadControls {
    pub forward: bool,
    pub back: bool,
    pub walk_left: bool,
    pub walk_right: bool,
    pub fire_dedicated: bool,
    pub aim: bool,
    pub melee_dedicated: bool,
    pub shared_click: bool,
    pub sprint: bool,
    pub loot: bool,
    pub jump: bool,
    pub wheel: bool,
    pub focus: bool,
    pub context: bool,
    pub b_button: bool,
    pub rb_button: bool,
}

/// Samples the user's configured bindings for the handful of console-only pad channels
/// (wheel, focus/look-behind, sprint, loot/enter, context/unhook, fire, and left stick)
/// while keeping mouse look and aiming 100% native on device 0 (no aim assist).
pub fn native_pad_controls(keys: impl Iterator<Item = u8>) -> NativePadControls {
    let primary = FOOT_KEYS
        .each_ref()
        .map(|key| key.load(Relaxed).to_le_bytes());
    let alternate = FOOT_ALT_MOVEMENT
        .each_ref()
        .map(|key| key.load(Relaxed).to_le_bytes());
    let enter = ENTER_KEYS.load(Relaxed).to_le_bytes();
    let context = CONTEXT_KEYS.load(Relaxed).to_le_bytes();
    let wheel_pair = WHEEL_KEYS.load(Relaxed).to_le_bytes();
    let focus_pairs = FOCUS_KEYS.each_ref().map(|k| k.load(Relaxed).to_le_bytes());
    let item_wheel = ITEM_WHEEL_KEYS.load(Relaxed).to_le_bytes();
    let cover = COVER_KEYS.load(Relaxed).to_le_bytes();
    let duck = DUCK_KEYS.load(Relaxed).to_le_bytes();
    let phone_back = PHONE_BACK_KEYS.load(Relaxed).to_le_bytes();

    let mut held = [false; 11];
    let mut fire_dedicated = false;
    let mut melee_dedicated = false;
    let mut shared_click = false;
    let mut enter_down = false;
    let mut context_down = false;
    let mut wheel_down = false;
    let mut focus_down = false;
    let mut b_button = false;
    let mut rb_button = false;

    for key in keys {
        for (pressed, pair) in held.iter_mut().zip(primary) {
            *pressed |= pair.into_iter().any(|vk| matches_vk(vk, key));
        }
        for (pressed, pair) in held.iter_mut().zip(alternate) {
            *pressed |= pair.into_iter().any(|vk| matches_vk(vk, key));
        }
        let is_fire = primary[4].into_iter().any(|vk| matches_vk(vk, key));
        let is_melee = primary[6].into_iter().any(|vk| matches_vk(vk, key));
        if is_fire && is_melee {
            shared_click = true;
        } else if is_fire {
            fire_dedicated = true;
        } else if is_melee {
            melee_dedicated = true;
        }
        enter_down |= enter.into_iter().any(|vk| matches_vk(vk, key));
        context_down |= context.into_iter().any(|vk| matches_vk(vk, key));
        wheel_down |= wheel_pair.into_iter().any(|vk| matches_vk(vk, key));
        focus_down |= focus_pairs
            .iter()
            .any(|pair| pair.into_iter().any(|vk| matches_vk(*vk, key)));
        b_button |= duck.into_iter().any(|vk| matches_vk(vk, key))
            || phone_back.into_iter().any(|vk| matches_vk(vk, key));
        rb_button |= item_wheel.into_iter().any(|vk| matches_vk(vk, key))
            || cover.into_iter().any(|vk| matches_vk(vk, key));
    }
    let [forward, back, walk_left, walk_right, _, aim, _, sprint, loot, loot2, jump] = held;
    NativePadControls {
        forward,
        back,
        walk_left,
        walk_right,
        fire_dedicated,
        aim,
        melee_dedicated,
        shared_click,
        sprint,
        loot: loot || loot2 || enter_down,
        jump,
        wheel: wheel_down,
        focus: focus_down,
        context: context_down,
        b_button,
        rb_button,
    }
}

/// Sample the original stick, trigger and button controls used on foot.
/// The two Y-based loot actions can have independent keyboard bindings.
pub fn foot_controls(keys: impl Iterator<Item = u8>) -> [bool; 10] {
    if !TITLE_MOD.load(Relaxed) {
        return [false; 10];
    }
    let mut held = [false; 11];
    let primary = FOOT_KEYS
        .each_ref()
        .map(|key| key.load(Relaxed).to_le_bytes());
    let alternate = FOOT_ALT_MOVEMENT
        .each_ref()
        .map(|key| key.load(Relaxed).to_le_bytes());
    let left_mouse = keyboard_code(0x01);
    let shared_click = primary[4].contains(&left_mouse) && primary[6].contains(&left_mouse);
    let mut clicked = false;
    for key in keys {
        if shared_click && key == left_mouse {
            clicked = true;
            continue;
        }
        let matches = |vk| {
            vk != 0
                && (vk == key
                    || matches!(
                        (vk, key),
                        (0x10, 0xa0 | 0xa1) | (0x11, 0xa2 | 0xa3) | (0x12, 0xa4 | 0xa5)
                    ))
        };
        for (pressed, pair) in held.iter_mut().zip(primary) {
            *pressed |= pair.into_iter().any(matches);
        }
        for (pressed, pair) in held.iter_mut().zip(alternate) {
            *pressed |= pair.into_iter().any(matches);
        }
    }
    if clicked {
        // Match the stock X action for a punch or item use. Aiming changes
        // the same physical click to RT, without affecting the separate fire key.
        held[if held[5] { 4 } else { 6 }] = true;
    }
    FOOT_KEYS_DOWN.store(held.into_iter().any(|pressed| pressed), Relaxed);
    if NATIVE_IN_VEHICLE.load(Relaxed) {
        // The package tutorial can read both stick clicks while driving the boat.
        [false, false, false, false, false, false, false,
            held[7] && NATIVE_IN_BOAT.load(Relaxed), false, false]
    } else {
        let [forward, back, left, right, fire, aim, melee, sprint, loot, loot2, jump] = held;
        [forward, back, left, right, fire, aim, melee, sprint, loot || loot2, jump]
    }
}

#[cfg(not(test))]
fn read_pad_keys(text: &str) {
    read_pad_keys_inner(text);
}

#[cfg(test)]
pub(super) static TEST_LOCK: Mutex<()> = Mutex::new(());

#[cfg(test)]
pub(super) fn read_pad_keys(text: &str) {
    read_pad_keys_inner(text);
}

fn read_pad_keys_inner(text: &str) {
    for (action, default, target) in [
        ("accept", [0x0d, 0x20], &CONFIRM_KEYS),
        ("wheel", [0x04, 0x09], &WHEEL_KEYS),
        ("item_wheel", [b'Q', b'V'], &ITEM_WHEEL_KEYS),
        ("radio", [b'Q', 0x25], &RADIO_KEYS),
        ("cover", [b'Q', 0], &COVER_KEYS),
        ("duck", [0x11, 0], &DUCK_KEYS),
        ("phone_back", [0x08, 0], &PHONE_BACK_KEYS),
        ("look_behind", [b'H', 0], &FOCUS_KEYS[0]),
        ("INPUT_FOCUS_CAM", [b'H', 0], &FOCUS_KEYS[1]),
        ("forward", [b'W', 0], &FOOT_KEYS[0]),
        ("back", [b'S', 0], &FOOT_KEYS[1]),
        ("left", [b'A', 0], &FOOT_KEYS[2]),
        ("right", [b'D', 0], &FOOT_KEYS[3]),
        ("fire", [0x01, b'C'], &FOOT_KEYS[4]),
        ("aim", [0x02, 0], &FOOT_KEYS[5]),
        ("melee", [0x01, b'X'], &FOOT_KEYS[6]),
        ("sprint", [0x10, 0x05], &FOOT_KEYS[7]),
        ("INPUT_LOOT", [b'F', 0], &FOOT_KEYS[8]),
        ("INPUT_LOOT2", [b'F', 0], &FOOT_KEYS[9]),
        ("jump", [0x20, 0], &FOOT_KEYS[10]),
        ("enter", [b'F', 0], &ENTER_KEYS),
        ("context", [b'E', 0], &CONTEXT_KEYS),
        ("INPUT_MOVE_UD-", [0, 0], &FOOT_ALT_MOVEMENT[0]),
        ("INPUT_MOVE_UD+", [0, 0], &FOOT_ALT_MOVEMENT[1]),
        ("INPUT_MOVE_LR-", [0, 0], &FOOT_ALT_MOVEMENT[2]),
        ("INPUT_MOVE_LR+", [0, 0], &FOOT_ALT_MOVEMENT[3]),
        ("phone_up", [0x26, 0], &PHONE_KEYS[0]),
        ("phone_down", [0x28, 0], &PHONE_KEYS[1]),
        ("phone_left", [0x25, 0], &PHONE_KEYS[2]),
        ("phone_right", [0x27, 0], &PHONE_KEYS[3]),
        ("phone", [0x26, 0], &PHONE_KEYS[4]),
        ("reveal_hud", [b'Z', 0], &PHONE_KEYS[5]),
        ("accelerate", [b'W', 0], &VEHICLE_KEYS[0]),
        ("brake", [b'S', 0], &VEHICLE_KEYS[1]),
        ("steer_left", [b'A', 0], &VEHICLE_KEYS[2]),
        ("steer_right", [b'D', 0], &VEHICLE_KEYS[3]),
    ] {
        let keys = text.lines().find_map(|line| {
            let mut fields = line.strip_prefix("# bind ")?.split_whitespace();
            if fields.next()? != action {
                return None;
            }
            let mut next = || u8::from_str_radix(fields.next()?, 16).ok();
            Some([next()?, next()?])
        });
        target.store(
            u16::from_le_bytes(keys.unwrap_or(default).map(keyboard_code)),
            Relaxed,
        );
    }
}

/// Sample the four direct vehicle axes from the host's held keys. The context
/// comes from RAGE's active driving actions, independently of keyboard events.
pub fn vehicle_motion(keys: impl Iterator<Item = u8>) -> [bool; 4] {
    if TITLE_MOD.load(Relaxed) {
        return [false; 4];
    }
    let bindings = VEHICLE_KEYS
        .each_ref()
        .map(|ids| ids.load(Relaxed).to_le_bytes());
    let mut held = [false; 4];
    for key in keys {
        for (pressed, pair) in held.iter_mut().zip(bindings) {
            *pressed |= pair.into_iter().any(|vk| {
                vk != 0
                    && (vk == key
                        || matches!(
                            (vk, key),
                            (0x10, 0xa0 | 0xa1) | (0x11, 0xa2 | 0xa3) | (0x12, 0xa4 | 0xa5)
                        ))
            });
        }
    }
    VEHICLE_KEYS_DOWN.store(held.into_iter().any(|key| key), Relaxed);
    if VEHICLE_ACTIVE.load(Relaxed) {
        if held.into_iter().any(|key| key) {
            PAD_CONFIRM.store(false, Relaxed);
        }
        held
    } else {
        [false; 4]
    }
}

/// GameInput feeds these mouse buttons into the title's keyboard device.
pub fn keyboard_code(vk: u8) -> u8 {
    match vk {
        0x01 => 0x7c,
        0x02 => 0x7d,
        0x04 => 0x7e,
        0x05 => 0x7f,
        0x06 => 0x80,
        _ => vk,
    }
}

const fn joaat(name: &str) -> u32 {
    let mut hash = 0u32;
    let mut i = 0;
    while i < name.len() {
        hash = hash.wrapping_add(name.as_bytes()[i].to_ascii_lowercase() as u32);
        hash = hash.wrapping_add(hash << 10);
        hash ^= hash >> 6;
        i += 1;
    }
    hash = hash.wrapping_add(hash << 3);
    hash ^= hash >> 11;
    hash.wrapping_add(hash << 15)
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Context {
    Foot,
    Drive,
    Bike,
    Boat,
    Fly,
    Menu,
}

#[derive(Clone, Copy)]
struct Action {
    context: Option<Context>,
    id: u32,
    sign: Option<f32>,
}

#[derive(Default)]
struct Binding {
    play: Vec<Action>,
    menu: Vec<Action>,
}

fn parse_keys(text: &str) -> [Binding; 256] {
    let mut bindings: [Binding; 256] = std::array::from_fn(|_| Binding::default());
    let actions = |text: &str| {
        text.split(',')
            .map(str::trim)
            .filter(|name| !name.is_empty())
            .map(|name| {
                let (name, context) = if let Some(name) = name.strip_prefix("foot:") {
                    (name, Some(Context::Foot))
                } else if let Some(name) = name.strip_prefix("drive:") {
                    (name, Some(Context::Drive))
                } else if let Some(name) = name.strip_prefix("fly:") {
                    (name, Some(Context::Fly))
                } else {
                    (name, None)
                };
                let (name, sign) = match name.as_bytes().last() {
                    Some(b'-') => (&name[..name.len() - 1], Some(-1.0)),
                    Some(b'+') => (&name[..name.len() - 1], Some(1.0)),
                    _ => (name, None),
                };
                Action {
                    id: joaat(name),
                    sign,
                    context,
                }
            })
            .collect::<Vec<_>>()
    };
    for line in text.lines() {
        let Some((key, spec)) = line.split_once('=') else {
            continue;
        };
        let Ok(vk) = u8::from_str_radix(key.trim(), 16) else {
            continue;
        };
        let (play, menu) = spec.split_once('|').unwrap_or((spec, ""));
        let codes = match vk {
            0x10 => [0xa0, 0xa1],
            0x11 => [0xa2, 0xa3],
            0x12 => [0xa4, 0xa5],
            _ => [keyboard_code(vk); 2],
        };
        for code in codes {
            bindings[code as usize] = Binding {
                play: actions(play),
                menu: actions(menu),
            };
        }
    }
    bindings
}

#[repr(C)]
#[derive(Clone, Copy)]
struct Event {
    source: u32,
    kind: u32,
    extra: u32,
    value: f32,
}

type Handler = unsafe extern "system" fn(*mut c_void, *const Event);

#[derive(Clone, Copy)]
struct Buffer {
    object: usize,
    handler: Handler,
}

impl Buffer {
    fn send(self, source: u32, kind: u32, value: f32) {
        // This handler serializes appends with the title's own buffer lock.
        let event = Event {
            source: source << 8 | 1,
            kind,
            extra: 0,
            value,
        };
        unsafe { (self.handler)(self.object as *mut c_void, &event) };
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
struct Source {
    code: u32,
    axis: bool,
    value: f32,
}

/// The title can replace the table and its records during a scene change.
/// ReadProcessMemory lets a read fail if an address has already been unmapped.
fn read(at: usize, bytes: &mut [u8]) -> bool {
    let mut copied = 0;
    unsafe {
        ReadProcessMemory(
            GetCurrentProcess(),
            at as *const c_void,
            bytes.as_mut_ptr().cast(),
            bytes.len(),
            &mut copied,
        ) != 0
            && copied == bytes.len()
    }
}

fn read_ptr(at: usize) -> usize {
    let mut bytes = [0; std::mem::size_of::<usize>()];
    read(at, &mut bytes)
        .then(|| usize::from_le_bytes(bytes))
        .unwrap_or_default()
}

struct ActionTable {
    entries: Vec<u8>,
}

impl ActionTable {
    fn read(base: usize, entries: &mut Vec<u8>) -> bool {
        let mut count = [0; 4];
        let array = read_ptr(base + ACTION_ARRAY);
        if array == 0 || !read(base + ACTION_COUNT, &mut count) {
            return false;
        }
        let count = u32::from_le_bytes(count) as usize;
        if !(1..=4096).contains(&count) {
            return false;
        }
        entries.resize(count * ACTION_SIZE, 0);
        read(array, entries)
    }

    fn find(&self, id: u32) -> Option<&[u8]> {
        self.entries
            .chunks_exact(ACTION_SIZE)
            .find(|action| action[0x128..0x12c] == id.to_le_bytes())
    }

    fn active(action: &[u8]) -> bool {
        action[0x158] & 2 != 0
    }

    fn context(&self) -> Context {
        let active = |name| self.find(joaat(name)).is_some_and(Self::active);
        let paused = ["INPUT_GAME_MENU_ACCEPT", "INPUT_FRONTEND_MAP_MOVE_LR"]
            .into_iter()
            .any(active);
        let walking = self.find(PLAY_ACTION);
        if paused && walking.is_none_or(|action| !Self::active(action)) {
            return Context::Menu;
        }
        let vehicle = |name| {
            let Some(action) = self.find(joaat(name)) else {
                return false;
            };
            if Self::active(action) {
                return true;
            }
            if paused || walking.is_none_or(Self::active) || action[4..8] == [0; 4] {
                return false;
            }
            // The action's stock entry is enabled at +0x41 during linking.
            // Scripted driving can permit it while walking is disabled.
            let entries = usize::from_le_bytes(action[8..16].try_into().unwrap());
            let entry = if entries == 0 { 0 } else { read_ptr(entries) };
            let mut enabled = [0];
            entry != 0 && read(entry + 0x41, &mut enabled) && enabled[0] == 1
        };
        let boat_names = [
            "INPUT_VEH_BOAT_ACCELERATE",
            "INPUT_VEH_BOAT_BRAKE",
            "INPUT_VEH_BOAT_TURN_LEFT_ONLY",
            "INPUT_VEH_BOAT_TURN_RIGHT_ONLY",
        ];
        let drive_names = ["INPUT_VEH_ACCELERATE", "INPUT_VEH_BRAKE", "INPUT_VEH_CAR_ACCELERATE"];
        let fly_names = [
            "INPUT_VEH_PLANE_PITCH_UP_ONLY",
            "INPUT_VEH_FLY_PITCH_UP_ONLY",
            "INPUT_VEH_PLANE_THROTTLE_UP",
            "INPUT_VEH_FLY_THROTTLE_UP",
        ];
        // Actions that are really active decide first: boat actions can report
        // as enabled (`entry + 0x41`) in cars and planes, which previously
        // misclassified them as boats.
        if fly_names.into_iter().any(active) {
            Context::Fly
        } else if [
            "INPUT_VEH_CAR_ACCELERATE",
            "INPUT_VEH_CAR_BRAKE",
            "INPUT_VEH_CAR_TURN_LEFT_ONLY",
        ]
        .into_iter()
        .any(active)
        {
            Context::Drive
        } else if boat_names.into_iter().any(active) {
            Context::Boat
        } else if drive_names.into_iter().any(active) {
            Context::Drive
        } else if boat_names.into_iter().any(vehicle) {
            Context::Boat
        } else if drive_names.into_iter().any(vehicle) {
            Context::Drive
        } else if active("INPUT_VEH_PUSHBIKE_PEDAL_ALT") {
            Context::Bike
        } else if self
            .find(PLAY_ACTION)
            .is_some_and(|action| !Self::active(action))
            || self.find(PLAY_ACTION).is_none() && active("INPUT_FRONTEND_ACCEPT")
        {
            Context::Menu
        } else {
            Context::Foot
        }
    }

    fn resolve(&self, actions: &[Action], context: Context) -> Option<Source> {
        for binding in actions {
            let direct = matches!(context, Context::Boat | Context::Drive);
            let scope = if matches!(context, Context::Boat | Context::Bike) {
                Context::Drive
            } else {
                context
            };
            // Scoped driving controls on the boat use actual pad state.
            // Global actions, such as leaving the boat, still use the relay.
            if binding.context.is_some_and(|mode| {
                mode != scope
                    || direct
                        && binding.id != joaat("INPUT_VEH_HANDBRAKE")
                        && binding.id != joaat("INPUT_VEH_JUMP")
            }) {
                continue;
            }
            let Some(action) = self.find(binding.id) else {
                continue;
            };
            if !Self::active(action) || action[4..8] == [0; 4] {
                continue;
            }
            let entries = usize::from_le_bytes(action[8..16].try_into().ok()?);
            let entry = if entries == 0 { 0 } else { read_ptr(entries) };
            if entry == 0 {
                continue;
            }
            let desc = read_ptr(entry + 0x10);
            let mut descriptor = [0; 16];
            if desc == 0 || !read(desc, &mut descriptor) {
                continue;
            }
            let count = u32::from_le_bytes(descriptor[4..8].try_into().ok()?) as usize;
            let records = usize::from_le_bytes(descriptor[8..16].try_into().ok()?);
            let mut record_bytes = [0; 256 * 12];
            if records == 0
                || !(1..=256).contains(&count)
                || !read(records, &mut record_bytes[..count * 12])
            {
                continue;
            }
            for record in record_bytes[..count * 12].chunks_exact(12) {
                let code = u32::from_le_bytes(record[..4].try_into().ok()?);
                if !(0x3000..=0x3013).contains(&code) {
                    continue;
                }
                let axis = matches!(code, 0x3009 | 0x300c | 0x3010..=0x3013);
                let value = if axis {
                    binding
                        .sign
                        .unwrap_or(if record[8] == 1 { -1.0 } else { 1.0 })
                } else {
                    1.0
                };
                return Some(Source { code, axis, value });
            }
        }
        None
    }
}

struct Held {
    key: u8,
    source: Option<Source>,
    follow: bool,
}

struct State {
    base: usize,
    file: PathBuf,
    modified: Option<SystemTime>,
    bindings: [Binding; 256],
    held: Vec<Held>,
    buffer: Buffer,
    checked: Instant,
    table: ActionTable,
    last_motion_context: Option<Context>,
}

impl State {
    fn resolve(&self, key: u8, context: Context) -> Option<Source> {
        let binding = &self.bindings[key as usize];
        if context == Context::Menu {
            return self.table.resolve(&binding.menu, context);
        }
        let fire = joaat("INPUT_ATTACK");
        let melee = joaat("INPUT_MELEE_ATTACK_LIGHT");
        let aim = joaat("INPUT_AIM");
        if context == Context::Foot
            && let Some(attack) = binding.play.iter().find(|a| a.id == fire)
            && binding.play.iter().any(|a| a.id == melee)
            && self.held.iter().any(|h| {
                h.source.is_some()
                    && self.bindings[h.key as usize]
                        .play
                        .iter()
                        .any(|a| a.id == aim)
            })
            && let Some(source) = self.table.resolve(std::slice::from_ref(attack), context)
        {
            return Some(source);
        }
        self.table.resolve(&binding.play, context)
    }

    fn combined(&self, code: u32, axis: bool) -> f32 {
        let mut values = self
            .held
            .iter()
            .filter_map(|h| h.source)
            .filter(|s| s.code == code);
        if axis {
            let min = if matches!(code, 0x3009 | 0x300c) {
                0.0
            } else {
                -1.0
            };
            values.map(|s| s.value).sum::<f32>().clamp(min, 1.0)
        } else {
            if values.next().is_some() { 1.0 } else { 0.0 }
        }
    }

    fn replace(&mut self, index: usize, next: Option<Source>) {
        let previous = self.held[index].source;
        if previous == next {
            return;
        }
        let old_value = previous.map(|s| self.combined(s.code, s.axis));
        let next_value = next.map(|s| self.combined(s.code, s.axis));
        self.held[index].source = next;
        for (source, before) in previous.zip(old_value).into_iter().chain(
            next.zip(next_value)
                .filter(|(s, _)| previous.is_none_or(|p| p.code != s.code)),
        ) {
            let after = self.combined(source.code, source.axis);
            if before != after {
                let kind = if source.axis {
                    3
                } else if after == 0.0 {
                    11
                } else {
                    7
                };
                self.buffer.send(source.code, kind, after);
            }
        }
    }

    fn refresh(&mut self) {
        if self.checked.elapsed() < Duration::from_secs(1) {
            return;
        }
        self.checked = Instant::now();
        let modified = std::fs::metadata(&self.file)
            .and_then(|m| m.modified())
            .ok();
        if modified.is_some() && modified != self.modified {
            match std::fs::read_to_string(&self.file) {
                Ok(text) => {
                    let text = text.trim_start_matches('\u{feff}');
                    if TITLE_MOD.load(Relaxed) {
                        self.modified = modified;
                        tracing::info!("title action bindings change on restart");
                        return;
                    }
                    self.bindings = parse_keys(text);
                    read_pad_keys(text);
                    self.modified = modified;
                    tracing::info!("game action bindings reloaded");
                }
                Err(error) => tracing::warn!(%error, "could not reload game action bindings"),
            }
        }
    }

    fn event(&mut self, key: u8, kind: u32) {
        let existing = self.held.iter().position(|h| h.key == key);
        if kind == 11 {
            if let Some(index) = existing {
                self.replace(index, None);
                self.held.swap_remove(index);
            }
        } else if kind == 7 && existing.is_none() {
            let binding = &self.bindings[key as usize];
            if binding.play.is_empty() && binding.menu.is_empty() {
                return;
            }
            let source = if ActionTable::read(self.base, &mut self.table.entries) {
                let context = self.table.context();
                let source = self.resolve(key, context);
                self.note_play_input(key, context, source);
                source
            } else {
                None
            };
            let follow = source.is_none_or(|s| s.axis);
            let index = self.held.len();
            self.held.push(Held {
                key,
                source: None,
                follow,
            });
            self.replace(index, source);
        }
    }

    fn note_play_input(&self, key: u8, context: Context, source: Option<Source>) {
        if context != Context::Menu
            && source.is_some_and(|s| s.axis)
            && self.bindings[key as usize]
                .play
                .iter()
                .any(|a| a.context == Some(context))
        {
            PAD_CONFIRM.store(false, Relaxed);
        }
    }

    fn follow_context(&mut self) {
        let following = self.held.iter().any(|h| h.follow);
        if !following
            && !VEHICLE_KEYS_DOWN.load(Relaxed)
            && !VEHICLE_ACTIVE.load(Relaxed)
            && !VEHICLE_ANY.load(Relaxed)
        {
            return;
        }
        let Some(context) = update_vehicle_context(
            self.base,
            &mut self.table,
            &mut self.last_motion_context,
            VEHICLE_KEYS_DOWN.load(Relaxed),
        ) else {
            return;
        };
        if !following {
            return;
        }
        for i in 0..self.held.len() {
            let key = &self.held[i];
            if !key.follow {
                continue;
            }
            // Only continuous controls transfer across scenes. Tap actions
            // such as Enter Vehicle must wait for a fresh press before firing.
            let source = self.resolve(key.key, context).filter(|s| s.axis);
            self.note_play_input(key.key, context, source);
            self.replace(i, source);
        }
    }
}

fn update_vehicle_context(
    base: usize,
    table: &mut ActionTable,
    last_context: &mut Option<Context>,
    log_driving: bool,
) -> Option<Context> {
    if !ActionTable::read(base, &mut table.entries) {
        VEHICLE_ACTIVE.store(false, Relaxed);
        VEHICLE_ANY.store(false, Relaxed);
        FLY_ACTIVE.store(false, Relaxed);
        return None;
    }
    let context = table.context();
    let vehicle = matches!(context, Context::Drive | Context::Boat);
    // A menu or wheel opened from a vehicle (the radio menu) reports the Menu
    // context: keep the vehicle state it was opened from.
    if context != Context::Menu {
        let any = matches!(context, Context::Drive | Context::Boat | Context::Bike | Context::Fly);
        let fly = context == Context::Fly;
        if VEHICLE_ANY.swap(any, Relaxed) != any || FLY_ACTIVE.swap(fly, Relaxed) != fly {
            tracing::info!(?context, vehicle = any, fly, "vehicle state for the keyboard and mouse");
        }
    }
    if log_driving && *last_context != Some(context) {
        tracing::info!(?context, "active game context for driving keys");
        *last_context = Some(context);
    }
    if VEHICLE_ACTIVE.swap(vehicle, Relaxed) != vehicle {
        tracing::info!(active = vehicle, "RAGE vehicle axes");
    }
    Some(context)
}

// Native keys use separate RAGE sources for button and signed axis input.
const AXIS_BASE: u32 = 0x100;
const AXIS_COUNT: usize = 256;
const MOUSE_AXIS_X: u32 = AXIS_BASE + AXIS_COUNT as u32;
const MOUSE_AXIS_Y: u32 = MOUSE_AXIS_X + 1;
const KEY_WORDS: usize = 4;
const SOURCE_WORDS: usize = KEY_WORDS + (AXIS_COUNT + 2).div_ceil(64);
/// Counts per second that reach full look deflection at sensitivity 1.0.
const MOUSE_FULL_CPS: f32 = 1200.0;
/// Radial deadzone lift to clear RAGE's internal camera stick deadzone without distorting angles.
const MOUSE_DEADZONE: f32 = 0.14;
/// Exponential smoothing time constant (seconds) for velocity stability across uneven poll intervals.
pub(super) const MOUSE_SMOOTH_S: f32 = 0.014;
/// Idle timeout after which velocity snaps cleanly to zero.
pub(super) const MOUSE_IDLE_MS: u64 = 18;

static MOUSE_DELTA: [std::sync::atomic::AtomicI32; 2] = [
    std::sync::atomic::AtomicI32::new(0),
    std::sync::atomic::AtomicI32::new(0),
];
static MOUSE_CONFIG: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

#[derive(Clone, Copy, Default)]
struct AxisBinds {
    action: u32,
    negative: [u64; KEY_WORDS],
    positive: [u64; KEY_WORDS],
}

impl AxisBinds {
    fn value(self, held: [u64; KEY_WORDS]) -> i8 {
        let down = |keys: [u64; KEY_WORDS]| keys.into_iter().zip(held).any(|(a, b)| a & b != 0);
        i8::from(down(self.positive)) - i8::from(down(self.negative))
    }
}

static NATIVE_AXES: OnceLock<Vec<AxisBinds>> = OnceLock::new();

fn native_record(key: u8, action: Action, axes: &mut Vec<AxisBinds>) -> (u32, u32, u32) {
    let mut axis = action.sign.map(|sign| (action.id, sign));
    for (left, right, combined) in [
        (
            "INPUT_MOVE_LEFT_ONLY",
            "INPUT_MOVE_RIGHT_ONLY",
            "INPUT_MOVE_LR",
        ),
        (
            "INPUT_MOVE_UP_ONLY",
            "INPUT_MOVE_DOWN_ONLY",
            "INPUT_MOVE_UD",
        ),
        (
            "INPUT_VEH_CAR_TURN_LEFT_ONLY",
            "INPUT_VEH_CAR_TURN_RIGHT_ONLY",
            "INPUT_VEH_CAR_TURN_LR",
        ),
        (
            "INPUT_VEH_BOAT_TURN_LEFT_ONLY",
            "INPUT_VEH_BOAT_TURN_RIGHT_ONLY",
            "INPUT_VEH_BOAT_TURN_LR",
        ),
        (
            "INPUT_VEH_MOVE_LEFT_ONLY",
            "INPUT_VEH_MOVE_RIGHT_ONLY",
            "INPUT_VEH_MOVE_LR",
        ),
        (
            "INPUT_VEH_FLY_ROLL_LEFT_ONLY",
            "INPUT_VEH_FLY_ROLL_RIGHT_ONLY",
            "INPUT_VEH_FLY_ROLL_LR",
        ),
        (
            "INPUT_VEH_PLANE_ROLL_LEFT_ONLY",
            "INPUT_VEH_PLANE_ROLL_RIGHT_ONLY",
            "INPUT_VEH_PLANE_ROLL_LR",
        ),
        (
            "INPUT_VEH_FLY_PITCH_DOWN_ONLY",
            "INPUT_VEH_FLY_PITCH_UP_ONLY",
            "INPUT_VEH_FLY_PITCH_UD",
        ),
        (
            "INPUT_VEH_PLANE_PITCH_DOWN_ONLY",
            "INPUT_VEH_PLANE_PITCH_UP_ONLY",
            "INPUT_VEH_PLANE_PITCH_UD",
        ),
    ] {
        if action.id == joaat(left) {
            axis = Some((joaat(combined), -1.0));
            break;
        }
        if action.id == joaat(right) {
            axis = Some((joaat(combined), 1.0));
            break;
        }
    }
    if let Some((axis, sign)) = axis {
        let index = axes
            .iter()
            .position(|entry| entry.action == axis)
            .unwrap_or_else(|| {
                let index = axes.len();
                axes.push(AxisBinds {
                    action: axis,
                    ..AxisBinds::default()
                });
                index
            });
        let keys = if sign < 0.0 {
            &mut axes[index].negative
        } else {
            &mut axes[index].positive
        };
        keys[key as usize / 64] |= 1u64 << (key % 64);
        (axis, AXIS_BASE + index as u32, 2)
    } else {
        (action.id, u32::from(key), 0)
    }
}

struct HostKeys {
    sampled: [u64; KEY_WORDS],
    delivered: [u64; KEY_WORDS],
    axes: [i8; AXIS_COUNT],
    delivered_axes: [i8; AXIS_COUNT],
    mouse: [f32; 2],
    delivered_mouse: [f32; 2],
    mouse_vel: [f32; 2],
    mouse_poll: Option<Instant>,
    mouse_at: Option<Instant>,
    pending: Vec<Event>,
}

static HOST_KEYS: Mutex<HostKeys> = Mutex::new(HostKeys {
    sampled: [0; KEY_WORDS],
    delivered: [0; KEY_WORDS],
    axes: [0; AXIS_COUNT],
    delivered_axes: [0; AXIS_COUNT],
    mouse: [0.0; 2],
    delivered_mouse: [0.0; 2],
    mouse_vel: [0.0; 2],
    mouse_poll: None,
    mouse_at: None,
    pending: Vec::new(),
});

impl HostKeys {
    fn queue(&mut self, next: [u64; KEY_WORDS], axes: [i8; AXIS_COUNT]) {
        // A long pause can leave the input reader idle. Keep the transitions
        // bounded, then reconcile directly against the last delivered state.
        if self.pending.len() >= 512 {
            self.pending.clear();
            self.sampled = self.delivered;
            self.axes = self.delivered_axes;
            self.mouse = self.delivered_mouse;
        }
        for (word, (before, after)) in self.sampled.into_iter().zip(next).enumerate() {
            let mut changed = before ^ after;
            while changed != 0 {
                let bit = changed.trailing_zeros();
                let down = after & (1 << bit) != 0;
                let code = word as u32 * 64 + bit;
                self.pending.push(Event {
                    source: code << 8, // RAGE keyboard device 0
                    kind: if down { 7 } else { 11 },
                    extra: 0,
                    value: if down { 1.0 } else { 0.0 },
                });
                changed &= changed - 1;
            }
        }
        self.sampled = next;
        for (axis, (&before, &after)) in self.axes.iter().zip(&axes).enumerate() {
            if before != after {
                self.pending.push(Event {
                    source: (AXIS_BASE + axis as u32) << 8,
                    kind: 3,
                    extra: 0,
                    value: f32::from(after),
                });
            }
        }
        self.axes = axes;
    }

    fn queue_mouse(&mut self, next: [f32; 2]) {
        if self.pending.len() >= 512 {
            self.pending.clear();
            self.sampled = self.delivered;
            self.axes = self.delivered_axes;
            self.mouse = self.delivered_mouse;
        }
        for (i, (&before, &after)) in self.mouse.iter().zip(&next).enumerate() {
            if before != after {
                self.pending.push(Event {
                    source: (MOUSE_AXIS_X + i as u32) << 8,
                    kind: 3,
                    extra: 0,
                    value: after,
                });
            }
        }
        self.mouse = next;
    }
}

/// Maps smoothed mouse velocity (counts/sec) radially into `[-1.0, 1.0]`
/// preserving exact 360-degree movement angles while clearing RAGE's deadzone.
pub(super) fn mouse_velocity_to_axis(vx: f32, vy: f32, sensitivity: f32, invert_y: bool) -> [f32; 2] {
    let sx = vx * sensitivity / MOUSE_FULL_CPS;
    let sy = (if invert_y { -vy } else { vy }) * sensitivity / MOUSE_FULL_CPS;
    let r = sx.hypot(sy);
    if r < 1e-4 {
        return [0.0, 0.0];
    }
    let mag = (MOUSE_DEADZONE + r.min(1.0) * (1.0 - MOUSE_DEADZONE)).min(1.0);
    let scale = mag / r;
    [(sx * scale).clamp(-1.0, 1.0), (sy * scale).clamp(-1.0, 1.0)]
}
/// Accumulates raw host mouse deltas for time-normalized velocity delivery
/// in [`deliver_host_keys`].
pub fn sample_host_mouse(dx: i32, dy: i32, sensitivity: f32, invert_y: bool) {
    if !TITLE_MOD.load(Relaxed) || !ready() {
        return;
    }
    if dx != 0 || dy != 0 {
        crate::mouselook::note_mouse_move();
    }
    if dx != 0 {
        MOUSE_DELTA[0].fetch_add(dx, Relaxed);
    }
    if dy != 0 {
        MOUSE_DELTA[1].fetch_add(dy, Relaxed);
    }
    let sens_bits = (sensitivity.clamp(0.1, 10.0) * 100.0).round() as u32;
    let packed = (sens_bits & 0x7fff_ffff) | (u32::from(invert_y) << 31);
    MOUSE_CONFIG.store(packed, Relaxed);
}

/// Receives focused host readings, independently of the console keyboard's
/// event producer. Each registered key is its own RAGE source.
pub fn sample_host_keys(keys: impl Iterator<Item = u8>) {
    if !TITLE_MOD.load(Relaxed) || !ready() {
        return;
    }
    let mut held = [0; KEY_WORDS];
    let mut next = [0; KEY_WORDS];
    for key in keys {
        let word = key as usize / 64;
        let bit = 1u64 << (key % 64);
        held[word] |= bit;
        if title_bindings::linked(u32::from(key)) {
            next[word] |= bit;
        }
    }
    let mut axes = [0; AXIS_COUNT];
    if let Some(mapped) = NATIVE_AXES.get() {
        for (i, axis) in mapped.iter().enumerate() {
            if title_bindings::linked(AXIS_BASE + i as u32) {
                axes[i] = axis.value(held);
            }
        }
    }
    let mut host = HOST_KEYS.lock().unwrap_or_else(|p| p.into_inner());
    if host.sampled != next || host.axes != axes {
        host.queue(next, axes);
    }
}

/// Gives queued keyboard transitions to the game's input buffer from the
/// title's own GameInput reading call, with its TLS installed.
pub fn deliver_host_keys() {
    if !TITLE_MOD.load(Relaxed) || !ready() {
        return;
    }
    let Some(state) = STATE.get() else { return };
    static DELIVERY: Mutex<()> = Mutex::new(());
    let Ok(_delivery) = DELIVERY.try_lock() else {
        return;
    };
    let events = {
        let mut host = HOST_KEYS.lock().unwrap_or_else(|p| p.into_inner());
        let now = Instant::now();
        let dt = host
            .mouse_poll
            .map_or(0.008, |prev| now.duration_since(prev).as_secs_f32())
            .clamp(0.0005, 0.05);
        host.mouse_poll = Some(now);
        let dx = MOUSE_DELTA[0].swap(0, Relaxed);
        let dy = MOUSE_DELTA[1].swap(0, Relaxed);
        if dx != 0 || dy != 0 {
            host.mouse_at = Some(now);
        }
        let idle = crate::mouselook::native_aim_active()
            || crate::mouselook::ui_mode() != super::menumouse::UiMode::None
            || host
                .mouse_at
                .is_none_or(|at| now.duration_since(at) >= Duration::from_millis(MOUSE_IDLE_MS));
        if idle {
            host.mouse_vel = [0.0, 0.0];
        } else {
            let alpha = (dt / MOUSE_SMOOTH_S).min(1.0);
            let inst_vx = dx as f32 / dt;
            let inst_vy = dy as f32 / dt;
            host.mouse_vel[0] += (inst_vx - host.mouse_vel[0]) * alpha;
            host.mouse_vel[1] += (inst_vy - host.mouse_vel[1]) * alpha;
        }
        let packed = MOUSE_CONFIG.load(Relaxed);
        let sensitivity = if packed == 0 {
            1.0
        } else {
            (packed & 0x7fff_ffff) as f32 / 100.0
        };
        let invert_y = (packed >> 31) != 0;
        let [mx, my] = mouse_velocity_to_axis(
            host.mouse_vel[0],
            host.mouse_vel[1],
            sensitivity,
            invert_y,
        );
        let next_mouse = [
            if title_bindings::linked(MOUSE_AXIS_X) { mx } else { 0.0 },
            if title_bindings::linked(MOUSE_AXIS_Y) { my } else { 0.0 },
        ];
        if (host.mouse[0] - next_mouse[0]).abs() > 1e-4
            || (host.mouse[1] - next_mouse[1]).abs() > 1e-4
            || (next_mouse == [0.0; 2] && host.mouse != [0.0; 2])
        {
            host.queue_mouse(next_mouse);
        }
        if host.pending.is_empty() {
            return;
        }
        host.delivered = host.sampled;
        host.delivered_axes = host.axes;
        host.delivered_mouse = host.mouse;
        std::mem::take(&mut host.pending)
    };
    let buffer = {
        let state = state.lock().unwrap_or_else(|p| p.into_inner());
        if events.iter().any(|event| {
            event.kind == 7
                && state.bindings[(event.source >> 8) as usize]
                    .play
                    .iter()
                    .any(|a| a.context.is_some())
        }) {
            PAD_CONFIRM.store(false, Relaxed);
        }
        state.buffer
    };
    for event in events {
        static SENT: AtomicU16 = AtomicU16::new(0);
        static AXES_SENT: AtomicU16 = AtomicU16::new(0);
        let sent = if event.kind == 3 { &AXES_SENT } else { &SENT };
        let count = sent.load(Relaxed);
        let pending = || {
            let mut bytes = [0; 2];
            read(buffer.object + 0x26b8, &mut bytes).then(|| u16::from_le_bytes(bytes))
        };
        let before = (count < 48).then(pending).flatten();
        unsafe { (buffer.handler)(buffer.object as *mut c_void, &event) };
        if count < 48 {
            sent.store(count + 1, Relaxed);
            tracing::trace!(source = event.source >> 8, kind = event.kind, value = event.value, ?before, after = ?pending(), "host key delivered to RAGE input buffer");
        }
    }
}

unsafe extern "system" fn relay(_: *mut c_void, event: *const Event) {
    let Some(state) = STATE.get() else { return };
    let event = unsafe { *event };
    if let Ok(key) = u8::try_from(event.source >> 8) {
        state
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .event(key, event.kind);
    }
}

/// Installs RAGE native action bindings if `blake3_hex` matches the supported retail build.
pub fn start_for(blake3_hex: &str, base: usize, file: PathBuf) -> std::io::Result<()> {
    if blake3_hex != crate::mouselook::BUILD {
        tracing::info!("action bindings: inactive (image build differs)");
        return Ok(());
    }
    start(base, file)
}

/// Call only for the exact supported build, before executing the mapped image.
pub fn start(base: usize, file: PathBuf) -> std::io::Result<()> {
    let text = std::fs::read_to_string(&file)?;
    let text = text.trim_start_matches('\u{feff}');
    let bindings = parse_keys(text);
    read_pad_keys(text);
    if std::env::var_os("VICTORY_TITLE_BINDINGS").is_some_and(|value| value == "1") {
        let mut records = Vec::new();
        let mut axes = Vec::new();
        for (key, binding) in bindings.iter().enumerate() {
            for action in binding.play.iter().chain(&binding.menu) {
                records.push(native_record(key as u8, *action, &mut axes));
            }
        }
        for action in [
            "INPUT_LOOK_LR",
            "INPUT_SCRIPT_RIGHT_AXIS_X",
            "INPUT_MINIGAME_FISHING_RIGHT_AXIS_X",
            "INPUT_FRONTEND_RIGHT_AXIS_X",
            "INPUT_GAME_MENU_RIGHT_AXIS_X",
            "INPUT_FRONTEND_MAP_ROTATE_LR",
            "INPUT_CINEMATIC_CAM_LR",
        ] {
            records.push((joaat(action), MOUSE_AXIS_X, 2));
        }
        for action in [
            "INPUT_LOOK_UD",
            "INPUT_SCRIPT_RIGHT_AXIS_Y",
            "INPUT_MINIGAME_FISHING_RIGHT_AXIS_Y",
            "INPUT_FRONTEND_RIGHT_AXIS_Y",
            "INPUT_GAME_MENU_RIGHT_AXIS_Y",
            "INPUT_FRONTEND_MAP_ROTATE_UD",
            "INPUT_CINEMATIC_CAM_UD",
        ] {
            records.push((joaat(action), MOUSE_AXIS_Y, 2));
        }
        if axes.len() > AXIS_COUNT {
            return Err(std::io::Error::other("too many native input axes"));
        }
        records.sort_unstable();
        records.dedup();
        // The caller verifies the original executable hash before any patch.
        unsafe { title_bindings::install(base, records) }?;
        NATIVE_AXES
            .set(axes)
            .map_err(|_| std::io::Error::other("native axes already configured"))?;
        TITLE_MOD.store(true, Relaxed);
    }
    let modified = std::fs::metadata(&file).and_then(|m| m.modified()).ok();
    std::thread::Builder::new()
        .name("game action bindings".into())
        .spawn(move || {
            let (keyboard, node) = loop {
                let keyboard = read_ptr(base + KEYBOARD_SLOT);
                let pad = read_ptr(base + PAD_SLOT);
                if pad != 0 && (TITLE_MOD.load(Relaxed) || keyboard != 0) {
                    let node = read_ptr(pad + 8);
                    if node != 0 {
                        break (keyboard, node);
                    }
                }
                std::thread::sleep(Duration::from_millis(50));
            };
            let handler = read_ptr(node + 8);
            let object = read_ptr(node);
            if object == 0
                || handler != base + BUFFER_HANDLER
                || !TITLE_MOD.load(Relaxed) && read_ptr(keyboard + 8) != 0
            {
                tracing::warn!(
                    "game action bindings could not attach to the expected RAGE input devices"
                );
                return;
            }
            let buffer = Buffer {
                object,
                handler: unsafe { std::mem::transmute::<usize, Handler>(handler) },
            };
            let state = Mutex::new(State {
                base,
                file,
                modified,
                bindings,
                held: Vec::new(),
                buffer,
                checked: Instant::now(),
                last_motion_context: None,
                table: ActionTable {
                    entries: Vec::new(),
                },
            });
            if STATE.set(state).is_err() {
                return;
            }
            if TITLE_MOD.load(Relaxed) {
                READY.store(true, Relaxed);
                tracing::info!("host keyboard and mouse transport ready for native RAGE sources");
                let mut table = ActionTable {
                    entries: Vec::new(),
                };
                let mut last_context = None;
                loop {
                    std::thread::sleep(Duration::from_millis(50));
                    update_vehicle_context(base, &mut table, &mut last_context, false);
                }
            }
            // Subscriber node layout: object, callback, next, and reserved space.
            let node = Box::leak(Box::new([
                0usize,
                relay as Handler as usize,
                0,
                0,
                0,
                0,
                0,
                0,
            ]));
            let subscriber = node.as_ptr();
            // The keyboard device's subscriber head is a single pointer-sized word.
            let attached = unsafe {
                WriteProcessMemory(
                    GetCurrentProcess(),
                    (keyboard + 8) as *mut c_void,
                    std::ptr::from_ref(&subscriber).cast(),
                    std::mem::size_of_val(&subscriber),
                    std::ptr::null_mut(),
                ) != 0
            };
            if !attached {
                tracing::warn!("could not set the RAGE keyboard subscriber");
                return;
            }
            READY.store(true, Relaxed);
            tracing::info!("game action bindings attached to RAGE keyboard device");
            let state = STATE.get().expect("action state installed");
            loop {
                std::thread::sleep(Duration::from_millis(50));
                let mut state = state.lock().unwrap_or_else(|p| p.into_inner());
                state.refresh();
                state.follow_context();
            }
        })?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_pad_controls_respects_rebinds_and_mouse_codes() {
        let _guard = TEST_LOCK.lock().unwrap_or_else(|p| p.into_inner());
        read_pad_keys(
            "# bind forward 5A 00\n\
             # bind back 53 00\n\
             # bind left 51 00\n\
             # bind right 44 00\n\
             # bind fire 01 43\n\
             # bind sprint 10 05\n\
             # bind enter 46 00\n\
             # bind context 45 00\n\
             # bind jump 20 00\n\
             # bind wheel 04 09\n\
             # bind look_behind 48 00\n",
        );

        let c = native_pad_controls([b'Z', b'Q', 0x7c, 0xa0, b'F', b'E', 0x20, 0x09, b'H'].into_iter());
        assert!(c.forward && !c.back && c.walk_left && !c.walk_right);
        assert!(c.shared_click && c.sprint && c.loot && c.jump && c.wheel && c.focus && c.context);

        // Mouse 4 (0x05 -> 0x7f) triggers sprint, Middle Mouse (0x04 -> 0x7e) triggers wheel.
        let c_mouse = native_pad_controls([0x7f, 0x7e].into_iter());
        assert!(c_mouse.sprint && c_mouse.wheel);
    }

    #[test]
    fn native_record_combines_move_only_actions_into_axes() {
        let mut axes = Vec::new();
        let up = native_record(
            b'W',
            Action {
                context: Some(Context::Foot),
                id: joaat("INPUT_MOVE_UP_ONLY"),
                sign: None,
            },
            &mut axes,
        );
        let down = native_record(
            b'S',
            Action {
                context: Some(Context::Foot),
                id: joaat("INPUT_MOVE_DOWN_ONLY"),
                sign: None,
            },
            &mut axes,
        );
        assert_eq!(up.0, joaat("INPUT_MOVE_UD"));
        assert_eq!(down.0, joaat("INPUT_MOVE_UD"));
        assert_eq!(up.1, down.1);
        assert_eq!(up.2, 2);
    }

    #[test]
    fn radial_mouse_velocity_preserves_angle_and_clears_deadzone() {
        let [x, y] = mouse_velocity_to_axis(300.0, 100.0, 1.0, false);
        assert!(x > 0.0 && y > 0.0);
        // Exact 3:1 angle preserved (no per-axis square deadzone distortion).
        assert!((x / y - 3.0).abs() < 1e-4);
        assert!(x.hypot(y) > MOUSE_DEADZONE);
        assert_eq!(mouse_velocity_to_axis(0.0, 0.0, 1.0, false), [0.0, 0.0]);
    }
}
