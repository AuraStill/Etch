use super::*;
const INK: u32 = 0xe7eeed;
const MUTED: u32 = 0xa1b4b3;
const BG: u32 = 0x11191c;
const LINE: u32 = 0x2a363a;
const ACCENT: u32 = 0x66f6b2;
const DEEP: u32 = 0x08261d;

const TOOLS: [(Tool, &str, &str, &str); 12] = [
    (
        Tool::Select,
        "选择",
        "v",
        "[ ] 切换 · 拖动移动 · 双击改字 · Delete 删除",
    ),
    (
        Tool::Crop,
        "框选",
        "c",
        "拖出需要的区域，复制或保存时只输出选区",
    ),
    (Tool::Pan, "平移", "g", "拖动画布平移，滚轮或双指捏合缩放"),
    (Tool::Rect, "矩形", "r", "拖动绘制矩形边框"),
    (Tool::Arrow, "箭头", "a", "从起点拖向箭头指向的位置"),
    (
        Tool::Text,
        "文字",
        "t",
        "点击输入 · 回车完成 · Shift 回车换行",
    ),
    (
        Tool::Note,
        "备注",
        "n",
        "从指向位置拖到备注框 · 也可单击放置",
    ),
    (
        Tool::Step,
        "步骤",
        "s",
        "单击连续编号 · 用选择工具双击添加说明",
    ),
    (Tool::Pen, "画笔", "p", "按住鼠标绘制，松开完成一笔"),
    (Tool::Marker, "荧光笔", "b", "拖动添加半透明标记"),
    (
        Tool::Mosaic,
        "马赛克",
        "m",
        "拖出打码区域，导出前检查遮挡效果",
    ),
    (Tool::Spotlight, "聚光", "h", "框选重点，压暗周围区域"),
];

fn shortcut(key: &str, secondary: bool, shift: bool, editing: bool) -> Option<Command> {
    if secondary {
        return Some(match key {
            "o" => Command::Open,
            "v" => Command::Paste,
            "p" => Command::Pin,
            "n" => Command::Capture,
            "s" => Command::Save,
            "c" => Command::Copy,
            "z" if shift => Command::Redo,
            "z" => Command::Undo,
            "y" => Command::Redo,
            "0" => Command::Fit,
            "=" | "+" => Command::ZoomIn,
            "-" => Command::ZoomOut,
            "w" | "q" => Command::Close,
            _ => return None,
        });
    }
    match key {
        "escape" => Some(Command::Cancel),
        "enter" if !editing => Some(Command::Capture),
        "d" => Some(Command::Delay),
        "o" if editing => Some(Command::Recognize),
        "[" | "]" if editing => Some(Command::Cycle(key == "[")),
        _ if editing => TOOLS
            .iter()
            .find(|t| t.2 == key)
            .map(|t| Command::Tool(t.0)),
        _ => None,
    }
}
fn row() -> Div {
    div().flex().flex_row().items_center()
}
fn column() -> Div {
    div().flex().flex_col()
}
fn gap() -> Div {
    div().flex_1()
}
fn separator() -> Div {
    div().w(px(1.)).h(px(18.)).bg(rgb(LINE)).mx_1()
}

impl Workbench {
    fn key(&mut self, e: &KeyDownEvent, w: &mut Window, cx: &mut Context<Self>) {
        if self.palette.is_some() {
            self.palette_key(e, w, cx);
            return;
        }
        if self.draft.is_some() && !self.busy {
            self.draft_key(e, w, cx);
            return;
        }
        let k = &e.keystroke;
        if self.reader().is_some() && k.key != "tab" {
            let cmd = match k.key.as_str() {
                "escape" => Command::Cancel,
                "w" if k.modifiers.secondary(cx) => Command::Cancel,
                "a" if k.modifiers.secondary(cx) => Command::Full,
                "c" if k.modifiers.secondary(cx) => Command::CopyText,
                "up" | "down" => Command::Cycle(k.key == "up"),
                "o" if !k.modifiers.secondary(cx) && !k.modifiers.alt && !e.is_held => {
                    Command::Recognize
                }
                "enter"
                    if self.focus.is_focused(w)
                        && self.reader().is_some_and(|r| r.failed)
                        && !e.is_held =>
                {
                    Command::Recognize
                }
                "enter" if self.focus.is_focused(w) && !e.is_held => Command::Review,
                _ => return,
            };
            self.dispatch(cmd, w, cx);
            cx.stop_propagation();
            return;
        }
        if self.board.as_ref().is_some_and(|b| b.selected.is_some())
            && !k.modifiers.secondary(cx)
            && !k.modifiers.alt
            && !e.prefer_character_input
        {
            let n = if k.modifiers.shift { 10 } else { 1 };
            let action = match k.key.as_str() {
                "left" => Some(Command::Nudge(-n, 0)),
                "right" => Some(Command::Nudge(n, 0)),
                "up" => Some(Command::Nudge(0, -n)),
                "down" => Some(Command::Nudge(0, n)),
                "delete" | "backspace" => Some(Command::Delete),
                "enter" if self.overlay.is_none() => Some(Command::EditText),
                _ => None,
            };
            if let Some(cmd) = action {
                self.dispatch(cmd, w, cx);
                cx.stop_propagation();
                return;
            }
        }
        if self.overlay.is_none()
            && !self.busy
            && !self.confirming
            && !self.board.as_ref().is_some_and(|b| b.drag.is_some())
            && cx
                .try_global::<shortcuts::Shortcuts>()
                .is_some_and(|keys| keys.forward(e))
        {
            cx.stop_propagation();
            return;
        }
        if self.overlay.is_some() && !e.prefer_character_input && !k.modifiers.alt {
            let secondary = k.modifiers.secondary(cx);
            let special = match k.key.as_str() {
                "a" if secondary => Some(Command::Full),
                "enter" if !secondary && self.focus.is_focused(w) => Some(Command::Copy),
                "tab" if !k.modifiers.shift && self.enabled(Command::NextScreen) => {
                    Some(Command::NextScreen)
                }
                "e" if !secondary => Some(Command::Edit),
                "l" if !secondary => Some(Command::Long),
                _ => None,
            };
            if let Some(cmd) = special {
                if !e.is_held {
                    self.dispatch(cmd, w, cx);
                }
                cx.stop_propagation();
                return;
            }
            if !secondary && !self.busy && !self.confirming {
                if k.key == "space" && self.focus.is_focused(w) {
                    if !e.is_held
                        && let Some(overlay) = &mut self.overlay
                    {
                        overlay.flipped = !overlay.flipped;
                        cx.notify();
                    }
                    cx.stop_propagation();
                    return;
                }
                if let Some(b) = &mut self.board
                    && b.drag.is_none()
                    && let Some(crop) = b.crop
                {
                    let step = if k.modifiers.shift { 10 } else { 1 };
                    let delta = match k.key.as_str() {
                        "up" => Some((0, -step)),
                        "down" => Some((0, step)),
                        "left" => Some((-step, 0)),
                        "right" => Some((step, 0)),
                        _ => None,
                    };
                    if let Some((dx, dy)) = delta {
                        b.crop = Some(crop.translated(dx, dy, b.editor.scene().dimensions()));
                        cx.stop_propagation();
                        cx.notify();
                        return;
                    }
                }
            }
        }
        if k.key == "tab" {
            if k.modifiers.shift {
                w.focus_prev(cx);
            } else {
                w.focus_next(cx);
            }
            cx.stop_propagation();
            return;
        }
        if k.modifiers.alt || e.prefer_character_input {
            return;
        }
        let Some(cmd) = shortcut(
            &k.key,
            k.modifiers.secondary(cx),
            k.modifiers.shift,
            self.board.is_some(),
        ) else {
            return;
        };
        if e.is_held
            && !matches!(
                cmd,
                Command::ZoomIn | Command::ZoomOut | Command::Undo | Command::Redo
            )
        {
            return;
        }
        if k.key == "enter" && !self.focus.is_focused(w) {
            return;
        }
        self.dispatch(cmd, w, cx);
        cx.stop_propagation();
    }

    pub(super) fn button(
        &self,
        cmd: Command,
        label: impl Into<SharedString>,
        cx: &mut Context<Self>,
    ) -> Stateful<Div> {
        let label = label.into();
        let enabled = self.enabled(cmd);
        let chosen = match cmd {
            Command::Tool(t) => self.tool == t,
            Command::Width(n) => self.width == n,
            _ => false,
        };
        let primary = matches!(cmd, Command::Copy | Command::CopyText | Command::FinishText)
            || (cmd == Command::Capture && self.board.is_none());
        row()
            .id(SharedString::from(format!("{cmd:?}")))
            .role(accesskit::Role::Button)
            .aria_label(label.clone())
            .flex_shrink_0()
            .justify_center()
            .h(px(32.))
            .px(px(10.))
            .gap_2()
            .border_1()
            .border_color(transparent_black())
            .rounded_md()
            .text_size(px(13.))
            .font_weight(FontWeight::MEDIUM)
            .bg(rgb(if primary {
                ACCENT
            } else if chosen {
                0x194639
            } else {
                0x1b262b
            }))
            .text_color(rgb(if primary {
                DEEP
            } else if chosen {
                ACCENT
            } else {
                INK
            }))
            .when(!enabled, |b| b.opacity(0.38))
            .when(enabled, |b| {
                b.focusable()
                    .tab_stop(true)
                    .cursor_pointer()
                    .focus_visible(|s| s.border_color(rgb(0x81cbff)))
                    .hover(move |s| {
                        s.bg(rgb(if primary {
                            0x93ffce
                        } else if chosen {
                            0x255946
                        } else {
                            0x303e43
                        }))
                    })
                    .on_click(cx.listener(move |app, e: &ClickEvent, w, cx| {
                        app.dispatch(cmd, w, cx);
                        if app.overlay.is_some() && !matches!(e, ClickEvent::Keyboard(_)) {
                            app.focus.focus(w, cx);
                        }
                    }))
            })
            .child(label)
    }

    fn feedback(&self) -> Stateful<Div> {
        div()
            .id("feedback")
            .role(accesskit::Role::Status)
            .aria_label(self.message.clone())
            .text_color(rgb(ACCENT))
            .child(self.message.clone())
    }

    fn library_view(&self, cx: &mut Context<Self>) -> Stateful<Div> {
        use Setting::*;
        let state = cx.global::<Library>().0.clone();
        let p = &state.current.settings;
        let button = |action, label, cx: &mut Context<Self>| {
            self.button(Command::Settings(action), label, cx)
        };
        let mut recent = column().gap_2();
        for (i, entry) in state.current.entries.iter().enumerate() {
            recent = recent.child(
                self.button(
                    Command::Settings(Recent(i)),
                    format!("打开第 {} 张    {} × {}", i + 1, entry.width, entry.height),
                    cx,
                )
                .justify_start()
                .h(px(48.)),
            );
        }
        if state.current.entries.is_empty() {
            recent = recent.child(
                div()
                    .text_color(rgb(MUTED))
                    .child("暂无记录 · 开启后只保留最近 3 张已交付图片"),
            );
        } else {
            recent = recent.child(button(Clear, "清空历史", cx));
        }
        #[cfg(target_os = "macos")]
        let recent = recent
            .child(div().mt_2().child("系统权限"))
            .child(button(Permissions, "检查录屏与自动滚动权限", cx))
            .child(button(AllowScroll, "授权自动滚动", cx));
        column()
            .id("history-settings")
            .overflow_y_scroll()
            .size_full()
            .p_6()
            .gap_4()
            .child(
                row()
                    .gap_3()
                    .child(button(Open, "← 首页", cx))
                    .child(div().text_size(px(20.)).child("历史与设置")),
            )
            .child(
                row()
                    .gap_3()
                    .items_start()
                    .child(
                        column()
                            .flex_1()
                            .gap_3()
                            .child("本机历史")
                            .child(button(
                                History,
                                if p.history {
                                    "记录已开启 · 点击关闭"
                                } else {
                                    "开启复制与保存历史"
                                },
                                cx,
                            ))
                            .child(recent),
                    )
                    .child(
                        column()
                            .flex_1()
                            .gap_3()
                            .child("偏好设置")
                            .child(button(
                                Ocr,
                                if p.ocr {
                                    "离线识字  ·  开"
                                } else {
                                    "离线识字  ·  关"
                                },
                                cx,
                            ))
                            .child(
                                row()
                                    .gap_2()
                                    .child("默认字号")
                                    .child(button(Size(-2), "−", cx))
                                    .child(p.size.to_string())
                                    .child(button(Size(2), "+", cx)),
                            )
                            .child(button(
                                Folder,
                                if p.download.is_some() {
                                    "更换默认保存目录"
                                } else {
                                    "选择默认保存目录"
                                },
                                cx,
                            ))
                            .child(button(
                                if state.backup.is_some() {
                                    Rollback
                                } else {
                                    Import
                                },
                                if state.backup.is_some() {
                                    "撤销旧版导入"
                                } else {
                                    "从旧版数据文件夹导入"
                                },
                                cx,
                            ))
                            .child(div().text_color(rgb(MUTED)).child(
                                "导入旧版色板、识字偏好、保存目录与最近 3 张图片，原文件保持不变。",
                            )),
                    ),
            )
            .child(self.feedback())
    }
    fn home(&self, cx: &mut Context<Self>) -> Div {
        let hint = if cfg!(target_os = "macos") {
            "⌘ O"
        } else {
            "Ctrl O"
        };
        let mut choices = column().flex_shrink_0().w_full().gap_2();
        for (cmd, label, key) in [
            (Command::Capture, "框选截图", "Enter"),
            (Command::Delay, "延迟 3 秒截图", "D"),
            (Command::Open, "打开图片", hint),
            (
                Command::Paste,
                "粘贴图片",
                if cfg!(target_os = "macos") {
                    "⌘ V"
                } else {
                    "Ctrl V"
                },
            ),
        ] {
            choices = choices.child(
                self.button(cmd, label, cx)
                    .justify_between()
                    .px_4()
                    .w_full()
                    .h(px(43.))
                    .rounded_lg()
                    .text_size(px(15.))
                    .child(div().text_size(px(12.)).opacity(0.8).child(key)),
            );
        }
        row()
            .size_full()
            .bg(rgb(0x080f10))
            .child(
                column()
                    .h_full()
                    .id("home-actions")
                    .overflow_y_scroll()
                    .w(relative(0.42))
                    .px(px(24.))
                    .py(px(20.))
                    .child(
                        img(cx.global::<Artwork>().mark.clone())
                            .w(px(112.))
                            .h(px(29.)),
                    )
                    .child(gap())
                    .child(
                        div()
                            .text_size(px(24.))
                            .font_weight(FontWeight::SEMIBOLD)
                            .child("截图与标注"),
                    )
                    .child(
                        div()
                            .mt_2()
                            .mb_6()
                            .text_color(rgb(MUTED))
                            .text_size(px(13.))
                            .child("拖动框选 · 就地标注 · 回车复制"),
                    )
                    .child(choices)
                    .child(
                        self.button(Command::Settings(Setting::Open), "历史与设置", cx)
                            .mt_2()
                            .w_full(),
                    )
                    .when_some(
                        cx.try_global::<shortcuts::Shortcuts>()
                            .map(|k| k.label.clone()),
                        |el, label| {
                            el.child(
                                self.button(Command::ChangeKey, label, cx)
                                    .mt_2()
                                    .w_full()
                                    .bg(transparent_black())
                                    .text_color(rgb(MUTED)),
                            )
                        },
                    )
                    .child(self.feedback().mt_4().text_size(px(13.)))
                    .child(gap())
                    .child(
                        self.button(Command::Practice, "用示例练习全屏框选   →", cx)
                            .bg(transparent_black())
                            .text_color(rgb(MUTED))
                            .px_1(),
                    ),
            )
            .child(
                div()
                    .id("sample-art")
                    .relative()
                    .cursor_pointer()
                    .flex_1()
                    .h_full()
                    .overflow_hidden()
                    .child(
                        div()
                            .id("poster")
                            .size_full()
                            .on_click(
                                cx.listener(|app, _, w, cx| app.dispatch(Command::Sample, w, cx)),
                            )
                            .child(
                                img(cx.global::<Artwork>().poster.clone())
                                    .size_full()
                                    .object_fit(ObjectFit::Cover),
                            ),
                    )
                    .child(
                        self.button(Command::Sample, "编辑示例图  →", cx)
                            .absolute()
                            .bottom_4()
                            .right_4(),
                    ),
            )
    }

    fn capture_view(
        &self,
        b: &Board,
        layer: &capture::Overlay,
        viewport: Size<Pixels>,
        cx: &mut Context<Self>,
    ) -> Div {
        let (vw, vh) = (f32::from(viewport.width), f32::from(viewport.height));
        let selected = b.selection();
        let dragging = b.drag.is_some();
        let mut content = column().relative().size_full().child(self.canvas(cx));
        let screen = if layer.practice {
            format!("示例 {}/{}", layer.number, layer.count)
        } else {
            format!("屏幕 {}/{}", layer.number, layer.count)
        };
        let card = column()
            .absolute()
            .occlude()
            .p_2()
            .rounded_xl()
            .gap_1()
            .border_1()
            .border_color(rgb(0x354744))
            .bg(rgba(0x10191bf9))
            .shadow_lg();
        if self.draft.is_some() || self.reader().is_some() {
            return content;
        }
        if self.confirming {
            return content.child(
                card.left(px(((vw - 380.) / 2.).max(0.)))
                    .top(px((vh - 60.) / 2.))
                    .child(
                        row()
                            .gap_2()
                            .child("放弃这次标注？")
                            .child(self.button(Command::Cancel, "继续标注", cx))
                            .child(self.button(Command::Discard, "放弃并退出", cx)),
                    ),
            );
        }
        let Some(area) = selected else {
            if dragging {
                return content;
            }
            let mut bar = row()
                .gap_2()
                .px_1()
                .child(div().text_color(rgb(ACCENT)).child(screen.clone()));
            if layer.count > 1 {
                bar = bar.child(self.button(Command::NextScreen, "切屏 ⇥", cx));
            }
            let key = if cfg!(target_os = "macos") {
                "全屏 ⌘ A"
            } else {
                "全屏 Ctrl A"
            };
            let tip = if self.message.is_empty() {
                "拖动框选 · 空格移动工具栏"
            } else {
                self.message.as_str()
            };
            bar = bar
                .child(
                    div()
                        .id("capture-tip")
                        .role(accesskit::Role::Status)
                        .aria_label(format!("{screen} · {tip}"))
                        .text_color(rgb(INK))
                        .child(tip.to_owned()),
                )
                .child(self.button(Command::Full, key, cx))
                .child(self.button(Command::Close, "取消 Esc", cx));
            let width = if layer.count > 1 { 495. } else { 422. };
            return content.child(
                card.left(px(((vw - width) / 2.).max(0.)))
                    .top(px(if layer.flipped { vh - 78. } else { 24. }))
                    .child(bar),
            );
        };
        let r = b.bounds(area);
        let dim = format!("{} × {}", area.w, area.h);
        if dragging {
            if self.tool == Tool::Crop {
                content = content.child(
                    div()
                        .absolute()
                        .left(px(f32::from(r.origin.x).min((vw - 132.).max(0.))))
                        .top(px((f32::from(r.origin.y) - 34.).max(4.)))
                        .rounded_md()
                        .bg(rgb(BG))
                        .px_3()
                        .py_1()
                        .text_color(rgb(ACCENT))
                        .child(dim),
                );
            }
            return content;
        }
        let width = 754f32.min((vw - 16.).max(290.));
        let x = (f32::from(r.center().x) - width / 2.).clamp(8., (vw - width - 8.).max(8.));
        let bottom = f32::from(r.bottom_right().y) + 12.;
        let top = f32::from(r.origin.y) - 12.;
        let h = if width < 490. {
            217.
        } else if width < 720. {
            166.
        } else {
            119.
        };
        let y = if layer.flipped {
            if bottom + h <= vh {
                (top - h).max(8.)
            } else {
                8.
            }
        } else if bottom + h <= vh {
            bottom
        } else if top >= h {
            top - h
        } else {
            (vh - h - 12.).max(8.)
        };
        let mut tools = row().gap_1().flex_wrap().w_full();
        for (tool, label, _, _) in TOOLS {
            if tool != Tool::Pan {
                tools = tools.child(self.button(Command::Tool(tool), label, cx).px_2());
            }
        }
        tools = tools
            .child(gap())
            .child(self.button(Command::Undo, "撤销", cx).px_2())
            .child(self.button(Command::Redo, "重做", cx).px_2())
            .child(self.button(Command::Close, "退出", cx).px_2());
        let props = self
            .properties(b, true, cx)
            .w_full()
            .child(gap())
            .when(b.editor.last().is_none(), |el| {
                el.child(self.button(Command::Long, "长截图 L", cx))
            })
            .child(self.button(Command::Recognize, "识字 O", cx))
            .child(self.button(Command::Edit, "编辑与保存", cx))
            .child(self.button(Command::Copy, "复制 ↵", cx));
        let tip = if !self.message.is_empty() {
            self.message.as_str()
        } else if self.tool == Tool::Crop {
            "拖动调整 · 方向键微调 · 空格移动工具栏"
        } else {
            TOOLS
                .iter()
                .find(|t| t.0 == self.tool)
                .map(|t| t.3)
                .unwrap_or("")
        };
        let info = row()
            .id("selection-info")
            .role(accesskit::Role::Status)
            .aria_label(format!("{screen} · {dim} · {tip}"))
            .gap_2()
            .px_1()
            .text_size(px(12.))
            .text_color(rgb(MUTED))
            .child(screen)
            .child(div().text_color(rgb(ACCENT)).child(dim))
            .child(gap())
            .child(tip.to_owned());
        content.child(
            card.w(px(width))
                .left(px(x))
                .top(px(y))
                .child(info)
                .child(tools)
                .child(props),
        )
    }

    fn swatches(&self, mut props: Div, cx: &mut Context<Self>) -> Div {
        for (i, (color, name)) in COLORS.iter().enumerate() {
            props = props.child(
                self.button(Command::Color(editing::ink(i)), "", cx)
                    .aria_label(*name)
                    .p_0()
                    .gap_0()
                    .size(px(24.))
                    .rounded_full()
                    .border_color(if editing::ink(i) == self.color {
                        rgb(ACCENT).into()
                    } else {
                        transparent_black()
                    })
                    .child(div().size(px(16.)).rounded_full().bg(rgb(*color))),
            );
        }
        props.child(
            self.button(Command::Palette, "调色", cx)
                .aria_label("自定义颜色与透明度")
                .px_1()
                .border_color(rgba(palette::packed(self.color))),
        )
    }

    fn sizes(&self, props: Div, cx: &mut Context<Self>) -> Div {
        props
            .child(
                self.button(Command::Size(-2), "A−", cx)
                    .aria_label("缩小字号")
                    .px_2(),
            )
            .child(
                div()
                    .min_w(px(30.))
                    .text_center()
                    .child(format!("{}", self.font_size)),
            )
            .child(
                self.button(Command::Size(2), "A+", cx)
                    .aria_label("增大字号")
                    .px_2(),
            )
    }

    fn properties(&self, b: &Board, overlay: bool, cx: &mut Context<Self>) -> Div {
        let tool = b
            .selected
            .and_then(|id| b.editor.tool(id))
            .unwrap_or(self.tool);
        let mut bar = row().gap_1().flex_wrap();
        if matches!(
            tool,
            Tool::Rect
                | Tool::Arrow
                | Tool::Pen
                | Tool::Marker
                | Tool::Text
                | Tool::Note
                | Tool::Step
        ) {
            bar = self.swatches(bar, cx).child(separator());
        }
        match tool {
            Tool::Text | Tool::Note | Tool::Step => {
                if b.selected.is_some() {
                    bar = bar.child(self.button(
                        Command::EditText,
                        if tool == Tool::Step {
                            "编辑说明"
                        } else {
                            "编辑文字"
                        },
                        cx,
                    ));
                } else {
                    bar = self.sizes(bar, cx);
                    if tool == Tool::Step {
                        bar = bar.child(
                            div()
                                .ml_2()
                                .text_color(rgb(MUTED))
                                .child(format!("下一个  {}", b.editor.next_step())),
                        );
                    }
                }
            }
            Tool::Rect | Tool::Arrow | Tool::Pen | Tool::Marker | Tool::Mosaic => {
                for (n, label) in [(2, "细"), (4, "中"), (8, "粗")] {
                    bar = bar.child(self.button(Command::Width(n), label, cx).px_2().h(px(28.)));
                }
            }
            Tool::Crop if overlay => {
                bar = bar
                    .child(self.button(Command::Full, "全屏", cx))
                    .child(self.button(Command::ResetCrop, "重新框选", cx));
            }
            _ => {
                let hint = match tool {
                    Tool::Select => "点击标注或按 [ ] 切换图层",
                    Tool::Pan => "拖动平移 · 滚轮缩放",
                    Tool::Crop => "框选输出范围",
                    _ => "拖动调整聚光区域",
                };
                bar = bar.child(div().text_color(rgb(MUTED)).child(hint));
            }
        }
        if self.tool == Tool::Select && b.selected.is_none() && b.editor.last().is_some() {
            bar = bar.child(self.button(Command::Cycle(true), "选中上一处", cx));
        }
        if b.selected.is_some() {
            bar = bar.child(
                self.button(Command::Delete, "删除", cx)
                    .text_color(rgb(0xff998e)),
            );
        }
        if !overlay && b.crop.is_some() {
            bar = bar
                .child(gap())
                .child(self.button(Command::ResetCrop, "取消框选", cx).h(px(28.)));
        }
        bar
    }

    fn text_card(
        &self,
        d: &input::Draft,
        viewport: Size<Pixels>,
        cx: &mut Context<Self>,
    ) -> Stateful<Div> {
        let point = self
            .board
            .as_ref()
            .map(|b| b.screen(d.spec.anchor))
            .unwrap_or_default();
        let (vw, vh) = (f32::from(viewport.width), f32::from(viewport.height));
        let width = (vw - 16.).clamp(280., 498.);
        let x = f32::from(point.x).clamp(8., (vw - width - 8.).max(8.));
        let y = f32::from(point.y);
        // Keep the source anchor visible while the draft is typeset on the canvas.
        let y = if y >= 216. {
            y - 208.
        } else {
            let scale = self.board.as_ref().map_or(1., |b| b.view.scale());
            (y + 12. + d.spec.size as f32 * scale * 2.3).min((vh - 198.).max(6.))
        };
        let title = if self.reader().is_some() {
            "校对识别文字"
        } else {
            match d.spec.tool {
                Tool::Note => "备注",
                Tool::Step => "步骤说明",
                _ => "文字",
            }
        };
        let mut top = row()
            .w_full()
            .gap_1()
            .flex_wrap()
            .child(div().text_color(rgb(ACCENT)).mr_2().child(title));
        if self.reader().is_none() {
            top = self.swatches(top, cx).child(gap());
            top = self.sizes(top, cx);
        }
        let view = cx.entity();
        let focus = self.focus.clone();
        let field = div()
            .id("label-input")
            .w_full()
            .h(px(83.))
            .p(px(7.))
            .rounded_md()
            .border_1()
            .border_color(rgb(0x46866f))
            .bg(rgb(0x0c1417))
            .role(accesskit::Role::MultilineTextInput)
            .aria_label(title)
            .aria_value(d.spec.text.clone())
            .cursor(CursorStyle::IBeam)
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|app, e: &MouseDownEvent, w, cx| {
                    app.focus.focus(w, cx);
                    if let Some(d) = app.draft.as_mut() {
                        d.pointer(e.position, true, e.modifiers.shift);
                    }
                    cx.notify();
                }),
            )
            .on_mouse_move(cx.listener(|app, e: &MouseMoveEvent, _, cx| {
                if e.pressed_button == Some(MouseButton::Left)
                    && let Some(d) = app.draft.as_mut()
                {
                    d.pointer(e.position, false, true);
                    cx.notify();
                }
            }))
            .on_mouse_up(
                MouseButton::Left,
                cx.listener(|app, _, _, _| {
                    if let Some(d) = app.draft.as_mut() {
                        d.stop_drag();
                    }
                }),
            )
            .on_mouse_up_out(
                MouseButton::Left,
                cx.listener(|app, _, _, _| {
                    if let Some(d) = app.draft.as_mut() {
                        d.stop_drag();
                    }
                }),
            )
            .child(
                canvas(
                    |_, _, _| (),
                    move |bounds, _, w, cx| {
                        if !view.read(cx).busy && view.read(cx).palette.is_none() {
                            w.handle_input(
                                &focus,
                                ElementInputHandler::new(bounds, view.clone()),
                                cx,
                            );
                        }
                        w.with_content_mask(Some(ContentMask { bounds }), |w| {
                            view.update(cx, |app, cx| {
                                if let Some(d) = &mut app.draft {
                                    d.paint(bounds, w, cx);
                                }
                            });
                        });
                    },
                )
                .size_full(),
            );
        let hint = if self.message.is_empty() {
            "Shift ↵ 换行 · Esc 取消"
        } else {
            self.message.as_str()
        };
        column()
            .id("draft-card")
            .absolute()
            .occlude()
            .top(px(y))
            .left(px(x))
            .w(px(width))
            .p_2()
            .gap_2()
            .border_1()
            .border_color(rgb(0x3a5952))
            .rounded_xl()
            .bg(rgb(BG))
            .shadow_lg()
            .child(top)
            .child(field)
            .child(
                row()
                    .gap_1()
                    .child(div().flex_1().text_color(rgb(MUTED)).child(hint.to_owned()))
                    .child(self.button(Command::Cancel, "取消", cx))
                    .child(
                        self.button(
                            Command::FinishText,
                            if self.reader().is_some() {
                                "复制文字 ↵"
                            } else {
                                "完成 ↵"
                            },
                            cx,
                        )
                        .bg(rgb(ACCENT))
                        .text_color(rgb(DEEP)),
                    ),
            )
    }

    fn pin_view(&self, cx: &mut Context<Self>) -> Div {
        let controls = row()
            .h(px(46.))
            .px_2()
            .gap_1()
            .child(self.button(Command::Copy, "复制", cx))
            .child(self.button(Command::Save, "保存", cx))
            .child(self.button(Command::Recognize, "识字", cx))
            .child(gap())
            .child(self.button(Command::ZoomOut, "−", cx))
            .child(self.button(Command::ZoomIn, "+", cx))
            .child(self.button(Command::Fit, "适应", cx))
            .child(self.button(Command::Close, "关闭", cx));
        column()
            .size_full()
            .child(div().flex().min_h_0().flex_1().child(self.canvas(cx)))
            .when(!self.message.is_empty() && self.reader().is_none(), |el| {
                el.child(self.feedback().px_2())
            })
            .child(controls)
    }

    fn workspace(&self, b: &Board, wide: bool, cx: &mut Context<Self>) -> Div {
        let bar = row()
            .h(px(56.))
            .when(wide, |el| el.px_4().gap_2())
            .when(!wide, |el| el.px_2().gap_1())
            .border_b_1()
            .border_color(rgb(LINE))
            .when(wide, |el| {
                el.child(
                    img(cx.global::<Artwork>().mark.clone())
                        .w(px(68.))
                        .h(px(18.))
                        .mr_2(),
                )
            })
            .child(self.button(Command::Home, "首页", cx))
            .child(self.button(Command::Capture, "截图", cx))
            .when(wide, |el| {
                el.child(self.button(Command::Delay, "延迟 3 秒", cx))
            })
            .child(self.button(Command::Open, "打开", cx))
            .child(gap())
            .child(self.button(Command::Undo, "撤销", cx))
            .child(self.button(Command::Redo, "重做", cx))
            .child(separator())
            .child(self.button(
                Command::Recognize,
                if wide { "识别文字 O" } else { "识字" },
                cx,
            ))
            .child(self.button(Command::Pin, "钉图", cx))
            .child(self.button(Command::Save, "保存 PNG", cx))
            .child(self.button(
                Command::Copy,
                if b.crop.is_some() {
                    "复制选区"
                } else {
                    "复制图片"
                },
                cx,
            ));
        let mut rail = column()
            .id("tools")
            .overflow_y_scroll()
            .w(px(118.))
            .p_2()
            .gap(px(2.))
            .flex_shrink_0()
            .border_r_1()
            .border_color(rgb(LINE));
        for (t, label, key, _) in TOOLS {
            rail = rail.child(
                self.button(Command::Tool(t), label, cx)
                    .w_full()
                    .h(px(29.))
                    .justify_between()
                    .child(
                        div()
                            .text_size(px(11.))
                            .text_color(rgb(MUTED))
                            .child(key.to_uppercase()),
                    ),
            );
        }
        let area = b.crop.unwrap_or_else(|| b.editor.scene().full());
        let props = self
            .properties(b, false, cx)
            .min_h(px(46.))
            .py_1()
            .px_2()
            .border_b_1()
            .border_color(rgb(LINE));
        let help = TOOLS
            .iter()
            .find(|t| t.0 == self.tool)
            .map(|t| t.3)
            .unwrap_or("");
        let status = if self.reader().is_some() {
            ""
        } else if self.message.is_empty() {
            help
        } else {
            self.message.as_str()
        };
        let footer = row()
            .h(px(46.))
            .gap_2()
            .px_3()
            .border_t_1()
            .border_color(rgb(LINE))
            .child(
                div()
                    .text_color(rgb(MUTED))
                    .child(format!("{} × {}", area.w, area.h)),
            )
            .child(separator())
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .text_color(rgb(if self.message.is_empty() {
                        MUTED
                    } else {
                        ACCENT
                    }))
                    .id("editor-info")
                    .role(accesskit::Role::Status)
                    .aria_label(format!("{} × {} · {status}", area.w, area.h))
                    .child(status.to_owned()),
            )
            .child(self.button(Command::ZoomOut, "−", cx))
            .child(
                div()
                    .w(px(48.))
                    .text_center()
                    .child(format!("{:.0}%", b.view.scale() * 100.)),
            )
            .child(self.button(Command::ZoomIn, "+", cx))
            .child(self.button(Command::Fit, "适应", cx));
        column()
            .size_full()
            .child(bar)
            .child(
                row().flex_1().min_h_0().child(rail.h_full()).child(
                    column()
                        .flex_1()
                        .min_w_0()
                        .h_full()
                        .child(props)
                        .child(div().flex().flex_1().min_h_0().child(self.canvas(cx))),
                ),
            )
            .child(footer)
    }
}

impl Render for Workbench {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let content = if let (Some(overlay), Some(board)) = (&self.overlay, &self.board) {
            self.capture_view(board, overlay, window.viewport_size(), cx)
        } else if self.pinned {
            self.pin_view(cx)
        } else if let Some(b) = &self.board {
            self.workspace(b, window.bounds().size.width >= px(920.), cx)
        } else if self.library {
            div().size_full().child(self.library_view(cx))
        } else {
            self.home(cx)
        };
        column()
            .relative()
            .size_full()
            .bg(rgb(BG))
            .text_color(rgb(INK))
            .text_size(px(12.))
            .track_focus(&self.focus)
            .on_key_down(cx.listener(Self::key))
            .child(content)
            .when(self.reader().is_some() && self.draft.is_none(), |root| {
                let above = self.overlay.is_some()
                    && self.board.as_ref().is_some_and(|b| {
                        b.crop.is_some_and(|r| {
                            b.bounds(r).center().y > window.viewport_size().height / 2.
                        })
                    });
                let failed = self.reader().is_some_and(|r| r.failed);
                let reading = self.reader().is_some_and(|r| r.layout.is_some());
                root.child(
                    column()
                        .absolute()
                        .occlude()
                        .id("read-actions")
                        .when(above, |el| el.top(px(8.)))
                        .when(!above, |el| el.bottom(px(8.)))
                        .left(px(8.))
                        .max_w(px(400.).min(window.viewport_size().width - px(16.)))
                        .p_2()
                        .rounded_lg()
                        .bg(rgb(BG))
                        .border_1()
                        .border_color(rgb(LINE))
                        .gap_1()
                        .child(self.feedback())
                        .child(
                            row()
                                .gap_1()
                                .flex_wrap()
                                .when(failed, |bar| {
                                    bar.child(self.button(Command::Recognize, "重试 O", cx))
                                })
                                .when(reading, |bar| {
                                    bar.child(self.button(Command::Full, "全选", cx))
                                        .child(self.button(Command::Review, "校对", cx))
                                        .child(self.button(Command::CopyText, "复制文字", cx))
                                })
                                .child(self.button(
                                    Command::Cancel,
                                    if reading || failed {
                                        "退出 Esc"
                                    } else {
                                        "取消识别"
                                    },
                                    cx,
                                )),
                        ),
                )
            })
            .when_some(
                self.draft
                    .as_ref()
                    .filter(|d| !(self.busy && d.id.is_none() && d.spec.tool == Tool::Step)),
                |el, d| el.child(self.text_card(d, window.viewport_size(), cx)),
            )
            .when_some(self.palette.as_ref(), |el, p| {
                el.child(self.palette_card(p, cx))
            })
    }
}

#[cfg(test)]
mod tests {
    use super::{Command, TOOLS, Tool, shortcut};
    #[test]
    fn context_and_platform_shortcuts() {
        assert_eq!(shortcut("c", true, false, true), Some(Command::Copy));
        assert_eq!(
            shortcut("c", false, false, true),
            Some(Command::Tool(Tool::Crop))
        );
        assert_eq!(shortcut("z", true, true, true), Some(Command::Redo));
        for (t, _, k, _) in TOOLS {
            assert_eq!(shortcut(k, false, false, true), Some(Command::Tool(t)));
            assert_eq!(shortcut(k, false, false, false), None);
        }
    }
}
