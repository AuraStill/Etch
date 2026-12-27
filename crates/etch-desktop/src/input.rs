//! UTF-8 storage, UTF-16 platform ranges, grapheme-aware keyboard navigation.
use super::*;
use std::ops::Range;
use unicode_segmentation::UnicodeSegmentation;

fn byte(text: &str, offset: usize) -> usize {
    let mut n = 0;
    for (i, c) in text.char_indices() {
        n += c.len_utf16();
        if n > offset {
            return i;
        }
    }
    text.len()
}
fn bytes(text: &str, r: Range<usize>) -> Range<usize> {
    byte(text, r.start)..byte(text, r.end.max(r.start))
}
fn utf16(text: &str, r: Range<usize>) -> Range<usize> {
    text[..r.start].encode_utf16().count()..text[..r.end].encode_utf16().count()
}

struct Row {
    span: Range<usize>,
    origin: Point<Pixels>,
    line: ShapedLine,
}
type Snapshot = (String, usize, usize);

pub(super) struct Draft {
    pub id: Option<LayerId>,
    pub spec: LabelSpec,
    pub preview_task: Option<Task<()>>,
    dirty: bool,
    anchor: usize,
    cursor: usize,
    marked: Option<Range<usize>>,
    rows: Vec<Row>,
    dragging: bool,
    undo: Vec<Snapshot>,
    redo: Vec<Snapshot>,
}
impl Draft {
    pub fn new(id: Option<LayerId>, spec: LabelSpec) -> Self {
        let cursor = spec.text.len();
        Self {
            id,
            spec,
            preview_task: None,
            dirty: false,
            anchor: cursor,
            cursor,
            marked: None,
            rows: Vec::new(),
            dragging: false,
            undo: Vec::new(),
            redo: Vec::new(),
        }
    }
    pub fn composing(&self) -> bool {
        self.marked.is_some()
    }
    fn range(&self) -> Range<usize> {
        self.cursor.min(self.anchor)..self.cursor.max(self.anchor)
    }
    fn snapshot(&self) -> Snapshot {
        (self.spec.text.clone(), self.anchor, self.cursor)
    }
    fn restore(&mut self, redo: bool) {
        let previous = if redo {
            self.redo.pop()
        } else {
            self.undo.pop()
        };
        if let Some(state) = previous {
            let current = self.snapshot();
            if redo {
                self.undo.push(current)
            } else {
                self.redo.push(current)
            };
            (self.spec.text, self.anchor, self.cursor) = state;
            self.dirty = true;
            self.rows.clear();
        }
    }
    fn replace(
        &mut self,
        range: Option<Range<usize>>,
        s: &str,
        marked: bool,
        selected: Option<Range<usize>>,
    ) -> bool {
        let r = range
            .map(|r| bytes(&self.spec.text, r))
            .or_else(|| self.marked.clone())
            .unwrap_or_else(|| self.range());
        if self.spec.text[..r.start].chars().count()
            + self.spec.text[r.end..].chars().count()
            + s.chars().take(4001).count()
            > 4000
        {
            return false;
        }
        if self.marked.is_none() {
            if self.undo.len() == 64 {
                self.undo.remove(0);
            }
            self.undo.push(self.snapshot());
            self.redo.clear();
        }
        self.spec.text.replace_range(r.clone(), s);
        self.dirty = true;
        let end = r.start + s.len();
        self.marked = (marked && !s.is_empty()).then_some(r.start..end);
        if let Some(sel) = selected {
            let sel = bytes(s, sel);
            self.anchor = r.start + sel.start;
            self.cursor = r.start + sel.end;
        } else {
            self.anchor = end;
            self.cursor = end;
        }
        self.rows.clear();
        true
    }
    fn boundary(&self, right: bool) -> usize {
        let text = &self.spec.text;
        if right {
            text[self.cursor..]
                .graphemes(true)
                .next()
                .map_or(text.len(), |s| self.cursor + s.len())
        } else {
            text[..self.cursor]
                .grapheme_indices(true)
                .next_back()
                .map_or(0, |(i, _)| i)
        }
    }
    fn point_index(&self, p: Point<Pixels>) -> Option<usize> {
        let row = self
            .rows
            .iter()
            .rev()
            .find(|r| r.origin.y <= p.y)
            .or_else(|| self.rows.first())?;
        Some(row.span.start + row.line.closest_index_for_x(p.x - row.origin.x))
    }
    pub fn pointer(&mut self, p: Point<Pixels>, start: bool, extend: bool) {
        if self.composing() {
            return;
        }
        if start {
            self.dragging = true;
        }
        if self.dragging
            && let Some(i) = self.point_index(p)
        {
            self.cursor = i;
            if start && !extend {
                self.anchor = i;
            }
        }
    }
    pub fn stop_drag(&mut self) {
        self.dragging = false;
    }
    pub fn paint(&mut self, b: Bounds<Pixels>, w: &mut Window, cx: &mut App) {
        let text = &self.spec.text;
        let selected = self.range();
        let row_index = text[..self.cursor].bytes().filter(|&b| b == b'\n').count();
        let first = row_index.saturating_sub(2);
        self.rows.clear();
        if text.is_empty() {
            let placeholder = if self.spec.tool == Tool::Step {
                "输入可选说明"
            } else {
                "在这里输入文字"
            };
            let run = TextRun {
                len: placeholder.len(),
                font: w.text_style().font(),
                color: rgb(0x839595).into(),
                background_color: None,
                underline: None,
                strikethrough: None,
            };
            let line = w
                .text_system()
                .shape_line(placeholder.into(), px(15.), &[run], None);
            let _ = line.paint(b.origin, px(23.), TextAlign::Left, None, w, cx);
        }
        let mut start = 0;
        for (i, s) in text.split('\n').enumerate().take(first + 3) {
            let span = start..start + s.len();
            start = span.end + 1;
            if i < first {
                continue;
            }
            let run = TextRun {
                len: s.len(),
                font: w.text_style().font(),
                color: rgb(0xeaf7f4).into(),
                background_color: None,
                underline: None,
                strikethrough: None,
            };
            let line = w
                .text_system()
                .shape_line(s.to_owned().into(), px(16.), &[run], None);
            let x = |v: usize| line.x_for_index(v.clamp(span.start, span.end) - span.start);
            let cursor = x(self.cursor);
            let scroll = if i == row_index {
                (cursor - b.size.width + px(6.)).max(px(0.))
            } else {
                px(0.)
            };
            let origin = b.origin + point(-scroll, px((i - first) as f32 * 23.));
            let bounds = |r: &Range<usize>, top: f32, h: f32| {
                Bounds::new(
                    origin + point(x(r.start), px(top)),
                    size((x(r.end) - x(r.start)).max(px(1.5)), px(h)),
                )
            };
            if selected.start < span.end && selected.end > span.start && !selected.is_empty() {
                w.paint_quad(fill(bounds(&selected, 0., 23.), rgb(0x28585b)));
            }
            let _ = line.paint(origin, px(23.), TextAlign::Left, None, w, cx);
            if let Some(r) = &self.marked
                && r.start < span.end
                && r.end > span.start
            {
                w.paint_quad(fill(bounds(r, 21., 2.), rgb(0xf2bd66)));
            }
            if i == row_index && selected.is_empty() {
                w.paint_quad(fill(bounds(&selected, 2., 19.), rgb(0x66f6b2)));
            }
            self.rows.push(Row { span, origin, line });
        }
    }
}

impl Workbench {
    fn changed_input(&mut self, ok: bool, w: &mut Window, cx: &mut Context<Self>) {
        self.message = if ok {
            String::new()
        } else {
            "文字最多 4000 字".into()
        };
        w.notify_text_input_changed(&self.focus);
        if self.reader().is_none()
            && self
                .draft
                .as_mut()
                .is_some_and(|d| !d.composing() && std::mem::take(&mut d.dirty))
        {
            self.preview_label(w, cx);
        }
        cx.notify();
    }
    pub(super) fn draft_key(&mut self, e: &KeyDownEvent, w: &mut Window, cx: &mut Context<Self>) {
        let k = &e.keystroke;
        let secondary = k.modifiers.secondary(cx);
        let Some(d) = self.draft.as_mut() else { return };
        if self.busy {
            cx.stop_propagation();
            return;
        }
        // Let the IME receive Enter, arrows and Escape until composition ends.
        if d.composing() || e.prefer_character_input {
            return;
        }
        let shift = k.modifiers.shift;
        let mut ok = true;
        let range = d.range();
        match (secondary, k.key.as_str()) {
            (true, "=" | "+" | "-") => {
                self.dispatch(Command::Size(if k.key == "-" { -2 } else { 2 }), w, cx);
                cx.stop_propagation();
                return;
            }
            (true, "a") => {
                d.anchor = 0;
                d.cursor = d.spec.text.len();
            }
            (true, "z") => d.restore(shift),
            (true, "c" | "x") => {
                if !range.is_empty() {
                    cx.write_to_clipboard(ClipboardItem::new_string(d.spec.text[range].to_owned()));
                    if k.key == "x" {
                        ok = d.replace(None, "", false, None);
                    }
                }
            }
            (true, "v") => {
                if let Some(s) = cx.read_from_clipboard().and_then(|item| item.text()) {
                    ok = d.replace(
                        None,
                        &s.replace("\r\n", "\n").replace('\r', "\n"),
                        false,
                        None,
                    );
                }
            }
            (_, "left" | "right" | "home" | "end" | "up" | "down") => {
                let right = k.key == "right";
                let pos = match k.key.as_str() {
                    "home" => 0,
                    "end" => d.spec.text.len(),
                    "up" | "down" => {
                        let text = &d.spec.text;
                        let start = text[..d.cursor].rfind('\n').map_or(0, |a| a + 1);
                        let col = text[start..d.cursor].graphemes(true).count();
                        let row = if k.key == "up" {
                            if start == 0 {
                                0
                            } else {
                                text[..start - 1].rfind('\n').map_or(0, |a| a + 1)
                            }
                        } else {
                            text[d.cursor..]
                                .find('\n')
                                .map_or(text.len(), |i| i + d.cursor + 1)
                        };
                        row + text[row..]
                            .split('\n')
                            .next()
                            .unwrap_or("")
                            .graphemes(true)
                            .take(col)
                            .map(str::len)
                            .sum::<usize>()
                    }
                    _ if secondary => {
                        if right {
                            d.spec.text.len()
                        } else {
                            0
                        }
                    }
                    _ if !range.is_empty() && !shift => {
                        if right {
                            range.end
                        } else {
                            range.start
                        }
                    }
                    _ => d.boundary(right),
                };
                d.cursor = pos;
                if !shift {
                    d.anchor = pos;
                }
            }
            (_, "delete" | "backspace") => {
                if range.is_empty() {
                    d.anchor = d.boundary(k.key == "delete");
                }
                if d.anchor != d.cursor {
                    ok = d.replace(None, "", false, None);
                }
            }
            (false, "enter") if shift => ok = d.replace(None, "\n", false, None),
            (_, "enter" | "escape") => {
                if !e.is_held {
                    self.dispatch(
                        if k.key == "escape" {
                            Command::Cancel
                        } else {
                            Command::FinishText
                        },
                        w,
                        cx,
                    );
                }
                cx.stop_propagation();
                return;
            }
            _ => return,
        }
        self.changed_input(ok, w, cx);
        cx.stop_propagation();
    }
}

impl EntityInputHandler for Workbench {
    // The OS can still ask the previous frame's handler about the next key.
    // Stop claiming printable input as soon as the draft leaves editing.
    fn accepts_text_input(&self, _: &mut Window, _: &mut Context<Self>) -> bool {
        !self.busy && self.draft.is_some()
    }

    fn text_for_range(
        &mut self,
        r: Range<usize>,
        actual: &mut Option<Range<usize>>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<String> {
        let text = &self.draft.as_ref()?.spec.text;
        let r = bytes(text, r);
        *actual = Some(utf16(text, r.clone()));
        Some(text[r].to_owned())
    }
    fn selected_text_range(
        &mut self,
        _: bool,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<UTF16Selection> {
        let d = self.draft.as_ref()?;
        Some(UTF16Selection {
            range: utf16(&d.spec.text, d.range()),
            reversed: d.cursor < d.anchor,
        })
    }
    fn set_selected_text_range(&mut self, r: Range<usize>, w: &mut Window, cx: &mut Context<Self>) {
        if let Some(d) = &mut self.draft {
            let r = bytes(&d.spec.text, r);
            d.cursor = r.end;
            d.anchor = r.start;
            w.notify_text_selection_changed(&self.focus);
            cx.notify();
        }
    }
    fn text_length_utf16(&mut self, _: &mut Window, _: &mut Context<Self>) -> Option<usize> {
        Some(self.draft.as_ref()?.spec.text.encode_utf16().count())
    }
    fn marked_text_range(&self, _: &mut Window, _: &mut Context<Self>) -> Option<Range<usize>> {
        let d = self.draft.as_ref()?;
        Some(utf16(&d.spec.text, d.marked.clone()?))
    }
    fn unmark_text(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        if let Some(d) = &mut self.draft {
            d.marked = None;
            self.changed_input(true, w, cx);
        }
    }
    fn replace_text_in_range(
        &mut self,
        r: Option<Range<usize>>,
        s: &str,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if !self.busy
            && let Some(d) = &mut self.draft
        {
            let ok = d.replace(r, s, false, None);
            self.changed_input(ok, w, cx);
        }
    }
    fn replace_and_mark_text_in_range(
        &mut self,
        r: Option<Range<usize>>,
        s: &str,
        sel: Option<Range<usize>>,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if !self.busy
            && let Some(d) = &mut self.draft
        {
            let ok = d.replace(r, s, true, sel);
            self.changed_input(ok, w, cx);
        }
    }
    fn bounds_for_range(
        &mut self,
        r: Range<usize>,
        bounds: Bounds<Pixels>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<Bounds<Pixels>> {
        let d = self.draft.as_ref()?;
        let r = bytes(&d.spec.text, r);
        let Some(row) = d
            .rows
            .iter()
            .find(|v| v.span.contains(&r.start) || v.span.end == r.start)
        else {
            return Some(bounds);
        };
        let a = row.line.x_for_index(r.start - row.span.start);
        let b = row
            .line
            .x_for_index(r.end.min(row.span.end) - row.span.start);
        Some(Bounds::new(
            row.origin + point(a, px(0.)),
            size((b - a).max(px(1.)), px(23.)),
        ))
    }
    fn character_index_for_point(
        &mut self,
        p: Point<Pixels>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<usize> {
        let d = self.draft.as_ref()?;
        Some(d.spec.text[..d.point_index(p)?].encode_utf16().count())
    }
}

#[cfg(test)]
mod tests {
    use super::{Draft, bytes, utf16};
    use etch_engine::{Color, LabelSpec, Point, Tool};
    #[test]
    fn composition_replaces_marked_range_and_undo_is_one_edit() {
        let mut d = Draft::new(
            None,
            LabelSpec {
                tool: Tool::Text,
                anchor: Point::default(),
                tip: None,
                size: 24,
                color: Color {
                    r: 0,
                    g: 0,
                    b: 0,
                    a: 255,
                },
                text: "🦀".into(),
            },
        );
        d.replace(None, "zh", true, Some(2..2));
        d.replace(None, "中文", true, Some(1..2));
        assert_eq!(utf16(&d.spec.text, d.range()), 3..4);
        d.replace(None, "中文", false, None);
        assert_eq!(d.spec.text, "🦀中文");
        assert!(!d.composing());
        d.restore(false);
        assert_eq!(d.spec.text, "🦀");
        assert_eq!(bytes(&d.spec.text, 1..2), 0..4);
        d.replace(None, "e\u{301}", false, None);
        assert_eq!(d.boundary(false), 4);
        assert!(!d.replace(None, &"字".repeat(4001), false, None));
    }
}
