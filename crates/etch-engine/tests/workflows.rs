use etch_engine::{Color, Editor, Point, Region, Tool, Viewport};
use image::{Rgba, RgbaImage, imageops};
use std::sync::Arc;

const INK: Color = Color {
    r: 255,
    g: 64,
    b: 20,
    a: 255,
};
fn p(x: f32, y: f32) -> Point {
    Point { x, y }
}
fn fixture() -> RgbaImage {
    RgbaImage::from_fn(1027, 620, |x, y| {
        Rgba([x as u8, y as u8, (x + y) as u8, 255])
    })
}

#[test]
fn history_keeps_immutable_output_and_does_not_copy_unmodified_images() {
    let mut ed = Editor::new(fixture()).unwrap();
    let before = ed.scene().clone();
    let region = before.full();
    let original = before.output(region).unwrap();
    assert!(Arc::ptr_eq(&original, &ed.scene().output(region).unwrap()));
    ed.commit(Tool::Pen, vec![p(5., 4.), p(20., 8.), p(21., 13.)], INK, 4.)
        .unwrap();
    let edited = ed.scene().clone();
    assert_ne!(edited.output(region).unwrap(), original);
    assert!(ed.history(false).is_some());
    assert_eq!(ed.scene().output(region).unwrap(), original);
    assert!(ed.history(false).is_none());
    assert!(
        ed.commit(Tool::Pen, vec![p(1., 1.), p(f32::NAN, 3.)], INK, 4.)
            .is_err()
    );
    assert!(ed.history(true).is_some());
    assert_eq!(
        ed.scene().output(region).unwrap(),
        edited.output(region).unwrap()
    );
}

#[test]
fn tiles_and_reverse_crop_match_full_composite() {
    let mut ed = Editor::new(fixture()).unwrap();
    for (tool, a, b) in [
        (Tool::Rect, p(48., 60.), p(800., 512.)),
        (Tool::Arrow, p(110., 60.), p(600., 590.)),
        (Tool::Marker, p(470., 300.), p(710., 300.)),
        (Tool::Spotlight, p(201., 70.), p(980., 550.)),
        (Tool::Mosaic, p(486., 485.), p(700., 600.)),
    ] {
        ed.commit(tool, vec![a, b], INK, 5.).unwrap();
    }
    let scene = ed.scene();
    let full = scene.render(scene.full()).unwrap();
    let view = Viewport::new(scene.dimensions(), (1027., 620.));
    for tile in view.tiles(1.) {
        let r = tile.area;
        let expected = imageops::crop_imm(&full, r.x, r.y, r.w, r.h).to_image();
        let actual = scene.render(r).unwrap();
        let errors = actual
            .pixels()
            .zip(expected.pixels())
            .filter(|(a, b)| a != b)
            .count();
        assert_eq!(errors, 0, "{tile:?}");
        let bgra = scene.tile_bgra(tile).unwrap();
        for (a, b) in actual.pixels().zip(bgra.pixels()) {
            assert_eq!(a.0, [b[2], b[1], b[0], b[3]]);
        }
    }
    let r = Region::between(p(605.7, 549.1), p(501.2, 510.9)).unwrap();
    assert_eq!(
        scene.render(r).unwrap(),
        imageops::crop_imm(&full, 501, 510, 105, 40).to_image()
    );
    assert_eq!(full.get_pixel(511, 511), full.get_pixel(514, 514));
}

#[test]
fn cursor_zoom_and_long_image_visibility() {
    let mut view = Viewport::new((1024, 32768), (800., 640.));
    assert_eq!(view.tiles(2.).len(), 16);
    let anchor = p(400., 300.);
    let before = view.unproject(anchor);
    view.zoom(anchor, 64.);
    assert_eq!(view.unproject(anchor), before);
    assert!(view.tiles(2.).len() <= 6);
    view.pan(-1e6, -1e6);
    let corner = view.unproject(p(800., 640.));
    assert_eq!(corner, p(1024., 32768.));
    view.resize((501., 350.));
    for dpi in [1., 1.25, 1.5, 2., 3.] {
        for tile in view.tiles(dpi) {
            assert!(tile.area.fits((1024, 32768)));
            assert!(tile.area.w.div_ceil(tile.sample) <= 512);
        }
    }
}
#[test]
fn reject_invalid_bounds() {
    assert!(Editor::new(RgbaImage::new(0, 5)).is_err());
    let ed = Editor::new(fixture()).unwrap();
    assert!(
        ed.scene()
            .render(Region {
                x: u32::MAX,
                y: 0,
                w: 2,
                h: 10
            })
            .is_err()
    );
    assert!(Region::between(p(1., 1.), p(1., 1.)).is_none());
}

#[test]
fn history_tracks_local_damage_saved_state_and_replacement_branches() {
    let mut ed = Editor::new(fixture()).unwrap();
    let damage = ed
        .commit(Tool::Arrow, vec![p(120., 504.), p(255., 504.)], INK, 8.)
        .unwrap();
    assert!(damage.intersects(Region {
        x: 0,
        y: 512,
        w: 512,
        h: 108
    }));
    assert!(!damage.intersects(Region {
        x: 512,
        y: 0,
        w: 512,
        h: 512
    }));
    ed.mark_saved();
    assert!(!ed.has_changes());
    assert_eq!(ed.history(false), Some(damage));
    assert!(ed.has_changes());
    assert_eq!(ed.history(true), Some(damage));
    assert!(!ed.has_changes());
    ed.history(false);
    for _ in 0..105 {
        ed.commit(Tool::Rect, vec![p(3., 4.), p(120., 200.)], INK, 5.)
            .unwrap();
        assert!(!ed.can_redo());
        assert!(ed.has_changes());
    }
    let frozen = ed.scene().clone();
    for _ in 0..100 {
        assert!(ed.history(false).is_some());
    }
    assert!(!ed.can_undo());
    assert_ne!(frozen.render(frozen.full()).unwrap(), fixture());
}

#[test]
fn stitched_frames_can_be_edited_without_a_format_conversion() {
    let page = RgbaImage::from_fn(192, 700, |x, y| {
        let n = y.wrapping_mul(0x9e37_79b9) ^ x.wrapping_mul(0x85eb_ca77);
        Rgba([n as u8, (n >> 16) as u8, (n >> 24) as u8, 255])
    });
    let viewport = |y| imageops::crop_imm(&page, 0, y, 192, 400).to_image();
    for (start, end) in [(0, 300), (300, 0)] {
        let mut stitcher = etch_engine::ScrollStitcher::new(viewport(start));
        stitcher.push(viewport(150));
        stitcher.push(viewport(end));
        let mut editor = Editor::new(stitcher.finish().unwrap()).unwrap();
        let area = editor.scene().full();
        assert!(editor.scene().render(area).unwrap() == page);
        editor
            .commit(Tool::Mosaic, vec![p(80., 130.), p(120., 580.)], INK, 8.)
            .unwrap();
        assert!(editor.scene().render(area).unwrap() != page);
        assert!(editor.history(false).is_some());
        assert!(editor.scene().render(area).unwrap() == page);
    }
}

#[test]
fn unannotated_tiles_preserve_alpha_and_row_stride_to_last_pixel() {
    use etch_engine::Tile;
    let original = RgbaImage::from_fn(1031, 517, |x, y| {
        Rgba([x as u8, y as u8, (x ^ y) as u8, (x + y * 35) as u8])
    });
    let size = original.dimensions();
    let ed = Editor::new(original.clone()).unwrap();
    let view = Viewport::new(size, (1031., 517.));
    let mut pixels = 0;
    for tile in view.tiles(1.) {
        let bgra = ed.scene().tile_bgra(tile).unwrap();
        let r = tile.area;
        assert_eq!(bgra.dimensions(), (r.w, r.h));
        for (x, y, sample) in bgra.enumerate_pixels() {
            let [red, green, blue, alpha] = original.get_pixel(r.x + x, r.y + y).0;
            assert_eq!(sample.0, [blue, green, red, alpha]);
            pixels += 1;
        }
    }
    assert_eq!(pixels, size.0 * size.1);
    for w in [0, 8, u32::MAX] {
        let area = Region {
            x: 1024,
            y: 512,
            w,
            h: 5,
        };
        assert!(ed.scene().tile_bgra(Tile { area, sample: 1 }).is_err());
    }
}
