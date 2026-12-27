//! All user geometry is stored in source pixels. The UI only owns the projection.
mod edit;
mod label;
mod paint;
pub use label::{LabelSpec, warm_fonts};
pub use uuid::Uuid as LayerId;
mod selection;
mod viewport;
pub use paint::arrow_head;
pub use selection::{SelectionAction, SelectionDrag};

use anyhow::{Result, ensure};
use etch_core::domain::*;
pub use etch_core::{
    domain::{Color, PointF as Point},
    services::ScrollStitcher,
};
use image::RgbaImage;
use std::{collections::VecDeque, sync::Arc};
use uuid::Uuid;
pub use viewport::{Region, Tile, Viewport};

pub const MAX_PIXELS: u64 = 128 * 1024 * 1024 / 4;
pub const MAX_EDGE: u32 = 32768;

pub fn check_size(w: u32, h: u32) -> Result<()> {
    ensure!(
        w > 0 && h > 0 && w.max(h) <= MAX_EDGE && u64::from(w) * u64::from(h) <= MAX_PIXELS,
        "图像须在 128 MiB 和 32768 像素边长以内"
    );
    Ok(())
}

pub trait CaptureSource {
    fn excludes_own_windows(&self) -> bool {
        false
    }
    fn capture(&self) -> Result<RgbaImage>;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tool {
    Pan,
    Select,
    Text,
    Note,
    Step,
    Crop,
    Rect,
    Arrow,
    Pen,
    Marker,
    Mosaic,
    Spotlight,
}

#[derive(Clone)]
pub struct Scene {
    source: Arc<RgbaImage>,
    layers: Arc<Vec<Layer>>,
}

#[derive(Clone)]
struct Layer {
    ink: Arc<Annotation>,
    extent: Region,
    label: Option<Arc<label::Mask>>,
}

// A change stores the two versions of just one layer. The image, glyph masks
// and paths are shared with in-flight exports, never replayed to undo an edit.
#[derive(Clone)]
struct Change {
    slot: usize,
    old: Option<Layer>,
    new: Option<Layer>,
    damage: Region,
    before: u64,
    after: u64,
}

impl Change {
    // Account for masks retained only by edits. Moving/recoloring shares the
    // same mask; those operations cost no additional glyph buffers.
    fn retained_bytes(&self) -> usize {
        let Some(old) = self.old.as_ref().and_then(|v| v.label.as_ref()) else {
            return 0;
        };
        if self
            .new
            .as_ref()
            .and_then(|v| v.label.as_ref())
            .is_some_and(|v| Arc::ptr_eq(v, old))
        {
            return 0;
        }
        old.w as usize * old.h as usize
    }
}

#[derive(Clone)]
pub struct Editor {
    scene: Scene,
    undo: VecDeque<Change>,
    redo: Vec<Change>,
    saved: u64,
    revision: u64,
    serial: u64,
    undo_bytes: usize,
}

impl Editor {
    pub fn new(source: RgbaImage) -> Result<Self> {
        Self::from_shared(Arc::new(source))
    }

    pub fn from_shared(source: Arc<RgbaImage>) -> Result<Self> {
        let (w, h) = source.dimensions();
        check_size(w, h)?;
        Ok(Self {
            scene: Scene {
                source,
                layers: Arc::default(),
            },
            redo: Vec::new(),
            undo: VecDeque::new(),
            saved: 0,
            revision: 0,
            serial: 0,
            undo_bytes: 0,
        })
    }
    pub fn scene(&self) -> &Scene {
        &self.scene
    }
    /// A freshly stitched image has no backing file, even before its first edit.
    pub fn from_capture(image: RgbaImage) -> Result<Self> {
        let mut editor = Self::new(image)?;
        editor.revision = 1;
        editor.serial = 1;
        Ok(editor)
    }
    pub fn mark_saved(&mut self) {
        self.saved = self.revision;
    }
    pub fn has_changes(&self) -> bool {
        self.saved != self.revision
    }
    pub fn can_undo(&self) -> bool {
        !self.undo.is_empty()
    }
    pub fn can_redo(&self) -> bool {
        !self.redo.is_empty()
    }

    fn apply(&mut self, change: &Change, forward: bool) {
        let (before, after) = if forward {
            (&change.old, &change.new)
        } else {
            (&change.new, &change.old)
        };
        let layers = Arc::make_mut(&mut self.scene.layers);
        match (before, after) {
            (None, Some(layer)) => layers.insert(change.slot, layer.clone()),
            (Some(_), Some(layer)) => layers[change.slot] = layer.clone(),
            (Some(_), None) => {
                layers.remove(change.slot);
            }
            (None, None) => unreachable!(),
        }
        self.revision = if forward { change.after } else { change.before };
    }

    fn record(&mut self, slot: usize, new: Option<Layer>) -> Region {
        let old = self.scene.layers.get(slot).cloned();
        let damage = match (&old, &new) {
            (Some(a), Some(b)) => a.extent.union(b.extent),
            (Some(l), None) | (None, Some(l)) => l.extent,
            _ => unreachable!(),
        };
        if old
            .as_ref()
            .zip(new.as_ref())
            .is_some_and(|(a, b)| a.ink == b.ink)
        {
            return damage;
        }
        self.serial += 1;
        let change = Change {
            slot,
            old,
            new,
            damage,
            before: self.revision,
            after: self.serial,
        };
        self.apply(&change, true);
        self.redo.clear();
        self.undo_bytes += change.retained_bytes();
        while self.undo.len() >= 100 || self.undo_bytes > 32 * 1024 * 1024 {
            let Some(evicted) = self.undo.pop_front() else {
                break;
            };
            self.undo_bytes -= evicted.retained_bytes();
        }
        self.undo.push_back(change);
        damage
    }

    pub fn history(&mut self, redo: bool) -> Option<Region> {
        let change = if redo {
            self.redo.pop()?
        } else {
            self.undo.pop_back()?
        };
        let damage = change.damage;
        self.apply(&change, redo);
        if redo {
            self.undo_bytes += change.retained_bytes();
            self.undo.push_back(change)
        } else {
            self.undo_bytes -= change.retained_bytes();
            self.redo.push(change)
        }
        Some(damage)
    }

    /// One gesture produces one checkpoint, regardless of pointer sample count.
    pub fn commit(
        &mut self,
        tool: Tool,
        points: Vec<Point>,
        color: Color,
        stroke: f32,
    ) -> Result<Region> {
        ensure!(
            points.len() >= 2 && stroke.is_finite() && stroke > 0.,
            "请在图上拖动"
        );
        let a = points[0];
        let b = points[points.len() - 1];
        let rect = RectF {
            x: a.x.min(b.x),
            y: a.y.min(b.y),
            w: (b.x - a.x).abs(),
            h: (b.y - a.y).abs(),
        };
        let common = Common {
            id: Uuid::new_v4(),
            z: i32::try_from(self.scene.layers.len() + 1)?,
            color,
            opacity: if tool == Tool::Marker { 0.4 } else { 1. },
        };
        let layer = match tool {
            Tool::Rect => Annotation::Rect(RectAnnotation {
                common,
                rect,
                stroke,
            }),
            Tool::Arrow => Annotation::Arrow(ArrowAnnotation {
                common,
                from: a,
                to: b,
                stroke,
            }),
            Tool::Pen => Annotation::Pen(PenAnnotation {
                common,
                points,
                stroke,
            }),
            Tool::Marker => Annotation::Marker(PenAnnotation {
                common,
                points,
                stroke,
            }),
            Tool::Mosaic => Annotation::Mosaic(MosaicAnnotation {
                common,
                rect,
                block: (stroke * 4.).clamp(8., 64.) as u32,
            }),
            Tool::Spotlight => Annotation::Highlight(HighlightAnnotation {
                common,
                areas: vec![rect],
                mask_opacity: 0.57,
            }),
            _ => anyhow::bail!("请选择绘图工具"),
        };
        let (w, h) = self.scene.dimensions();
        layer.validate(w, h)?;
        let extent = paint::extent(&layer, self.scene.full());
        Ok(self.record(
            self.scene.layers.len(),
            Some(Layer {
                ink: Arc::new(layer),
                extent,
                label: None,
            }),
        ))
    }
}

impl Scene {
    pub fn dimensions(&self) -> (u32, u32) {
        self.source.dimensions()
    }
    pub fn full(&self) -> Region {
        Region {
            x: 0,
            y: 0,
            w: self.source.width(),
            h: self.source.height(),
        }
    }
    pub fn render(&self, area: Region) -> Result<RgbaImage> {
        ensure!(area.fits(self.dimensions()), "选区超出图像范围");
        paint::render(&self.source, &self.layers, area)
    }

    /// OCR never receives the underlying image. Replace even small mosaic
    /// blocks with flat pixels before passing the crop to the local recognizer.
    pub fn recognition_input(&self, area: Region) -> Result<Arc<RgbaImage>> {
        // A screenshot is normally already opaque. Share it with the pipe
        // writer instead of making another full-height copy for long pages.
        let mut snapshot = self.output(area)?;
        let masks = self
            .layers
            .iter()
            .any(|l| l.tool() == Tool::Mosaic && l.extent.intersects(area));
        if !masks
            && snapshot
                .as_raw()
                .as_chunks::<4>()
                .0
                .iter()
                .all(|px| px[3] == 255)
        {
            return Ok(snapshot);
        }
        let pixels = Arc::make_mut(&mut snapshot);
        for l in self
            .layers
            .iter()
            .filter(|l| l.tool() == Tool::Mosaic && l.extent.intersects(area))
        {
            let r = l.extent;
            let left = area.x.max(r.x) - area.x;
            let right = (area.x + area.w).min(r.x + r.w) - area.x;
            for y in area.y.max(r.y)..(area.y + area.h).min(r.y + r.h) {
                let start = ((y - area.y) * area.w + left) as usize * 4;
                let end = start + (right - left) as usize * 4;
                pixels.as_mut()[start..end].fill(255);
            }
        }
        for pixel in pixels.pixels_mut() {
            let a = pixel[3] as u32;
            if a < 255 {
                for c in &mut pixel.0[..3] {
                    *c = ((*c as u32 * a + 255 * (255 - a) + 127) / 255) as u8;
                }
                pixel[3] = 255;
            }
        }
        Ok(snapshot)
    }
    /// Use the original bytes for unmodified full-size exports.
    pub fn output(&self, area: Region) -> Result<Arc<RgbaImage>> {
        if self.layers.is_empty() && self.full() == area {
            return Ok(self.source.clone());
        }
        Ok(Arc::new(self.render(area)?))
    }

    pub fn tile_bgra(&self, tile: Tile) -> Result<RgbaImage> {
        let area = tile.area;
        if tile.sample == 1
            && !self
                .layers
                .iter()
                .any(|layer| layer.extent.intersects(area))
        {
            ensure!(area.fits(self.dimensions()), "图块超出图像范围");
            // Copy and swizzle in one pass. The source and destination strides
            // differ at the right edge and on partial crops.
            let mut result = RgbaImage::new(area.w, area.h);
            let stride = self.source.width() as usize;
            let width = area.w as usize;
            let rows = self.source.as_raw().as_chunks::<4>().0;
            for (y, row) in result
                .as_mut()
                .as_chunks_mut::<4>()
                .0
                .chunks_exact_mut(width)
                .enumerate()
            {
                let start = (area.y as usize + y) * stride + area.x as usize;
                for (out, &[r, g, b, a]) in row.iter_mut().zip(&rows[start..start + width]) {
                    *out = [b, g, r, a];
                }
            }
            return Ok(result);
        }
        let mut pixels = self.render(area)?;
        if tile.sample > 1 {
            pixels = image::imageops::thumbnail(
                &pixels,
                area.w.div_ceil(tile.sample),
                area.h.div_ceil(tile.sample),
            );
        }
        for p in pixels.as_mut().as_chunks_mut::<4>().0 {
            p.swap(0, 2);
        }
        Ok(pixels)
    }
}
