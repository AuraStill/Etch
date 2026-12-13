//! Signed vertical registration. Pixel coordinates must stay integral: even
//! small subpixel warps blur text. See docs/SCROLL-STITCHING.md.
use image::RgbaImage;
use std::collections::HashMap;

#[derive(Default)]
struct Votes {
    count: usize,
    first: usize,
    last: usize,
}

impl Votes {
    fn add(&mut self, y: usize) {
        if self.count == 0 {
            self.first = y;
        }
        self.first = self.first.min(y);
        self.last = self.last.max(y);
        self.count += 1;
    }

    fn distributed(&self, overlap: usize) -> bool {
        self.count >= 6 && self.last - self.first >= overlap / 4
    }
}

/// Match only descriptors that are unique on BOTH sides. A fixed toolbar
/// contributes to the stationary peak, never to the competing motion peaks.
fn consensus(old: &[u64], new: &[u64]) -> Option<i32> {
    let mut pairs = HashMap::<u64, (Option<usize>, Option<usize>)>::with_capacity(old.len());
    for (y, &key) in old.iter().enumerate() {
        pairs
            .entry(key)
            .and_modify(|p| p.0 = None)
            .or_insert((Some(y), None));
    }
    for (y, key) in new.iter().enumerate() {
        if let Some((previous, current)) = pairs.get_mut(key) {
            if current.replace(y).is_some() {
                *previous = None;
            }
        }
    }
    let mut peaks = HashMap::<i32, Votes>::new();
    let mut moving = 0;
    for (previous, current) in pairs.into_values() {
        let (Some(old_y), Some(new_y)) = (previous, current) else {
            continue;
        };
        let shift = old_y as i32 - new_y as i32;
        peaks.entry(shift).or_default().add(new_y);
        moving += usize::from(shift != 0);
    }
    let stationary = peaks.remove(&0).unwrap_or_default();
    if let Some((shift, votes)) = peaks.iter().max_by_key(|(_, votes)| votes.count) {
        let overlap = new.len().saturating_sub(shift.unsigned_abs() as usize);
        if votes.count * 4 >= moving * 3
            && (votes.distributed(overlap)
                || (votes.count >= 8
                    && overlap <= new.len() / 2
                    && continuous_overlap(old, new, *shift, overlap)))
        {
            return Some(*shift);
        }
    }
    (moving == 0 && stationary.distributed(new.len())).then_some(0)
}

// A large jump may leave just one distinctive line of text. Accept it
// only inside a long, uninterrupted run of identical descriptors.
fn continuous_overlap(old: &[u64], new: &[u64], shift: i32, overlap: usize) -> bool {
    let a = old.iter().skip(shift.max(0) as usize);
    let b = new.iter().skip(shift.min(0).unsigned_abs() as usize);
    let mut run = 0;
    for (left, right) in a.zip(b) {
        run = if left == right { run + 1 } else { 0 };
        if run >= overlap.div_ceil(2).max(16) {
            return true;
        }
    }
    false
}

fn sparse_rows(image: &RgbaImage) -> Vec<u64> {
    let width = image.width() as usize;
    let columns: [usize; 48] = std::array::from_fn(|i| (2 * i + 1) * width / 96);
    image
        .as_raw()
        .chunks_exact(width * 4)
        .map(|row| {
            columns.iter().fold(0xcbf29ce484222325_u64, |hash, &x| {
                let pixel = row
                    .get(x * 4..x * 4 + 4)
                    .and_then(|p| p.try_into().ok())
                    .map(u32::from_le_bytes)
                    .unwrap_or_default();
                (hash ^ u64::from(pixel)).wrapping_mul(0x100000001b3)
            })
        })
        .collect()
}

// Include narrow identifiers that can fall entirely between the sparse
// probes. Exclude only the outer gutter where the scrollbar animates.
fn dense_row(row: &[u8]) -> u64 {
    use std::hash::{DefaultHasher, Hasher};
    let inset = (row.len() / 4 / 50) * 4;
    let mut hash = DefaultHasher::new();
    hash.write(row.get(inset..row.len() - inset).unwrap_or(row));
    hash.finish()
}

// A color-managed first screenshot and the first video sample can round
// channel values differently. Reduce a row to its light/dark edge pattern
// for a final vote, still requiring unique, spatially distributed strips.
fn contrast_strips(frame: &RgbaImage) -> Vec<u64> {
    let stride = frame.width() as usize * 4;
    let inset = stride / 4 / 50 * 4;
    let rows = frame
        .as_raw()
        .chunks_exact(stride)
        .map(|row| {
            let mut hash = 0xcbf29ce484222325_u64;
            for (i, pixel) in row
                .get(inset..stride - inset)
                .unwrap_or(row)
                .chunks_exact(4)
                .enumerate()
            {
                if let [r, g, b, _] = pixel {
                    if u16::from(*r) + u16::from(*g) * 2 + u16::from(*b) < 512 {
                        hash = (hash ^ i as u64).wrapping_mul(0x100000001b3);
                    }
                }
            }
            hash
        })
        .collect::<Vec<_>>();
    strips(&rows).collect()
}

// Pool adjacent lines to retain the shape of a glyph even if the individual
// scanlines of its vertical stems would be indistinguishable.
fn strips(rows: &[u64]) -> impl Iterator<Item = u64> + '_ {
    rows.windows(3).filter_map(|w| match w {
        [a, b, c] => Some(a.rotate_left(13) ^ b.rotate_left(31) ^ c),
        _ => None,
    })
}

/// Detect exact tiling in linear time using the prefix function. A wheel
/// estimate cannot distinguish a small reversal from a whole extra tile.
fn periodic(keys: &[u64]) -> bool {
    if keys.len() < 16 {
        return false;
    }
    let mut prefix = Vec::with_capacity(keys.len());
    prefix.push(0);
    let mut matched = 0;
    for key in keys.iter().skip(1) {
        while matched > 0 && keys.get(matched) != Some(key) {
            matched = prefix.get(matched - 1).copied().unwrap_or(0);
        }
        matched += usize::from(keys.get(matched) == Some(key));
        prefix.push(matched);
    }
    matched >= keys.len().div_ceil(2)
}

// Ignore simultaneous changes to fixed chrome and a localized badge or
// ticker. Without distributed exact matches, a repeated list can otherwise
// give a high patch score for one whole extra card.
fn localized_change(a: &RgbaImage, b: &RgbaImage) -> bool {
    let (width, height) = a.dimensions();
    let (mut left, mut right, mut top) = (width, 0, height);
    let margin = height / 8;
    for y in (margin..height - margin).step_by((height / 100).max(1) as usize) {
        for x in (width / 50..width - width / 50).step_by((width / 96).max(1) as usize) {
            let old = a.get_pixel(x, y).0;
            let new = b.get_pixel(x, y).0;
            if (0..3).any(|c| old[c].abs_diff(new[c]) > 10) {
                left = left.min(x);
                right = right.max(x);
                top = top.min(y);
                if right - left >= width / 5 || y - top >= height / 2 {
                    return false;
                }
            }
        }
    }
    true
}

pub(super) fn scanline_translation(previous: &RgbaImage, next: &RgbaImage) -> Option<i32> {
    if previous.dimensions() != next.dimensions() || previous.height() < 32 || previous.width() < 24
    {
        return None;
    }
    if let Some(shift) = consensus(&sparse_rows(previous), &sparse_rows(next)).filter(|&s| s != 0) {
        return Some(shift);
    }
    let stride = previous.width() as usize * 4;
    let dense = |frame: &RgbaImage| {
        frame
            .as_raw()
            .chunks_exact(stride)
            .map(dense_row)
            .collect::<Vec<_>>()
    };
    let old = dense(previous);
    let new = dense(next);
    if let Some(shift) = consensus(
        &strips(&old).collect::<Vec<_>>(),
        &strips(&new).collect::<Vec<_>>(),
    ) {
        return Some(shift);
    }
    let mut changed = old
        .iter()
        .zip(&new)
        .enumerate()
        .filter(|(_, (a, b))| a != b)
        .map(|(i, _)| i);
    let first = changed.next().unwrap_or(0);
    let end = changed.next_back().map_or(first, |y| y + 1);
    if end - first < new.len() / 4
        || localized_change(previous, next)
        || old.get(first..end).is_some_and(periodic) && new.get(first..end).is_some_and(periodic)
    {
        return Some(0);
    }
    consensus(&contrast_strips(previous), &contrast_strips(next))
}

/// A cache of row fingerprints, built lazily only after losing overlap.
/// It contains no pixels and can grow only as far as the bounded output.
#[derive(Default)]
pub(super) struct OutputHistory {
    rows: Vec<u64>,
}

impl OutputHistory {
    pub(super) fn contains(&mut self, output: &[u8], frame: &RgbaImage, footer: u32) -> bool {
        let stride = frame.width() as usize * 4;
        let height = frame.height().saturating_sub(footer) as usize;
        if stride == 0 || height < 16 || output.len() / stride <= height {
            return false;
        }
        let Some(suffix) = output.get(self.rows.len() * stride..) else {
            return false;
        };
        self.rows.extend(suffix.chunks_exact(stride).map(dense_row));
        let keys = frame
            .as_raw()
            .chunks_exact(stride)
            .take(height)
            .map(dense_row)
            .collect::<Vec<_>>();
        let mut anchors = HashMap::with_capacity(height);
        for (y, key) in strips(&keys).enumerate() {
            anchors
                .entry(key)
                .and_modify(|v| *v = None)
                .or_insert(Some(y));
        }
        let mut votes = HashMap::<usize, Votes>::new();
        for (row, key) in strips(&self.rows).enumerate() {
            let Some(&Some(y)) = anchors.get(&key) else {
                continue;
            };
            let Some(origin) = row.checked_sub(y) else {
                continue;
            };
            if origin + height > self.rows.len() {
                continue;
            }
            let peak = votes.entry(origin).or_default();
            peak.add(y);
            if peak.distributed(height) {
                return true;
            }
        }
        false
    }

    pub(super) fn truncate(&mut self, height: usize) {
        self.rows.truncate(height);
    }
}
