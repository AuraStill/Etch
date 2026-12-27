//! Shape only on edit. Cached alpha masks are shared by tiles, history and exports.
use super::*;
use cosmic_text::{Attrs, Buffer, FontSystem, Metrics, Shaping, SwashCache, Weight, Wrap};
use image::{Pixel, Rgba};
use std::sync::{Mutex, OnceLock};

#[derive(Clone, Debug, PartialEq)]
pub struct LabelSpec {
    pub tool: Tool,
    pub anchor: Point,
    pub tip: Option<Point>,
    pub text: String,
    pub size: u16,
    pub color: Color,
}

pub(super) struct Mask {
    pub w: u32,
    pub h: u32,
    alpha: Vec<u8>,
}

fn fonts() -> &'static Mutex<(FontSystem, SwashCache)> {
    static FONTS: OnceLock<Mutex<(FontSystem, SwashCache)>> = OnceLock::new();
    FONTS.get_or_init(|| Mutex::new((FontSystem::new(), SwashCache::new())))
}
pub fn warm_fonts() {
    let _ = fonts();
}

fn shape(spec: &LabelSpec, order: u32, limit: Region) -> Result<Mask> {
    ensure!((10..=144).contains(&spec.size), "字号须在 10 至 144 之间");
    ensure!(
        spec.text.chars().take(4001).count() <= 4000,
        "文字最多 4000 字"
    );
    ensure!(
        spec.tool == Tool::Step || !spec.text.trim().is_empty(),
        "请输入文字"
    );
    let size = spec.size as f32;
    let text = match spec.tool {
        Tool::Step if spec.text.trim().is_empty() => order.to_string(),
        Tool::Step => format!("{order}  {}", spec.text),
        _ => spec.text.clone(),
    };
    let pad = if spec.tool == Tool::Text {
        2
    } else {
        (size * 0.38).ceil() as u32
    };
    ensure!(
        limit.w > pad * 2 + size as u32,
        "选区太窄，请缩小字号或扩大选区"
    );
    let mut guard = fonts()
        .lock()
        .map_err(|_| anyhow::anyhow!("无法加载字体"))?;
    let (system, cache) = &mut *guard;
    if cache.image_cache.len() > 1024 {
        *cache = SwashCache::new();
    }
    let mut buffer = Buffer::new(system, Metrics::new(size, (size * 1.32).ceil()));
    buffer.set_size(Some((limit.w - 2 * pad) as f32), None);
    buffer.set_wrap(Wrap::WordOrGlyph);
    let attrs = Attrs::new().weight(if spec.tool == Tool::Step {
        Weight::BOLD
    } else {
        Weight::MEDIUM
    });
    buffer.set_text(&text, &attrs, Shaping::Advanced, None);
    buffer.shape_until_scroll(system, false);
    let mut width = 0f32;
    let mut height = 0f32;
    for run in buffer.layout_runs() {
        width = width.max(run.line_w);
        height = height.max(run.line_top + run.line_height);
    }
    let mut w = width.ceil() as u32 + pad * 2;
    let mut h = height.ceil() as u32 + pad * 2;
    if spec.tool == Tool::Step && spec.text.trim().is_empty() {
        w = w.max(h);
        h = w;
    }
    ensure!(
        w <= limit.w && h <= limit.h && w as u64 * h as u64 <= 4 * 1024 * 1024,
        "文字超出可用区域，请缩小字号或缩短文字"
    );
    let mut alpha = vec![0u8; (w * h) as usize];
    let ox = ((w as f32 - width) * 0.5).round() as i32;
    let oy = ((h as f32 - height) * 0.5).round() as i32;
    buffer.draw(
        system,
        cache,
        cosmic_text::Color::rgb(255, 255, 255),
        |x, y, sw, sh, c| {
            for j in y + oy..y + oy + sh as i32 {
                for i in x + ox..x + ox + sw as i32 {
                    if (i as u32) < w && (j as u32) < h {
                        let val = &mut alpha[j as usize * w as usize + i as usize];
                        *val = (*val).max(c.a());
                    }
                }
            }
        },
    );
    ensure!(
        alpha.iter().any(|&v| v != 0),
        "没有可绘制的字符，请检查系统字体"
    );
    Ok(Mask { w, h, alpha })
}

impl Editor {
    pub fn next_step(&self) -> u32 {
        self.scene
            .layers
            .iter()
            .filter_map(|l| match l.ink.as_ref() {
                Annotation::Step(s) => Some(s.order),
                _ => None,
            })
            .max()
            .unwrap_or(0)
            + 1
    }
    // Run on a worker using a document snapshot. Commit the result as one edit.
    pub fn set_label(
        &mut self,
        id: Option<LayerId>,
        spec: LabelSpec,
        limit: Region,
    ) -> Result<(LayerId, Region)> {
        ensure!(
            limit.fits(self.scene.dimensions()) && spec.anchor.is_finite(),
            "位置无效"
        );
        ensure!(
            matches!(spec.tool, Tool::Text | Tool::Step | Tool::Note),
            "请选择文字类工具"
        );
        let slot = match id {
            Some(id) => self.slot(id)?,
            None => self.scene.layers.len(),
        };
        let previous = self.scene.layers.get(slot);
        ensure!(
            previous.is_none_or(|l| l.tool() == spec.tool),
            "标注类型不匹配"
        );
        let order = match previous.map(|l| l.ink.as_ref()) {
            Some(Annotation::Step(s)) => s.order,
            _ if spec.tool == Tool::Step => self.next_step(),
            _ => 0,
        };
        let mask = shape(&spec, order, limit)?;
        let used: usize = self
            .scene
            .layers
            .iter()
            .enumerate()
            .filter(|(i, _)| *i != slot)
            .filter_map(|(_, l)| l.label.as_ref())
            .map(|m| m.alpha.len())
            .sum();
        ensure!(
            used + mask.alpha.len() <= 64 * 1024 * 1024,
            "文字图层过多，请减小字号"
        );
        let common = Common {
            id: id.unwrap_or_else(Uuid::new_v4),
            z: slot as i32 + 1,
            color: spec.color,
            opacity: 1.,
        };
        let id = common.id;
        let (w, h) = (mask.w as f32, mask.h as f32);
        let mut anchor = spec.anchor;
        let radius = w.min(h) / 2.;
        if spec.tool == Tool::Step {
            anchor.x -= radius;
            anchor.y -= h / 2.;
        }
        anchor.x = anchor
            .x
            .round()
            .clamp(limit.x as f32, (limit.x + limit.w - mask.w) as f32);
        anchor.y = anchor
            .y
            .round()
            .clamp(limit.y as f32, (limit.y + limit.h - mask.h) as f32);
        let font_size = spec.size as f32;
        let text = spec.text;
        let ink = match spec.tool {
            Tool::Note => Annotation::Note(NoteAnnotation {
                common,
                rect: RectF {
                    x: anchor.x,
                    y: anchor.y,
                    w,
                    h,
                },
                arrow_tip: spec.tip.unwrap_or(spec.anchor),
                line_end: None,
                text_anchor: anchor,
                text,
                font_size,
            }),
            Tool::Step => {
                let center = Point {
                    x: anchor.x + radius,
                    y: anchor.y + h / 2.,
                };
                Annotation::Step(StepAnnotation {
                    common,
                    circle_center: center,
                    radius,
                    line_end: center,
                    text_anchor: anchor,
                    text,
                    order,
                    seq: order as u64,
                    font_size,
                })
            }
            _ => Annotation::Text(TextAnnotation {
                common,
                anchor,
                text,
                font_size,
            }),
        };
        let layer = Layer::build(ink, Some(Arc::new(mask)), self.scene.full())?;
        Ok((id, self.record(slot, Some(layer))))
    }
}

impl Layer {
    pub(super) fn body(&self) -> Option<Region> {
        let mask = self.label.as_ref()?;
        let p = match self.ink.as_ref() {
            Annotation::Text(s) => s.anchor,
            Annotation::Note(s) => s.text_anchor,
            Annotation::Step(s) => s.text_anchor,
            _ => return None,
        };
        Some(Region {
            x: p.x.round() as u32,
            y: p.y.round() as u32,
            w: mask.w,
            h: mask.h,
        })
    }
    pub(super) fn draw_label(&self, out: &mut RgbaImage, area: Region) {
        let (Some(mask), Some(body)) = (&self.label, self.body()) else {
            return;
        };
        let color = self.ink.common().color;
        let fg = Rgba([color.r, color.g, color.b, color.a]);
        let text = self.tool() == Tool::Text;
        let mut ink = if text {
            fg
        } else if 299 * color.r as u32 + 587 * color.g as u32 + 114 * color.b as u32 > 148000 {
            Rgba([13, 23, 29, 255])
        } else {
            Rgba([255; 4])
        };
        if let Annotation::Note(n) = self.ink.as_ref() {
            let tip = n.arrow_tip;
            let end = Point {
                x: tip
                    .x
                    .clamp((body.x + 3) as f32, (body.x + body.w - 3) as f32),
                y: tip
                    .y
                    .clamp((body.y + 3) as f32, (body.y + body.h - 3) as f32),
            };
            let stroke = (n.font_size * 0.065).max(1.4);
            // Project just the strip touched by the leader onto each scanline.
            // Include the round tip, both caps and an extra antialias pixel.
            let margin = stroke * 2.4 + 1.;
            let top = (tip.y.min(end.y) - margin) as u32;
            let bottom = (tip.y.max(end.y) + margin).ceil() as u32;
            let dy = end.y - tip.y;
            let x_at = |y: f32| tip.x + (end.x - tip.x) * ((y - tip.y) / dy).clamp(0., 1.);
            for y in area.y.max(top)..(area.y + area.h).min(bottom) {
                let (a, b) = if dy.abs() < 0.001 {
                    (tip.x, end.x)
                } else {
                    (x_at(y as f32 - margin), x_at(y as f32 + margin))
                };
                let left = (a.min(b) - margin) as u32;
                let right = (a.max(b) + margin).ceil() as u32;
                for x in area.x.max(left)..(area.x + area.w).min(right) {
                    let p = Point {
                        x: x as f32 + 0.5,
                        y: y as f32 + 0.5,
                    };
                    let mut d = edit::distance(p, tip, end) - stroke;
                    if (p.x - tip.x).abs() <= margin && (p.y - tip.y).abs() <= margin {
                        d = d.min((p.x - tip.x).hypot(p.y - tip.y) - stroke * 2.4);
                    }
                    if d < 0.5 {
                        let mut c = fg;
                        c[3] = ((0.5 - d).clamp(0., 1.) * color.a as f32) as u8;
                        out.get_pixel_mut(x - area.x, y - area.y).blend(&c);
                    }
                }
            }
        }
        let radius = if self.tool() == Tool::Step {
            (body.h.min(body.w) as f32 * 0.5).min(if body.w == body.h { 1000. } else { 16. })
        } else {
            8.
        };
        for y in area.y.max(body.y)..(area.y + area.h).min(body.y + body.h) {
            for x in area.x.max(body.x)..(area.x + area.w).min(body.x + body.w) {
                let (i, j) = (x - body.x, y - body.y);
                let pixel = out.get_pixel_mut(x - area.x, y - area.y);
                if !text {
                    let dx = (radius - 0.5 - i.min(body.w - 1 - i) as f32).max(0.);
                    let dy = (radius - 0.5 - j.min(body.h - 1 - j) as f32).max(0.);
                    if dx == 0. || dy == 0. {
                        if color.a == 255 {
                            *pixel = fg;
                        } else {
                            pixel.blend(&fg);
                        }
                    } else {
                        let mut c = fg;
                        c[3] = ((radius + 0.5 - dx.hypot(dy)).clamp(0., 1.) * color.a as f32) as u8;
                        pixel.blend(&c);
                    }
                }
                ink[3] = ((mask.alpha[(j * body.w + i) as usize] as u16 * color.a as u16 + 127)
                    / 255) as u8;
                if ink[3] > 0 {
                    pixel.blend(&ink);
                }
            }
        }
    }
}

#[test]
fn projected_leaders_match_full_scan_outside_the_note() {
    let mut editor = Editor::new(RgbaImage::new(350, 240)).unwrap();
    let full = editor.scene().full();
    let spec = LabelSpec {
        tool: Tool::Note,
        text: "Etch".into(),
        size: 24,
        color: Color {
            r: 130,
            g: 0,
            b: 20,
            a: 255,
        },
        anchor: Point { x: 125., y: 98. },
        tip: Some(Point { x: 12., y: 14. }),
    };
    let (id, _) = editor.set_label(None, spec, full).unwrap();
    let body = editor.scene.layers[0].body().unwrap();
    let stroke = 24.0_f32 * 0.065;
    for (x, y) in [
        (9.1, 14.3),
        (330., 221.),
        (20., 135.),
        (343.7, 98.),
        (145., 0.),
        (0.1, 230.6),
        (350., 4.),
    ] {
        let tip = Point { x, y };
        editor.retarget(id, 0, tip).unwrap();
        let end = Point {
            x: x.clamp((body.x + 3) as f32, (body.x + body.w - 3) as f32),
            y: y.clamp((body.y + 3) as f32, (body.y + body.h - 3) as f32),
        };
        let pixels = editor.scene().render(full).unwrap();
        for (i, j, actual) in pixels.enumerate_pixels() {
            if (body.x..body.x + body.w).contains(&i) && (body.y..body.y + body.h).contains(&j) {
                continue;
            }
            let p = Point {
                x: i as f32 + 0.5,
                y: j as f32 + 0.5,
            };
            let d =
                (edit::distance(p, tip, end) - stroke).min((p.x - x).hypot(p.y - y) - stroke * 2.4);
            let mut expected = Rgba([0; 4]);
            expected.blend(&Rgba([130, 0, 20, ((0.5 - d) * 255.) as u8]));
            assert_eq!(*actual, expected, "tip {tip:?}, at {i},{j}");
        }
    }
}
