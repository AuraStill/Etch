use etch_engine::{Color, Editor, LabelSpec, Point, Region, Tool, Viewport};
use image::{Rgba, RgbaImage, imageops};
fn p(x: f32, y: f32) -> Point {
    Point { x, y }
}
const RED: Color = Color {
    r: 250,
    g: 30,
    b: 20,
    a: 255,
};
fn editor() -> Editor {
    Editor::new(RgbaImage::from_pixel(1200, 750, Rgba([42, 46, 32, 255]))).unwrap()
}
fn spec(tool: Tool, text: &str) -> LabelSpec {
    LabelSpec {
        tool,
        text: text.into(),
        anchor: p(480., 494.),
        tip: Some(p(440., 454.)),
        size: 28,
        color: RED,
    }
}
#[test]
fn label_edits_preserve_pixels_across_tiles_crops_and_history() {
    for tool in [Tool::Note, Tool::Text, Tool::Step] {
        let mut ed = editor();
        let full = ed.scene().full();
        let (id, _) = ed
            .set_label(None, spec(tool, "你好 Etch\n第二行"), full)
            .unwrap();
        let frame = ed.frame(id).unwrap();
        let before = ed.scene().clone();
        ed.mark_saved();
        let all = before.render(full).unwrap();
        assert!(all != *editor().scene().output(full).unwrap());
        for t in Viewport::new((1200, 750), (1200., 750.)).tiles(1.) {
            let r = t.area;
            assert!(
                before.render(r).unwrap()
                    == imageops::crop_imm(&all, r.x, r.y, r.w, r.h).to_image()
            );
        }
        let crop = Region {
            x: 476,
            y: 470,
            w: 150,
            h: 99,
        };
        assert!(
            before.render(crop).unwrap()
                == imageops::crop_imm(&all, crop.x, crop.y, crop.w, crop.h).to_image()
        );
        let mut label = ed.label(id).unwrap();
        label.text = "更新后的说明".to_owned();
        let (same, damage) = ed.set_label(Some(id), label, full).unwrap();
        assert_eq!(id, same);
        assert!(frame.intersects(damage) && ed.has_changes());
        ed.move_by(id, 100, -65).unwrap();
        ed.remove(id).unwrap();
        assert_eq!(ed.last(), None);
        for _ in 0..3 {
            ed.history(false).unwrap();
        }
        assert!(!ed.has_changes());
        assert_eq!(ed.frame(id), Some(frame));
        assert!(ed.scene().render(full).unwrap() == all);
        ed.history(true).unwrap();
        assert!(ed.has_changes());
        ed.history(false).unwrap();
        ed.restyle(id, Color { g: 220, ..RED }, 4).unwrap();
        assert!(!ed.can_redo() && ed.has_changes());
        assert!(ed.scene().render(full).unwrap() != all);
        assert!(before.render(full).unwrap() == all);
    }
}
#[test]
fn step_numbers_remain_stable_and_invalid_edits_are_atomic() {
    let mut ed = editor();
    let full = ed.scene().full();
    let (a, _) = ed.set_label(None, spec(Tool::Step, ""), full).unwrap();
    let (b, _) = ed.set_label(None, spec(Tool::Step, ""), full).unwrap();
    assert_eq!(ed.next_step(), 3);
    ed.remove(a).unwrap();
    assert_eq!(ed.next_step(), 3);
    ed.mark_saved();
    let bad = spec(Tool::Step, &"a".repeat(4001));
    assert!(ed.set_label(Some(b), bad, full).is_err());
    assert!(!ed.has_changes());
    let mut s = spec(Tool::Note, "左下边缘");
    s.anchor = p(1199., 749.);
    let (id, _) = ed.set_label(None, s, full).unwrap();
    assert!(ed.frame(id).unwrap().fits((1200, 750)));
    ed.move_by(id, i32::MIN, i32::MAX).unwrap();
    assert!(ed.frame(id).unwrap().fits((1200, 750)));
}
#[test]
fn topmost_hit_and_non_tail_mutations_restore_order_and_savepoints() {
    let mut ed = editor();
    ed.commit(Tool::Arrow, vec![p(100., 100.), p(350., 350.)], RED, 4.)
        .unwrap();
    let arrow = ed.last().unwrap();
    assert_eq!(ed.hit(p(105., 310.), 4.), None);
    ed.commit(Tool::Rect, vec![p(200., 200.), p(310., 310.)], RED, 4.)
        .unwrap();
    let rect = ed.last().unwrap();
    let clip = ed.scene().full();
    assert_eq!(ed.cycle(None, true, clip), Some(rect));
    assert_eq!(ed.cycle(Some(rect), false, clip), Some(arrow));
    assert_eq!(ed.cycle(Some(arrow), true, clip), Some(rect));
    assert_eq!(
        ed.cycle(
            Some(arrow),
            false,
            Region {
                x: 95,
                y: 95,
                w: 12,
                h: 12
            }
        ),
        Some(arrow)
    );
    assert_eq!(ed.hit(p(200., 200.), 1.), Some(rect));
    assert_eq!(ed.hit(p(230., 230.), 1.), Some(arrow));
    ed.mark_saved();
    ed.retarget(arrow, 0, p(10., 200.)).unwrap();
    assert!(ed.has_changes());
    ed.remove(arrow).unwrap();
    assert_eq!(ed.last(), Some(rect));
    ed.history(false).unwrap();
    ed.history(false).unwrap();
    assert!(!ed.has_changes());
    assert_eq!(ed.hit(p(200., 200.), 1.), Some(rect));
    ed.resize(
        rect,
        Region {
            x: 50,
            y: 50,
            w: 90,
            h: 80,
        },
    )
    .unwrap();
    assert!(ed.has_changes() && !ed.can_redo());
    assert_eq!(ed.hit(p(50., 60.), 1.), Some(rect));
}

#[test]
fn narrow_multiline_step_can_be_reopened_against_right_edge() {
    let mut ed = editor();
    let full = ed.scene().full();
    let mut step = spec(Tool::Step, "A\nB\nC\nD\nE\nF");
    step.anchor = p(1199., 748.);
    let (id, _) = ed.set_label(None, step, full).unwrap();
    let frame = ed.frame(id).unwrap();
    assert!(frame.h > frame.w && frame.fits((1200, 750)));
    ed.mark_saved();
    ed.set_label(Some(id), ed.label(id).unwrap(), full).unwrap();
    assert_eq!(ed.frame(id), Some(frame));
    assert!(!ed.has_changes());
}
#[test]
fn mosaic_remains_opaque_over_labels_and_survives_undo() {
    let mut ed = editor();
    let full = ed.scene().full();
    let (id, _) = ed
        .set_label(None, spec(Tool::Text, "secret"), full)
        .unwrap();
    let r = ed.frame(id).unwrap();
    ed.commit(Tool::Mosaic, vec![r.handles()[0], r.handles()[4]], RED, 4.)
        .unwrap();
    let masked = ed.scene().render(r).unwrap();
    assert!(masked.pixels().all(|p| p.0 == [42, 46, 32, 255]));
    ed.history(false).unwrap();
    assert_ne!(masked, ed.scene().render(r).unwrap());
    ed.history(true).unwrap();
    assert_eq!(masked, ed.scene().render(r).unwrap());
}
