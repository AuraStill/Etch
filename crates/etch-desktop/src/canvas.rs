use super::{Command, LabelSpec, LayerId, Workbench};
use etch_engine::{Editor, Point as Pixel, Region, Scene, Tile, Tool, Viewport, arrow_head};
use etch_engine::{SelectionAction, SelectionDrag};
use gpui::{prelude::*, *};
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
};

type Tiles = HashMap<Tile, Arc<RenderImage>>;

#[::core::prelude::v1::test]
fn previews_are_reversible_and_only_matching_drafts_commit() {
    let mut board = Board::new(Editor::new(image::RgbaImage::new(520, 280)).unwrap());
    let full = board.editor.scene().full();
    let mut spec = LabelSpec {
        tool: Tool::Text,
        anchor: Pixel { x: 80., y: 120. },
        tip: None,
        text: "Etch".into(),
        size: 24,
        color: super::editing::ink(0),
    };
    let (layer, _) = board.editor.set_label(None, spec.clone(), full).unwrap();
    board.mark_saved();
    let original = board.editor.scene().render(full).unwrap();
    spec.text = "Etch 03".into();
    let preview = |b: &Board| {
        let mut editor = b.editor.clone();
        let (_, damage) = editor.set_label(Some(layer), spec.clone(), full).unwrap();
        LabelPreview {
            editor,
            layer,
            damage,
            spec: spec.clone(),
        }
    };
    board.show_preview(Some(preview(&board)));
    let shown = board.display_scene().render(full).unwrap();
    assert!(shown != original && !board.has_changes());
    assert!(
        board
            .accept_preview(&LabelSpec {
                size: 26,
                ..spec.clone()
            })
            .is_none()
    );
    board.show_preview(None);
    assert!(board.display_scene().render(full).unwrap() == original && !board.has_changes());
    board.show_preview(Some(preview(&board)));
    assert_eq!(board.accept_preview(&spec), Some(layer));
    assert!(*board.editor.scene().output(full).unwrap() == shown && board.has_changes());
    board.editor.history(false).unwrap();
    assert!(board.display_scene().render(full).unwrap() == original && !board.has_changes());
}

#[::core::prelude::v1::test]
fn repeated_capture_and_pin_release_cpu_images() {
    let source = Arc::new(image::RgbaImage::new(530, 270));
    for _ in 0..24 {
        let editor = Editor::from_shared(source.clone()).unwrap();
        let frozen = Board::pin(Board::prepare_capture(editor.clone()).unwrap());
        let pin = Board::pin(Board::prepare_pin(editor, (260., 135.), 2.).unwrap());
        let refs: Vec<_> = frozen
            .tiles
            .values()
            .chain(pin.tiles.values())
            .map(Arc::downgrade)
            .collect();
        assert!(refs.len() >= 2);
        drop((frozen, pin));
        assert_eq!(Arc::strong_count(&source), 1);
        assert!(refs.iter().all(|tile| tile.upgrade().is_none()));
    }
}

fn render_tiles(scene: &Scene, tiles: Vec<Tile>) -> anyhow::Result<Tiles> {
    tiles
        .into_iter()
        .map(|tile| {
            let pixels = scene.tile_bgra(tile)?;
            Ok((
                tile,
                Arc::new(RenderImage::new([image::Frame::new(pixels)])),
            ))
        })
        .collect()
}

pub struct Board {
    pub editor: Editor,
    pub reader: Option<super::reader::Reader>,
    preview: Option<LabelPreview>,
    pub view: Viewport,
    pub crop: Option<Region>,
    pub selected: Option<LayerId>,
    saved_crop: Option<Region>,
    pub drag: Option<Drag>,
    origin: Point<Pixels>,
    tiles: Tiles,
    dirty: HashSet<Tile>,
    hover: CursorStyle,
    pending: Option<Task<()>>,
    failed: bool,
}

// The original editor stays untouched until the user confirms the draft.
pub(super) struct LabelPreview {
    pub editor: Editor,
    pub layer: LayerId,
    pub damage: Region,
    pub spec: LabelSpec,
}

pub struct Drag {
    tool: Tool,
    points: Vec<Pixel>,
    last: Pixel,
    stroke: f32,
    selection: Option<SelectionDrag>,
    edit: Option<EditDrag>,
}

#[derive(Clone, Copy)]
enum EditDrag {
    Move,
    Resize(SelectionDrag),
    Endpoint(usize),
}
impl Board {
    fn display_scene(&self) -> &Scene {
        self.preview
            .as_ref()
            .map_or(&self.editor, |p| &p.editor)
            .scene()
    }
    pub(super) fn show_preview(&mut self, next: Option<LabelPreview>) {
        let old = self.preview.as_ref().map(|p| p.damage);
        let new = next.as_ref().map(|p| p.damage);
        self.preview = next;
        if let Some(area) = old.into_iter().chain(new).reduce(Region::union) {
            self.refresh_area(area);
        }
    }
    pub(super) fn accept_preview(&mut self, spec: &LabelSpec) -> Option<LayerId> {
        if &self.preview.as_ref()?.spec != spec {
            return None;
        }
        let next = self.preview.take()?;
        // In-flight tiles already describe this exact snapshot.
        self.editor = next.editor;
        Some(next.layer)
    }
    pub fn move_delta(&self, id: LayerId, dx: i32, dy: i32, overlay: bool) -> (i32, i32) {
        if overlay && let (Some(frame), Some(clip)) = (self.editor.frame(id), self.crop) {
            return frame.offset_inside(dx, dy, clip);
        }
        (dx, dy)
    }
    fn edit_handle(&self, p: Pixel) -> Option<EditDrag> {
        let id = self.selected?;
        let radius = 7. / self.view.scale();
        if let Some(points) = self.editor.endpoints(id)
            && let Some(i) = points
                .iter()
                .position(|a| (a.x - p.x).hypot(a.y - p.y) <= radius)
        {
            return Some(EditDrag::Endpoint(i));
        }
        if matches!(
            self.editor.tool(id),
            Some(Tool::Rect | Tool::Mosaic | Tool::Spotlight)
        ) {
            let gesture = SelectionDrag::start(p, self.editor.frame(id), radius);
            if !matches!(
                gesture.action(),
                SelectionAction::Draw | SelectionAction::Move
            ) {
                return Some(EditDrag::Resize(gesture));
            }
        }
        None
    }
    pub fn prepare_capture(editor: Editor) -> anyhow::Result<(Editor, Tiles)> {
        let size = editor.scene().dimensions();
        let view = Viewport::new(size, (size.0 as f32, size.1 as f32));
        let tiles = render_tiles(editor.scene(), view.tiles(1.))?;
        Ok((editor, tiles))
    }
    pub fn selection(&self) -> Option<Region> {
        if let Some(d) = &self.drag
            && let Some(gesture) = d.selection
        {
            return gesture
                .project(*d.points.last()?, self.editor.scene().dimensions())
                .or(self.crop);
        }
        self.crop
    }
    // Prepare the first batch off the UI thread, before showing a new window.
    pub fn prepare_pin(
        editor: Editor,
        size: (f32, f32),
        dpi: f32,
    ) -> anyhow::Result<(Editor, Tiles)> {
        let view = Viewport::new(editor.scene().dimensions(), size);
        let mut first = view.tiles(dpi);
        first.truncate(8);
        let tiles = render_tiles(editor.scene(), first)?;
        Ok((editor, tiles))
    }
    pub fn pin((editor, tiles): (Editor, Tiles)) -> Self {
        Self {
            tiles,
            ..Self::new(editor)
        }
    }
    pub fn new(editor: Editor) -> Self {
        let view = Viewport::new(editor.scene().dimensions(), (1., 1.));
        Self {
            editor,
            reader: None,
            preview: None,
            view,
            crop: None,
            selected: None,
            saved_crop: None,
            drag: None,
            origin: Point::default(),
            tiles: HashMap::new(),
            dirty: HashSet::new(),
            hover: CursorStyle::Crosshair,
            pending: None,
            failed: false,
        }
    }
    #[cfg(all(target_os = "macos", feature = "soak"))]
    pub(super) fn probe_tiles(&self) -> Vec<std::sync::Weak<RenderImage>> {
        self.tiles.values().map(Arc::downgrade).collect()
    }

    pub fn has_changes(&self) -> bool {
        self.crop != self.saved_crop || self.editor.has_changes()
    }
    pub fn mark_saved(&mut self) {
        self.editor.mark_saved();
        self.saved_crop = self.crop;
    }
    pub fn invalidate(&mut self, w: &mut Window) {
        self.invalidate_area(w, self.editor.scene().full());
    }
    pub fn invalidate_area(&mut self, w: &mut Window, area: Region) {
        self.pending = None;
        self.failed = false;
        self.dirty.retain(|tile| !tile.area.intersects(area));
        self.tiles.retain(|tile, image| {
            if !tile.area.intersects(area) {
                return true;
            }
            let _ = w.drop_image(image.clone());
            false
        });
    }
    // Keep the last complete tile visible while rasterizing ordinary strokes.
    // Redactions and history still invalidate immediately to avoid exposing pixels.
    pub(super) fn refresh_area(&mut self, area: Region) {
        self.pending = None;
        self.failed = false;
        self.dirty.extend(
            self.tiles
                .keys()
                .filter(|t| t.area.intersects(area))
                .copied(),
        );
    }
    fn selection_cursor(&self, position: Point<Pixels>) -> CursorStyle {
        if self.crop.is_none() || !self.bounds(self.editor.scene().full()).contains(&position) {
            return CursorStyle::Crosshair;
        }
        let p = self.view.unproject(self.local(position));
        match SelectionDrag::start(p, self.crop, 6. / self.view.scale()).action() {
            SelectionAction::Draw => CursorStyle::Crosshair,
            SelectionAction::Move => CursorStyle::OpenHand,
            SelectionAction::Horizontal => CursorStyle::ResizeLeftRight,
            SelectionAction::Vertical => CursorStyle::ResizeUpDown,
            SelectionAction::NorthWestSouthEast => CursorStyle::ResizeUpLeftDownRight,
            SelectionAction::NorthEastSouthWest => CursorStyle::ResizeUpRightDownLeft,
        }
    }
    fn local(&self, p: Point<Pixels>) -> Pixel {
        Pixel {
            x: (p.x - self.origin.x).into(),
            y: (p.y - self.origin.y).into(),
        }
    }
    pub(super) fn screen(&self, p: Pixel) -> Point<Pixels> {
        let p = self.view.project(p);
        self.origin + point(px(p.x), px(p.y))
    }
    pub fn bounds(&self, r: Region) -> Bounds<Pixels> {
        let a = self.screen(Pixel {
            x: r.x as f32,
            y: r.y as f32,
        });
        let b = self.screen(Pixel {
            x: (r.x + r.w) as f32,
            y: (r.y + r.h) as f32,
        });
        Bounds::from_corners(a, b)
    }

    fn paint(
        &mut self,
        bounds: Bounds<Pixels>,
        ink: u32,
        tool: Tool,
        overlay: bool,
        w: &mut Window,
        cx: &mut Context<Workbench>,
    ) {
        self.origin = bounds.origin;
        self.view
            .resize((bounds.size.width.into(), bounds.size.height.into()));
        let visible = self.view.tiles(w.scale_factor());
        let full = self.bounds(self.editor.scene().full());
        w.paint_quad(fill(full, rgb(0x232e30)));
        // Keep a single in-flight batch. Dropping the board cancels delivery to a newer document.
        if self.pending.is_none() && !self.failed {
            let missing = visible
                .iter()
                .filter(|t| !self.tiles.contains_key(t) || self.dirty.contains(t))
                .take(8)
                .copied()
                .collect::<Vec<_>>();
            if !missing.is_empty() {
                let scene = self.display_scene().clone();
                self.pending = Some(cx.spawn_in(w, async move |weak, cx| {
                    let batch = cx
                        .background_spawn(async move { render_tiles(&scene, missing) })
                        .await;
                    let _ = weak.update_in(cx, |app, w, cx| {
                        let Some(b) = &mut app.board else { return };
                        b.pending = None;
                        match batch {
                            Ok(images) => {
                                for (tile, image) in images {
                                    b.dirty.remove(&tile);
                                    if let Some(old) = b.tiles.insert(tile, image) {
                                        let _ = w.drop_image(old);
                                    }
                                }
                            }
                            Err(err) => {
                                b.failed = true;
                                app.message = err.to_string();
                            }
                        }
                        cx.notify();
                    });
                }));
            }
        }
        // Evict offscreen tiles explicitly, including Metal atlas entries.
        if self.tiles.len() > visible.len() + 12 {
            self.tiles.retain(|tile, image| {
                let keep = visible.contains(tile);
                if !keep {
                    self.dirty.remove(tile);
                    let _ = w.drop_image(image.clone());
                }
                keep
            });
        }
        for tile in visible {
            if let Some(image) = self.tiles.get(&tile) {
                // Adjacent tiles must round their shared edge identically.
                let bounds = self.bounds(tile.area);
                let rect = Bounds::from_corners(
                    w.pixel_snap_point(bounds.origin),
                    w.pixel_snap_point(bounds.bottom_right()),
                );
                if w.paint_image(rect, rect, Corners::default(), image.clone(), 0, false)
                    .is_err()
                {
                    w.paint_quad(outline(rect, rgb(0xfb6969), BorderStyle::Solid));
                }
            }
        }
        let mut region = self.selection();
        if let Some(d) = &self.drag {
            let start = d.points[0];
            let end = *d.points.last().unwrap_or(&start);
            let a = self.screen(start);
            let z = self.screen(end);
            let mut path = PathBuilder::stroke(px(d.stroke * self.view.scale()));
            match d.tool {
                Tool::Select => {
                    if let Some(EditDrag::Endpoint(i)) = d.edit
                        && let Some(id) = self.selected
                    {
                        let other = self
                            .editor
                            .endpoints(id)
                            .and_then(|pts| pts.get(1 - i).copied())
                            .unwrap_or(start);
                        path.move_to(self.screen(other));
                        path.line_to(z);
                    }
                }
                Tool::Note => {
                    path.move_to(a);
                    path.line_to(z);
                }
                Tool::Text | Tool::Step | Tool::Crop => {}
                Tool::Spotlight => region = Region::between(start, end),
                Tool::Rect | Tool::Mosaic => {
                    if let Some(area) = Region::between(start, end) {
                        let r = self.bounds(area);
                        if d.tool == Tool::Mosaic {
                            w.paint_quad(fill(r, rgb(0x364548)));
                        }
                        path.add_polygon(
                            &[r.origin, r.top_right(), r.bottom_right(), r.bottom_left()],
                            true,
                        );
                    }
                }
                Tool::Arrow => {
                    path.move_to(a);
                    path.line_to(z);
                    let [left, right] = arrow_head(start, end, d.stroke);
                    path.move_to(self.screen(left));
                    path.line_to(z);
                    path.line_to(self.screen(right));
                }
                Tool::Pen | Tool::Marker => {
                    path.move_to(a);
                    for p in d.points.iter().skip(1) {
                        path.line_to(self.screen(*p));
                    }
                }
                Tool::Pan => {}
            }
            if let Ok(p) = path.build() {
                let alpha = if d.tool == Tool::Marker { 102 } else { 255 };
                w.paint_path(p, rgba((ink & 0xffffff00) | ((ink & 255) * alpha / 255)));
            }
        }
        if let Some(area) = region {
            let r = self.bounds(area);
            let a = full.origin;
            let b = full.bottom_right();
            let c = r.origin;
            let d = r.bottom_right();
            for (from, to) in [
                (a, point(b.x, c.y)),
                (point(a.x, d.y), b),
                (point(a.x, c.y), point(c.x, d.y)),
                (point(d.x, c.y), point(b.x, d.y)),
            ] {
                if to.x > from.x && to.y > from.y {
                    w.paint_quad(fill(Bounds::from_corners(from, to), rgba(0x040a10ac)));
                }
            }
            w.paint_quad(outline(r, rgb(0x61f6ba), BorderStyle::Solid));
            if tool == Tool::Crop && self.drag.is_none() {
                for handle in area.handles() {
                    let c = self.screen(handle);
                    let rect = Bounds::new(c - point(px(3.5), px(3.5)), size(px(7.), px(7.)));
                    w.paint_quad(fill(rect, rgb(0xeefff8)));
                    w.paint_quad(outline(rect, rgb(0x13805a), BorderStyle::Solid));
                }
            }
        } else if overlay && self.drag.is_none() {
            w.paint_quad(fill(full, rgba(0x040a1049)));
        }
        if let Some(reader) = &self.reader {
            if let Some(layout) = &reader.layout {
                let top = self.view.unproject(Pixel::default()).y;
                let bottom = self
                    .view
                    .unproject(Pixel {
                        x: 0.,
                        y: bounds.size.height.into(),
                    })
                    .y;
                for r in layout.boxes(top, bottom) {
                    w.paint_quad(fill(self.bounds(r), rgba(0x48a4ff68)));
                }
            }
            return;
        }
        if self.preview.is_none()
            && let Some(id) = self.selected
            && let Some(mut frame) = self.editor.frame(id)
        {
            if let Some(d) = &self.drag
                && let Some(&end) = d.points.last()
            {
                let start = d.points[0];
                let size = self.editor.scene().dimensions();
                frame = match d.edit {
                    Some(EditDrag::Move) => {
                        let (dx, dy) = self.move_delta(
                            id,
                            (end.x - start.x).round() as i32,
                            (end.y - start.y).round() as i32,
                            overlay,
                        );
                        frame.translated(dx, dy, size)
                    }
                    Some(EditDrag::Resize(g)) => g.project(end, size).unwrap_or(frame),
                    _ => frame,
                };
            }
            let rect = self.bounds(frame);
            w.paint_quad(outline(rect, rgb(0x58cbff), BorderStyle::Solid));
            if self.drag.is_none() {
                let handles = if matches!(
                    self.editor.tool(id),
                    Some(Tool::Rect | Tool::Mosaic | Tool::Spotlight)
                ) {
                    frame.handles().to_vec()
                } else {
                    self.editor.endpoints(id).unwrap_or_default()
                };
                for handle in handles {
                    let box_ = Bounds::new(
                        self.screen(handle) - point(px(4.), px(4.)),
                        size(px(8.), px(8.)),
                    );
                    w.paint_quad(fill(box_, rgb(0xffffff)));
                    w.paint_quad(outline(box_, rgb(0x006ba4), BorderStyle::Solid));
                }
            }
        }
    }
}

impl Workbench {
    pub(super) fn start_drag(
        &mut self,
        e: &MouseDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.reader().is_some()
            && self.draft.is_none()
            && let Some(b) = self.board.as_mut()
        {
            let p = b.view.unproject(b.local(e.position));
            if let Some(layout) = b.reader.as_mut().and_then(|r| r.layout.as_mut()) {
                layout.pointer(p, e.click_count);
                self.focus.focus(w, cx);
                cx.notify();
            }
            return;
        }
        // Keep rapid numbered clicks in order while the first glyphs are being shaped.
        if self.busy
            && self.after_label.is_none()
            && self.tool == Tool::Step
            && self
                .draft
                .as_ref()
                .is_some_and(|d| d.id.is_none() && d.spec.tool == Tool::Step)
            && let Some(b) = &self.board
            && e.button == MouseButton::Left
        {
            let target = if self.overlay.is_some() {
                b.crop.unwrap_or_else(|| b.editor.scene().full())
            } else {
                b.editor.scene().full()
            };
            if b.bounds(target).contains(&e.position) && self.step_queue.len() < 32 {
                self.step_queue.push_back(LabelSpec {
                    tool: Tool::Step,
                    anchor: b.view.unproject(b.local(e.position)),
                    tip: None,
                    text: String::new(),
                    size: self.font_size,
                    color: self.color,
                });
            }
            return;
        }
        if self.busy || self.confirming || self.draft.is_some() {
            return;
        }
        if self.overlay.is_some() && e.button == MouseButton::Middle {
            return;
        }
        if e.click_count == 2
            && self.tool == Tool::Crop
            && self.overlay.is_some()
            && self
                .board
                .as_ref()
                .is_some_and(|b| b.crop.is_some_and(|r| b.bounds(r).contains(&e.position)))
        {
            self.dispatch(Command::Copy, w, cx);
            return;
        }
        let Some(b) = &mut self.board else { return };
        self.focus.focus(w, cx);
        let last = b.local(e.position);
        let mut tool = if e.button == MouseButton::Middle {
            Tool::Pan
        } else {
            self.tool
        };
        if !b.bounds(b.editor.scene().full()).contains(&e.position) && tool != Tool::Pan {
            return;
        }
        let start = b.view.unproject(last);
        if self.overlay.is_some()
            && tool != Tool::Crop
            && !b.crop.is_some_and(|r| b.bounds(r).contains(&e.position))
        {
            return;
        }
        let mut edit = None;
        if e.click_count == 2
            && matches!(tool, Tool::Select | Tool::Text | Tool::Note)
            && let Some(id) = b.editor.hit(start, 5. / b.view.scale())
            && let Some(spec) = b.editor.label(id)
        {
            b.selected = Some(id);
            self.tool = Tool::Select;
            self.begin_label(Some(id), spec, w, cx);
            return;
        }
        if tool == Tool::Select {
            edit = b.edit_handle(start);
            if edit.is_none() {
                b.selected = b.editor.hit(start, 5. / b.view.scale());
                if let Some(id) = b.selected {
                    if let Some((color, width)) = b.editor.style(id) {
                        self.color = color;
                        self.width = width;
                    }
                    edit = Some(EditDrag::Move);
                } else if self.overlay.is_none() {
                    tool = Tool::Pan;
                } else {
                    cx.notify();
                    return;
                }
            }
        }
        let selection =
            (tool == Tool::Crop).then(|| SelectionDrag::start(start, b.crop, 6. / b.view.scale()));
        let stroke = self.width as f32 * if tool == Tool::Marker { 5. } else { 1. };
        b.drag = Some(Drag {
            tool,
            points: vec![start],
            last,
            stroke,
            selection,
            edit,
        });
        self.message.clear();
        cx.notify();
    }
    fn drag_to(&mut self, position: Point<Pixels>, cx: &mut Context<Self>) {
        let Some(b) = &mut self.board else { return };
        let pos = b.local(position);
        if let Some(layout) = b.reader.as_mut().and_then(|r| r.layout.as_mut()) {
            if layout.dragging {
                layout.pointer(b.view.unproject(pos), 0);
                cx.notify();
            }
            return;
        }
        let Some(d) = &mut b.drag else {
            if matches!(self.tool, Tool::Crop | Tool::Select) {
                let hover = if self.tool == Tool::Select {
                    let p = b.view.unproject(pos);
                    match b.edit_handle(p) {
                        Some(EditDrag::Endpoint(_)) => CursorStyle::Crosshair,
                        Some(EditDrag::Resize(g)) => match g.action() {
                            SelectionAction::Horizontal => CursorStyle::ResizeLeftRight,
                            SelectionAction::Vertical => CursorStyle::ResizeUpDown,
                            SelectionAction::NorthWestSouthEast => {
                                CursorStyle::ResizeUpLeftDownRight
                            }
                            _ => CursorStyle::ResizeUpRightDownLeft,
                        },
                        _ if b.bounds(b.editor.scene().full()).contains(&position)
                            && b.editor.hit(p, 5. / b.view.scale()).is_some() =>
                        {
                            CursorStyle::OpenHand
                        }
                        _ => CursorStyle::Arrow,
                    }
                } else {
                    b.selection_cursor(position)
                };
                if b.hover != hover {
                    b.hover = hover;
                    cx.notify();
                }
            }
            return;
        };
        if d.tool == Tool::Pan {
            b.view.pan(pos.x - d.last.x, pos.y - d.last.y);
        } else {
            let mut target = b.view.unproject(pos);
            if self.overlay.is_some()
                && d.tool != Tool::Crop
                && let Some(r) = b.crop
            {
                target.x = target.x.clamp(r.x as f32, (r.x + r.w) as f32);
                target.y = target.y.clamp(r.y as f32, (r.y + r.h) as f32);
            }
            if matches!(d.tool, Tool::Pen | Tool::Marker) {
                if (pos.x - d.last.x).hypot(pos.y - d.last.y) < 0.6 {
                    return;
                }
            } else {
                d.points.truncate(1);
            }
            d.points.push(target);
        }
        d.last = pos;
        cx.notify();
    }
    pub(super) fn end_drag(&mut self, e: &MouseUpEvent, w: &mut Window, cx: &mut Context<Self>) {
        self.drag_to(e.position, cx);
        let Some(b) = &mut self.board else { return };
        if let Some(layout) = b.reader.as_mut().and_then(|r| r.layout.as_mut()) {
            layout.release();
            cx.notify();
            return;
        }
        let Some(d) = b.drag.take() else { return };
        cx.notify();
        if d.tool == Tool::Pan || d.points.len() < 2 {
            return;
        }
        let a = d.points[0];
        let z = d.points[d.points.len() - 1];
        if matches!(d.tool, Tool::Note | Tool::Text | Tool::Step) {
            let mut anchor = a;
            if d.tool == Tool::Note {
                anchor = if (a.x - z.x).hypot(a.y - z.y) > 5. / b.view.scale() {
                    z
                } else {
                    let shift = self.font_size as f32 * 2.;
                    let limit = b.crop.unwrap_or_else(|| b.editor.scene().full());
                    Pixel {
                        x: if a.x + shift * 3. < (limit.x + limit.w) as f32 {
                            a.x + shift
                        } else {
                            (a.x - shift * 3.).max(limit.x as f32)
                        },
                        y: if a.y > limit.y as f32 + 2. * shift {
                            a.y - shift * 1.5
                        } else {
                            a.y + shift
                        },
                    }
                };
            }
            let spec = LabelSpec {
                tool: d.tool,
                anchor,
                tip: (d.tool == Tool::Note).then_some(a),
                size: self.font_size,
                text: String::new(),
                color: self.color,
            };
            if d.tool == Tool::Step {
                self.draft = Some(super::input::Draft::new(None, spec));
                self.finish_text(w, cx);
            } else {
                self.begin_label(None, spec, w, cx);
            }
            return;
        }
        if d.points.len() == 2 && a == z {
            return;
        }
        if let Some(op) = d.edit
            && let Some(id) = b.selected
        {
            let result = match op {
                EditDrag::Move => {
                    let (dx, dy) = b.move_delta(
                        id,
                        (z.x - a.x).round() as i32,
                        (z.y - a.y).round() as i32,
                        self.overlay.is_some(),
                    );
                    b.editor.move_by(id, dx, dy)
                }
                EditDrag::Endpoint(i) => b.editor.retarget(id, i, z),
                EditDrag::Resize(g) => {
                    let Some(r) = g.project(z, b.editor.scene().dimensions()) else {
                        return;
                    };
                    b.editor.resize(id, r)
                }
            };
            match result {
                Ok(damage) if b.editor.tool(id) == Some(Tool::Mosaic) => {
                    b.invalidate_area(w, damage)
                }
                Ok(damage) => b.refresh_area(damage),
                Err(err) => self.message = err.to_string(),
            }
            return;
        }
        if d.tool == Tool::Crop {
            if let Some(r) = d
                .selection
                .and_then(|gesture| gesture.project(z, b.editor.scene().dimensions()))
            {
                b.crop = Some(r);
            }
            return;
        }
        match b.editor.commit(d.tool, d.points, self.color, d.stroke) {
            Ok(damage) => {
                if d.tool == Tool::Mosaic {
                    b.invalidate_area(w, damage);
                } else {
                    b.refresh_area(damage);
                }
            }
            Err(err) => self.message = err.to_string(),
        }
    }
    pub fn canvas(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let weak = cx.weak_entity();
        let cursor = match (&self.board, self.tool) {
            (Some(b), _) if b.reader.is_some() => CursorStyle::IBeam,
            (Some(b), Tool::Crop) if b.crop.is_some() => {
                if b.drag.is_some() && b.hover == CursorStyle::OpenHand {
                    CursorStyle::ClosedHand
                } else {
                    b.hover
                }
            }
            (_, Tool::Pan) => CursorStyle::OpenHand,
            (Some(b), Tool::Select) if b.drag.is_some() => CursorStyle::ClosedHand,
            (Some(b), Tool::Select) => b.hover,
            (_, Tool::Text) => CursorStyle::IBeam,
            _ => CursorStyle::Crosshair,
        };
        div()
            .id("canvas")
            .flex_1()
            .min_w_0()
            .h_full()
            .overflow_hidden()
            .cursor(cursor)
            .bg(rgb(0x0b1013))
            .on_mouse_down(MouseButton::Left, cx.listener(Self::start_drag))
            .on_mouse_down(MouseButton::Middle, cx.listener(Self::start_drag))
            .on_mouse_move(
                cx.listener(|app, e: &MouseMoveEvent, _, cx| app.drag_to(e.position, cx)),
            )
            .on_mouse_up(MouseButton::Left, cx.listener(Self::end_drag))
            .on_mouse_up(MouseButton::Middle, cx.listener(Self::end_drag))
            .on_mouse_up_out(MouseButton::Left, cx.listener(Self::end_drag))
            .on_mouse_up_out(MouseButton::Middle, cx.listener(Self::end_drag))
            .on_scroll(cx.listener(|app, e: &ScrollEvent, _, cx| {
                let Some(b) = &mut app.board else { return };
                if app.overlay.is_some() || app.draft.is_some() || b.drag.is_some() {
                    return;
                }
                let delta = e.delta.pixel_delta(px(32.));
                let dy = f32::from(delta.y);
                if e.delta.precise() && !e.modifiers.secondary(cx) {
                    b.view.pan(delta.x.into(), dy);
                } else {
                    b.view
                        .zoom(b.local(e.position), (dy.clamp(-180., 180.) * 0.005).exp());
                }
                cx.notify();
            }))
            .on_pinch(cx.listener(|app, e: &PinchEvent, _, cx| {
                if app.overlay.is_none()
                    && app.draft.is_none()
                    && let Some(b) = &mut app.board
                    && b.drag.is_none()
                {
                    b.view.zoom(b.local(e.position), 1. + e.delta);
                    cx.notify();
                }
            }))
            .child(
                gpui::canvas(
                    |_, _, _| (),
                    move |bounds, _, w, cx| {
                        let _ = weak.update(cx, |app, cx| {
                            if let Some(b) = &mut app.board {
                                b.paint(
                                    bounds,
                                    super::palette::packed(app.color),
                                    app.tool,
                                    app.overlay.is_some(),
                                    w,
                                    cx,
                                );
                            }
                        });
                    },
                )
                .size_full(),
            )
    }
}
