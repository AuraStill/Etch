//! Run every desktop profile on any host without capturing a desktop, invoking
//! a portal or claiming the general clipboard. System event delivery is separate.
use etch_engine::{Color, Editor, LabelSpec, Point, Region, SelectionDrag, Tool, Viewport};
use etch_platform::{
    image_from_bytes,
    shortcut::{Desktop, Preset},
    write_png,
};
use image::{Rgba, RgbaImage, imageops};

fn point(x: f32, y: f32) -> Point {
    Point { x, y }
}
const COLOR: Color = Color {
    r: 255,
    g: 80,
    b: 30,
    a: 128,
};

fn simulate(desktop: Desktop, origin: (f32, f32), size: (u32, u32), scale: f32) {
    let logical = (size.0 as f32 / scale, size.1 as f32 / scale);
    let view = Viewport::new(size, logical);
    let from_screen = |x: f32, y: f32| view.unproject(point(x - origin.0, y - origin.1));
    let region = SelectionDrag::start(from_screen(origin.0 + 480., origin.1 + 360.), None, 6.)
        .project(from_screen(origin.0 + 80., origin.1 + 40.), size)
        .unwrap();
    let physical = |n: f32| (n * scale) as u32;
    assert_eq!(
        region,
        Region {
            x: physical(80.),
            y: physical(40.),
            w: physical(400.),
            h: physical(320.)
        }
    );
    if desktop == Desktop::Wayland {
        assert_eq!(desktop.preset(false), None);
        assert_eq!(desktop.preset(true), None);
        assert!(!desktop.can_request_scroll());
    } else {
        assert_eq!(desktop.preset(false), Some(Preset::ControlShift5));
        assert_eq!(desktop.preset(true), Some(Preset::ControlShift6));
        assert!(desktop.can_request_scroll());
    }
    assert_eq!(desktop.fullscreen(), desktop != Desktop::X11);
    let image = RgbaImage::from_fn(size.0, size.1, |x, y| Rgba([x as u8, y as u8, 5, 255]));
    let mut editor = Editor::from_capture(image).unwrap();
    assert!(editor.has_changes());
    let p = |x: f32, y: f32| point(region.x as f32 + x, region.y as f32 + y);
    editor
        .set_label(
            None,
            LabelSpec {
                tool: Tool::Text,
                text: "Etch 2026".into(),
                anchor: p(55., 55.),
                tip: None,
                size: 24,
                color: COLOR,
            },
            region,
        )
        .unwrap();
    editor
        .commit(Tool::Mosaic, vec![p(10., 10.), p(300., 155.)], COLOR, 8.)
        .unwrap();
    let snapshot = editor.scene().clone();
    let input = snapshot.recognition_input(region).unwrap();
    assert!(
        imageops::crop_imm(&*input, 10, 10, 290, 145)
            .to_image()
            .pixels()
            .all(|px| *px == Rgba([255; 4]))
    );
    assert_eq!(input.get_pixel(390, 250)[2], 5);
    let result = snapshot.output(region).unwrap();
    let all = snapshot.render(snapshot.full()).unwrap();
    assert!(*result == imageops::crop_imm(&all, region.x, region.y, region.w, region.h).to_image());
    editor.history(false).unwrap();
    assert!(editor.scene().recognition_input(region).unwrap() != input);
    let mut payload = vec![];
    write_png(&result, &mut payload).unwrap();
    assert!(image_from_bytes(&payload).unwrap() == *snapshot.output(region).unwrap());
    assert!(image_from_bytes(&payload[..payload.len() / 2]).is_err());
}

#[test]
fn windows_scaled_right_monitor() {
    simulate(Desktop::Windows, (1920., -120.), (1920, 1080), 1.5)
}
#[test]
fn x11_fractional_left_monitor() {
    simulate(Desktop::X11, (-1280., 0.), (1600, 900), 1.25)
}
#[test]
fn wayland_portrait_portal_and_manual_scroll() {
    simulate(Desktop::Wayland, (0., 0.), (1080, 1920), 2.)
}
#[test]
fn translucent_labels_on_transparent_source_export_and_undo() {
    for tool in [Tool::Text, Tool::Note, Tool::Step] {
        let mut e = Editor::new(RgbaImage::new(500, 300)).unwrap();
        let area = e.scene().full();
        let (id, _) = e
            .set_label(
                None,
                LabelSpec {
                    tool,
                    text: "Etch".into(),
                    anchor: point(100., 100.),
                    tip: Some(point(35., 35.)),
                    size: 32,
                    color: COLOR,
                },
                area,
            )
            .unwrap();
        let faded = e.scene().render(area).unwrap();
        assert!(faded.pixels().any(|p| p[3] == 128));
        e.restyle(id, Color { a: 255, ..COLOR }, 4).unwrap();
        assert!(e.scene().render(area).unwrap() != faded);
        e.history(false).unwrap();
        assert!(*e.scene().output(area).unwrap() == faded);
        e.history(false).unwrap();
        assert!(
            e.scene()
                .recognition_input(area)
                .unwrap()
                .pixels()
                .all(|p| p.0 == [255; 4])
        );
    }
}

#[test]
fn recognition_only_shares_unmodified_opaque_pixels() {
    for alpha in [0, 125, 255] {
        let editor =
            Editor::new(RgbaImage::from_pixel(140, 80, Rgba([10, 50, 90, alpha]))).unwrap();
        let s = editor.scene();
        let source = s.output(s.full()).unwrap();
        let input = s.recognition_input(s.full()).unwrap();
        assert_eq!(std::sync::Arc::ptr_eq(&source, &input), alpha == 255);
        assert_eq!(source.get_pixel(0, 0)[3], alpha);
        assert!(input.pixels().all(|pixel| pixel[3] == 255));
        if alpha == 0 {
            assert!(input.pixels().all(|pixel| *pixel == Rgba([255; 4])));
        }
    }
}
