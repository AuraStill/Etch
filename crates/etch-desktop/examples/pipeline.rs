//! CPU-only benchmark. No screen, user files or system clipboard are accessed.
use etch_engine::{Color, Editor, LabelSpec, Point, Region, SelectionDrag, Tool, Viewport};
use image::{Rgba, RgbaImage};
use std::{hint::black_box, time::Instant};

fn measure<T>(name: &str, count: usize, mut f: impl FnMut() -> T) {
    for _ in 0..3 {
        black_box(f());
    }
    let mut samples = Vec::with_capacity(count);
    for _ in 0..count {
        let t = Instant::now();
        let result = black_box(f());
        samples.push(t.elapsed().as_secs_f64() * 1000.);
        drop(result);
    }
    samples.sort_by(f64::total_cmp);
    println!(
        "{name},{count},{:.6},{:.6}",
        (samples[(count - 1) / 2] + samples[count / 2]) / 2.,
        samples[(count * 95).div_ceil(100) - 1]
    );
}

fn main() -> anyhow::Result<()> {
    println!("scene,n,p50_ms,p95_ms");
    let mut view = Viewport::new((1024, 32768), (1024., 768.));
    view.zoom(view.center(), 64.);
    measure("long_pan_tile_plan", 2000, || {
        view.pan(0., -4.);
        view.tiles(2.)
    });
    let img = RgbaImage::from_fn(3840, 2160, |x, y| {
        Rgba([(x >> 4) as u8, (y >> 4) as u8, ((x + y) >> 4) as u8, 255])
    });
    let mut editor = Editor::new(img)?;
    let full = editor.scene().full();
    measure("4k_snapshot", 1000, || editor.scene().output(full).unwrap());
    let view = Viewport::new((3840, 2160), (1920., 1080.));
    let tiles = view.tiles(2.);
    measure("4k_freeze_bgra", 40, || {
        tiles
            .iter()
            .map(|&tile| editor.scene().tile_bgra(tile).unwrap())
            .collect::<Vec<_>>()
    });
    let crop = Region {
        x: 38,
        y: 30,
        w: 1512,
        h: 1180,
    };
    let gesture = SelectionDrag::start(Point { x: 160., y: 180. }, Some(crop), 12.);
    let mut i = 0;
    measure("1000_selection_moves", 100, || {
        for _ in 0..1000 {
            i = (i + 1) % 1500;
            black_box(gesture.project(
                Point {
                    x: i as f32,
                    y: (i / 2) as f32,
                },
                (3840, 2160),
            ));
        }
    });
    let color = Color {
        r: 255,
        g: 64,
        b: 48,
        a: 255,
    };
    editor.commit(
        Tool::Arrow,
        vec![Point { x: 45., y: 400. }, Point { x: 345., y: 55. }],
        color,
        8.,
    )?;
    editor.commit(
        Tool::Mosaic,
        vec![Point { x: 1020., y: 1100. }, Point { x: 1500., y: 1240. }],
        color,
        4.,
    )?;
    let scene = editor.scene();
    measure("512_annotated_tile_bgra", 100, || {
        scene.tile_bgra(tiles[0]).unwrap()
    });
    measure("4k_annotated_rgba", 40, || scene.output(full).unwrap());
    measure("1512x1180_selection_rgba", 40, || {
        scene.output(crop).unwrap()
    });
    measure("4k_annotated_png", 40, || {
        let frame = scene.output(full).unwrap();
        let mut png = Vec::new();
        etch_platform::write_png(&frame, &mut png).unwrap();
        png
    });
    let label = LabelSpec {
        tool: Tool::Note,
        text: "检查选区  •  Etch 03".into(),
        size: 28,
        anchor: Point { x: 1100., y: 900. },
        tip: Some(Point { x: 60., y: 40. }),
        color,
    };
    let (id, _) = editor.set_label(None, label.clone(), full)?;
    measure("note_relayout", 100, || {
        let mut ed = editor.clone();
        ed.set_label(Some(id), label.clone(), full).unwrap()
    });
    measure("4k_note_arrow_mosaic", 40, || {
        editor.scene().output(full).unwrap()
    });
    measure("move_note_undo", 1000, || {
        editor.move_by(id, 1, 1).unwrap();
        editor.history(false).unwrap()
    });
    for i in 0..100 {
        let x = 1500. + (i % 10) as f32 * 60.;
        let y = 400. + (i / 10) as f32 * 80.;
        editor.commit(
            Tool::Rect,
            vec![
                Point { x, y },
                Point {
                    x: x + 50.,
                    y: y + 55.,
                },
            ],
            color,
            4.,
        )?;
    }
    measure("hit_through_100_shapes", 2000, || {
        editor.hit(black_box(Point { x: 1105., y: 905. }), 5.)
    });
    Ok(())
}
