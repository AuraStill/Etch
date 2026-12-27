//! One owner for the stream, target token, and contiguous stitcher. A slow UI
//! may drop previews, never the user's finish request or the verified output.
#[cfg(target_os = "macos")]
use super::macos::Sampler;
use anyhow::{Result, ensure};
use etch_engine::{Region, ScrollStitcher};
use image::RgbaImage;
use std::{
    thread,
    time::{Duration, Instant},
};

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Action {
    Pause,
    Resume,
    Auto(i32),
    Step(i32),
    Finish,
    Cancel,
}
pub enum Event {
    Progress {
        preview: Option<RgbaImage>,
        height: u32,
        hint: String,
        paused: bool,
    },
    Done(RgbaImage),
    Error(String),
}
#[derive(Clone, Copy)]
pub struct Source {
    pub display: u32,
    pub dimensions: (u32, u32),
    pub area: Region,
    pub practice: bool,
}
#[cfg(any(not(target_os = "macos"), test))]
fn stream_pixels(
    frame: RgbaImage,
    expected: (u32, u32),
    crop: Option<Region>,
) -> Result<RgbaImage> {
    ensure!(
        frame.dimensions() == expected,
        "屏幕像素尺寸已变更，请重新框选"
    );
    let Some(r) = crop else { return Ok(frame) };
    ensure!(r.fits(expected), "屏幕范围已变更");
    if (r.w, r.h) == expected {
        return Ok(frame);
    }
    Ok(image::imageops::crop_imm(&frame, r.x, r.y, r.w, r.h).to_image())
}

#[cfg(not(target_os = "macos"))]
struct Stream {
    recorder: xcap::VideoRecorder,
    frames: xcap::FrameReceiver,
    expected: (u32, u32),
    crop: Option<Region>,
}
#[cfg(not(target_os = "macos"))]
impl Drop for Stream {
    fn drop(&mut self) {
        let _ = self.recorder.stop();
    }
}

#[cfg(not(target_os = "macos"))]
struct Sampler {
    stream: Option<Stream>,
    #[cfg(target_os = "linux")]
    scale: f32,
    monitor: xcap::Monitor,
    area: Region,
    origin: (i32, i32),
}
#[cfg(not(target_os = "macos"))]
impl Sampler {
    fn start(id: u32, area: Region, dimensions: (u32, u32)) -> Result<Self> {
        use anyhow::Context;
        let monitor = xcap::Monitor::all()?
            .into_iter()
            .find(|m| m.id().ok() == Some(id))
            .context("显示器已断开")?;
        let logical = (monitor.width()?, monitor.height()?);
        // Windows reports physical coordinates. Capture only the region via
        // desktop duplication, with the synchronous backend as a fallback.
        #[cfg(target_os = "windows")]
        let stream = {
            ensure!(logical == dimensions, "屏幕尺寸已变更，请重新框选");
            let options = xcap::VideoRecorderOptions {
                fps: 15,
                channel_capacity: Some(1),
                region: Some(xcap::CaptureRegion {
                    x: area.x,
                    y: area.y,
                    width: area.w,
                    height: area.h,
                }),
                ..Default::default()
            };
            monitor
                .video_recorder_with_options(options)
                .ok()
                .and_then(|(recorder, frames)| {
                    recorder.start().ok()?;
                    Some(Stream {
                        recorder,
                        frames,
                        expected: (area.w, area.h),
                        crop: None,
                    })
                })
        };
        // X11 capture_region accepts logical coordinates, so fractional
        // scaling can otherwise drop a source row. A Wayland stream keeps
        // one portal grant open for the session instead of one per tick.
        #[cfg(target_os = "linux")]
        let scale = monitor.scale_factor()?;
        #[cfg(target_os = "linux")]
        let stream = if super::shortcut::is_wayland() || logical != dimensions || scale != 1. {
            let (recorder, frames) = monitor
                .video_recorder()
                .context("无法启动长截图，请检查共享屏幕权限")?;
            recorder.start().context("未开始共享，请重试")?;
            Some(Stream {
                recorder,
                frames,
                expected: dimensions,
                crop: Some(area),
            })
        } else {
            None
        };
        let origin = (monitor.x()?, monitor.y()?);
        Ok(Self {
            stream,
            #[cfg(target_os = "linux")]
            scale,
            monitor,
            area,
            origin,
        })
    }
    fn next(&mut self) -> Result<Option<RgbaImage>> {
        ensure!(
            self.origin == (self.monitor.x()?, self.monitor.y()?),
            "屏幕位置已变更"
        );
        if let Some(stream) = &self.stream {
            use std::sync::mpsc::TryRecvError;
            let f = match stream.frames.try_recv() {
                Ok(f) => f,
                Err(TryRecvError::Empty) => return Ok(None),
                Err(TryRecvError::Disconnected) => anyhow::bail!("屏幕共享已停止"),
            };
            let pixels = RgbaImage::from_raw(f.width, f.height, f.raw)
                .ok_or_else(|| anyhow::anyhow!("采集帧不完整"))?;
            return stream_pixels(pixels, stream.expected, stream.crop).map(Some);
        }
        let r = self.area;
        Ok(Some(self.monitor.capture_region(r.x, r.y, r.w, r.h)?))
    }
    #[cfg(target_os = "windows")]
    fn advance(&mut self, target: &mut u64, direction: i32) -> bool {
        use windows_sys::Win32::{Foundation::POINT, UI::WindowsAndMessaging::*};
        let r = self.area;
        let x = self.origin.0 + (r.x + r.w / 2) as i32;
        let y = self.origin.1 + (r.y + r.h / 2) as i32;
        if i16::try_from(x).is_err() || i16::try_from(y).is_err() {
            return false;
        }
        // SAFETY: re-resolve the window under the selection for every step.
        // Never post to our own process or to the global input queue.
        unsafe {
            let h = WindowFromPoint(POINT { x, y });
            let mut pid = 0;
            if h.is_null()
                || GetWindowThreadProcessId(h, &mut pid) == 0
                || pid == std::process::id()
            {
                return false;
            }
            let token = ((pid as u64) << 32) | (h as usize as u32 as u64);
            if *target != 0 && token != *target {
                return false;
            }
            *target = token;
            let pos = (((y as u16 as u32) << 16) | x as u16 as u32) as isize;
            PostMessageW(
                h,
                WM_MOUSEWHEEL,
                ((-direction * 120) as u16 as usize) << 16,
                pos,
            ) != 0
        }
    }
    #[cfg(target_os = "linux")]
    fn advance(&mut self, target: &mut u64, direction: i32) -> bool {
        if !super::shortcut::Desktop::current().can_request_scroll() {
            return false;
        }
        let r = self.area;
        super::window::x11_step(
            (self.origin.0 as f32 * self.scale).round() as i32 + (r.x + r.w / 2) as i32,
            (self.origin.1 as f32 * self.scale).round() as i32 + (r.y + r.h / 2) as i32,
            target,
            direction,
        )
        .is_ok()
    }
}

struct Session {
    stitch: ScrollStitcher,
    source: Source,
    sampler: Option<Sampler>,
    example: Option<RgbaImage>,
    offset: i32,
    target: u64,
    auto: i32,
    paused: bool,
    idle: u8,
    last_scroll: Instant,
    hint: String,
}
impl Session {
    fn new(source: Source, first: RgbaImage) -> Result<Self> {
        let area = source.area;
        ensure!(
            area.fits(source.dimensions)
                && first.dimensions() == (area.w, area.h)
                && area.w >= 96
                && area.h >= 128,
            "长截图请至少框选 96 × 128 像素"
        );
        let example = source.practice.then(|| first.clone());
        Ok(Self {
            stitch: ScrollStitcher::new(first),
            source,
            sampler: None,
            example,
            offset: 0,
            target: 0,
            auto: 0,
            paused: false,
            idle: 0,
            last_scroll: Instant::now(),
            hint: if source.practice {
                "按 ↑ ↓ 单步练习或选择自动"
            } else {
                "请在选区内缓慢滚动"
            }
            .into(),
        })
    }
    fn pause(&mut self, msg: &str) {
        self.sampler = None;
        self.auto = 0;
        self.paused = true;
        self.hint = msg.into();
    }
    fn control(&mut self, action: Action) -> Result<bool> {
        #[cfg(target_os = "macos")]
        if self.needs_permission(action, super::can_scroll) {
            super::request_scroll_access();
            return Ok(false);
        }
        match action {
            Action::Pause => self.pause("已暂停 · 回到上次位置后继续"),
            Action::Resume | Action::Auto(_) => {
                self.auto = if let Action::Auto(dir) = action {
                    dir.signum()
                } else {
                    0
                };
                self.paused = false;
                self.idle = 0;
                self.last_scroll = Instant::now();
                self.hint = if self.auto == 0 {
                    "手动滚动 · 保持画面重叠"
                } else {
                    "自动滚动 · 按空格暂停"
                }
                .into();
            }
            Action::Step(delta) if self.source.practice && !self.paused => {
                return self.simulate(delta.signum());
            }
            _ => {}
        }
        Ok(false)
    }
    #[cfg(target_os = "macos")]
    fn needs_permission(&mut self, action: Action, allowed: impl FnOnce() -> bool) -> bool {
        if !self.source.practice && matches!(action, Action::Auto(d) if d != 0) && !allowed() {
            // Stop the stream before System Settings can cover the selection.
            self.pause("请在辅助功能授权后再点自动 · 继续可手动滚动");
            return true;
        }
        false
    }
    // A synthetic document extends the built-in example in both directions.
    // Pixel rows are independent of scroll order, including when reversing.
    fn simulate(&mut self, direction: i32) -> Result<bool> {
        let Some(page) = &self.example else {
            return Ok(false);
        };
        let h = page.height() as i32;
        let bound = h * 3;
        self.offset = (self.offset + direction * (h / 5)).clamp(-bound, bound);
        let frame = RgbaImage::from_fn(page.width(), page.height(), |x, y| {
            let row = y as i32 + self.offset;
            let mut px = *page.get_pixel(x, row.rem_euclid(h) as u32);
            if !(0..h).contains(&row) {
                let n = (row as u32).wrapping_mul(0x9e3779b9) ^ x.wrapping_mul(0x85ebca77);
                px[0] = (px[0] / 2).saturating_add((n >> 25) as u8);
                px[2] = (px[2] / 2).saturating_add((n >> 17) as u8 / 2);
            }
            px
        });
        self.ingest(frame)
    }
    fn ingest(&mut self, frame: RgbaImage) -> Result<bool> {
        let r = self.source.area;
        ensure!(
            frame.dimensions() == (r.w, r.h),
            "画面尺寸已变更，请完成当前长图"
        );
        let previous = self.stitch.output_height();
        self.stitch.push(frame);
        let changed = self.stitch.output_height() != previous;
        if changed {
            self.idle = 0;
            self.hint = match (self.stitch.extending_up(), self.auto != 0) {
                (true, true) => "自动向上拼接",
                (false, true) => "自动向下拼接",
                (true, false) => "已向上扩展",
                (false, false) => "已向下扩展",
            }
            .into();
        }
        if self.stitch.reached_output_limit() {
            self.pause("已达长度上限，请完成长图");
        } else if self.stitch.resynchronizations() > 0 {
            self.auto = 0;
            self.hint = "重叠不足 · 请回滚至上次位置".into();
        }
        Ok(changed)
    }
    fn tick(&mut self, commands: &async_channel::Receiver<Action>) -> Result<bool> {
        let src = self.source;
        if !src.practice && self.sampler.is_none() {
            self.sampler = Some(Sampler::start(src.display, src.area, src.dimensions)?);
        }
        // Starting a native stream can involve a slow permission dialogue.
        // Process a pending pause/cancel before posting any more input.
        if commands.is_closed() || !commands.is_empty() {
            return Ok(false);
        }
        let due = self.auto != 0 && self.last_scroll.elapsed() >= Duration::from_millis(320);
        if due {
            self.last_scroll = Instant::now();
            self.idle += 1;
            if self.idle > 5 {
                self.auto = 0;
                self.hint = "页面未继续扩展 · 已转手动".into();
            } else if src.practice {
                return self.simulate(self.auto);
            } else if !self
                .sampler
                .as_mut()
                .is_some_and(|s| s.advance(&mut self.target, self.auto))
            {
                #[cfg(target_os = "macos")]
                if !super::can_scroll() {
                    self.pause("辅助功能权限已失效 · 继续可手动滚动");
                    return Ok(false);
                }
                self.auto = 0;
                self.hint = "目标窗口不可用 · 请手动滚动".into();
            }
        }
        if let Some(sampler) = self.sampler.as_mut()
            && let Some(frame) = sampler.next()?
        {
            return self.ingest(frame);
        }
        Ok(false)
    }
}
/// The UI never waits for a slow OS capture. A terminal command is always
/// admitted, even when repeated direction keys have filled the queue.
pub struct Controller {
    tx: async_channel::Sender<Action>,
    worker: thread::Thread,
}
impl Controller {
    pub fn try_send(&self, action: Action) -> Result<()> {
        if matches!(action, Action::Cancel | Action::Finish | Action::Pause) {
            self.tx
                .force_send(action)
                .map_err(|_| anyhow::anyhow!("长截图已结束"))?;
        } else {
            self.tx
                .try_send(action)
                .map_err(|_| anyhow::anyhow!("请稍后重试"))?;
        }
        self.worker.unpark();
        Ok(())
    }
}
impl Drop for Controller {
    fn drop(&mut self) {
        self.tx.close();
        self.worker.unpark();
    }
}
pub fn start(
    source: Source,
    first: RgbaImage,
) -> Result<(Controller, async_channel::Receiver<Event>)> {
    let (tx, rx) = async_channel::bounded(8);
    let (send, events) = async_channel::bounded(1);
    let handle = thread::Builder::new()
        .name("etch-scroll".into())
        .spawn(move || {
            if let Err(e) = run(source, first, rx, &send) {
                let _ = send.force_send(Event::Error(e.to_string()));
            }
        })?;
    Ok((
        Controller {
            tx,
            worker: handle.thread().clone(),
        },
        events,
    ))
}
fn run(
    source: Source,
    first: RgbaImage,
    rx: async_channel::Receiver<Action>,
    send: &async_channel::Sender<Event>,
) -> Result<()> {
    let mut s = Session::new(source, first)?;
    let mut previous = String::new();
    let mut dirty = true;
    let mut last = Instant::now() - Duration::from_secs(1);
    loop {
        if send.is_closed() || rx.is_closed() {
            return Ok(());
        }
        let update = dirty && last.elapsed() >= Duration::from_millis(115);
        if !send.is_full() && (update || s.hint != previous) {
            let preview = if update {
                Some(s.stitch.preview(360, 320)?)
            } else {
                None
            };
            if send
                .try_send(Event::Progress {
                    preview,
                    height: s.stitch.output_height(),
                    hint: s.hint.clone(),
                    paused: s.paused,
                })
                .is_ok()
            {
                previous.clone_from(&s.hint);
                if update {
                    dirty = false;
                    last = Instant::now();
                }
            }
        }
        let idle = s.paused || (source.practice && s.auto == 0);
        let wait = if idle && !dirty && s.hint == previous {
            Duration::from_secs(3600)
        } else {
            Duration::from_millis(58)
        };
        let action = rx.try_recv().or_else(|_| {
            // An unpark token also survives the race between try_recv and park.
            thread::park_timeout(wait);
            rx.try_recv()
        });
        let res = match action {
            Ok(Action::Cancel) | Err(async_channel::TryRecvError::Closed) => return Ok(()),
            Ok(Action::Finish) => {
                s.sampler = None;
                let _ = send.force_send(Event::Done(s.stitch.finish()?));
                return Ok(());
            }
            Ok(action) => s.control(action),
            Err(async_channel::TryRecvError::Empty) if !idle => s.tick(&rx),
            _ => continue,
        };
        match res {
            Ok(changed) => dirty |= changed,
            Err(e) => s.pause(&format!("{} · 可重试或完成", e)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::{Rgba, imageops};
    fn fixture() -> (Source, RgbaImage) {
        let source = Source {
            display: 77,
            dimensions: (192, 400),
            area: Region {
                x: 0,
                y: 0,
                w: 192,
                h: 400,
            },
            practice: true,
        };
        let page = RgbaImage::from_fn(192, 1700, |x, y| {
            let n = y.wrapping_mul(0x9e3779b9) ^ x.wrapping_mul(0x85ebca77);
            Rgba([n as u8, (n >> 16) as u8, (n >> 24) as u8, 255])
        });
        (source, page)
    }
    #[test]
    fn recovery_does_not_bridge_a_gap_or_lose_a_reverse_extension() {
        let (source, page) = fixture();
        let frame = |y| imageops::crop_imm(&page, 0, y, 192, 400).to_image();
        let mut s = Session::new(source, frame(300)).unwrap();
        for y in [450, 600, 600, 1100, 1250, 1300] {
            s.ingest(frame(y)).unwrap();
        }
        assert_eq!(s.stitch.output_height(), 700);
        s.pause("模拟断流");
        assert!(s.paused && s.sampler.is_none());
        s.control(Action::Resume).unwrap();
        for y in [600, 450, 300, 150, 0] {
            s.ingest(frame(y)).unwrap();
        }
        assert!(s.ingest(RgbaImage::new(10, 1)).is_err());
        assert!(
            s.stitch.finish().unwrap() == imageops::crop_imm(&page, 0, 0, 192, 1000).to_image()
        );
    }
    #[test]
    #[cfg(target_os = "macos")]
    fn only_explicit_auto_on_a_real_selection_can_prompt() {
        let (source, page) = fixture();
        let mut session =
            Session::new(source, imageops::crop_imm(&page, 0, 0, 192, 400).to_image()).unwrap();
        assert!(!session.needs_permission(Action::Auto(1), || panic!("practice")));
        session.source.practice = false;
        for action in [
            Action::Resume,
            Action::Pause,
            Action::Auto(0),
            Action::Finish,
            Action::Cancel,
        ] {
            assert!(!session.needs_permission(action, || panic!("passive action")));
        }
        session.auto = -1;
        session.target = 88;
        assert!(session.needs_permission(Action::Auto(1), || false));
        assert!(session.paused && session.sampler.is_none() && session.hint.contains("辅助功能"));
        assert!(!session.needs_permission(Action::Auto(-1), || true));
        assert!(session.paused && session.auto == 0);
        session.control(Action::Resume).unwrap();
        assert!(!session.paused && session.auto == 0 && session.target == 88);
        assert_eq!(session.stitch.output_height(), 400);
    }
    #[test]
    fn interrupted_auto_session_cannot_retarget_or_discard_the_last_verified_rows() {
        let (source, page) = fixture();
        let frame = |y| imageops::crop_imm(&page, 0, y, 192, 400).to_image();
        for resume in [false, true] {
            let mut session = Session::new(source, frame(0)).unwrap();
            session.control(Action::Auto(1)).unwrap();
            session.target = 0x1234_5678;
            for y in [100, 200, 300] {
                session.ingest(frame(y)).unwrap();
            }
            session.pause("屏幕录制权限已撤回");
            assert_eq!(session.auto, 0);
            assert!(session.paused && session.sampler.is_none());
            if resume {
                session.control(Action::Resume).unwrap();
                assert_eq!(session.auto, 0);
                assert_eq!(session.target, 0x1234_5678);
                for y in [300, 400, 500] {
                    session.ingest(frame(y)).unwrap();
                }
            }
            let end = if resume { 900 } else { 700 };
            assert!(
                session.stitch.finish().unwrap()
                    == imageops::crop_imm(&page, 0, 0, 192, end).to_image()
            );
        }
    }
    #[test]
    fn fractional_desktop_stream_preserves_odd_source_edges_and_rejects_resize() {
        let r = Region {
            x: 11,
            y: 77,
            w: 311,
            h: 345,
        };
        let pixels = RgbaImage::from_fn(640, 480, |x, y| Rgba([x as u8, y as u8, 0, 255]));
        let expected = imageops::crop_imm(&pixels, r.x, r.y, r.w, r.h).to_image();
        assert!(stream_pixels(pixels, (640, 480), Some(r)).unwrap() == expected);
        assert!(stream_pixels(expected, (r.h, r.w), None).is_err());
        assert!(stream_pixels(RgbaImage::new(480, 640), (640, 480), Some(r)).is_err());
    }
    #[test]
    fn priority_actions_survive_a_full_direction_queue() {
        let (tx, rx) = async_channel::bounded(8);
        let ctl = Controller {
            tx,
            worker: thread::current(),
        };
        for _ in 0..8 {
            ctl.try_send(Action::Step(1)).unwrap();
        }
        assert!(ctl.try_send(Action::Step(1)).is_err());
        ctl.try_send(Action::Pause).unwrap();
        ctl.try_send(Action::Finish).unwrap();
        let events: Vec<_> = std::iter::from_fn(|| rx.try_recv().ok()).collect();
        assert_eq!(&events[6..], &[Action::Pause, Action::Finish]);
    }
    #[test]
    fn dropping_a_paused_session_releases_the_worker() {
        let (source, page) = fixture();
        let (tx, rx) = start(source, imageops::crop_imm(&page, 0, 0, 192, 400).to_image()).unwrap();
        tx.try_send(Action::Pause).unwrap();
        while let Ok(Event::Progress { paused: false, .. }) = rx.recv_blocking() {}
        drop(tx);
        assert!(rx.recv_blocking().is_err());
    }
    #[test]
    fn bounded_worker_finishes_while_previews_are_not_consumed() {
        let (source, page) = fixture();
        let (tx, rx) = start(source, imageops::crop_imm(&page, 0, 0, 192, 400).to_image()).unwrap();
        for action in [
            Action::Step(1),
            Action::Step(1),
            Action::Pause,
            Action::Step(1),
            Action::Resume,
            Action::Finish,
        ] {
            tx.try_send(action).unwrap();
        }
        let mut height = 0;
        while let Ok(event) = rx.recv_blocking() {
            if let Event::Done(image) = event {
                height = image.height();
            }
        }
        assert_eq!(height, 560);
        assert!(tx.try_send(Action::Resume).is_err());
    }
}
