//! On-demand, cancellable local OCR. Pixels and recognition results travel
//! through anonymous pipes, never via an image path or shell interpreter.
use anyhow::{Context, Result, ensure};
use etch_engine::{Point, Region};
use image::RgbaImage;
use std::{
    io::{Read, Write},
    process::{Command, Stdio},
    sync::atomic::{AtomicBool, Ordering},
    thread,
    time::{Duration, Instant},
};
use unicode_segmentation::UnicodeSegmentation;

#[derive(serde::Deserialize, Debug)]
struct Line {
    text: String,
    bounds: [[f32; 2]; 2],
    #[serde(default)]
    stops: Vec<f32>,
}
pub struct Layout {
    lines: Vec<Line>,
    // Reading order can cross columns. Index geometry independently.
    by_top: Vec<usize>,
    max_bottom: Vec<f32>,
    start: (usize, usize),
    end: (usize, usize),
    pub dragging: bool,
}
impl Layout {
    fn from_lines(mut lines: Vec<Line>, area: Region) -> Result<Self> {
        lines.retain(|l| {
            let [[x, y], [w, h]] = l.bounds;
            !l.text.trim().is_empty()
                && w > 0.
                && h > 0.
                && x >= 0.
                && y >= 0.
                && x + w <= area.w as f32 + 1.
                && y + h <= area.h as f32 + 1.
        });
        ensure!(!lines.is_empty(), "未找到文字，请扩大选区或检查语言包");
        ensure!(lines.len() <= 32768, "文字过多，请缩小选区");
        for l in &mut lines {
            let n = l.text.graphemes(true).count();
            let [[x, _], [w, _]] = l.bounds;
            if l.stops.len() != n + 1
                || l.stops.windows(2).any(|p| p[1] <= p[0])
                || l.stops[0] < x - 1.
                || l.stops[n] > x + w + 1.
            {
                l.stops = (0..=n).map(|i| x + w * i as f32 / n as f32).collect();
            }
            for s in &mut l.stops {
                *s += area.x as f32;
            }
            l.bounds[0][0] += area.x as f32;
            l.bounds[0][1] += area.y as f32;
        }
        let mut by_top: Vec<_> = (0..lines.len()).collect();
        by_top.sort_unstable_by(|&a, &b| lines[a].bounds[0][1].total_cmp(&lines[b].bounds[0][1]));
        let mut bottom = 0_f32;
        let max_bottom = by_top
            .iter()
            .map(|&i| {
                let [[_, y], [_, h]] = lines[i].bounds;
                bottom = bottom.max(y + h);
                bottom
            })
            .collect();
        let mut layout = Self {
            lines,
            by_top,
            max_bottom,
            start: (0, 0),
            end: (0, 0),
            dragging: false,
        };
        layout.all();
        Ok(layout)
    }
    pub fn all(&mut self) {
        self.start = (0, 0);
        let i = self.lines.len() - 1;
        self.end = (i, self.lines[i].stops.len() - 1);
        self.dragging = false;
    }
    pub fn step(&mut self, forward: bool) {
        let n = self.lines.len();
        let i = if forward {
            (self.end.0 + 1) % n
        } else {
            (self.start.0 + n - 1) % n
        };
        self.line(i);
    }
    fn line(&mut self, i: usize) {
        self.start = (i, 0);
        self.end = (i, self.lines[i].stops.len() - 1);
        self.dragging = false;
    }
    fn band(&self, top: f32, bottom: f32) -> &[usize] {
        let a = self.max_bottom.partition_point(|&y| y < top);
        let b = self
            .by_top
            .partition_point(|&i| self.lines[i].bounds[0][1] <= bottom);
        &self.by_top[a..b]
    }
    fn nearest(&self, p: Point) -> usize {
        let distance = |i: usize| {
            let [[x, y], [w, h]] = self.lines[i].bounds;
            let dx = p.x - p.x.clamp(x, x + w);
            let dy = p.y - p.y.clamp(y, y + h);
            dx * dx + dy * dy
        };
        // A nearby line gives an upper bound. A line outside that vertical
        // radius cannot be closer, even if it is in a different column.
        let pivot = self
            .by_top
            .partition_point(|&i| self.lines[i].bounds[0][1] <= p.y);
        let first = self.by_top[pivot.saturating_sub(1)];
        let r = distance(first).sqrt() + 1.;
        self.band(p.y - r, p.y + r)
            .iter()
            .copied()
            .min_by(|&a, &b| distance(a).total_cmp(&distance(b)).then(a.cmp(&b)))
            .unwrap_or(first)
    }
    pub fn pointer(&mut self, p: Point, clicks: usize) {
        if clicks == 0 && !self.dragging {
            return;
        }
        let i = self.nearest(p);
        let l = &self.lines[i];
        let k = l.stops.partition_point(|x| *x < p.x).min(l.stops.len() - 1);
        let k = if k > 0 && p.x < (l.stops[k] + l.stops[k - 1]) / 2. {
            k - 1
        } else {
            k
        };
        if clicks >= 3 {
            self.line(i);
            return;
        }
        if clicks == 2 {
            let mut a = 0;
            for part in l.text.split_word_bounds() {
                let b = a + part.graphemes(true).count();
                if p.x <= l.stops[b] && !part.trim().is_empty() {
                    self.start = (i, a);
                    self.end = (i, b);
                    self.dragging = false;
                    return;
                }
                a = b;
            }
            self.line(i);
            return;
        }
        if clicks == 1 {
            self.start = (i, k);
            self.dragging = true;
        }
        self.end = (i, k);
    }
    pub fn release(&mut self) {
        if self.dragging && self.start == self.end {
            self.line(self.start.0);
        }
        self.dragging = false;
    }
    fn range(&self, i: usize) -> Option<(&Line, usize, usize)> {
        let (a, b) = (self.start.min(self.end), self.start.max(self.end));
        if !(a.0..=b.0).contains(&i) {
            return None;
        }
        let l = &self.lines[i];
        let start = if i == a.0 { a.1 } else { 0 };
        let end = if i == b.0 { b.1 } else { l.stops.len() - 1 };
        (start < end).then_some((l, start, end))
    }
    pub fn boxes(&self, top: f32, bottom: f32) -> impl Iterator<Item = Region> + '_ {
        self.band(top, bottom)
            .iter()
            .filter_map(|&i| self.range(i))
            .filter(move |(l, _, _)| l.bounds[0][1] + l.bounds[1][1] >= top)
            .map(|(l, a, b)| Region {
                x: l.stops[a] as u32,
                y: l.bounds[0][1] as u32,
                w: (l.stops[b] - l.stops[a]).ceil() as u32,
                h: l.bounds[1][1].ceil() as u32,
            })
    }
    pub fn selected(&self) -> String {
        let mut text = String::new();
        for (l, a, b) in (self.start.0.min(self.end.0)..=self.start.0.max(self.end.0))
            .filter_map(|i| self.range(i))
        {
            if !text.is_empty() {
                text.push('\n');
            }
            text.extend(l.text.graphemes(true).skip(a).take(b - a));
        }
        text
    }
}
#[cfg(any(not(target_os = "macos"), test))]
fn tsv(data: &[u8]) -> Result<Vec<Line>> {
    let mut lines: Vec<Line> = Vec::new();
    let mut last = String::new();
    for row in std::str::from_utf8(data)?.lines() {
        let cols: Vec<_> = row.splitn(12, '\t').collect();
        if cols.len() != 12 || cols[0] != "5" || cols[11].trim().is_empty() {
            continue;
        }
        let key = cols[1..5].join(":");
        let (x, y, w, h) = (
            cols[6].parse::<u32>()? as f32,
            cols[7].parse::<u32>()? as f32,
            cols[8].parse::<u32>()? as f32,
            cols[9].parse::<u32>()? as f32,
        );
        if key == last
            && let Some(line) = lines.last_mut()
        {
            let [[lx, ly], [lw, lh]] = line.bounds;
            let left = x.min(lx);
            let top = y.min(ly);
            line.bounds = [
                [left, top],
                [(x + w).max(lx + lw) - left, (y + h).max(ly + lh) - top],
            ];
            if line.text.ends_with(|c: char| c.is_ascii_alphanumeric()) {
                line.text.push(' ');
            }
            line.text.push_str(cols[11]);
        } else {
            lines.push(Line {
                text: cols[11].into(),
                bounds: [[x, y], [w, h]],
                stops: vec![],
            });
        }
        last = key;
    }
    Ok(lines)
}

pub fn recognize(pixels: &RgbaImage, area: Region, cancel: &AtomicBool) -> Result<Layout> {
    ensure!(!cancel.load(Ordering::Acquire), "识别已取消");
    ensure!(pixels.dimensions() == (area.w, area.h), "识别范围已变更");
    // Comparing adjacent RGBA pixels short-circuits at the first difference.
    // A fully redacted image needs neither a child process nor a language model.
    let raw = pixels.as_raw();
    ensure!(
        raw.len() > 4 && raw[4..] != raw[..raw.len() - 4],
        "未识别到文字，请重新框选"
    );
    with_recovery(
        cancel,
        Instant::now() + Duration::from_secs(90),
        |deadline| run_once(pixels, area, cancel, deadline),
    )
}

// This marker is reserved for an interrupted helper, never for a permanent
// configuration error, cancellation, invalid input, or a legitimate empty page.
#[derive(Debug)]
struct Interrupted;
impl std::fmt::Display for Interrupted {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("识别服务中断，请重试或缩小选区")
    }
}
impl std::error::Error for Interrupted {}

fn with_recovery<T>(
    cancel: &AtomicBool,
    deadline: Instant,
    mut run: impl FnMut(Instant) -> Result<T>,
) -> Result<T> {
    for attempt in 0..=1 {
        ensure!(!cancel.load(Ordering::Acquire), "识别已取消");
        ensure!(Instant::now() < deadline, "识别超时，请缩小选区");
        match run(deadline) {
            Err(e) if attempt == 0 && e.is::<Interrupted>() => continue,
            result => return result,
        }
    }
    unreachable!()
}

// Only the helper knows which tile failed. It already made the one allowed
// fallback attempt. Never rescan a whole document on a terminal exit code.
#[cfg(any(target_os = "macos", test))]
fn check_vision_status(code: Option<i32>) -> Result<()> {
    match code {
        Some(0) => Ok(()),
        Some(4) => anyhow::bail!("未识别到文字，请重新框选"),
        Some(5) => anyhow::bail!("本机识别暂时不可用，请重试或缩小选区"),
        Some(7) => anyhow::bail!("系统文字识别服务未返回结果，请稍后重试或检查运行环境"),
        Some(2 | 3) => anyhow::bail!("识别图像无效，请重新框选"),
        _ => anyhow::bail!("系统文字识别失败，请重试或检查系统组件"),
    }
}

fn run_once(
    pixels: &RgbaImage,
    area: Region,
    cancel: &AtomicBool,
    deadline: Instant,
) -> Result<Layout> {
    #[cfg(target_os = "macos")]
    let mut cmd = {
        let exe = std::env::current_exe()?;
        let mut dir = exe.parent().context("无法定位文字识别组件")?;
        if dir.ends_with("out")
            && let Some(build) = dir.ancestors().find(|p| p.ends_with("build"))
        {
            dir = build.parent().context("无法定位构建目录")?;
        }
        if matches!(
            dir.file_name().and_then(|s| s.to_str()),
            Some("deps" | "examples")
        ) {
            dir = dir.parent().context("未找到辅助程序")?;
        }
        let mut cmd = Command::new(dir.join("EtchOCRHelper"));
        cmd.env("ETCH_OCR_LAYOUT", "1")
            .args([area.w.to_string(), area.h.to_string()]);
        cmd
    };
    #[cfg(not(target_os = "macos"))]
    let mut cmd = {
        let mut cmd = Command::new("tesseract");
        cmd.args(["stdin", "stdout", "-l", "chi_sim+chi_tra+eng", "tsv"]);
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(0x08000000);
        }
        cmd
    };
    let mut child = cmd
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .context(if cfg!(target_os = "macos") {
            "未找到 EtchOCRHelper，请重新构建应用"
        } else {
            "请安装本地 Tesseract 及中英语言包并加入 PATH"
        })?;
    let mut stdin = child.stdin.take().context("无法连接识别组件")?;
    let stdout = child.stdout.take().context("无法读取识别结果")?;
    let bytes = thread::scope(|scope| -> Result<Vec<u8>> {
        let writer = scope.spawn(move || -> Result<()> {
            #[cfg(target_os = "macos")]
            stdin.write_all(pixels.as_raw())?;
            #[cfg(not(target_os = "macos"))]
            {
                super::write_png(pixels, &mut stdin)?;
                stdin.flush()?;
            }
            Ok(())
        });
        let reader = scope.spawn(move || {
            let mut data = Vec::new();
            stdout
                .take(8 * 1024 * 1024 + 1)
                .read_to_end(&mut data)
                .map(|_| data)
        });
        let status = loop {
            if cancel.load(Ordering::Acquire) || Instant::now() >= deadline {
                let _ = child.kill();
                let _ = child.wait();
                anyhow::bail!("识别已取消或超时，请缩小选区");
            }
            match child.try_wait() {
                Ok(Some(status)) => break status,
                Ok(None) => thread::sleep(Duration::from_millis(16)),
                Err(err) => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(err).context("无法获取识别进度");
                }
            }
        };
        let written = writer.join().map_err(|_| anyhow::anyhow!("识别输入失败"))?;
        let data = reader
            .join()
            .map_err(|_| anyhow::anyhow!("识别输出失败"))??;
        ensure!(data.len() <= 8 * 1024 * 1024, "识别结果过长，请缩小选区");
        if status.code().is_none()
            || (status.success() && data.is_empty() && cfg!(target_os = "macos"))
        {
            return Err(Interrupted.into());
        }
        #[cfg(target_os = "macos")]
        check_vision_status(status.code())?;
        #[cfg(not(target_os = "macos"))]
        ensure!(
            status.success(),
            "离线识别失败，请检查系统文字识别组件或语言包"
        );
        written.context("无法传入识别图像")?;
        Ok(data)
    })?;
    #[cfg(target_os = "macos")]
    let lines = serde_json::from_slice(&bytes).map_err(|_| Interrupted)?;
    #[cfg(not(target_os = "macos"))]
    let lines = tsv(&bytes)?;
    Layout::from_lines(lines, area)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn vision_status_distinguishes_unavailable_service_from_empty_text() {
        for (code, message) in [
            (2, "图像"),
            (3, "图像"),
            (4, "未识别到文字"),
            (5, "暂时不可用"),
            (6, "系统组件"),
            (7, "系统文字识别服务"),
        ] {
            let failure = check_vision_status(Some(code)).unwrap_err();
            assert!(failure.to_string().contains(message));
            assert!(!failure.is::<Interrupted>());
        }
        check_vision_status(Some(0)).unwrap();
    }

    #[test]
    fn recovery_is_bounded_and_cancel_beats_retry() {
        let cancel = AtomicBool::new(false);
        let deadline = Instant::now() + Duration::from_secs(1);
        let mut calls = 0;
        let recovered = with_recovery(&cancel, deadline, |d| {
            calls += 1;
            assert_eq!(d, deadline);
            if calls == 1 {
                Err(Interrupted.into())
            } else {
                Ok(123)
            }
        });
        assert_eq!(recovered.unwrap(), 123);
        assert_eq!(calls, 2);
        let mut calls = 0;
        assert!(
            with_recovery::<()>(&cancel, deadline, |_| {
                calls += 1;
                Err(Interrupted.into())
            })
            .is_err()
        );
        assert_eq!(calls, 2);
        assert!(
            with_recovery::<()>(&cancel, deadline, |_| {
                calls += 1;
                anyhow::bail!("permanent")
            })
            .is_err()
        );
        assert_eq!(calls, 3);
        assert!(with_recovery::<()>(&cancel, Instant::now(), |_| panic!("expired")).is_err());
        assert!(
            with_recovery::<()>(&cancel, deadline, |_| {
                calls += 1;
                cancel.store(true, Ordering::Release);
                Err(Interrupted.into())
            })
            .is_err()
        );
        assert_eq!(calls, 4);
    }

    #[test]
    fn spatial_index_matches_exhaustive_hit_testing_on_overlapping_columns() {
        let area = Region {
            x: 30,
            y: 15,
            w: 1400,
            h: 12000,
        };
        let lines = (0..1000)
            .map(|i| Line {
                text: format!("line {i}"),
                bounds: [
                    [((i * 257) % 1100) as f32, ((i * 997) % 11800) as f32],
                    [225., (12 + i % 170) as f32],
                ],
                stops: vec![],
            })
            .collect();
        let layout = Layout::from_lines(lines, area).unwrap();
        for y in (0..12100).step_by(47) {
            let p = Point {
                x: ((y * 121) % 1400) as f32,
                y: y as f32,
            };
            let exhaustive = layout
                .lines
                .iter()
                .enumerate()
                .min_by_key(|(_, l)| {
                    let [[x, y], [w, h]] = l.bounds;
                    ((p.x - p.x.clamp(x, x + w)).powi(2) + (p.y - p.y.clamp(y, y + h)).powi(2))
                        as u64
                })
                .unwrap()
                .0;
            assert_eq!(layout.nearest(p), exhaustive);
            let expected = layout
                .lines
                .iter()
                .filter(|l| l.bounds[0][1] <= p.y + 80. && l.bounds[0][1] + l.bounds[1][1] >= p.y)
                .count();
            assert_eq!(layout.boxes(p.y, p.y + 80.).count(), expected);
        }
    }
    #[test]
    fn fully_masked_frame_returns_without_launching_a_helper() {
        let image = RgbaImage::from_pixel(100, 120, image::Rgba([175, 80, 27, 255]));
        let region = Region {
            x: 32,
            y: 7,
            w: 100,
            h: 120,
        };
        let err = recognize(&image, region, &AtomicBool::new(false))
            .err()
            .unwrap();
        assert_eq!(err.to_string(), "未识别到文字，请重新框选");
    }
    #[test]
    fn linux_and_windows_tsv_and_vision_support_reverse_selection() {
        let area = Region {
            x: 7,
            y: 20,
            w: 250,
            h: 120,
        };
        let data =
            b"5\t1\t2\t1\t1\t1\t0\t0\t30\t20\t98\tOne\n5\t1\t2\t1\t1\t2\t44\t0\t25\t20\t80\tTwo";
        let mut layout = Layout::from_lines(tsv(data).unwrap(), area).unwrap();
        assert_eq!(layout.selected(), "One Two");
        layout.pointer(Point { x: 8., y: 23. }, 2);
        assert_eq!(layout.selected(), "One");
        let json = r#"[{"text":"中🦀文","bounds":[[5,1],[42,12]],"stops":[5,17,35,47]}]"#;
        let mut layout = Layout::from_lines(serde_json::from_str(json).unwrap(), area).unwrap();
        layout.pointer(Point { x: 54., y: 23. }, 1);
        layout.pointer(Point { x: 24., y: 23. }, 0);
        assert_eq!(layout.selected(), "🦀文");
        assert_eq!(layout.boxes(0., 100.).next().unwrap().x, 24);
        assert!(recognize(&RgbaImage::new(250, 120), area, &AtomicBool::new(true)).is_err());
    }
    #[cfg(target_os = "macos")]
    #[test]
    #[ignore = "requires Apple Vision and a GUI session, synthetic input only"]
    fn vision_synthetic() {
        use etch_engine::{Color, Editor, LabelSpec, Tool};
        let mut ed = Editor::new(RgbaImage::from_pixel(980, 225, image::Rgba([255; 4]))).unwrap();
        let area = ed.scene().full();
        ed.set_label(
            None,
            LabelSpec {
                anchor: Point { x: 50., y: 50. },
                tool: Tool::Text,
                size: 64,
                text: "Etch Desktop 2026".into(),
                tip: None,
                color: Color {
                    r: 0,
                    g: 0,
                    b: 0,
                    a: 255,
                },
            },
            area,
        )
        .unwrap();
        let image = ed.scene().recognition_input(area).unwrap();
        let text = recognize(&image, area, &AtomicBool::new(false))
            .unwrap()
            .selected();
        assert!(text.contains("2026"));
    }
}
