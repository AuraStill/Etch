//! Signed vertical registration. Pixel coordinates must stay integral: even
//! small subpixel warps blur text. See docs/SCROLL-STITCHING.md.
use super::Edge;
use image::RgbaImage;
use std::collections::{HashMap, VecDeque};
use std::sync::OnceLock;

// Keep row fingerprints with their immutable pixels. Promotion of a pending
// frame and swapping endpoints both move the cache with the viewport.
pub(super) struct Viewport {
    pixels: RgbaImage,
    rows: OnceLock<Vec<u64>>,
}

impl<C> From<image::ImageBuffer<image::Rgba<u8>, C>> for Viewport
where
    C: std::ops::Deref<Target = [u8]> + Into<Vec<u8>>,
{
    fn from(image: image::ImageBuffer<image::Rgba<u8>, C>) -> Self {
        let pixels = RgbaImage::from_raw(image.width(), image.height(), image.into_raw().into())
            .expect("validated RGBA layout");
        Self {
            pixels,
            rows: OnceLock::new(),
        }
    }
}

impl std::ops::Deref for Viewport {
    type Target = RgbaImage;

    fn deref(&self) -> &RgbaImage {
        &self.pixels
    }
}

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
fn consensus(old: &[u64], new: &[u64], agrees: impl FnOnce(i32) -> bool) -> Option<i32> {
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
        // A header and a footer alone can span the viewport after a jump.
        // Only stationary votes from the body can establish a still page.
        let margin = new.len() / 6;
        if shift != 0 || (margin..new.len() - margin).contains(&new_y) {
            peaks.entry(shift).or_default().add(new_y);
        }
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
            // Color dithering can eliminate nearly every exact descriptor,
            // leaving a tiny coherent peak on repeated glyphs. A majority
            // among those few survivors does not establish page movement.
            if votes.count * 16 >= overlap || agrees(*shift) {
                return Some(*shift);
            }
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
            let content = row.get(inset..stride - inset).unwrap_or(row);
            let (pixels, _) = content.as_chunks::<4>();
            let mut hash = 0xcbf29ce484222325_u64;
            for (i, &[r, g, b, _]) in pixels.iter().enumerate() {
                if u16::from(r) + u16::from(g) * 2 + u16::from(b) < 512 {
                    hash = (hash ^ i as u64).wrapping_mul(0x100000001b3);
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

// The same KMP prefix table detects exact tiling and aligns viewport borders.
fn advance(keys: &[u64], prefix: &[usize], mut matched: usize, key: u64) -> usize {
    while matched > 0 && keys.get(matched) != Some(&key) {
        matched = prefix[matched - 1];
    }
    matched + usize::from(keys.get(matched) == Some(&key))
}

fn prefix_table(keys: &[u64]) -> Vec<usize> {
    let mut prefix = vec![0; keys.len()];
    for i in 1..keys.len() {
        prefix[i] = advance(keys, &prefix, prefix[i - 1], keys[i]);
    }
    prefix
}

fn periodic(keys: &[u64]) -> bool {
    keys.len() >= 16 && prefix_table(keys)[keys.len() - 1] >= keys.len().div_ceil(2)
}

// Ignore simultaneous changes to fixed chrome and a localized badge or
// ticker. Without distributed exact matches, a repeated list can otherwise
// give a high patch score for one whole extra card.
fn localized_change(a: &RgbaImage, b: &RgbaImage) -> bool {
    let (width, height) = a.dimensions();
    let (mut left, mut right) = (width, 0);
    let margin = height / 8;
    let stride = (height / 100).max(1);
    let mut changed_height = 0;
    // Disjoint animations in a single column do not move the rows between
    // them. Measure the actual affected height, not their bounding box.
    for y in (margin..height - margin).step_by(stride as usize) {
        let mut changed = false;
        for x in (width / 50..width - width / 50).step_by((width / 96).max(1) as usize) {
            let old = a.get_pixel(x, y).0;
            let new = b.get_pixel(x, y).0;
            if (0..3).any(|c| old[c].abs_diff(new[c]) > 10) {
                left = left.min(x);
                right = right.max(x);
                changed = true;
                if right - left >= width / 5 {
                    return false;
                }
            }
        }
        if changed {
            changed_height += stride;
            if changed_height >= height / 2 {
                return false;
            }
        }
    }
    true
}

// The longest suffix of a equal to a prefix of b, using the KMP failure
// table. This stays linear even on pages with large areas of whitespace.
fn shared_rows(a: &[u64], b: &[u64]) -> impl Iterator<Item = usize> {
    let prefix = prefix_table(b);
    let longest = a.iter().fold(0, |n, &key| advance(b, &prefix, n, key));
    std::iter::successors(Some(longest), move |&count| {
        count.checked_sub(1).map(|index| prefix[index])
    })
}

// Exact fingerprints need only the longest border. A coarser descriptor
// (e.g. line spacing) may suggest multiple borders, each requiring pixel proof.
fn match_borders(
    left: &[u64],
    right: &[u64],
    attempts: usize,
    mut accepts: impl FnMut(usize, usize) -> bool,
) -> Option<i32> {
    let min_overlap = (right.len() / 5).max(24);
    shared_rows(left, right)
        .take(attempts)
        .take_while(|&count| count >= min_overlap)
        .find_map(|count| {
            let distance = right.len() - count;
            (distance >= super::MIN_MEANINGFUL_DELTA as usize && accepts(distance, count))
                .then_some(distance as i32)
        })
}

fn directional_match(last: Option<i32>, candidate: impl Fn(i32) -> Option<i32>) -> Option<i32> {
    match (candidate(1), candidate(-1).map(|v| -v)) {
        (Some(d), Some(u)) => last.filter(|&v| v == d || v == u).or(Some(0)),
        (down, up) => down.or(up),
    }
}

// On short viewports a large step can leave only part of one repeated
// card in view. No single row needs to be unique if the entire overlap
// agrees, reaches both content boundaries and contains enough texture.
fn boundary_shift(old: &[u64], new: &[u64], last: Option<i32>) -> Option<i32> {
    directional_match(last, |sign| {
        let (a, b) = if sign > 0 { (old, new) } else { (new, old) };
        match_borders(a, b, 1, |distance, count| {
            textured(&b[..count], last == Some(sign * distance as i32))
        })
    })
}

// The frozen screenshot and the first stream frame can differ by a few
// RGB levels. Locate possible borders from the spacing of text lines, then
// compare every interior pixel. Identical line spacing alone proves nothing.
fn rounded_boundary(
    upper: &RgbaImage,
    lower: &RgbaImage,
    top: usize,
    end: usize,
    upper_keys: &[u64],
    lower_keys: &[u64],
    last: Option<i32>,
) -> Option<i32> {
    let stride = upper.width() as usize * 4;
    let inset = stride / 4 / 50 * 4;
    let pattern = |image: &RgbaImage| {
        image.as_raw()[top * stride..end * stride]
            .chunks_exact(stride)
            .map(|row| {
                let body = &row[inset..stride - inset];
                u64::from(
                    body.as_chunks::<4>()
                        .0
                        .iter()
                        .any(|pixel| (0..3).any(|c| pixel[c].abs_diff(body[c]) > 32)),
                )
            })
            .collect::<Vec<_>>()
    };
    let a = pattern(upper);
    let b = pattern(lower);
    directional_match(last, |sign| {
        let (from, to, keys, left, right) = if sign > 0 {
            (upper, lower, lower_keys, &a, &b)
        } else {
            (lower, upper, upper_keys, &b, &a)
        };
        match_borders(left, right, 6, |distance, count| {
            if !textured(
                &keys[top..top + count],
                last == Some(sign * distance as i32),
            ) {
                return false;
            }
            let old = &from.as_raw()[(top + distance) * stride..end * stride];
            let new = &to.as_raw()[top * stride..(top + count) * stride];
            old.chunks_exact(stride)
                .zip(new.chunks_exact(stride))
                .all(|(l, r)| {
                    l[inset..stride - inset]
                        .iter()
                        .zip(&r[inset..stride - inset])
                        .all(|(x, y)| x.abs_diff(*y) <= 3)
                })
        })
    })
}

fn textured(rows: &[u64], established: bool) -> bool {
    let needed = if established { 2 } else { 12 };
    rows.windows(2)
        .filter(|p| p[0] != p[1])
        .take(needed)
        .count()
        == needed
}

// Remove a uniform per-row brightness offset without discarding small
// differences in an identifier, even when the whole line is dark.
fn relative_strips(frame: &RgbaImage) -> Vec<u64> {
    let stride = frame.width() as usize * 4;
    let inset = stride / 4 / 50 * 4;
    let rows: Vec<_> = frame
        .as_raw()
        .chunks_exact(stride)
        .map(|row| {
            let row = &row[inset..stride - inset];
            let luma = |p: &[u8; 4]| u16::from(p[0]) + 2 * u16::from(p[1]) + u16::from(p[2]);
            let pixels = row.as_chunks::<4>().0;
            let base = luma(&pixels[0]);
            pixels
                .iter()
                .step_by(3)
                .fold(0xcbf29ce484222325_u64, |h, p| {
                    (h ^ u64::from(luma(p).wrapping_sub(base))).wrapping_mul(0x100000001b3)
                })
        })
        .collect();
    strips(&rows).collect()
}

#[cfg(test)]
pub(super) fn scanline_translation(previous: &RgbaImage, next: &RgbaImage) -> Option<i32> {
    translation(previous, next, None)
}

pub(super) fn translation(
    previous: &RgbaImage,
    next: &RgbaImage,
    last: Option<i32>,
) -> Option<i32> {
    translation_with_rows(previous, next, last, &OnceLock::new(), &OnceLock::new())
}

pub(super) fn viewport_translation(
    previous: &Viewport,
    next: &Viewport,
    last: Option<i32>,
) -> Option<i32> {
    translation_with_rows(previous, next, last, &previous.rows, &next.rows)
}

// Only used when few unique rows survive. Count the moving pixels rather
// than whitespace or fixed chrome. Ignore minor color rounding. Sampling
// is bounded even for high resolution frames.
fn plausible_motion(previous: &RgbaImage, next: &RgbaImage, shift: i32) -> bool {
    let (a, b) = Edge::from_delta(shift).ordered(previous, next);
    let delta = shift.unsigned_abs();
    let (w, h) = a.dimensions();
    let overlap = h - delta;
    let margin = (h / 8).min(overlap / 4);
    let mut changed = 0;
    let mut aligned = 0;
    let error = |p: &[u8; 4], q: &[u8; 4]| {
        p[0].abs_diff(q[0])
            .max(p[1].abs_diff(q[1]))
            .max(p[2].abs_diff(q[2]))
    };
    for y in (margin..overlap - margin).step_by(overlap.div_ceil(112) as usize) {
        for x in (w / 50..w - w / 50).step_by(w.div_ceil(120) as usize) {
            let pixel = &b.get_pixel(x, y).0;
            if error(pixel, &a.get_pixel(x, y).0) > 24 {
                changed += 1;
                aligned += u32::from(error(pixel, &a.get_pixel(x, y + delta).0) <= 12);
            }
        }
    }
    // Low-texture changes provide too few samples to veto a row match.
    // Otherwise require the same 3/4 majority as the correspondence vote.
    changed < 16 || aligned * 4 >= changed * 3
}

fn translation_with_rows(
    previous: &RgbaImage,
    next: &RgbaImage,
    last: Option<i32>,
    previous_rows: &OnceLock<Vec<u64>>,
    next_rows: &OnceLock<Vec<u64>>,
) -> Option<i32> {
    if previous.dimensions() != next.dimensions() || previous.height() < 32 || previous.width() < 24
    {
        return None;
    }
    let old = previous_rows.get_or_init(|| sparse_rows(previous));
    let new = next_rows.get_or_init(|| sparse_rows(next));
    let agrees = |shift| plausible_motion(previous, next, shift);
    if let Some(shift) = consensus(old, new, agrees).filter(|&s| s != 0) {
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
        agrees,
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
    let top = super::alignment::detect_fixed_edge(previous, next, true) as usize;
    let end = old.len() - super::alignment::detect_fixed_edge(previous, next, false) as usize;
    boundary_shift(&old[top..end], &new[top..end], last)
        .or_else(|| rounded_boundary(previous, next, top, end, &old, &new, last))
        .or_else(|| consensus(&contrast_strips(previous), &contrast_strips(next), agrees))
        .or_else(|| consensus(&relative_strips(previous), &relative_strips(next), agrees))
}

/// A cache of row fingerprints, built lazily only after losing overlap.
/// It contains no pixels and can grow only as far as the bounded output.
#[derive(Default)]
pub(super) struct OutputHistory {
    rows: Option<VecDeque<u64>>,
}

impl OutputHistory {
    fn index(output: &VecDeque<u8>, stride: usize) -> VecDeque<u64> {
        let (front, mut back) = output.as_slices();
        let mut rows = VecDeque::with_capacity(output.len() / stride);
        let mut chunks = front.chunks_exact(stride);
        rows.extend(chunks.by_ref().map(dense_row));
        // At most one row can straddle the deque's physical boundary.
        let tail = chunks.remainder();
        if !tail.is_empty() {
            let (rest, remaining) = back.split_at(stride - tail.len());
            rows.push_back(dense_row(&[tail, rest].concat()));
            back = remaining;
        }
        rows.extend(back.chunks_exact(stride).map(dense_row));
        rows
    }

    pub(super) fn contains(&mut self, output: &VecDeque<u8>, frame: &RgbaImage) -> bool {
        let stride = frame.width() as usize * 4;
        let height = frame.height() as usize;
        if stride == 0 || height < 16 || output.len() / stride <= height {
            return false;
        }
        // Only the first lookup visits all pixels. Later lookups touch the
        // compact descriptors even when the pixel deque wraps at its head.
        let rows = self.rows.get_or_insert_with(|| Self::index(output, stride));
        debug_assert_eq!(rows.len(), output.len() / stride);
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
        let rows = rows.make_contiguous();
        for (row, key) in strips(rows).enumerate() {
            let Some(&Some(y)) = anchors.get(&key) else {
                continue;
            };
            let Some(origin) = row.checked_sub(y) else {
                continue;
            };
            if origin + height > rows.len() {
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

    pub(super) fn replace_edge(&mut self, edge: Edge, removed: usize, added: &[u8], stride: usize) {
        let Some(rows) = &mut self.rows else {
            return;
        };
        let keys = added.chunks_exact(stride).map(dense_row);
        match edge {
            Edge::Top => {
                rows.drain(..removed);
                for key in keys.rev() {
                    rows.push_front(key);
                }
            }
            Edge::Bottom => {
                rows.truncate(rows.len() - removed);
                rows.extend(keys);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn separated_badges_do_not_turn_stationary_text_into_a_gap() {
        let page = RgbaImage::from_fn(320, 480, |x, y| {
            let v = if x < 200 && y % 36 < 18 { 42 } else { 242 };
            image::Rgba([v, v, v, 255])
        });
        let widgets = |rows: &[std::ops::Range<u32>]| {
            RgbaImage::from_fn(320, 480, |x, y| {
                if (264..308).contains(&x) && rows.iter().any(|r| r.contains(&y)) {
                    image::Rgba([23, 82, 180, 255])
                } else {
                    *page.get_pixel(x, y)
                }
            })
        };
        let animation = widgets(&[68..99, 382..407]);
        assert!(localized_change(&page, &animation));
        assert_eq!(translation(&page, &animation, None), Some(0));
        let scrolling_column = widgets(&[60..180, 180..420]);
        assert!(!localized_change(&page, &scrolling_column));
    }

    #[test]
    fn history_survives_wrapped_rows_and_replacing_both_sticky_bands() {
        let stride = 12;
        let data: Vec<u8> = (0..120).collect();
        let expected: VecDeque<_> = data.chunks_exact(stride).map(dense_row).collect();
        for offset in 0..data.len() {
            let mut pixels: VecDeque<_> = data.clone().into();
            pixels.rotate_left(offset);
            for (byte, value) in pixels.iter_mut().zip(&data) {
                *byte = *value;
            }
            assert_eq!(OutputHistory::index(&pixels, stride), expected);
        }
        let mut history = OutputHistory {
            rows: Some(expected.clone()),
        };
        history.replace_edge(Edge::Top, 1, &[222; 24], stride);
        history.replace_edge(Edge::Bottom, 2, &[111; 36], stride);
        let data = [&[222; 24][..], &data[12..96], &[111; 36][..]].concat();
        let rebuilt: VecDeque<_> = data.chunks_exact(stride).map(dense_row).collect();
        assert_eq!(history.rows, Some(rebuilt));
    }

    #[test]
    fn a_separator_needs_an_established_stride_and_blank_space_never_counts() {
        let mut old: Vec<u64> = (1..=240).chain([0; 74]).collect();
        let mut new: Vec<u64> = [0; 74].into_iter().chain(301..=540).collect();
        assert_eq!(boundary_shift(&old, &new, Some(240)), None);
        old[265] = 700;
        new[25] = 700;
        assert_eq!(boundary_shift(&old, &new, None), None);
        assert_eq!(boundary_shift(&old, &new, Some(-240)), None);
        assert_eq!(boundary_shift(&old, &new, Some(240)), Some(240));
        assert_eq!(boundary_shift(&new, &old, Some(-240)), Some(-240));
        new[64] = 701;
        assert_eq!(boundary_shift(&old, &new, Some(240)), None);
    }

    #[test]
    fn matching_borders_handle_repeated_prefixes() {
        for len in 1..100 {
            let a: Vec<u64> = (0..len).map(|i| ((i * 3 + 1) % 7) as u64).collect();
            for offset in 0..len {
                let mut b = a.clone();
                b.rotate_left(offset);
                let expected = (0..=len).rev().find(|&n| a.ends_with(&b[..n])).unwrap();
                assert_eq!(shared_rows(&a, &b).next(), Some(expected));
            }
        }
    }
}
