//! Original keyboard keycaps for the title's Scaleform button library.
//! The game archive is read normally; only the decompressed request is changed.

mod font;

use std::collections::HashMap;
use std::sync::OnceLock;
use victory_formats::gfx::{self, Change, Contour, Edge, Movie, Point, ShapeBody, Sprite};

pub(super) const ARCHIVE_OFFSET: u64 = 0x117d7000;
pub(super) const MOVIE_SIZE: usize = 28_148;
const PREFIX: &[u8] = b"platform_xbsx.input_icons.Main_Button_";

// Higher-priority icons come first if the replacement needs to fit a smaller buffer.
const ACTIONS: &[(u32, &str)] = &[
    (33, "y"),
    (30, "a"),
    (31, "b"),
    (32, "x"),
    (34, "lb"),
    (36, "rb"),
    (16, "ls"),
    (25, "rs"),
    (38, "menu"),
    (39, "view"),
    (35, "lt"),
    (37, "rt"),
    (4, "up"),
    (5, "down"),
    (6, "left"),
    (7, "right"),
    (12, "move_up"),
    (13, "move_down"),
    (14, "move_left"),
    (15, "move_right"),
];

type EmPoint = [f64; 2];

struct Glyph {
    contours: Vec<Contour<EmPoint>>,
    advance_ems: f64,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum PromptStyle {
    Xbox,
    Keyboard,
    PlayStation,
}

fn style() -> PromptStyle {
    static STYLE: OnceLock<PromptStyle> = OnceLock::new();
    *STYLE.get_or_init(|| {
        if let Some(val) = std::env::var_os("VICTORY_PROMPT_STYLE") {
            let s = val.to_string_lossy();
            if s.eq_ignore_ascii_case("ps") || s.eq_ignore_ascii_case("playstation") {
                return PromptStyle::PlayStation;
            }
            if s.eq_ignore_ascii_case("keyboard") || s.eq_ignore_ascii_case("kbm") {
                return PromptStyle::Keyboard;
            }
            if s.eq_ignore_ascii_case("xbox") {
                return PromptStyle::Xbox;
            }
        }
        if std::env::var_os("VICTORY_KEY_PROMPTS").is_some_and(|value| value == "1") {
            PromptStyle::Keyboard
        } else {
            PromptStyle::Xbox
        }
    })
}

pub(super) fn enabled() -> bool {
    style() != PromptStyle::Xbox
}

pub(super) fn replace(out: &mut [u8]) {
    let prompt_style = style();
    let Some((movie, count)) = key_caps(out, prompt_style) else {
        tracing::warn!("button prompts: no compatible replacements fit this movie");
        return;
    };
    out[..movie.len()].copy_from_slice(&movie);
    out[movie.len()..].fill(0);
    let kind = match prompt_style {
        PromptStyle::PlayStation => "PlayStation",
        PromptStyle::Keyboard => "keyboard",
        PromptStyle::Xbox => "Xbox",
    };
    tracing::info!(count, style = kind, "button prompts: Ocean Drive icons served");
}

fn default_pc_key(action: &str) -> Option<u8> {
    Some(match action {
        "move_up" => b'W',
        "move_down" => b'S',
        "move_left" => b'A',
        "move_right" => b'D',
        "a" => 0x20,
        "b" => 0x11,
        "x" => b'R',
        "y" => b'F',
        "lb" => 0x09,
        "rb" => b'Q',
        "ls" => 0x10,
        "rs" => b'H',
        "menu" => 0x1B,
        "view" => b'M',
        "lt" => 0x02,
        "rt" => 0x01,
        "up" => 0x26,
        "down" => 0x28,
        "left" => 0x25,
        "right" => 0x27,
        _ => return None,
    })
}

fn controls_file_keys() -> HashMap<String, u8> {
    let Some(file) = std::env::var_os("VICTORY_CONTROLS_FILE") else {
        return HashMap::new();
    };
    let Ok(text) = std::fs::read_to_string(file) else {
        return HashMap::new();
    };
    text.lines()
        .filter_map(|line| {
            let mut words = line.split_whitespace();
            let name = words.next()?;
            let key = words
                .filter_map(|w| u8::from_str_radix(w, 16).ok())
                .find(|&k| k != 0)?;
            Some((name.to_owned(), key))
        })
        .collect()
}

fn prompt_key(action: &str) -> Option<u8> {
    static NATIVE: OnceLock<Option<HashMap<String, u8>>> = OnceLock::new();
    let native = NATIVE.get_or_init(|| {
        let file = std::env::var_os("VICTORY_ACTION_KEYS_FILE")?;
        let text = std::fs::read_to_string(file).ok()?;
        Some(text.lines().filter_map(|line| {
            if let Some(bind) = line.strip_prefix("# bind ") {
                let mut fields = bind.split_whitespace();
                let name = match fields.next()? {
                    "accelerate" => "drive_rt",
                    "brake" => "drive_lt",
                    _ => return None,
                };
                let a = u8::from_str_radix(fields.next()?, 16).ok()?;
                let b = u8::from_str_radix(fields.next()?, 16).ok()?;
                return Some((name.to_owned(), if a != 0 { a } else { b }));
            }
            let (action, key) = line.strip_prefix("# prompt ")?.split_once(' ')?;
            Some((action.to_owned(), u8::from_str_radix(key, 16).ok()?))
        }).collect())
    });
    if let Some(keys) = native {
        return keys.get(action).copied().filter(|&key| key != 0);
    }
    static CONTROLS: OnceLock<HashMap<String, u8>> = OnceLock::new();
    CONTROLS
        .get_or_init(controls_file_keys)
        .get(action)
        .copied()
        .or_else(|| default_pc_key(action))
}

fn poly_contour(vertices: &[(i32, i32)]) -> Contour {
    let point = |(x, y)| Point { x, y };
    Contour {
        start: point(vertices[0]),
        edges: vertices[1..]
            .iter()
            .copied()
            .chain([vertices[0]])
            .map(|p| Edge::Line(point(p)))
            .collect(),
    }
}

fn cap() -> Contour {
    // A chamfered keycap drawn from scratch in the movie's 64px cell.
    poly_contour(&[
        (190, 70),
        (1090, 70),
        (1210, 190),
        (1210, 1090),
        (1090, 1210),
        (190, 1210),
        (70, 1090),
        (70, 190),
    ])
}

fn ps_label(action: &str) -> Option<&'static str> {
    Some(match action {
        "lb" => "L1",
        "rb" => "R1",
        "lt" => "L2",
        "rt" => "R2",
        "ls" => "L3",
        "rs" => "R3",
        "menu" => "OPT",
        "view" => "PAD",
        _ => return None,
    })
}

fn ps_face_symbol(action: &str) -> Option<(Vec<Contour>, [u8; 4])> {
    match action {
        "a" => Some((
            vec![poly_contour(&[
                (395, 465),
                (465, 395),
                (640, 570),
                (815, 395),
                (885, 465),
                (710, 640),
                (885, 815),
                (815, 885),
                (640, 710),
                (465, 885),
                (395, 815),
                (570, 640),
            ])],
            [124, 178, 255, 255],
        )),
        "b" => {
            let circle = |radius: f64, reverse: bool| -> Contour {
                let n = 16usize;
                let pts: Vec<(i32, i32)> = (0..n)
                    .map(|i| {
                        let idx = if reverse { n - i } else { i };
                        let a = (idx as f64) * std::f64::consts::TAU / (n as f64);
                        (
                            (640.0 + radius * a.cos()).round() as i32,
                            (640.0 + radius * a.sin()).round() as i32,
                        )
                    })
                    .collect();
                poly_contour(&pts)
            };
            Some((vec![circle(355.0, false), circle(255.0, true)], [255, 102, 102, 255]))
        }
        "x" => Some((
            vec![
                poly_contour(&[(325, 325), (955, 325), (955, 955), (325, 955)]),
                poly_contour(&[(425, 425), (425, 855), (855, 855), (855, 425)]),
            ],
            [232, 135, 216, 255],
        )),
        "y" => Some((
            vec![
                poly_contour(&[(640, 270), (1010, 910), (270, 910)]),
                poly_contour(&[(640, 460), (430, 815), (850, 815)]),
            ],
            [82, 224, 184, 255],
        )),
        _ => None,
    }
}

fn key_label(key: u8) -> Option<String> {
    Some(match key {
        b'A'..=b'Z' | b'0'..=b'9' => char::from(key).to_string(),
        0x70..=0x87 => format!("F{}", key - 0x6f),
        0x01 => "LMB".into(),
        0x02 => "RMB".into(),
        0x04 => "MMB".into(),
        0x05 => "M4".into(),
        0x06 => "M5".into(),
        0x08 => "Back".into(),
        0x09 => "Tab".into(),
        0x0d => "Enter".into(),
        0x10 | 0xa0 | 0xa1 => "Shift".into(),
        0x11 | 0xa2 | 0xa3 => "Ctrl".into(),
        0x12 | 0xa4 | 0xa5 => "Alt".into(),
        0x1b => "Esc".into(),
        0x20 => "Space".into(),
        0x21 => "PgUp".into(),
        0x22 => "PgDn".into(),
        0x23 => "End".into(),
        0x24 => "Home".into(),
        0x25 => "←".into(),
        0x26 => "↑".into(),
        0x27 => "→".into(),
        0x28 => "↓".into(),
        0x2d => "Ins".into(),
        0x2e => "Del".into(),
        0x60..=0x69 => format!("Num{}", key - 0x60),
        _ => return None,
    })
}

fn label(
    text: &str,
    fonts: &font::Fonts,
    cached: &mut HashMap<char, Option<Glyph>>,
) -> Option<Vec<Contour>> {
    let mut pen = 0.0;
    let mut outlines = Vec::new();
    for character in text.chars() {
        let glyph = cached
            .entry(character)
            .or_insert_with(|| fonts.glyph(character))
            .as_ref()?;
        outlines.extend(
            glyph
                .contours
                .iter()
                .map(|contour| contour.map(|[x, y]| [x + pen, -y])),
        );
        pen += glyph.advance_ems;
    }
    let ([left, top], [right, bottom]) = outlines.iter().flat_map(Contour::points).fold(
        ([f64::INFINITY; 2], [f64::NEG_INFINITY; 2]),
        |([left, top], [right, bottom]), [x, y]| {
            ([left.min(x), top.min(y)], [right.max(x), bottom.max(y)])
        },
    );
    if left >= right || top >= bottom {
        return None;
    }
    let scale = (930.0 / (right - left)).min(720.0 / (bottom - top));
    let place = |[x, y]: EmPoint| Point {
        x: (640.0 + (x - (left + right) / 2.0) * scale).round() as i32,
        y: (640.0 + (y - (top + bottom) / 2.0) * scale).round() as i32,
    };
    Some(outlines.iter().map(|contour| contour.map(place)).collect())
}

fn still_shapes(sprite: &Sprite) -> Option<Vec<u16>> {
    let mut placed: Vec<_> = sprite
        .placements
        .iter()
        .map(|p| match p.change {
            Change::Place(id) if p.frame == 0 => Some((p.depth, id)),
            _ => None,
        })
        .collect::<Option<_>>()?;
    placed.sort_unstable();
    if placed.windows(2).any(|pair| pair[0].0 == pair[1].0) {
        return None;
    }
    Some(placed.into_iter().map(|(_, id)| id).collect())
}

fn key_caps(bytes: &[u8], prompt_style: PromptStyle) -> Option<(Vec<u8>, usize)> {
    let movie = Movie::parse(bytes)?;
    let classes: HashMap<u32, u16> = movie
        .classes()?
        .into_iter()
        .filter_map(|(sprite, name)| {
            let number = std::str::from_utf8(name.strip_prefix(PREFIX)?)
                .ok()?
                .parse()
                .ok()?;
            Some((number, sprite))
        })
        .collect();
    if classes.len() < 30
        || ![30, 31, 32, 33].iter().all(|id| classes.contains_key(id))
        || movie.defines_buttons()
    {
        return None;
    }
    let sprites = movie.sprites()?;
    let timeline = movie.timeline()?;
    let mut uses = HashMap::new();
    for placement in sprites
        .iter()
        .flat_map(|sprite| &sprite.placements)
        .chain(&timeline)
    {
        match placement.change {
            Change::Place(id) | Change::Mask(id) | Change::Replace(id) => {
                *uses.entry(id).or_insert(0u32) += 1
            }
            Change::Unread => return None,
            Change::Modify | Change::Remove => {}
        }
    }

    let fonts = font::Fonts::open();
    let mut glyphs = HashMap::new();
    let mut bodies: Vec<ShapeBody> = Vec::new();
    let mut ends = Vec::new();
    for &(number, action) in ACTIONS {
        let Some(sprite) = classes
            .get(&number)
            .and_then(|id| sprites.iter().find(|sprite| sprite.id == *id))
        else {
            continue;
        };
        let Some(shapes) = still_shapes(sprite) else {
            continue;
        };
        let [back, front, rest @ ..] = shapes.as_slice() else {
            continue;
        };
        if shapes
            .iter()
            .any(|id| uses.get(id) != Some(&1) || movie.shape_counts().get(id) != Some(&1))
        {
            continue;
        }
        let (back_color, front_color, outline) = match prompt_style {
            PromptStyle::PlayStation => {
                if let Some((contours, color)) = ps_face_symbol(action) {
                    ([32, 34, 42, 255], color, contours)
                } else if let Some(contours) =
                    ps_label(action).and_then(|text| label(text, &fonts, &mut glyphs))
                {
                    ([32, 34, 42, 255], [242, 245, 252, 255], contours)
                } else {
                    continue;
                }
            }
            PromptStyle::Keyboard => {
                let Some(outline) = prompt_key(action)
                    .and_then(key_label)
                    .and_then(|text| label(&text, &fonts, &mut glyphs))
                else {
                    continue;
                };
                ([255, 217, 232, 255], [38, 20, 32, 255], outline)
            }
            PromptStyle::Xbox => return None,
        };
        bodies.push(gfx::shape(*back, back_color, &[cap()])?);
        bodies.push(gfx::shape(*front, front_color, &outline)?);
        for &id in rest {
            bodies.push(gfx::shape(id, [0; 4], &[])?);
        }
        ends.push(bodies.len());
    }

    for (index, &end) in ends.iter().enumerate().rev() {
        let updated = movie.replace_shapes(&bodies[..end])?;
        if updated.len() <= bytes.len() {
            return Some((updated, index + 1));
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn playstation_face_symbols_and_labels_cover_buttons() {
        for action in ["a", "b", "x", "y"] {
            let (contours, _) = ps_face_symbol(action).expect("face button geometry");
            assert!(!contours.is_empty());
        }
        assert_eq!(ps_label("lb"), Some("L1"));
        assert_eq!(ps_label("rb"), Some("R1"));
        assert_eq!(ps_label("lt"), Some("L2"));
        assert_eq!(ps_label("rt"), Some("R2"));
        assert_eq!(ps_label("ls"), Some("L3"));
        assert_eq!(ps_label("rs"), Some("R3"));
        assert_eq!(ps_label("menu"), Some("OPT"));
        assert_eq!(ps_label("view"), Some("PAD"));
    }
}
