//! Identical, synthetic input for the macOS 2.4.1 C API and desktop encoder.
//! No clipboard, application windows, files or system capture.
use etch_core::{EtchNativeBuffer, etch_core_buffer_free, etch_core_clipboard_png};
use etch_engine::ScrollStitcher;
use image::{Rgba, RgbaImage, imageops};
use std::{hint::black_box, time::Instant};
fn legacy(frame: &RgbaImage) -> usize {
    let mut buf = EtchNativeBuffer {
        data: std::ptr::null_mut(),
        width: 0,
        height: 0,
        length: 0,
    };
    // SAFETY: the source stays alive during the synchronous call, and the
    // library gets its buffer back once, on this thread.
    unsafe {
        assert!(etch_core_clipboard_png(
            frame.as_ptr(),
            frame.len(),
            frame.width(),
            frame.height(),
            &mut buf
        ));
        let len = buf.length;
        etch_core_buffer_free(&mut buf);
        len
    }
}
fn desktop(frame: &RgbaImage) -> usize {
    let mut bytes = Vec::new();
    etch_platform::write_png(frame, &mut bytes).unwrap();
    bytes.len()
}
fn measure(name: &str, round: u32, mut values: Vec<f64>) {
    values.sort_by(f64::total_cmp);
    let n = values.len();
    println!(
        "{name},{round},{n},{:.6},{:.6}",
        (values[(n - 1) / 2] + values[n / 2]) * 0.5,
        values[(95 * n).div_ceil(100) - 1]
    );
}
type Encoder = fn(&RgbaImage) -> usize;
#[cfg(target_os = "macos")]
fn observe_heap(phase: &str, session: u32) {
    #[derive(Default)]
    #[repr(C)]
    struct Statistics {
        blocks: u32,
        in_use: usize,
        high_water: usize,
        reserved: usize,
    }
    unsafe extern "C" {
        fn proc_pid_rusage(pid: i32, flavor: i32, stats: *mut u64) -> i32;
        fn malloc_zone_statistics(zone: *mut std::ffi::c_void, stats: *mut Statistics);
    }
    let mut sample = Statistics::default();
    // SAFETY: malloc/malloc.h accepts NULL to aggregate all zones. The
    // caller owns the C-layout output, with no allocator state retained.
    unsafe { malloc_zone_statistics(std::ptr::null_mut(), &mut sample) };
    // SAFETY: sys/resource.h RUSAGE_INFO_V0 has a 16-byte UUID followed
    // by ten u64 fields. Query our own process only. A denied query gives 0.
    let mut usage = [0u64; 12];
    unsafe {
        proc_pid_rusage(std::process::id() as i32, 0, usage.as_mut_ptr());
    }
    eprintln!(
        "{phase},{session},{},{},{},{},{}",
        sample.blocks, sample.in_use, sample.reserved, usage[8], usage[9]
    );
}
#[cfg(not(target_os = "macos"))]
fn observe_heap(_: &str, _: u32) {}
fn main() {
    println!("scene,round,n,p50_ms,p95_ms");
    // The default is the paired timing run. Separating processes is useful
    // when measuring allocator high-water marks for just one input workload.
    let workload = std::env::args().nth(1);
    let selected = workload.as_deref();
    if selected == Some("sessions") {
        worker_sessions();
        return;
    }
    assert!(
        matches!(selected, None | Some("scroll" | "2.4.1_png" | "rc1_png")),
        "expected sessions, scroll, 2.4.1_png or rc1_png"
    );
    if selected != Some("scroll") {
        let frame = RgbaImage::from_fn(3840, 2160, |x, y| {
            Rgba([(x >> 4) as u8, (y >> 4) as u8, ((x + y) >> 4) as u8, 255])
        });
        let encoders: [(&str, Encoder); 2] = [("2.4.1_png", legacy), ("rc1_png", desktop)];
        for _ in 0..3 {
            match selected {
                Some("2.4.1_png") => {
                    black_box(legacy(&frame));
                }
                Some("rc1_png") => {
                    black_box(desktop(&frame));
                }
                _ => assert_eq!(legacy(&frame), desktop(&frame)),
            }
        }
        for round in 1..=5 {
            for k in 0..2 {
                let (name, encode) = encoders[((round + k) % 2) as usize];
                if selected.is_some_and(|only| only != name) {
                    continue;
                }
                measure(
                    name,
                    round,
                    (0..40)
                        .map(|_| {
                            let t = Instant::now();
                            black_box(encode(&frame));
                            t.elapsed().as_secs_f64() * 1000.
                        })
                        .collect(),
                );
            }
        }
        if selected.is_some() {
            return;
        }
    }
    let page = RgbaImage::from_fn(1280, 3600, |x, y| {
        let n = y.wrapping_mul(0x9e3779b9) ^ x.wrapping_mul(0x85ebca77);
        Rgba([n as u8, (n >> 16) as u8, (n >> 24) as u8, 255])
    });
    let frame = |k| imageops::crop_imm(&page, 0, k, 1280, 900).to_image();
    let profiling = std::env::var_os("ETCH_BENCH_HEAP").is_some();
    if profiling {
        eprintln!("phase,session,blocks,bytes_in_use,bytes_reserved,resident,footprint");
        observe_heap("source", 0);
    }
    for round in 0..=5 {
        let mut moving = vec![];
        let mut repeated = vec![];
        let mut preview = vec![];
        for i in 0..4 {
            let mut session = ScrollStitcher::new(frame(1350));
            for start in (0..10).rev().chain(1..=20) {
                let image = frame(start * 135);
                let copy = image.clone();
                let t = Instant::now();
                session.push(image);
                moving.push(t.elapsed().as_secs_f64() * 1000.);
                let t = Instant::now();
                session.push(copy);
                repeated.push(t.elapsed().as_secs_f64() * 1000.);
                let t = Instant::now();
                black_box(session.preview(360, 320).unwrap());
                preview.push(t.elapsed().as_secs_f64() * 1000.);
            }
            let n = round * 4 + i + 1;
            if profiling {
                observe_heap("stitched", n);
            }
            assert!(session.finish().unwrap() == page);
            if profiling {
                observe_heap("released", n);
            }
        }
        if round > 0 {
            measure("scroll_reverse_and_return", round, moving);
            measure("scroll_repeat", round, repeated);
            measure("scroll_preview", round, preview);
        }
    }
    drop(page);
    if profiling {
        observe_heap("end", 24);
    }
}

// Exercise the product's actual channel, worker and buffer handoff, with no
// GPU or WindowServer. Only the source is synthetic.
fn worker_sessions() {
    use etch_platform::scroll::{Action, Event, Source, start};
    use std::{thread, time::Duration};
    let src = Source {
        display: 0,
        dimensions: (490, 310),
        area: etch_engine::Region {
            x: 0,
            y: 0,
            w: 490,
            h: 310,
        },
        practice: true,
    };
    let input = RgbaImage::from_fn(490, 310, |x, y| {
        let p = y.wrapping_mul(0x9e3779b9) ^ x.wrapping_mul(0x85ebca77);
        Rgba([p as u8, (p >> 16) as u8, (p >> 24) as u8, 255])
    });
    eprintln!("phase,session,blocks,bytes_in_use,bytes_reserved,resident,footprint");
    for session in 1..=36 {
        let (control, events) = start(src, input.clone()).unwrap();
        assert!(matches!(events.recv_blocking(), Ok(Event::Progress { .. })));
        for _ in 0..6 {
            control.try_send(Action::Step(1)).unwrap();
            thread::sleep(Duration::from_millis(24));
            while let Ok(event) = events.try_recv() {
                assert!(matches!(event, Event::Progress { .. }));
            }
        }
        control.try_send(Action::Finish).unwrap();
        loop {
            match events
                .recv_blocking()
                .expect("worker closed before completion")
            {
                Event::Done(output) => {
                    assert_eq!(output.dimensions(), (490, 682));
                    let editor = etch_engine::Editor::from_capture(output).unwrap();
                    black_box(editor.scene().render(editor.scene().full()).unwrap());
                    break;
                }
                Event::Error(err) => panic!("{err}"),
                Event::Progress { .. } => {}
            }
        }
        drop((control, events));
        thread::sleep(Duration::from_millis(8));
        observe_heap("released", session);
    }
}
