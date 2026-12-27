use super::{Layer, Point, Region};
use anyhow::{Context, Result};
use etch_core::domain::{Annotation, RectF};
use image::{Rgba, RgbaImage};
use tiny_skia::{LineCap, LineJoin, Paint, PathBuilder, Pixmap, Stroke, Transform};

pub fn arrow_head(a: Point, b: Point, stroke: f32) -> [Point; 2] {
    let angle = (b.y - a.y).atan2(b.x - a.x);
    let len = (stroke * 4.5).min((b.x - a.x).hypot(b.y - a.y) * 0.65);
    [angle - 0.5, angle + 0.5].map(|t| Point {
        x: b.x - len * t.cos(),
        y: b.y - len * t.sin(),
    })
}

// Project each gesture to a conservative damage rectangle once, never per frame.
pub(super) fn extent(item: &Annotation, full: Region) -> Region {
    let bounds = |r: RectF, margin: f32| {
        let left = (r.x - margin).floor() as u32;
        let top = (r.y - margin).floor() as u32;
        let right = ((r.x + r.w + margin).ceil() as u32).min(full.w);
        let bottom = ((r.y + r.h + margin).ceil() as u32).min(full.h);
        Region {
            x: left,
            y: top,
            w: right - left,
            h: bottom - top,
        }
    };
    let points = |ps: &[Point], stroke: f32| {
        let (mut x, mut y, mut max_x, mut max_y) = (ps[0].x, ps[0].y, ps[0].x, ps[0].y);
        for p in ps {
            x = x.min(p.x);
            y = y.min(p.y);
            max_x = max_x.max(p.x);
            max_y = max_y.max(p.y);
        }
        bounds(
            RectF {
                x,
                y,
                w: max_x - x,
                h: max_y - y,
            },
            stroke + 2.,
        )
    };
    match item {
        Annotation::Mosaic(v) => bounds(v.rect, 0.),
        Annotation::Rect(v) => bounds(v.rect, v.stroke + 2.),
        Annotation::Arrow(v) => {
            let [a, b] = arrow_head(v.from, v.to, v.stroke);
            points(&[v.from, v.to, a, b], v.stroke)
        }
        Annotation::Pen(v) | Annotation::Marker(v) => points(&v.points, v.stroke),
        _ => full,
    }
}

fn copy_region(source: &RgbaImage, r: Region) -> RgbaImage {
    if r.w == source.width() && r.h == source.height() {
        return source.clone();
    }
    let mut out = RgbaImage::new(r.w, r.h);
    for (y, row) in out.as_mut().chunks_exact_mut(r.w as usize * 4).enumerate() {
        let start = ((y + r.y as usize) * source.width() as usize + r.x as usize) * 4;
        row.copy_from_slice(&source.as_raw()[start..start + row.len()]);
    }
    out
}

pub(super) fn render(source: &RgbaImage, layers: &[Layer], area: Region) -> Result<RgbaImage> {
    if !layers.iter().any(|l| area.intersects(l.extent)) {
        return Ok(copy_region(source, area));
    }
    // Always use identical source-anchored antialias clips for preview, crop and export.
    let mut output = None;
    for y in (area.y / 512 * 512..area.y + area.h).step_by(512) {
        for x in (area.x / 512 * 512..area.x + area.w).step_by(512) {
            let cell = Region {
                x,
                y,
                w: 512.min(source.width() - x),
                h: 512.min(source.height() - y),
            };
            if !layers.iter().any(|l| cell.intersects(l.extent)) {
                continue;
            }
            let tile = render_cell(source, layers, cell)?;
            if cell == area {
                return Ok(tile);
            }
            let out = output.get_or_insert_with(|| copy_region(source, area));
            let left = x.max(area.x);
            let bytes = ((x + cell.w).min(area.x + area.w) - left) as usize * 4;
            for row in y.max(area.y)..(y + cell.h).min(area.y + area.h) {
                let i = ((row - y) * cell.w + left - x) as usize * 4;
                let j = ((row - area.y) * area.w + left - area.x) as usize * 4;
                out.as_mut()[j..j + bytes].copy_from_slice(&tile.as_raw()[i..i + bytes]);
            }
        }
    }
    output.context("无有效选区")
}

fn render_cell(source: &RgbaImage, layers: &[Layer], area: Region) -> Result<RgbaImage> {
    let mut out = copy_region(source, area);
    for item in layers {
        if !area.intersects(item.extent) {
            continue;
        }
        let layer = item.ink.as_ref();
        let mut path = PathBuilder::new();
        let width = match layer {
            Annotation::Rect(v) => {
                let r = v.rect;
                path.move_to(r.x, r.y);
                path.line_to(r.x + r.w, r.y);
                path.line_to(r.x + r.w, r.y + r.h);
                path.line_to(r.x, r.y + r.h);
                path.close();
                v.stroke
            }
            Annotation::Arrow(v) => {
                let [left, right] = arrow_head(v.from, v.to, v.stroke);
                path.move_to(v.from.x, v.from.y);
                path.line_to(v.to.x, v.to.y);
                path.move_to(left.x, left.y);
                path.line_to(v.to.x, v.to.y);
                path.line_to(right.x, right.y);
                v.stroke
            }
            Annotation::Pen(v) | Annotation::Marker(v) => {
                path.move_to(v.points[0].x, v.points[0].y);
                for p in &v.points[1..] {
                    path.line_to(p.x, p.y);
                }
                v.stroke
            }
            Annotation::Mosaic(v) => {
                mosaic(source, &mut out, area, v.rect, v.block);
                continue;
            }
            Annotation::Highlight(v) => {
                for (x, y, p) in out.enumerate_pixels_mut() {
                    let (px, py) = ((x + area.x) as f32 + 0.5, (y + area.y) as f32 + 0.5);
                    if !v
                        .areas
                        .iter()
                        .any(|r| px >= r.x && py >= r.y && px < r.x + r.w && py < r.y + r.h)
                    {
                        for c in &mut p.0[..3] {
                            *c = (*c as f32 * (1. - v.mask_opacity)).round() as u8;
                        }
                    }
                }
                continue;
            }
            Annotation::Text(_) | Annotation::Note(_) | Annotation::Step(_) => {
                item.draw_label(&mut out, area);
                continue;
            }
        };
        let Some(path) = path.finish() else { continue };
        let bounds = path.bounds();
        let margin = width.ceil() + 2.;
        let x0 = ((bounds.left() - margin).floor() as u32).max(area.x);
        let y0 = ((bounds.top() - margin).floor() as u32).max(area.y);
        let x1 = ((bounds.right() + margin).ceil() as u32).min(area.x + area.w);
        let y1 = ((bounds.bottom() + margin).ceil() as u32).min(area.y + area.h);
        if x0 >= x1 || y0 >= y1 {
            continue;
        }
        let mut paint = Paint::default();
        let c = layer.common().color;
        paint.set_color_rgba8(
            c.r,
            c.g,
            c.b,
            (c.a as f32 * layer.common().opacity).round() as u8,
        );
        let stroke = Stroke {
            width,
            line_cap: LineCap::Round,
            line_join: LineJoin::Round,
            ..Default::default()
        };
        // Isolate premultiplied pixels to the stroke. Unpainted transparent pixels stay byte-identical.
        let mut overlay = Pixmap::new(x1 - x0, y1 - y0).context("标注范围过大")?;
        overlay.stroke_path(
            &path,
            &paint,
            &stroke,
            Transform::from_translate(-(x0 as f32), -(y0 as f32)),
            None,
        );
        for (dy, row) in overlay
            .data()
            .chunks_exact((x1 - x0) as usize * 4)
            .enumerate()
        {
            let start =
                (((y0 - area.y) as usize + dy) * area.w as usize + (x0 - area.x) as usize) * 4;
            let dest = &mut out.as_mut()[start..start + row.len()];
            for (src, dst) in row
                .as_chunks::<4>()
                .0
                .iter()
                .zip(dest.as_chunks_mut::<4>().0)
            {
                if src[3] == 0 {
                    continue;
                }
                if src[3] == 255 {
                    dst.copy_from_slice(src);
                    continue;
                }
                let rem = dst[3] as u32 * (255 - src[3] as u32);
                let alpha = src[3] as u32 * 255 + rem;
                for i in 0..3 {
                    dst[i] = ((src[i] as u32 * 65025 + dst[i] as u32 * rem + alpha / 2) / alpha)
                        .min(255) as u8;
                }
                dst[3] = ((alpha + 127) / 255) as u8;
            }
        }
    }
    Ok(out)
}

/// Block origin and sample population are independent of tile and export boundaries.
fn mosaic(src: &RgbaImage, out: &mut RgbaImage, area: Region, rect: RectF, block: u32) {
    let (left, top) = (rect.x.floor() as u32, rect.y.floor() as u32);
    let right = ((rect.x + rect.w).ceil() as u32).min(src.width());
    let bottom = ((rect.y + rect.h).ceil() as u32).min(src.height());
    let start = |coord: u32, origin: u32| origin + coord.saturating_sub(origin) / block * block;
    for y in (start(area.y, top)..bottom.min(area.y + area.h)).step_by(block as usize) {
        let end_y = (y + block).min(bottom);
        for x in (start(area.x, left)..right.min(area.x + area.w)).step_by(block as usize) {
            let end_x = (x + block).min(right);
            let mut sum = [0u32; 3];
            for sy in y..end_y {
                for sx in x..end_x {
                    let pixel = src.get_pixel(sx, sy);
                    for i in 0..3 {
                        sum[i] += pixel[i] as u32 * pixel[3] as u32;
                    }
                }
            }
            let n = (end_x - x) * (end_y - y) * 255;
            let [r, g, b] = sum.map(|s| (s / n) as u8);
            for dy in y.max(area.y)..end_y.min(area.y + area.h) {
                for dx in x.max(area.x)..end_x.min(area.x + area.w) {
                    out.put_pixel(dx - area.x, dy - area.y, Rgba([r, g, b, 255]));
                }
            }
        }
    }
}
