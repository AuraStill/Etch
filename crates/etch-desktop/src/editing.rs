use super::canvas::LabelPreview;
use super::*;

pub(super) fn ink(index: usize) -> etch_engine::Color {
    let c = COLORS[index].0;
    etch_engine::Color {
        r: (c >> 16) as u8,
        g: (c >> 8) as u8,
        b: c as u8,
        a: 255,
    }
}

impl Workbench {
    pub(super) fn begin_label(
        &mut self,
        id: Option<LayerId>,
        spec: LabelSpec,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.message.clear();
        self.font_size = spec.size;
        self.color = spec.color;
        self.draft = Some(input::Draft::new(id, spec));
        self.focus.focus(w, cx);
        w.request_virtual_keyboard();
        cx.notify();
    }

    pub(super) fn preview_label(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        if self.reader().is_none() {
            self.layout_label(false, w, cx);
        }
    }

    pub(super) fn finish_text(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        self.layout_label(true, w, cx);
    }

    fn layout_label(&mut self, commit: bool, w: &mut Window, cx: &mut Context<Self>) {
        let (Some(d), Some(board)) = (&mut self.draft, &mut self.board) else {
            return;
        };
        if self.busy || d.composing() {
            return;
        }
        // Dropping the task cancels delivery of a superseded layout. Navigation
        // and preedit updates don't enqueue work. Steps skip preview on creation.
        d.preview_task = None;
        if d.spec.tool != Tool::Step && d.spec.text.trim().is_empty() {
            board.show_preview(None);
            if commit {
                self.message = "请输入文字，或按 Esc 取消".into();
            }
            return;
        }
        if commit && let Some(layer) = board.accept_preview(&d.spec) {
            board.selected = (self.tool == Tool::Select).then_some(layer);
            self.draft = None;
            self.message.clear();
            self.focus.focus(w, cx);
            cx.notify();
            return;
        }
        let id = d.id;
        let spec = d.spec.clone();
        let limit = if self.overlay.is_some() {
            board.crop.unwrap_or_else(|| board.editor.scene().full())
        } else {
            board.editor.scene().full()
        };
        if commit {
            self.busy = true;
            self.message = "正在排版…".into();
        }
        let task = cx.spawn_in(w, async move |weak, cx| {
            if !commit {
                cx.background_executor()
                    .timer(Duration::from_millis(55))
                    .await;
            }
            // Clone metadata only after coalescing rapid edits. Source pixels,
            // paths and existing glyph masks stay shared.
            let Ok(Some(mut editor)) =
                weak.update(cx, |app, _| app.board.as_ref().map(|b| b.editor.clone()))
            else {
                return;
            };
            let result = cx
                .background_spawn(async move {
                    let (layer, damage) = editor.set_label(id, spec.clone(), limit)?;
                    Ok::<_, anyhow::Error>(LabelPreview {
                        editor,
                        layer,
                        damage,
                        spec,
                    })
                })
                .await;
            let _ = weak.update_in(cx, |app, w, cx| {
                let Some(board) = app.board.as_mut() else {
                    return;
                };
                if !commit {
                    if let Some(d) = &app.draft
                        && !d.composing()
                        && !app.busy
                    {
                        match result {
                            Ok(p) if p.spec == d.spec && d.id == id => {
                                board.show_preview(Some(p));
                                app.message.clear();
                            }
                            Err(err) => {
                                board.show_preview(None);
                                app.message = err.to_string();
                            }
                            _ => return,
                        }
                        cx.notify();
                    }
                    return;
                }
                app.busy = false;
                match result {
                    Ok(p) => {
                        let layer = p.layer;
                        let damage = p.damage;
                        board.show_preview(None);
                        board.editor = p.editor;
                        board.selected = (app.tool == Tool::Select).then_some(layer);
                        board.refresh_area(damage);
                        app.draft = None;
                        app.message.clear();
                        app.focus.focus(w, cx);
                    }
                    Err(err) => {
                        board.show_preview(None);
                        app.message = err.to_string();
                        app.after_label = None;
                        app.step_queue.clear();
                    }
                }
                if app.draft.is_none() {
                    if let Some(next) = app.step_queue.pop_front() {
                        app.draft = Some(input::Draft::new(None, next));
                        app.finish_text(w, cx);
                    } else if let Some(command) = app.after_label.take() {
                        app.dispatch(command, w, cx);
                    }
                }
                cx.notify();
            });
        });
        if commit {
            task.detach();
        } else {
            d.preview_task = Some(task);
        }
    }

    pub(super) fn edit_action(
        &mut self,
        cmd: Command,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if let Some(d) = self.draft.as_mut() {
            match cmd {
                Command::Color(i) => {
                    self.color = i;
                    d.spec.color = i;
                }
                Command::Size(delta) => {
                    d.spec.size = (d.spec.size as i16 + delta).clamp(10, 144) as u16;
                    self.font_size = d.spec.size;
                }
                Command::Cancel => {
                    self.draft = None;
                    if let Some(board) = &mut self.board {
                        board.show_preview(None);
                    }
                    self.message.clear();
                }
                Command::FinishText => self.finish_text(w, cx),
                _ => {}
            }
            if matches!(cmd, Command::Color(_) | Command::Size(_)) {
                self.preview_label(w, cx);
            }
            self.focus.focus(w, cx);
            return true;
        }
        if let Command::Size(delta) = cmd {
            self.font_size = (self.font_size as i16 + delta).clamp(10, 144) as u16;
            return true;
        }
        let Some(b) = &mut self.board else {
            return false;
        };
        if let Command::Cycle(backwards) = cmd {
            let clip = if self.overlay.is_some() {
                b.crop.unwrap_or_else(|| b.editor.scene().full())
            } else {
                b.editor.scene().full()
            };
            b.selected = b.editor.cycle(b.selected, backwards, clip);
            if let Some((color, width)) = b.selected.and_then(|id| b.editor.style(id)) {
                self.color = color;
                self.width = width;
            }
            self.tool = Tool::Select;
            self.message.clear();
            self.focus.focus(w, cx);
            return true;
        }
        let Some(id) = b.selected else { return false };
        if b.drag.is_some() || self.confirming {
            return false;
        }
        let result = match cmd {
            Command::Cancel => {
                b.selected = None;
                self.message.clear();
                return true;
            }
            Command::Delete => {
                b.selected = None;
                b.editor.remove(id)
            }
            Command::Nudge(dx, dy) => {
                let (dx, dy) = b.move_delta(id, dx, dy, self.overlay.is_some());
                b.editor.move_by(id, dx, dy)
            }
            Command::EditText => {
                if let Some(spec) = b.editor.label(id) {
                    self.begin_label(Some(id), spec, w, cx);
                }
                return true;
            }
            Command::Width(n) => {
                self.width = n;
                b.editor.restyle(id, self.color, n)
            }
            Command::Color(i) => {
                self.color = i;
                b.editor.restyle(id, i, self.width)
            }
            _ => return false,
        };
        match result {
            Ok(damage) => {
                self.message.clear();
                if cmd == Command::Delete || b.editor.tool(id) == Some(Tool::Mosaic) {
                    b.invalidate_area(w, damage);
                } else {
                    b.refresh_area(damage);
                }
            }
            Err(error) => self.message = error.to_string(),
        }
        true
    }
}
