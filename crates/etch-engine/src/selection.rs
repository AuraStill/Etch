//! Integer source pixels, independent of desktop origin or OS display scaling.
use super::{Point, Region};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SelectionAction {
    Draw,
    Move,
    Horizontal,
    Vertical,
    NorthWestSouthEast,
    NorthEastSouthWest,
}

#[derive(Clone, Copy, Debug)]
enum Gesture {
    Draw,
    Move(Region),
    Resize {
        fixed: Point,
        original: Region,
        horizontal: bool,
        vertical: bool,
    },
}

#[derive(Clone, Copy, Debug)]
pub struct SelectionDrag {
    anchor: Point,
    gesture: Gesture,
}

impl SelectionDrag {
    pub fn start(anchor: Point, existing: Option<Region>, radius: f32) -> Self {
        let gesture = existing.map_or(Gesture::Draw, |r| {
            let (x, y) = (r.x as f32, r.y as f32);
            let (end_x, end_y) = (x + r.w as f32, y + r.h as f32);
            if anchor.x < x - radius
                || anchor.x > end_x + radius
                || anchor.y < y - radius
                || anchor.y > end_y + radius
            {
                return Gesture::Draw;
            }
            let edge = |v: f32, low: f32, high: f32| {
                let distance = (v - low).abs().min((v - high).abs());
                if distance <= radius.min(((high - low) * 0.3).max(1.)) {
                    Some(if v < (low + high) * 0.5 { high } else { low })
                } else {
                    None
                }
            };
            let a = edge(anchor.x, x, end_x);
            let b = edge(anchor.y, y, end_y);
            if a.is_none() && b.is_none() {
                return if anchor.x >= x && anchor.x <= end_x && anchor.y >= y && anchor.y <= end_y {
                    Gesture::Move(r)
                } else {
                    Gesture::Draw
                };
            }
            Gesture::Resize {
                fixed: Point {
                    x: a.unwrap_or(x),
                    y: b.unwrap_or(y),
                },
                original: r,
                horizontal: a.is_some(),
                vertical: b.is_some(),
            }
        });
        Self { anchor, gesture }
    }

    /// Cursor feedback and actual dragging share the same hit test.
    pub fn action(self) -> SelectionAction {
        use SelectionAction::*;
        match self.gesture {
            Gesture::Draw => Draw,
            Gesture::Move(_) => Move,
            Gesture::Resize {
                vertical: false, ..
            } => Horizontal,
            Gesture::Resize {
                horizontal: false, ..
            } => Vertical,
            Gesture::Resize {
                fixed, original, ..
            } => {
                if (fixed.x == original.x as f32) == (fixed.y == original.y as f32) {
                    NorthWestSouthEast
                } else {
                    NorthEastSouthWest
                }
            }
        }
    }

    pub fn project(self, target: Point, size: (u32, u32)) -> Option<Region> {
        if !target.is_finite() || !self.anchor.is_finite() {
            return None;
        }
        let (w, h) = size;
        let clamp = |p: Point| Point {
            x: p.x.clamp(0., w as f32),
            y: p.y.clamp(0., h as f32),
        };
        let dx = (target.x - self.anchor.x).round() as i32;
        let dy = (target.y - self.anchor.y).round() as i32;
        let result = match self.gesture {
            Gesture::Draw => Region::between(clamp(self.anchor), clamp(target)),
            Gesture::Move(r) => Some(r.translated(dx, dy, size)),
            Gesture::Resize {
                fixed,
                original: r,
                horizontal,
                vertical,
            } => {
                let x = if horizontal {
                    (2. * r.x as f32 + r.w as f32 - fixed.x) + dx as f32
                } else {
                    r.x as f32 + r.w as f32
                };
                let y = if vertical {
                    (2. * r.y as f32 + r.h as f32 - fixed.y) + dy as f32
                } else {
                    r.y as f32 + r.h as f32
                };
                Region::between(fixed, clamp(Point { x, y }))
            }
        };
        result.filter(|r| r.fits(size))
    }
}

impl Region {
    pub fn offset_inside(self, dx: i32, dy: i32, clip: Region) -> (i32, i32) {
        let axis = |p: u32, w: u32, lo: u32, len: u32, d: i32| {
            // A tighter crop may already cut a stroke. Do not jump on first drag.
            let from = p as i32;
            let min = (lo as i32 - from).min(0);
            let max = ((lo + len) as i32 - from - w as i32).max(0);
            d.clamp(min, max)
        };
        (
            axis(self.x, self.w, clip.x, clip.w, dx),
            axis(self.y, self.h, clip.y, clip.h, dy),
        )
    }
    pub fn translated(self, dx: i32, dy: i32, (w, h): (u32, u32)) -> Self {
        Self {
            x: self
                .x
                .saturating_add_signed(dx)
                .min(w.saturating_sub(self.w)),
            y: self
                .y
                .saturating_add_signed(dy)
                .min(h.saturating_sub(self.h)),
            ..self
        }
    }

    pub fn handles(self) -> [Point; 8] {
        let (x, y) = (self.x as f32, self.y as f32);
        let (w, h) = (self.w as f32, self.h as f32);
        [
            (0., 0.),
            (0.5, 0.),
            (1., 0.),
            (1., 0.5),
            (1., 1.),
            (0.5, 1.),
            (0., 1.),
            (0., 0.5),
        ]
        .map(|(u, v)| Point {
            x: x + w * u,
            y: y + h * v,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const R: Region = Region {
        x: 30,
        y: 50,
        w: 150,
        h: 80,
    };
    #[test]
    fn eight_handles_move_only_the_correct_edges_at_mixed_dpi() {
        for scale in [1., 1.25, 1.5, 2., 3.] {
            for (i, p) in R.handles().into_iter().enumerate() {
                let start = Point {
                    x: p.x + 0.4,
                    y: p.y + 0.4,
                };
                let drag = SelectionDrag::start(start, Some(R), 6. * scale);
                use SelectionAction::*;
                assert_eq!(
                    drag.action(),
                    [
                        NorthWestSouthEast,
                        Vertical,
                        NorthEastSouthWest,
                        Horizontal,
                        NorthWestSouthEast,
                        Vertical,
                        NorthEastSouthWest,
                        Horizontal
                    ][i]
                );
                assert_eq!(drag.project(start, (200, 200)), Some(R));
                let target = Point {
                    x: start.x + 8.,
                    y: start.y + 5.,
                };
                let r = drag.project(target, (200, 200)).unwrap();
                assert_eq!(r.x, if matches!(i, 0 | 6 | 7) { 38 } else { 30 });
                assert_eq!(r.y, if i <= 2 { 55 } else { 50 });
                assert_eq!(r.x + r.w, if (2..=4).contains(&i) { 188 } else { 180 });
                assert_eq!(r.y + r.h, if (4..=6).contains(&i) { 135 } else { 130 });
            }
        }
    }
    #[test]
    fn reverse_draw_move_nudge_and_crossing_edges_stay_in_bounds() {
        let size = (200, 200);
        let drag = SelectionDrag::start(Point { x: 180., y: 130. }, None, 5.);
        assert_eq!(drag.project(Point { x: 30., y: 50. }, size), Some(R));
        let drag = SelectionDrag::start(Point { x: 80., y: 90. }, Some(R), 6.);
        assert_eq!(
            drag.project(Point { x: -900., y: 600. }, size),
            Some(Region { x: 0, y: 120, ..R })
        );
        assert_eq!(
            R.translated(i32::MAX, i32::MIN, size),
            Region { x: 50, y: 0, ..R }
        );
        let edge = SelectionDrag::start(R.handles()[3], Some(R), 8.);
        assert_eq!(
            edge.project(Point { x: -4., y: 44. }, size),
            Some(Region { x: 0, w: 30, ..R })
        );
        assert_eq!(drag.project(Point { x: f32::NAN, y: 0. }, size), None);
    }
}
