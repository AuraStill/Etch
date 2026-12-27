use super::Point;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Region {
    pub x: u32,
    pub y: u32,
    pub w: u32,
    pub h: u32,
}

impl Region {
    pub fn intersects(self, other: Self) -> bool {
        self.x < other.x.saturating_add(other.w)
            && other.x < self.x.saturating_add(self.w)
            && self.y < other.y.saturating_add(other.h)
            && other.y < self.y.saturating_add(self.h)
    }

    pub fn fits(self, (w, h): (u32, u32)) -> bool {
        self.w > 0
            && self.h > 0
            && self.x.checked_add(self.w).is_some_and(|x| x <= w)
            && self.y.checked_add(self.h).is_some_and(|y| y <= h)
    }

    pub fn between(a: Point, b: Point) -> Option<Self> {
        if !a.is_finite() || !b.is_finite() || (a.x - b.x).abs() < 0.5 || (a.y - b.y).abs() < 0.5 {
            return None;
        }
        let x = a.x.min(b.x).floor() as u32;
        let y = a.y.min(b.y).floor() as u32;
        Some(Self {
            x,
            y,
            w: a.x.max(b.x).ceil() as u32 - x,
            h: a.y.max(b.y).ceil() as u32 - y,
        })
    }
}

#[derive(Debug, Clone, Copy, Hash, PartialEq, Eq)]
pub struct Tile {
    pub area: Region,
    pub sample: u32,
}

#[derive(Clone, Copy, Debug)]
pub struct Viewport {
    image: (u32, u32),
    size: (f32, f32),
    offset: Point,
    scale: f32,
    fitted: bool,
}

impl Viewport {
    pub fn new(image: (u32, u32), size: (f32, f32)) -> Self {
        let mut view = Self {
            image,
            size,
            offset: Point::default(),
            scale: 1.,
            fitted: true,
        };
        view.fit();
        view
    }
    pub fn scale(self) -> f32 {
        self.scale
    }
    pub fn center(self) -> Point {
        Point {
            x: self.size.0 / 2.,
            y: self.size.1 / 2.,
        }
    }
    fn minimum(self) -> f32 {
        (self.size.0.max(1.) / self.image.0 as f32)
            .min(self.size.1.max(1.) / self.image.1 as f32)
            .min(1.)
    }
    pub fn resize(&mut self, size: (f32, f32)) {
        if self.size == size {
            return;
        }
        let old = self.center();
        self.size = size;
        if self.fitted {
            self.fit();
        } else {
            let new = self.center();
            self.pan(new.x - old.x, new.y - old.y);
        }
    }
    pub fn fit(&mut self) {
        self.scale = self.minimum();
        self.fitted = true;
        self.pan(0., 0.);
    }
    pub fn pan(&mut self, dx: f32, dy: f32) {
        let constrain = |offset: f32, free: f32| {
            if free >= 0. {
                free / 2.
            } else {
                offset.clamp(free, 0.)
            }
        };
        self.offset.x = constrain(
            self.offset.x + dx,
            self.size.0 - self.image.0 as f32 * self.scale,
        );
        self.offset.y = constrain(
            self.offset.y + dy,
            self.size.1 - self.image.1 as f32 * self.scale,
        );
    }
    pub fn zoom(&mut self, anchor: Point, factor: f32) {
        if !factor.is_finite() || factor <= 0. {
            return;
        }
        let p = self.unproject(anchor);
        self.scale = (self.scale * factor).clamp(self.minimum(), 32.);
        self.fitted = self.scale == self.minimum();
        let q = self.project(p);
        self.pan(anchor.x - q.x, anchor.y - q.y);
    }
    pub fn project(self, p: Point) -> Point {
        Point {
            x: p.x * self.scale + self.offset.x,
            y: p.y * self.scale + self.offset.y,
        }
    }
    pub fn unproject(self, p: Point) -> Point {
        Point {
            x: ((p.x - self.offset.x) / self.scale).clamp(0., self.image.0 as f32),
            y: ((p.y - self.offset.y) / self.scale).clamp(0., self.image.1 as f32),
        }
    }

    /// Each tile yields at most 512² RGBA texels. Raster scratch stays below 2048².
    pub fn tiles(self, dpi: f32) -> Vec<Tile> {
        let sample = if self.scale * dpi <= 0.25 {
            4
        } else if self.scale * dpi <= 0.5 {
            2
        } else {
            1
        };
        let side = 512 * sample;
        let start = self.unproject(Point::default());
        let end = self.unproject(Point {
            x: self.size.0,
            y: self.size.1,
        });
        let mut tiles = Vec::new();
        for row in (start.y as u32 / side)..(end.y.ceil() as u32).div_ceil(side) {
            let y = row * side;
            for col in (start.x as u32 / side)..(end.x.ceil() as u32).div_ceil(side) {
                let x = col * side;
                tiles.push(Tile {
                    area: Region {
                        x,
                        y,
                        w: side.min(self.image.0 - x),
                        h: side.min(self.image.1 - y),
                    },
                    sample,
                });
            }
        }
        tiles
    }
}
