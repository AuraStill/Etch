use super::*;
use etch_engine::Color;
use std::{cell::Cell, rc::Rc};
pub(super) fn packed(c: Color) -> u32 {
    u32::from_be_bytes([c.r, c.g, c.b, c.a])
}
#[derive(Clone, Copy)]
pub(super) struct Palette {
    v: [f32; 4],
    active: usize,
}
impl From<Color> for Palette {
    fn from(c: Color) -> Self {
        let [r, g, b] = [c.r, c.g, c.b].map(|v| v as f32 / 255.);
        let max = r.max(g).max(b);
        let d = max - r.min(g).min(b);
        let hue = if d == 0. {
            0.
        } else if max == r {
            ((g - b) / d).rem_euclid(6.)
        } else if max == g {
            (b - r) / d + 2.
        } else {
            (r - g) / d + 4.
        };
        Self {
            v: [
                hue / 6.,
                if max == 0. { 0. } else { d / max },
                max,
                c.a as f32 / 255.,
            ],
            active: 0,
        }
    }
}
impl Palette {
    pub fn color(&self) -> Color {
        let [h, s, v, a] = self.v;
        let f = |n: f32| {
            let k = (n + 6. * h) % 6.;
            ((v - v * s * k.min(4. - k).clamp(0., 1.)) * 255.).round() as u8
        };
        Color {
            r: f(5.),
            g: f(3.),
            b: f(1.),
            a: (a * 255.).round() as u8,
        }
    }
}
impl Workbench {
    pub(super) fn palette_key(&mut self, e: &KeyDownEvent, w: &mut Window, cx: &mut Context<Self>) {
        let Some(p) = &mut self.palette else {
            return;
        };
        let dir = if e.keystroke.key == "left" { -1. } else { 1. };
        match e.keystroke.key.as_str() {
            "up" => p.active = (p.active + 3) % 4,
            "down" => p.active = (p.active + 1) % 4,
            "right" | "left" => {
                let n = if e.keystroke.modifiers.shift { 10. } else { 1. };
                let steps = [360., 100., 100., 255.][p.active];
                p.v[p.active] = (p.v[p.active] + dir * n / steps).clamp(0., 1.);
            }
            "escape" => self.dispatch(Command::Cancel, w, cx),
            "enter" if self.focus.is_focused(w) => self.dispatch(Command::ApplyColor(false), w, cx),
            "tab" => {
                if e.keystroke.modifiers.shift {
                    w.focus_prev(cx)
                } else {
                    w.focus_next(cx)
                }
            }
            _ => return,
        }
        cx.notify();
        cx.stop_propagation();
    }
    pub(super) fn palette_card(&self, p: &Palette, cx: &mut Context<Self>) -> impl IntoElement {
        let color = p.color();
        let mut panel = div()
            .id("color-card")
            .w(px(384.))
            .p_4()
            .gap_3()
            .flex()
            .flex_col()
            .rounded_xl()
            .bg(rgb(0x121e22))
            .border_1()
            .border_color(rgb(0x406261))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap_3()
                    .child("自定义颜色")
                    .child(
                        div()
                            .w(px(90.))
                            .h(px(30.))
                            .bg(rgba(packed(color)))
                            .rounded_md(),
                    )
                    .child(color.to_hex()),
            );
        for (i, title) in ["色相", "饱和度", "亮度", "不透明度"].iter().enumerate() {
            let mut config = *p;
            let field = Rc::new(Cell::new(Bounds::<Pixels>::default()));
            let paint = field.clone();
            let adjust = move |app: &mut Workbench, x: Pixels, cx: &mut Context<Self>| {
                let b = field.get();
                if let Some(value) = &mut app.palette {
                    value.active = i;
                    value.v[i] =
                        (f32::from(x - b.origin.x) / f32::from(b.size.width).max(1.)).clamp(0., 1.);
                    cx.notify();
                }
            };
            let down = adjust.clone();
            let display = if i == 0 {
                format!("{:.0}°", p.v[i] * 360.)
            } else {
                format!("{:.0}%", p.v[i] * 100.)
            };
            let track = div()
                .id(("track", i))
                .flex_1()
                .h(px(26.))
                .role(accesskit::Role::Slider)
                .aria_label(*title)
                .aria_value(display.clone())
                .cursor_pointer()
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(move |app, e: &MouseDownEvent, _, cx| down(app, e.position.x, cx)),
                )
                .on_mouse_move(cx.listener(move |app, e: &MouseMoveEvent, _, cx| {
                    if e.pressed_button == Some(MouseButton::Left) {
                        adjust(app, e.position.x, cx)
                    }
                }))
                .child(
                    canvas(
                        |_, _, _| (),
                        move |b, _, w, _| {
                            paint.set(b);
                            let current = config.v[i];
                            for n in 0..96 {
                                config.v[i] = n as f32 / 95.;
                                if i == 0 {
                                    config.v[1] = 1.;
                                    config.v[2] = 1.;
                                }
                                if i != 3 {
                                    config.v[3] = 1.;
                                }
                                let a = b.origin + point(b.size.width * (n as f32 / 96.), px(4.));
                                w.paint_quad(fill(
                                    Bounds::new(a, size(b.size.width / 96. + px(0.5), px(18.))),
                                    rgba(packed(config.color())),
                                ));
                            }
                            let a = b.origin + point(b.size.width * current, px(0.));
                            w.paint_quad(fill(
                                Bounds::new(a - point(px(2.), px(0.)), size(px(5.), px(26.))),
                                rgb(0x101519),
                            ));
                            w.paint_quad(fill(
                                Bounds::new(a - point(px(1.), px(0.)), size(px(3.), px(26.))),
                                rgb(0xffffff),
                            ));
                        },
                    )
                    .size_full(),
                );
            panel = panel.child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(
                        div()
                            .w(px(60.))
                            .text_color(rgb(if i == p.active { 0x66f6b2 } else { 0xc3d5d6 }))
                            .child(*title),
                    )
                    .child(track)
                    .child(div().w(px(40.)).child(display)),
            );
        }
        let colors = cx.global::<Library>().0.current.settings.colors.clone();
        let mut saved = div().flex().gap_2().items_center().child("已保存");
        if colors.is_empty() {
            saved = saved.child("暂无 · 可保存 6 种颜色");
        }
        for (i, c) in colors.into_iter().enumerate() {
            saved = saved.child(
                div()
                    .id(("saved-color", i))
                    .role(accesskit::Role::Button)
                    .aria_label(c.to_hex())
                    .focusable()
                    .tab_stop(true)
                    .cursor_pointer()
                    .size(px(26.))
                    .rounded_full()
                    .bg(rgba(packed(c)))
                    .on_click(cx.listener(move |app, _, _, cx| {
                        app.palette = Some(c.into());
                        cx.notify();
                    })),
            );
        }
        panel = panel
            .child(saved)
            .child("↑ ↓ 切换参数 · ← → 微调 · Shift 加速")
            .child(
                div()
                    .flex()
                    .justify_end()
                    .gap_2()
                    .child(self.button(Command::Cancel, "取消", cx))
                    .child(self.button(Command::ApplyColor(true), "保存并应用", cx))
                    .child(
                        self.button(Command::ApplyColor(false), "应用 ↵", cx)
                            .bg(rgb(0x22624a)),
                    ),
            );
        div()
            .absolute()
            .inset_0()
            .occlude()
            .bg(rgba(0x00000065))
            .flex()
            .items_center()
            .justify_center()
            .child(panel)
    }
}
#[cfg(test)]
mod tests {
    use super::{Color, Palette};
    #[test]
    fn channel_round_trip() {
        for raw in ["#000", "#fff", "#718A9029", "#FFE912", "#FF018F40"] {
            let c = Color::from_hex(raw).unwrap();
            assert_eq!(Palette::from(c).color(), c);
        }
    }
}
