//! Opt-in ScreenCaptureKit lifetime test. Run only with Etch Test Scene
//! covering all screens. No image is saved or written to the clipboard.
#![cfg(target_os = "macos")]

use etch_engine::{CaptureSource, Region};
use etch_platform::{
    screen,
    scroll::{self, Action, Event, Source},
};
use std::{
    thread::sleep,
    time::{Duration, Instant},
};

unsafe extern "C" {
    fn etch_controlled_surface(display: u32) -> bool;
    fn proc_pid_rusage(pid: i32, flavor: i32, usage: *mut u64) -> i32;
    fn CGPreflightPostEventAccess() -> bool;
}

fn covered(ids: &[u32]) {
    for id in ids {
        // SAFETY: metadata only. The native gate checks the fixture bundle and coverage.
        assert!(
            unsafe { etch_controlled_surface(*id) },
            "Etch Test Scene must cover every display"
        );
    }
}

fn sample(n: usize, height: u32) -> u64 {
    let mut info = [0u64; 12];
    // SAFETY: RUSAGE_INFO_V0, current process, 96-byte output buffer.
    unsafe {
        assert_eq!(
            proc_pid_rusage(std::process::id() as i32, 0, info.as_mut_ptr()),
            0
        );
    }
    println!("session,{n},{height},{},{}", info[8], info[9]);
    info[8]
}

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    Still,
    FixedSource,
    Stream,
    Auto,
}

fn series(mode: Mode, count: usize) {
    let auto = mode == Mode::Auto;
    let mut main = screen::resolve(None).unwrap();
    let mut ids = vec![];
    for _ in 0..main.display.count {
        ids.push(main.display.id);
        main = screen::resolve(Some(main.display.id)).unwrap();
    }
    for _ in 0..ids.len() {
        if main.display.number == 1 {
            break;
        }
        main = screen::resolve(Some(main.display.id)).unwrap();
    }
    assert_eq!(main.display.number, 1);
    covered(&ids);
    // SAFETY: only inspect our own existing permission, without prompting.
    if auto {
        assert!(
            unsafe { CGPreflightPostEventAccess() },
            "automatic scrolling unavailable"
        );
    }
    let area = Region {
        x: 96,
        y: 180,
        w: 1160,
        h: 800,
    };
    let mut fixed = None;
    let mut warm = 0;
    let mut frame_bytes = 0;
    for n in 1..=count {
        covered(&ids);
        let (src, first) = if let Some((src, ref pixels)) = fixed {
            (src, image::RgbaImage::clone(pixels))
        } else {
            let pixels = main.capture().unwrap();
            frame_bytes = pixels.as_raw().len() as u64;
            if mode == Mode::Still {
                let height = pixels.height();
                drop(pixels);
                sleep(Duration::from_millis(120));
                let rss = sample(n, height);
                if n == 4 {
                    warm = rss;
                }
                continue;
            }
            assert!(area.fits(pixels.dimensions()));
            let src = Source {
                display: main.display.id,
                dimensions: pixels.dimensions(),
                area,
                practice: false,
            };
            let first =
                image::imageops::crop_imm(&pixels, area.x, area.y, area.w, area.h).to_image();
            drop(pixels);
            if mode == Mode::FixedSource {
                fixed = Some((src, first.clone()));
            }
            (src, first)
        };
        covered(&ids);
        let (controller, events) = scroll::start(src, first).unwrap();
        let start = Instant::now();
        let mut finishing = false;
        let mut started = false;
        let height = loop {
            assert!(start.elapsed() < Duration::from_secs(6), "stream timeout");
            covered(&ids);
            if let Ok(event) = events.try_recv() {
                match event {
                    Event::Progress {
                        paused,
                        height,
                        hint,
                        ..
                    } => {
                        assert!(
                            !paused && !hint.contains("不可用") && !hint.contains("未继续扩展"),
                            "{hint}"
                        );
                        if auto && !started {
                            controller
                                .try_send(Action::Auto(if n % 2 == 1 { 1 } else { -1 }))
                                .unwrap();
                            started = true;
                        }
                        if auto && !finishing && height >= area.h + 240 {
                            controller.try_send(Action::Finish).unwrap();
                            finishing = true;
                        }
                    }
                    Event::Done(image) => {
                        assert_eq!(image.width(), area.w);
                        if auto {
                            assert!(image.height() >= area.h + 240);
                        }
                        break image.height();
                    }
                    Event::Error(e) => panic!("{e}"),
                }
            }
            if !auto && !finishing && start.elapsed() >= Duration::from_millis(420) {
                controller.try_send(Action::Finish).unwrap();
                finishing = true;
            }
            sleep(Duration::from_millis(32));
        };
        drop((controller, events));
        sleep(Duration::from_millis(160));
        let rss = sample(n, height);
        if n == 4 {
            warm = rss;
        }
    }
    sleep(Duration::from_millis(900));
    let idle = sample(count + 1, 0);
    // Leave space for allocator and GPU pool warm-up. This still fails
    // if every capture retains another display-sized mapping.
    assert!(warm > 0 && frame_bytes > 0);
    assert!(
        idle.saturating_sub(warm) < (3 * frame_bytes).max(24 * 1024 * 1024),
        "resident growth after warm-up: {warm} -> {idle}"
    );
}

#[test]
#[ignore = "requires covered, authorized Etch Test Scene"]
fn controlled_stream_lifetimes() {
    series(Mode::Stream, 24);
}

#[test]
#[ignore = "requires covered Etch Test Scene, explicit consent, and automatic scroll permission"]
fn controlled_auto_lifetimes() {
    series(Mode::Auto, 12);
}

#[test]
#[ignore = "requires covered, authorized Etch Test Scene"]
fn controlled_still_lifetimes() {
    series(Mode::Still, 12);
}

#[test]
#[ignore = "requires covered, authorized Etch Test Scene"]
fn controlled_fixed_lifetimes() {
    series(Mode::FixedSource, 12);
}
