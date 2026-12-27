//! Opt-in release measurement. Drives the same GPUI entities as the desktop
//! using a synthetic source by default. Only protected modes use real
//! capture. Both require the dedicated test scene.
use super::*;
use etch_engine::Region;
use etch_platform::scroll::{Action, Source};
use std::time::Instant;

#[derive(Default)]
#[repr(C)]
struct Heap {
    blocks: u32,
    used: usize,
    high: usize,
    reserved: usize,
}

fn sample(n: usize, cx: &mut AsyncApp) {
    unsafe extern "C" {
        fn proc_pid_rusage(pid: i32, flavor: i32, usage: *mut u64) -> i32;
        fn malloc_zone_statistics(zone: *mut std::ffi::c_void, stats: *mut Heap);
    }
    let mut info = [0u64; 12];
    let mut heap = Heap::default();
    // SAFETY: our own RUSAGE_INFO_V0 and malloc_statistics_t, all zones.
    unsafe {
        assert_eq!(
            proc_pid_rusage(std::process::id() as i32, 0, info.as_mut_ptr()),
            0
        );
        malloc_zone_statistics(std::ptr::null_mut(), &mut heap);
    }
    let count = cx.update(|cx| cx.windows().len());
    println!(
        "{n},{count},{},{},{},{},{}",
        heap.blocks, heap.used, heap.reserved, info[8], info[9]
    );
    assert_eq!(count, 1);
}

async fn wait(cx: &mut AsyncApp, ms: u64) {
    cx.background_executor()
        .timer(Duration::from_millis(ms))
        .await;
}

async fn next_window<T: 'static>(cx: &mut AsyncApp, skip: WindowId) -> Result<WindowHandle<T>> {
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(5) {
        let found = cx.update(|cx| {
            cx.windows()
                .into_iter()
                .filter(|w| w.window_id() != skip)
                .find_map(|w| w.downcast::<T>())
        });
        if let Some(handle) = found {
            return Ok(handle);
        }
        wait(cx, 12).await;
    }
    anyhow::bail!("window timeout")
}
// All screens must have an opaque Etch Test Scene window. Never request
// or change permissions here, and abort if the fixture goes away.
fn protected_displays() -> Result<Vec<u32>> {
    unsafe extern "C" {
        fn etch_controlled_surface(display: u32) -> bool;
        fn CGPreflightPostEventAccess() -> bool;
    }
    // SAFETY: read-only preflight of this process's current permission.
    anyhow::ensure!(
        unsafe { CGPreflightPostEventAccess() },
        "automatic scroll unavailable"
    );
    let mut monitor = screen::resolve(None)?;
    let mut ids = Vec::with_capacity(monitor.display.count);
    for _ in 0..monitor.display.count {
        let id = monitor.display.id;
        // SAFETY: metadata-only coverage check, no pixels or user text.
        anyhow::ensure!(
            !ids.contains(&id) && unsafe { etch_controlled_surface(id) },
            "test scene missing or recording permission unavailable"
        );
        ids.push(id);
        monitor = screen::resolve(Some(id))?;
    }
    ids.sort_unstable();
    Ok(ids)
}

// Exercise the real canvas coordinate conversion, selection and tool handlers.
// No OS input events are generated.
fn gesture(
    app: &mut Workbench,
    rect: Region,
    w: &mut Window,
    cx: &mut Context<Workbench>,
) -> Result<()> {
    let bounds = app.board.as_ref().context("no capture")?.bounds(rect);
    app.start_drag(
        &MouseDownEvent {
            button: MouseButton::Left,
            position: bounds.origin,
            click_count: 1,
            ..Default::default()
        },
        w,
        cx,
    );
    app.end_drag(
        &MouseUpEvent {
            button: MouseButton::Left,
            position: bounds.bottom_right(),
            click_count: 1,
            ..Default::default()
        },
        w,
        cx,
    );
    Ok(())
}

// The only opt-in mode that writes the general pasteboard. Validate the
// synthetic page on the actual frozen crop before letting Copy run.
async fn copy_selection(
    cx: &mut AsyncApp,
    parent: WindowHandle<Workbench>,
    overlay: WindowHandle<Workbench>,
    ids: &[u32],
    previous: i32,
) -> Result<()> {
    let start = Instant::now();
    overlay.update(cx, |app, w, cx| app.dispatch(Command::Recognize, w, cx))?;
    loop {
        wait(cx, 32).await;
        if overlay.update(cx, |app, _, _| -> Result<_> {
            let reader = app.reader().context("reader not opened")?;
            anyhow::ensure!(!reader.failed, "recognition failed");
            Ok(reader.layout.is_some())
        })?? {
            break;
        }
        anyhow::ensure!(start.elapsed() < Duration::from_secs(12), "reader timeout");
    }
    overlay.update(cx, |app, w, cx| -> Result<()> {
        app.dispatch(Command::Full, w, cx);
        let text = app
            .reader()
            .and_then(|r| r.layout.as_ref())
            .context("no layout")?
            .selected();
        let markers = ["2026", "长截图测试", "本地识别"].map(|s| text.matches(s).count());
        println!("fixture markers {markers:?}");
        anyhow::ensure!(markers == [3, 3, 3], "unexpected test surface");
        app.dispatch(Command::Cancel, w, cx);
        app.dispatch(Command::Tool(Tool::Arrow), w, cx);
        gesture(
            app,
            Region {
                x: 130,
                y: 222,
                w: 480,
                h: 288,
            },
            w,
            cx,
        )?;
        anyhow::ensure!(
            app.board.as_ref().is_some_and(|b| b.editor.has_changes()),
            "missing ink"
        );
        Ok(())
    })??;
    wait(cx, 120).await;
    anyhow::ensure!(protected_displays()? == ids, "display change");
    let start = Instant::now();
    overlay.update(cx, |app, w, cx| app.dispatch(Command::Copy, w, cx))?;
    loop {
        wait(cx, 4).await;
        if parent.update(cx, |app, _, _| {
            !app.busy && app.message == "已复制  1180 × 516"
        })? {
            break;
        }
        anyhow::ensure!(start.elapsed() < Duration::from_secs(6), "copy timeout");
    }
    let delivered = start.elapsed();
    while etch_platform::focus_owner() != previous {
        anyhow::ensure!(
            start.elapsed() < Duration::from_secs(3),
            "focus not returned"
        );
        wait(cx, 8).await;
    }
    println!(
        "copy status {delivered:?}, focus returned {:?}",
        start.elapsed()
    );
    anyhow::ensure!(cx.update(|cx| cx.windows().len()) == 1, "overlay retained");
    println!("capture, crop, OCR, arrow, copy and overlay close passed");
    Ok(())
}

async fn controlled(
    cx: &mut AsyncApp,
    parent: WindowHandle<Workbench>,
    count: usize,
    copy: bool,
) -> Result<()> {
    let ids = protected_displays()?;
    let area = if copy {
        Region {
            x: 50,
            y: 172,
            w: 1180,
            h: 516,
        }
    } else {
        Region {
            x: 96,
            y: 180,
            w: 1160,
            h: 800,
        }
    };
    let home = parent.update(cx, |_, w, cx| w.display(cx).map(|d| d.id()))?;
    unsafe extern "C" {
        fn CGMainDisplayID() -> u32;
    }
    // SAFETY: query only. Only the main display has an interactive fixture.
    anyhow::ensure!(
        home.map(|d| u64::from(d) as u32) == Some(unsafe { CGMainDisplayID() }),
        "test must scroll on main display"
    );
    if copy {
        cx.update(|cx| cx.hide());
    } else {
        println!("round,windows,blocks,in_use,reserved,resident,footprint");
    }
    wait(cx, 350).await;
    let previous = if copy {
        let pid = etch_platform::focus_owner();
        anyhow::ensure!(pid != 0, "fixture must be in foreground");
        pid
    } else {
        sample(0, cx);
        0
    };
    for n in 1..=count {
        anyhow::ensure!(protected_displays()? == ids, "display change");
        let start = Instant::now();
        parent.update(cx, |app, w, cx| app.dispatch(Command::Capture, w, cx))?;
        let mut overlay = next_window::<Workbench>(cx, parent.window_id()).await?;
        for _ in 1..ids.len() {
            if overlay.update(cx, |_, w, cx| w.display(cx).map(|d| d.id()))? == home {
                break;
            }
            anyhow::ensure!(protected_displays()? == ids, "display change");
            overlay.update(cx, |app, w, cx| app.dispatch(Command::NextScreen, w, cx))?;
            while overlay.update(cx, |_, _, _| ()).is_ok() {
                anyhow::ensure!(start.elapsed() < Duration::from_secs(8), "switch timeout");
                wait(cx, 16).await;
            }
            overlay = next_window::<Workbench>(cx, parent.window_id()).await?;
        }
        wait(cx, 85).await;
        anyhow::ensure!(protected_displays()? == ids, "display change");
        overlay.update(cx, |app, w, cx| -> Result<()> {
            anyhow::ensure!(w.display(cx).map(|d| d.id()) == home, "wrong display");
            let board = app.board.as_mut().context("missing capture")?;
            anyhow::ensure!(
                area.fits(board.editor.scene().dimensions()),
                "screen too small"
            );
            gesture(app, area, w, cx)?;
            anyhow::ensure!(
                app.board.as_ref().and_then(|b| b.crop) == Some(area),
                "crop mismatch"
            );
            if !copy {
                app.dispatch(Command::Long, w, cx);
            }
            Ok(())
        })??;
        if copy {
            return copy_selection(cx, parent, overlay, &ids, previous).await;
        }
        let hud = next_window::<scroll::Hud>(cx, parent.window_id()).await?;
        let direction = if n % 2 == 1 { 1 } else { -1 };
        anyhow::ensure!(protected_displays()? == ids, "display change");
        hud.update(cx, |view, _, cx| view.send(Action::Auto(direction), cx))?;
        loop {
            wait(cx, 64).await;
            anyhow::ensure!(protected_displays()? == ids, "display change");
            if hud.update(cx, |view, _, _| view.probe_height())?? >= area.h + 240 {
                break;
            }
            anyhow::ensure!(start.elapsed() < Duration::from_secs(9), "no extension");
        }
        hud.update(cx, |view, _, cx| view.send(Action::Finish, cx))?;
        loop {
            wait(cx, 32).await;
            if parent.update(cx, |app, _, _| {
                !app.busy
                    && app
                        .board
                        .as_ref()
                        .is_some_and(|b| !b.probe_tiles().is_empty())
            })? {
                break;
            }
            anyhow::ensure!(start.elapsed() < Duration::from_secs(12), "editor timeout");
        }
        let (source, tiles) = parent.update(cx, |app, w, cx| -> Result<_> {
            let board = app.board.as_ref().context("no result")?;
            let scene = board.editor.scene();
            let (width, height) = scene.dimensions();
            anyhow::ensure!(
                width == area.w && height >= area.h + 240,
                "incomplete scroll"
            );
            let refs = (
                Arc::downgrade(&scene.output(scene.full())?),
                board.probe_tiles(),
            );
            app.execute(Command::Home, w, cx);
            cx.notify();
            Ok(refs)
        })??;
        wait(cx, 200).await;
        anyhow::ensure!(
            source.upgrade().is_none() && tiles.iter().all(|t| t.upgrade().is_none()),
            "retained document or texture"
        );
        sample(n, cx);
    }
    wait(cx, 1000).await;
    sample(count + 1, cx);
    Ok(())
}

async fn run(
    cx: &mut AsyncApp,
    parent: WindowHandle<Workbench>,
    mode: &str,
    count: usize,
) -> Result<()> {
    if mode == "protected" {
        return controlled(cx, parent, count, false).await;
    }
    if mode == "protected-copy" {
        anyhow::ensure!(count == 1, "specify protected-copy 1");
        return controlled(cx, parent, 1, true).await;
    }
    let display = parent.update(cx, |_, w, cx| w.display(cx).map(|d| d.id()))?;
    let area = Region {
        x: 180,
        y: 158,
        w: 490,
        h: 310,
    };
    let page = image::load_from_memory(POSTER)?.into_rgba8();
    let first = image::imageops::crop_imm(&page, area.x, area.y, area.w, area.h).to_image();
    let source = Source {
        display: 0,
        dimensions: page.dimensions(),
        area,
        practice: true,
    };
    drop(page);
    println!("round,windows,blocks,in_use,reserved,resident,footprint");
    parent.update(cx, |_, w, cx| {
        cx.activate(true);
        w.activate_window();
    })?;
    wait(cx, 360).await;
    sample(0, cx);
    for n in 1..=count {
        let mut task = None;
        match mode {
            "editor" => parent.update(cx, |app, _, cx| {
                app.board = Some(Board::new(Editor::from_capture(first.clone()).unwrap()));
                cx.notify();
            })?,
            "hud" | "cancel" | "step-cancel" => {
                let image = first.clone();
                task = Some(cx.spawn(async move |cx| {
                    scroll::show(
                        cx,
                        parent,
                        display,
                        Bounds::new(point(px(155.), px(140.)), size(px(490.), px(310.))),
                        source,
                        image,
                    )
                    .await
                }));
            }
            "overlay" | "full" => {
                parent.update(cx, |app, w, cx| app.dispatch(Command::Practice, w, cx))?;
                let overlay = next_window::<Workbench>(cx, parent.window_id()).await?;
                wait(cx, 85).await;
                overlay.update(cx, |app, w, cx| {
                    assert!(app.overlay.as_ref().is_some_and(|o| o.practice));
                    if mode == "overlay" {
                        app.dispatch(Command::Close, w, cx);
                    } else {
                        app.board.as_mut().unwrap().crop = Some(area);
                        app.dispatch(Command::Long, w, cx);
                    }
                })?;
            }
            _ => anyhow::bail!("invalid mode"),
        }
        if !matches!(mode, "overlay" | "editor") {
            let hud = next_window::<scroll::Hud>(cx, parent.window_id()).await?;
            wait(cx, 74).await;
            if mode != "cancel" {
                for _ in 0..6 {
                    hud.update(cx, |view, _, cx| view.send(Action::Step(1), cx))?;
                    wait(cx, 45).await;
                }
            }
            hud.update(cx, |view, _, cx| {
                if mode.ends_with("cancel") {
                    view.send(Action::Cancel, cx);
                    view.send(Action::Cancel, cx);
                } else {
                    view.send(Action::Finish, cx);
                }
            })?;
            if let Some(task) = task {
                task.await?;
            }
        }
        let start = Instant::now();
        while parent.update(cx, |app, _, _| app.busy)? {
            anyhow::ensure!(
                start.elapsed() < Duration::from_secs(5),
                "completion timeout"
            );
            wait(cx, 12).await;
        }
        wait(cx, 108).await;
        let mut refs = None;
        if !mode.ends_with("cancel") && mode != "overlay" {
            while parent.update(cx, |app, _, _| {
                app.board
                    .as_ref()
                    .is_none_or(|b| b.probe_tiles().is_empty())
            })? {
                anyhow::ensure!(start.elapsed() < Duration::from_secs(5), "render timeout");
                wait(cx, 16).await;
            }
            parent.update(cx, |app, w, cx| {
                let board = app.board.as_ref().expect("no document");
                let scene = board.editor.scene();
                if mode != "editor" {
                    assert_eq!(scene.dimensions(), (490, 682));
                }
                refs = Some((
                    Arc::downgrade(&scene.output(scene.full()).unwrap()),
                    board.probe_tiles(),
                ));
                app.execute(Command::Home, w, cx);
                cx.notify();
            })?;
        }
        wait(cx, 108).await;
        if let Some((image, tiles)) = refs {
            anyhow::ensure!(image.upgrade().is_none(), "retained document");
            anyhow::ensure!(
                !tiles.is_empty() && tiles.iter().all(|t| t.upgrade().is_none()),
                "tiles unavailable or retained"
            );
        }
        sample(n, cx);
    }
    wait(cx, 850).await;
    sample(count + 1, cx);
    Ok(())
}

pub(super) fn start(cx: &mut App) {
    let mode = std::env::args().nth(2).unwrap_or("full".into());
    let count = std::env::args()
        .nth(3)
        .and_then(|s| s.parse().ok())
        .unwrap_or(24);
    cx.set_global(Library(Default::default()));
    let home = open_home(cx, None);
    cx.spawn(async move |cx| {
        let result = run(cx, home.await.unwrap(), &mode, count).await;
        if let Err(e) = result {
            eprintln!("{e}");
            std::process::exit(1);
        }
        cx.update(|cx| cx.quit());
    })
    .detach();
}
