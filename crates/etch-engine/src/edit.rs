use super::*;
use anyhow::{Context, bail};
impl Region {
    pub fn union(self, b: Self) -> Self {
        let (x, y) = (self.x.min(b.x), self.y.min(b.y));
        Self {
            x,
            y,
            w: (self.x + self.w).max(b.x + b.w) - x,
            h: (self.y + self.h).max(b.y + b.h) - y,
        }
    }
    fn near(self, p: Point, t: f32) -> bool {
        p.x >= self.x as f32 - t
            && p.y >= self.y as f32 - t
            && p.x <= (self.x + self.w) as f32 + t
            && p.y <= (self.y + self.h) as f32 + t
    }
}
pub(super) fn distance(p: Point, a: Point, b: Point) -> f32 {
    let (dx, dy) = (b.x - a.x, b.y - a.y);
    let k =
        (((p.x - a.x) * dx + (p.y - a.y) * dy) / (dx * dx + dy * dy).max(0.00001)).clamp(0., 1.);
    let (x, y) = (p.x - a.x - k * dx, p.y - a.y - k * dy);
    (x * x + y * y).sqrt()
}
fn rectangle(r: RectF) -> Region {
    Region {
        x: r.x.floor() as u32,
        y: r.y.floor() as u32,
        w: (r.x + r.w).ceil() as u32 - r.x.floor() as u32,
        h: (r.y + r.h).ceil() as u32 - r.y.floor() as u32,
    }
}

impl Layer {
    pub(super) fn build(
        ink: Annotation,
        label: Option<Arc<label::Mask>>,
        full: Region,
    ) -> Result<Self> {
        ink.validate(full.w, full.h)?;
        let mut layer = Self {
            ink: Arc::new(ink),
            label,
            extent: full,
        };
        layer.extent = if let Some(body) = layer.body() {
            ensure!(body.fits((full.w, full.h)), "文字超出范围");
            if let Annotation::Note(n) = layer.ink.as_ref() {
                let margin = (n.font_size * 0.2).max(5.);
                let x = (n.arrow_tip.x - margin) as u32;
                let y = (n.arrow_tip.y - margin) as u32;
                body.union(Region {
                    x,
                    y,
                    w: ((n.arrow_tip.x + margin).ceil() as u32).min(full.w) - x,
                    h: ((n.arrow_tip.y + margin).ceil() as u32).min(full.h) - y,
                })
            } else {
                body
            }
        } else {
            paint::extent(&layer.ink, full)
        };
        Ok(layer)
    }
    pub(super) fn tool(&self) -> Tool {
        match self.ink.as_ref() {
            Annotation::Text(_) => Tool::Text,
            Annotation::Note(_) => Tool::Note,
            Annotation::Step(_) => Tool::Step,
            Annotation::Rect(_) => Tool::Rect,
            Annotation::Arrow(_) => Tool::Arrow,
            Annotation::Pen(_) => Tool::Pen,
            Annotation::Marker(_) => Tool::Marker,
            Annotation::Mosaic(_) => Tool::Mosaic,
            Annotation::Highlight(_) => Tool::Spotlight,
        }
    }
    fn frame(&self) -> Region {
        match self.ink.as_ref() {
            Annotation::Highlight(h) => rectangle(h.areas[0]),
            Annotation::Rect(r) => rectangle(r.rect),
            _ => self.extent,
        }
    }
    fn hit(&self, p: Point, t: f32) -> bool {
        if !self.extent.near(p, t) {
            return false;
        }
        let edge = |r: RectF, t: f32| {
            rectangle(r).near(p, t)
                && (p.x <= r.x + t
                    || p.x >= r.x + r.w - t
                    || p.y <= r.y + t
                    || p.y >= r.y + r.h - t)
        };
        match self.ink.as_ref() {
            Annotation::Rect(r) => edge(r.rect, t + r.stroke / 2.),
            Annotation::Arrow(a) => {
                let [l, r] = arrow_head(a.from, a.to, a.stroke);
                [a.from, l, r]
                    .iter()
                    .any(|&v| distance(p, v, a.to) <= t + a.stroke / 2.)
            }
            Annotation::Pen(a) | Annotation::Marker(a) => a
                .points
                .windows(2)
                .any(|v| distance(p, v[0], v[1]) <= t + a.stroke / 2.),
            Annotation::Highlight(h) => edge(h.areas[0], t),
            Annotation::Note(n) => {
                let r = n.rect;
                let end = Point {
                    x: n.arrow_tip.x.clamp(r.x, r.x + r.w),
                    y: n.arrow_tip.y.clamp(r.y, r.y + r.h),
                };
                rectangle(r).near(p, t) || distance(p, n.arrow_tip, end) <= t + 3.
            }
            _ => true,
        }
    }
}
impl Editor {
    pub(super) fn slot(&self, id: LayerId) -> Result<usize> {
        self.scene
            .layers
            .iter()
            .rposition(|l| l.ink.id() == id)
            .context("标注已不存在")
    }
    fn get(&self, id: LayerId) -> Option<&Layer> {
        self.scene.layers.get(self.slot(id).ok()?)
    }
    pub fn hit(&self, p: Point, tolerance: f32) -> Option<LayerId> {
        self.scene
            .layers
            .iter()
            .rev()
            .find(|l| l.hit(p, tolerance))
            .map(|l| l.ink.id())
    }
    pub fn cycle(
        &self,
        current: Option<LayerId>,
        backwards: bool,
        clip: Region,
    ) -> Option<LayerId> {
        let layers = &self.scene.layers;
        let count = layers.len();
        let start = current.and_then(|id| self.slot(id).ok());
        (0..count)
            .map(|i| {
                let idx = if backwards {
                    (start.unwrap_or(0) + count - 1 - i) % count
                } else {
                    (start.map_or(0, |k| k + 1) + i) % count
                };
                &layers[idx]
            })
            .find(|layer| layer.frame().intersects(clip))
            .map(|layer| layer.ink.id())
    }
    pub fn last(&self) -> Option<LayerId> {
        self.scene.layers.last().map(|l| l.ink.id())
    }
    pub fn frame(&self, id: LayerId) -> Option<Region> {
        Some(self.get(id)?.frame())
    }
    pub fn tool(&self, id: LayerId) -> Option<Tool> {
        Some(self.get(id)?.tool())
    }
    pub fn style(&self, id: LayerId) -> Option<(Color, u8)> {
        let a = self.get(id)?.ink.as_ref();
        let width = match a {
            Annotation::Arrow(a) => a.stroke,
            Annotation::Rect(r) => r.stroke,
            Annotation::Pen(p) => p.stroke,
            Annotation::Marker(p) => p.stroke / 5.,
            Annotation::Mosaic(m) => m.block as f32 / 4.,
            _ => 4.,
        };
        Some((a.common().color, width as u8))
    }
    pub fn label(&self, id: LayerId) -> Option<LabelSpec> {
        let layer = self.get(id)?;
        let (anchor, tip, text, size) = match layer.ink.as_ref() {
            Annotation::Text(t) => (t.anchor, None, &t.text, t.font_size),
            Annotation::Note(n) => (n.text_anchor, Some(n.arrow_tip), &n.text, n.font_size),
            Annotation::Step(s) => (s.circle_center, None, &s.text, s.font_size),
            _ => return None,
        };
        Some(LabelSpec {
            tool: layer.tool(),
            anchor,
            tip,
            text: text.clone(),
            size: size as u16,
            color: layer.ink.common().color,
        })
    }
    pub fn remove(&mut self, id: LayerId) -> Result<Region> {
        Ok(self.record(self.slot(id)?, None))
    }
    fn mutate(
        &mut self,
        id: LayerId,
        f: impl FnOnce(&mut Annotation) -> Result<()>,
    ) -> Result<Region> {
        let slot = self.slot(id)?;
        let layer = &self.scene.layers[slot];
        let mut ink = (*layer.ink).clone();
        f(&mut ink)?;
        let updated = Layer::build(ink, layer.label.clone(), self.scene.full())?;
        Ok(self.record(slot, Some(updated)))
    }
    pub fn restyle(&mut self, id: LayerId, color: Color, width: u8) -> Result<Region> {
        ensure!((1..=32).contains(&width), "无效线宽");
        self.mutate(id, |a| {
            a.common_mut().color = color;
            match a {
                Annotation::Arrow(v) => v.stroke = width as f32,
                Annotation::Rect(v) => v.stroke = width as f32,
                Annotation::Pen(v) => v.stroke = width as f32,
                Annotation::Marker(v) => v.stroke = width as f32 * 5.,
                Annotation::Mosaic(v) => v.block = (width as u32 * 4).clamp(8, 64),
                Annotation::Highlight(_) => bail!("请拖动聚光边框调整范围"),
                _ => {}
            }
            Ok(())
        })
    }
    pub fn move_by(&mut self, id: LayerId, dx: i32, dy: i32) -> Result<Region> {
        let original = self.get(id).context("标注已不存在")?.frame();
        let to = original.translated(dx, dy, self.scene.dimensions());
        let (x, y) = (
            to.x as f32 - original.x as f32,
            to.y as f32 - original.y as f32,
        );
        let point = |p: &mut Point| {
            p.x += x;
            p.y += y;
        };
        let rect = |r: &mut RectF| {
            r.x += x;
            r.y += y;
        };
        self.mutate(id, |a| {
            match a {
                Annotation::Arrow(a) => {
                    point(&mut a.from);
                    point(&mut a.to);
                }
                Annotation::Rect(r) => rect(&mut r.rect),
                Annotation::Pen(p) | Annotation::Marker(p) => p.points.iter_mut().for_each(point),
                Annotation::Mosaic(m) => rect(&mut m.rect),
                Annotation::Highlight(h) => h.areas.iter_mut().for_each(rect),
                Annotation::Text(t) => point(&mut t.anchor),
                Annotation::Note(n) => {
                    point(&mut n.arrow_tip);
                    point(&mut n.text_anchor);
                    rect(&mut n.rect);
                    if let Some(p) = n.line_end.as_mut() {
                        point(p)
                    }
                }
                Annotation::Step(s) => {
                    point(&mut s.text_anchor);
                    point(&mut s.circle_center);
                    point(&mut s.line_end);
                }
            }
            Ok(())
        })
    }
    pub fn endpoints(&self, id: LayerId) -> Option<Vec<Point>> {
        match self.get(id)?.ink.as_ref() {
            Annotation::Arrow(a) => Some(vec![a.from, a.to]),
            Annotation::Note(n) => Some(vec![n.arrow_tip]),
            _ => None,
        }
    }
    pub fn retarget(&mut self, id: LayerId, index: usize, target: Point) -> Result<Region> {
        self.mutate(id, |a| {
            match a {
                Annotation::Arrow(a) if index == 0 => a.from = target,
                Annotation::Arrow(a) if index == 1 => a.to = target,
                Annotation::Note(n) if index == 0 => n.arrow_tip = target,
                _ => bail!("无法移动该端点"),
            }
            Ok(())
        })
    }
    pub fn resize(&mut self, id: LayerId, r: Region) -> Result<Region> {
        ensure!(r.fits(self.scene.dimensions()), "选区超出图像");
        let rect = RectF {
            x: r.x as f32,
            y: r.y as f32,
            w: r.w as f32,
            h: r.h as f32,
        };
        self.mutate(id, |a| {
            match a {
                Annotation::Rect(v) => v.rect = rect,
                Annotation::Mosaic(v) => v.rect = rect,
                Annotation::Highlight(v) => v.areas[0] = rect,
                _ => bail!("不能调整此标注的边框"),
            }
            Ok(())
        })
    }
}
