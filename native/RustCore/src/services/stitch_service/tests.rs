use super::alignment::{
    find_expected_low_overlap_step, find_scroll_step_relaxed, minimum_overlap, row_comparison,
};
use super::registration::scanline_translation;
use super::*;
use image::Rgba;

fn document_page(height: u32) -> RgbaImage {
    RgbaImage::from_fn(192, height, |x, y| {
        let n = y.wrapping_mul(0x9e37_79b9) ^ x.wrapping_mul(0x85eb_ca77);
        Rgba([n as u8, (n >> 16) as u8, (n >> 24) as u8, 255])
    })
}

#[test]
fn short_overlaps_survive_a_change_in_pixel_rounding() {
    let viewport = |offset: u32, bias: u8| {
        RgbaImage::from_fn(192, 422, |x, y| {
            let row = offset + y;
            let local = row % 152;
            let ink = if !(72..386).contains(&y) {
                12
            } else if local < 45 && x < 155 {
                ((x + local * 5) % 100) as u8
            } else if (80..105).contains(&local) && x < 42 {
                (row / 152 * 22) as u8
            } else {
                240
            };
            Rgba([ink + bias, ink + bias, ink + bias, 255])
        })
    };
    let a = viewport(0, 0);
    let b = viewport(240, 1);
    assert_eq!(scanline_translation(&a, &b), Some(240));
    assert_eq!(scanline_translation(&b, &a), Some(-240));
    let mut down = ScrollStitcher::new(a.clone());
    down.push(b.clone());
    let mut up = ScrollStitcher::new(b);
    up.push(a);
    let upper = up.finish().unwrap();
    let lower = down.finish().unwrap();
    assert_eq!(upper.height(), 662);
    assert_eq!(upper.dimensions(), lower.dimensions());
    assert!(upper
        .iter()
        .zip(lower.iter())
        .all(|(a, b)| a.abs_diff(*b) <= 1));
}

#[test]
fn mixed_refresh_waits_for_both_sides_in_either_direction() {
    let page = RgbaImage::from_fn(384, 360, |x, y| {
        if x < 168 && y % 80 < 45 {
            return Rgba([248, 248, 248, 255]);
        }
        Rgba([(y * 7 + x) as u8, (y / 3) as u8, x as u8, 255])
    });
    let crop = |y| image::imageops::crop_imm(&page, 0, y, 384, 280).to_image();
    for (from, to) in [(0, 80), (80, 0)] {
        let a = crop(from);
        let b = crop(to);
        let mixed = RgbaImage::from_fn(384, 280, |x, y| {
            *(if x < 168 { &a } else { &b }).get_pixel(x, y)
        });
        let delta = to as i32 - from as i32;
        // The updated side by itself casts enough votes to pass.
        assert_eq!(scanline_translation(&a, &mixed), Some(delta));
        let mut stitcher = ScrollStitcher::new(a);
        assert!(!stitcher.push(mixed.clone()));
        assert!(stitcher.pending.is_none());
        assert!(!stitcher.append_signed(mixed, delta));
        stitcher.push(b);
        assert_eq!(stitcher.resynchronizations(), 0);
        assert!(stitcher.finish().unwrap() == page);
    }
}

#[test]
fn short_viewport_uses_the_same_decisions_in_both_directions() {
    // At 2x a 211pt selection has 422 rows, with just 182 rows of
    // overlap after a typical 120pt wheel step. Ignore wheel polarity.
    let page = document_page(422 + 240 * 8);
    let crop = |y| image::imageops::crop_imm(&page, 0, y, 192, 422).to_image();
    let replay = |origin: u32, sign: i32| {
        let mut stitcher = ScrollStitcher::new(crop(origin));
        let mut states = vec![];
        for (i, offset) in [
            240, 240, 480, 720, 480, 0, 240, 720, 960, 1200, 1440, 1680, 1920,
        ]
        .into_iter()
        .enumerate()
        {
            stitcher.set_expected_delta(if i % 2 == 0 { sign * 240 } else { 0 });
            let frame = crop((origin as i32 + sign * offset) as u32);
            let added = stitcher.push(frame);
            assert_eq!(stitcher.resynchronizations(), 0);
            states.push((added, stitcher.pending.is_some(), stitcher.output_height()));
        }
        assert_eq!(stitcher.resynchronizations(), 0);
        assert!(stitcher.finish().unwrap() == page);
        states
    };
    assert_eq!(replay(0, 1), replay(1920, -1));
}

#[test]
fn short_viewport_preserves_both_edges_after_a_gap() {
    let page = document_page(2900);
    let crop = |y| image::imageops::crop_imm(&page, 0, y, 192, 422).to_image();
    for sign in [1, -1] {
        let frame = |offset| crop((1239 + sign * offset) as u32);
        let mut stitcher = ScrollStitcher::new(frame(0));
        for pos in [240, 480, 1000, 1070, 1150, 1239] {
            stitcher.push(frame(pos));
        }
        assert_eq!(stitcher.resynchronizations(), 1);
        assert_eq!(stitcher.output_height(), 902);
        for pos in [
            480, 720, 960, 1200, 1239, 0, -240, -480, -720, -960, -1200, -1239,
        ] {
            stitcher.push(frame(pos));
        }
        assert_eq!(stitcher.resynchronizations(), 0);
        assert!(stitcher.finish().unwrap() == page);
    }
}

#[test]
fn contrast_matches_scroll_in_both_directions_after_color_rounding() {
    // No pixel colors match across captures. Only the shape of the
    // dark region survives, with a changing scrollbar in the gutter.
    let frame = |offset: u32, rounding: u8| {
        RgbaImage::from_fn(127, 80, |x, y| {
            let dark = x < 8 + y + offset || (x >= 125 && rounding == 0);
            let value = if dark { 24 } else { 230 } + rounding;
            Rgba([value, value, value, 255])
        })
    };
    let first = frame(0, 0);
    let second = frame(17, 1);
    assert_eq!(scanline_translation(&first, &second), Some(17));
    assert_eq!(scanline_translation(&second, &first), Some(-17));
}

#[test]
fn moving_scrollbar_and_rerasterized_cards_resist_wrong_wheel_estimates() {
    let frame = |offset: u32, phase: u8| {
        RgbaImage::from_fn(640, 400, |x, y| {
            let row = offset + y;
            let ink = if (50..55).contains(&x) && row % 64 < 12 {
                (row / 64) as u8 * 17
            } else if x >= 630 && (y + 400 - offset / 3) % 400 < 45 {
                75
            } else {
                ((x / 32 + row % 64) * 11 % 210) as u8
            };
            Rgba([ink + phase, ink + phase, ink + phase, 255])
        })
    };
    let mut stitcher = ScrollStitcher::new(frame(0, 0));
    for (y, phase) in [(93, 1), (186, 0), (144, 1), (207, 0), (297, 1), (340, 0)] {
        stitcher.set_expected_delta(157);
        stitcher.push(frame(y, phase));
    }
    let output = stitcher.finish().unwrap();
    assert_eq!(output.height(), 740);
    for y in 0..740 {
        let value = output.get_pixel(52, y).0[0];
        let expected = if y % 64 < 12 {
            (y / 64) as u8 * 17
        } else {
            ((1 + y % 64) * 11 % 210) as u8
        };
        assert!(value.abs_diff(expected) <= 1, "row {y}");
    }
}

#[test]
fn solid_toolbar_must_not_occlude_rows_at_every_seam() {
    let page = document_page(500);
    let frame = |offset| {
        RgbaImage::from_fn(192, 200, |x, y| {
            if y >= 180 {
                Rgba([15, 32, 40, 255])
            } else {
                *page.get_pixel(x, y + offset)
            }
        })
    };
    let output = stitch_downward(&[frame(0), frame(50), frame(120), frame(176)]).unwrap();
    assert_eq!(output.height(), 376);
    assert!(output
        .rows()
        .take(356)
        .zip(page.rows())
        .all(|(a, b)| a.eq(b)));
}

#[test]
fn pending_tail_is_not_shortened_by_reversing_before_done() {
    let page = document_page(274);
    let frame = |y| image::imageops::crop_imm(&page, 0, y, 192, 200).to_image();
    let mut stitcher = ScrollStitcher::new(frame(0));
    stitcher.push(frame(74));
    stitcher.push(frame(53));
    assert_eq!(stitcher.finish().unwrap().height(), 274);
}

#[test]
fn narrow_identifiers_between_sparse_columns_disambiguate_repeated_cards() {
    let page = RgbaImage::from_fn(960, 740, |x, y| {
        let local = y % 64;
        let marker = if (40..44).contains(&x) && local < 12 {
            (y / 64) as u8 * 21
        } else {
            0
        };
        Rgba([(local * 3) as u8, marker, (x * 3) as u8, 255])
    });
    let frame = |y| image::imageops::crop_imm(&page, 0, y, 960, 400).to_image();
    let mut stitcher = ScrollStitcher::new(frame(0));
    for y in [93, 186, 144, 207, 297, 340] {
        stitcher.set_expected_delta(157);
        stitcher.push(frame(y));
    }
    let output = stitcher.finish().unwrap();
    assert_eq!(output.height(), 740);
    assert!(output == page);
}

#[test]
fn invalid_geometry_cannot_reach_pixel_reads() {
    assert!(ScrollStitcher::new(RgbaImage::new(0, 200))
        .finish()
        .is_err());
    let mut stitcher = ScrollStitcher::new(fixed_footer_frame(0));
    assert!(!stitcher.append_with_delta(fixed_footer_frame(64), u32::MAX));
}

#[test]
fn rewind_beyond_one_screen_then_resume_does_not_reappend_history() {
    let page = document_page(920);
    let viewport = |y| image::imageops::crop_imm(&page, 0, y, 192, 200).to_image();
    let mut stitcher = ScrollStitcher::new(viewport(0));
    for y in [
        90, 180, 270, 360, 450, 540, 190, 130, 70, 130, 220, 310, 400, 490, 580, 670, 720,
    ] {
        stitcher.push(viewport(y));
    }
    let output = stitcher.finish().unwrap();
    assert_eq!(output.height(), page.height());
    assert_eq!(output, page);
}

#[test]
fn both_edges_grow_once_across_reversals_and_preview_matches_final_image() {
    let page = document_page(1100);
    let frame = |y| image::imageops::crop_imm(&page, 0, y, 192, 200).to_image();
    for path in [
        [
            450, 410, 300, 180, 90, 0, 250, 450, 580, 690, 800, 900, 580, 0,
        ],
        [
            450, 560, 670, 800, 900, 800, 500, 340, 230, 120, 30, 0, 0, 900,
        ],
        [
            450, 490, 400, 430, 350, 620, 230, 750, 110, 880, 0, 900, 0, 900,
        ],
    ] {
        let mut stitcher = ScrollStitcher::new(frame(path[0]));
        for y in &path[1..] {
            stitcher.push(frame(*y));
        }
        stitcher.flush_pending();
        assert_eq!(stitcher.resynchronizations(), 0);
        assert!(stitcher.preview(192, 1100).unwrap() == page);
        assert!(stitcher.finish().unwrap() == page);
    }
}

#[test]
fn upward_recovery_keeps_a_single_header_and_footer_and_shares_the_budget() {
    let mut stitcher = ScrollStitcher::with_output_budget(fixed_footer_frame(72), 180 * 4 * 232);
    assert!(stitcher.append_signed(fixed_footer_frame(48), -24));
    assert!(!stitcher.append_signed(fixed_footer_frame(72), -24));
    stitcher.push(fixed_footer_frame(24));
    stitcher.push(fixed_footer_frame(0));
    assert!(stitcher.reached_output_limit());
    assert!(!stitcher.push(fixed_footer_frame(96)));
    let result = stitcher.finish().unwrap();
    let expected = stitch_downward(&[
        fixed_footer_frame(0),
        fixed_footer_frame(24),
        fixed_footer_frame(48),
        fixed_footer_frame(72),
    ])
    .unwrap();
    assert!(result == expected);
}

#[test]
fn a_single_unique_record_in_a_short_overlap_beats_two_repeated_cards() {
    let frame = |offset: u32| {
        RgbaImage::from_fn(320, 440, |x, y| {
            if !(36..422).contains(&y) {
                return Rgba([15, y as u8, 30, 255]);
            }
            let row = y + offset;
            let marker = if (38..52).contains(&(row % 76)) && x < 80 {
                (row / 76) as u8 * 13
            } else {
                0
            };
            Rgba([(row % 76 * 3) as u8, marker, x as u8, 255])
        })
    };
    assert_eq!(scanline_translation(&frame(260), &frame(560)), Some(300));
    assert_eq!(scanline_translation(&frame(560), &frame(260)), Some(-300));
}

#[test]
fn animated_chrome_and_two_badges_cannot_advance_a_pending_list() {
    let frame = |offset: u32, t: u32| {
        RgbaImage::from_fn(640, 440, |x, y| {
            if !(36..422).contains(&y) {
                return Rgba([15, 30, if x < 240 { (t * 32) as u8 } else { 90 }, 255]);
            }
            if x > 550 && ((90 + t..120 + t).contains(&y) || (200 + t..206 + t).contains(&y)) {
                return Rgba([150, (t * 40) as u8, 80, 255]);
            }
            let row = (y + offset) % 76;
            let ink = if row < 14 && x < 400 {
                (x + row) as u8
            } else if row < 32 && (55..78).contains(&x) {
                ((y + offset) / 76 * 13) as u8
            } else {
                250
            };
            Rgba([ink, ink, ink, 255])
        })
    };
    let mut stitcher = ScrollStitcher::new(frame(0, 0));
    stitcher.push(frame(125, 1));
    for t in 2..6 {
        stitcher.push(frame(125, t));
    }
    assert_eq!(stitcher.resynchronizations(), 0);
    assert_eq!(stitcher.finish().unwrap().height(), 565);
}

#[test]
fn a_moving_widget_cannot_vote_for_a_stationary_page() {
    let frame = |offset| {
        RgbaImage::from_fn(192, 320, |x, y| {
            if (100..160).contains(&y) && (30..105).contains(&x) {
                let row: u32 = y + offset;
                return Rgba([(row * 13) as u8, (row ^ x) as u8, 52, 255]);
            }
            Rgba([if y % 28 < 4 && x < 172 { 30 } else { 245 }; 4])
        })
    };
    let mut stitcher = ScrollStitcher::new(frame(0));
    for y in [13, 29, 51] {
        stitcher.push(frame(y));
    }
    assert_eq!(stitcher.finish().unwrap().height(), 320);
}

#[test]
fn changing_footer_at_first_scroll_does_not_hide_the_last_text_lines() {
    let page = document_page(390);
    let frame = |offset| {
        RgbaImage::from_fn(192, 210, |x, y| {
            if y < 192 {
                return *page.get_pixel(x, y + offset);
            }
            if (197..205).contains(&y) && (28..58).contains(&x) && offset > 0 {
                return Rgba([232, 239, 242, 255]);
            }
            Rgba([15, 32, 40, 255])
        })
    };
    let result = stitch_downward(&[frame(0), frame(44), frame(103), frame(180)]).unwrap();
    assert_eq!(result.height(), 390);
    assert!(result
        .rows()
        .take(372)
        .zip(page.rows())
        .all(|(a, b)| a.eq(b)));
    assert!(result
        .rows()
        .skip(372)
        .zip(frame(180).rows().skip(192))
        .all(|(a, b)| a.eq(b)));
}

#[test]
fn short_fixed_footer_is_present_exactly_once() {
    let page = document_page(400);
    let frame = |offset| {
        RgbaImage::from_fn(192, 210, |x, y| {
            if y >= 192 {
                return Rgba([(x * 7) as u8, 18, 42, 255]);
            }
            *page.get_pixel(x, y + offset)
        })
    };
    let result = stitch_downward(&[frame(0), frame(44), frame(103), frame(180)]).unwrap();
    assert_eq!(result.height(), 390);
    assert!(result
        .rows()
        .take(372)
        .zip(page.rows())
        .all(|(a, b)| a.eq(b)));
    assert!(result
        .rows()
        .skip(372)
        .zip(frame(180).rows().skip(192))
        .all(|(a, b)| a.eq(b)));
}

#[test]
fn periodic_rows_cannot_turn_a_small_reversal_into_a_forward_repeat() {
    let frame = |offset| {
        RgbaImage::from_fn(192, 320, |x, y| {
            let row: u32 = (y + offset) % 40;
            Rgba([(row * 6) as u8, (x * 3) as u8, (row * 5) as u8, 255])
        })
    };
    let mut stitcher = ScrollStitcher::new(frame(8));
    stitcher.set_expected_delta(32);
    stitcher.push(frame(0));
    assert!(!stitcher.append_with_delta(frame(0), 32));
    assert_eq!(stitcher.finish().unwrap().height(), 320);
}

#[test]
fn an_oversized_first_step_signals_the_limit_before_done() {
    let page = document_page(400);
    let frame = |y| image::imageops::crop_imm(&page, 0, y, 192, 200).to_image();
    let mut stitcher = ScrollStitcher::with_output_budget(frame(0), 192 * 4 * 260);
    assert!(!stitcher.push(frame(80)));
    assert!(stitcher.reached_output_limit());
    assert!(stitcher.pending.is_none());
    assert_eq!(stitcher.finish().unwrap(), frame(0));
}

#[test]
fn limits_preserve_the_pending_step_that_still_fits() {
    let page = document_page(400);
    let frame = |y| image::imageops::crop_imm(&page, 0, y, 192, 200).to_image();
    let mut stitcher = ScrollStitcher::with_output_budget(frame(0), 192 * 4 * 260);
    stitcher.push(frame(45));
    stitcher.push(frame(90));
    assert!(stitcher.reached_output_limit());
    assert_eq!(stitcher.finish().unwrap().height(), 245);
}

#[test]
fn removes_overlapping_rows() {
    let mut first = RgbaImage::new(100, 100);
    for y in 0..100 {
        image::imageops::replace(
            &mut first,
            &RgbaImage::from_pixel(100, 1, Rgba([y as u8, 2, 3, 255])),
            0,
            y,
        );
    }
    let mut second = RgbaImage::new(100, 100);
    for y in 0..100 {
        image::imageops::replace(
            &mut second,
            &RgbaImage::from_pixel(100, 1, Rgba([(y + 60) as u8, 2, 3, 255])),
            0,
            y,
        );
    }
    let output = stitch_downward(&[first, second]).expect("stitch succeeds");
    assert_eq!(output.height(), 160);
}

#[test]
fn accepts_antialiasing_noise_in_otherwise_identical_rows() {
    let left = RgbaImage::from_pixel(20, 1, Rgba([120, 120, 120, 255]));
    let mut close = left.clone();
    close.put_pixel(3, 0, Rgba([121, 120, 119, 255]));
    close.put_pixel(4, 0, Rgba([119, 121, 120, 255]));
    let different = RgbaImage::from_pixel(20, 1, Rgba([100, 100, 100, 255]));

    assert!(row_comparison(&left, 0, &close, 0).score >= 0.9);
    assert!(row_comparison(&left, 0, &different, 0).score < 0.9);
}

#[test]
fn stitches_small_movements_with_less_than_sixteen_pixel_shift() {
    let first = image::RgbaImage::from_fn(100, 100, |_, y| image::Rgba([y as u8, 40, 80, 255]));
    let second =
        image::RgbaImage::from_fn(100, 100, |_, y| image::Rgba([(y + 8) as u8, 40, 80, 255]));
    let output = stitch_downward(&[first, second]).expect("small scroll should stitch");
    assert_eq!(output.height(), 108);
}

#[test]
fn relaxed_alignment_recovers_a_clean_vertical_scroll() {
    let width = 240;
    let height = 300;
    let page = |scroll: u32| {
        RgbaImage::from_fn(width, height, |x, y| {
            let page_y = y + scroll;
            let block = if page_y % 41 < 5 { 210 } else { 70 };
            Rgba([block, ((x / 11) % 8) as u8 * 24, (page_y / 9) as u8, 255])
        })
    };
    let first = page(0);
    let second = page(54);
    let step = find_scroll_step_relaxed(&first, &second, None, None)
        .expect("relaxed matcher finds the true scroll");
    assert!((step.delta as i32 - 54).abs() <= 1);
}

#[test]
fn tolerates_fixed_browser_header_and_dynamic_pixels() {
    let header = 14;
    let shift = 32;
    let width = 120;
    let height = 100;
    let page = |scroll: u32, timestamp: u8| {
        RgbaImage::from_fn(width, height, |x, y| {
            if y < header {
                if x == 3 && y == 3 {
                    Rgba([timestamp, 80, 120, 255])
                } else {
                    Rgba([24, 31, 46, 255])
                }
            } else {
                let page_y = y + scroll;
                Rgba([(page_y * 2) as u8, (x / 7) as u8, 180, 255])
            }
        })
    };

    let output =
        stitch_downward(&[page(0, 10), page(shift, 11)]).expect("fixed header must not fail");
    assert!((output.height() as i32 - (height + shift) as i32).abs() <= 1);
}

#[test]
fn stitches_multiple_scroll_steps_in_a_fixed_header_page() {
    let width = 140;
    let height = 110;
    let header = 18;
    let frame = |scroll: u32| {
        RgbaImage::from_fn(width, height, |x, y| {
            if y < header {
                Rgba([18, 38, 68, 255])
            } else {
                let row = y + scroll;
                Rgba([(row % 211) as u8, (x % 47) as u8, 155, 255])
            }
        })
    };

    let output = stitch_downward(&[frame(0), frame(29), frame(63), frame(91)])
        .expect("multiple scroll steps should stitch");
    assert_eq!(output.height(), height + 91);
}

#[test]
fn trims_a_fixed_footer_without_losing_scrolling_content() {
    let width = 180;
    let height = 160;
    let header = 16;
    let footer = 30;
    let frame = |scroll: u32| {
        RgbaImage::from_fn(width, height, |x, y| {
            if y < header {
                return Rgba([20, 34, 58, 255]);
            }
            if y >= height - footer {
                let marker = ((x / 9) % 7) as u8 * 21;
                return Rgba([marker, 52, 82, 255]);
            }
            let page_y = y + scroll;
            Rgba([
                (page_y.wrapping_mul(7) % 251) as u8,
                (x / 5) as u8,
                (page_y / 3) as u8,
                255,
            ])
        })
    };

    let output = stitch_downward(&[frame(0), frame(24), frame(48)])
        .expect("fixed footer should not prevent stitching");
    assert_eq!(output.height(), height + 48);
    assert_eq!(
        output.get_pixel(0, output.height() - 1),
        frame(48).get_pixel(0, height - 1)
    );
}

#[test]
fn finishing_after_external_confirmation_appends_each_row_once() {
    let frame = |offset| RgbaImage::from_fn(100, 100, |_, y| Rgba([(y + offset) as u8, 2, 3, 255]));
    let mut stitcher = ScrollStitcher::new(frame(0));
    let next = frame(60);
    assert!(!stitcher.push(next.clone()));
    assert!(!stitcher.push(next.clone()));
    assert!(stitcher.append_with_delta(next.clone(), 60));
    assert!(!stitcher.append_with_delta(next, 60));
    assert_eq!(stitcher.matched_frames(), 1);
    let result = stitcher.finish().unwrap();
    assert_eq!(result.height(), 160);
    for y in 0..result.height() {
        assert_eq!(result.get_pixel(0, y).0, [y as u8, 2, 3, 255]);
    }
}

fn fixed_footer_frame(scroll: u32) -> RgbaImage {
    RgbaImage::from_fn(180, 160, |x, y| {
        if y < 16 {
            return Rgba([20, 34, 58, 255]);
        }
        if y >= 130 {
            return Rgba([((x / 9) % 7) as u8 * 21, 52, 82, 255]);
        }
        let row = y + scroll;
        Rgba([((row * 7) % 251) as u8, (x / 5) as u8, (row / 3) as u8, 255])
    })
}

#[test]
fn recovered_frames_keep_sticky_footer_once_and_reject_impossible_deltas() {
    let first_frame = fixed_footer_frame(0);
    let mut stitcher = ScrollStitcher::new(first_frame.clone());
    assert!(stitcher.append_with_delta(fixed_footer_frame(24), 24));
    assert!(!stitcher.push(fixed_footer_frame(48)));
    assert!(stitcher.push(fixed_footer_frame(72)));
    assert_eq!(stitcher.output_height(), 232);
    assert!(!stitcher.append_with_delta(fixed_footer_frame(210), 138));
    let result = stitcher.finish().unwrap();
    assert_eq!(result.height(), 232);
    for y in 0..232 {
        let expected = if y < 130 {
            *first_frame.get_pixel(0, y)
        } else if y < 202 {
            Rgba([((y * 7) % 251) as u8, 0, (y / 3) as u8, 255])
        } else {
            Rgba([0, 52, 82, 255])
        };
        assert_eq!(*result.get_pixel(0, y), expected, "row {y}");
    }
}

#[test]
fn a_late_footer_detection_trims_only_the_latest_output_tail() {
    let mut stitcher = ScrollStitcher::new(fixed_footer_frame(0));
    assert!(stitcher.append_step(
        Edge::Bottom,
        fixed_footer_frame(24).into(),
        ScrollStep {
            top_trim: 16,
            delta: 24,
            bottom_trim: 0,
            score: 0.0
        },
    ));
    let preserved_prefix = stitcher.output.make_contiguous()[..154 * 180 * 4].to_vec();
    assert!(stitcher.append_with_delta(fixed_footer_frame(48), 24));
    let result = stitcher.finish().unwrap();
    assert_eq!(result.height(), 208);
    assert_eq!(
        &result.as_raw()[..preserved_prefix.len()],
        &preserved_prefix
    );
}

#[test]
fn keeps_a_detected_footer_trimmed_when_its_dynamic_edge_changes() {
    let width = 180;
    let height = 160;
    let footer = 30;
    let frame = |scroll: u32, phase: u8| {
        RgbaImage::from_fn(width, height, |x, y| {
            if y >= height - footer {
                if y == height - footer && x < 16 {
                    return Rgba([phase, 52, 82, 255]);
                }
                return Rgba([((x / 9) % 7) as u8 * 21, 52, 82, 255]);
            }
            let page_y = y + scroll;
            Rgba([
                (page_y.wrapping_mul(7) % 251) as u8,
                (x / 5) as u8,
                (page_y / 3) as u8,
                255,
            ])
        })
    };

    let output = stitch_downward(&[frame(0, 1), frame(24, 1), frame(48, 190)])
        .expect("a changing footer edge must not corrupt stitched content");
    assert_eq!(output.height(), height + 48);
    assert_eq!(output.get_pixel(0, 135), frame(48, 190).get_pixel(0, 87));
}

#[test]
fn a_non_scrolling_capture_returns_the_original_viewport() {
    let first = RgbaImage::from_fn(120, 180, |x, y| {
        Rgba([(y / 3) as u8, (x / 5) as u8, 90, 255])
    });
    let mut stitcher = ScrollStitcher::new(first.clone());
    assert!(!stitcher.push(first.clone()));
    assert!(!stitcher.push(first.clone()));
    let output = stitcher.finish().expect("static frames are a valid result");
    assert_eq!(output.dimensions(), first.dimensions());
    assert_eq!(output, first);
}

#[test]
fn upward_bounce_does_not_duplicate_the_last_card_or_drop_the_pending_tail() {
    let page = RgbaImage::from_fn(160, 450, |x, y| {
        let ink = if y % 73 < 24 { (x + y * 7) as u8 } else { 245 };
        Rgba([ink, (y / 73) as u8 * 30, 90, 255])
    });
    let viewport = |offset| image::imageops::crop_imm(&page, 0, offset, 160, 200).to_image();
    let mut stitcher = ScrollStitcher::new(viewport(0));
    for offset in [64, 128, 192, 250, 230, 250, 250] {
        stitcher.push(viewport(offset));
    }
    assert_eq!(stitcher.finish().unwrap(), page);
    assert_eq!(
        scanline_translation(&viewport(250), &viewport(230)),
        Some(-20)
    );
    let mut tail = ScrollStitcher::new(viewport(250));
    assert!(!tail.append_with_delta(viewport(230), 20));
}

#[test]
fn avoids_periodic_card_misalignment() {
    let width = 180;
    let height = 260;
    let header = 42;
    let frame = |scroll: u32| {
        RgbaImage::from_fn(width, height, |x, y| {
            if y < header {
                return Rgba([20, 34, 58, 255]);
            }
            let page_y = y + scroll;
            let card = page_y / 120;
            let within_card = page_y % 120;
            let marker = if within_card < 24 {
                (card as u8).wrapping_mul(47)
            } else {
                ((within_card / 6) as u8).wrapping_mul(13)
            };
            Rgba([marker, (x / 9) as u8, 170, 255])
        })
    };

    let output = stitch_downward(&[frame(0), frame(108)])
        .expect("periodic cards should align by unique card markers");
    assert_eq!(output.height(), height + 108);
}

#[test]
fn skips_an_unmatched_frame_and_continues() {
    let page =
        |offset: u32| RgbaImage::from_fn(100, 100, |_, y| Rgba([(offset + y) as u8, 40, 80, 255]));
    let unrelated = RgbaImage::from_fn(100, 100, |x, y| {
        Rgba([(x * 3) as u8, (y * 5) as u8, 10, 255])
    });

    let output = stitch_downward(&[page(0), unrelated, page(24)])
        .expect("later valid frame should still be stitched");
    assert_eq!(output.height(), 124);
}

#[test]
fn ignores_animation_without_vertical_scroll() {
    let frame = |timestamp: u8| {
        RgbaImage::from_fn(180, 220, |x, y| {
            let glyph = ((x / 7 + y / 13) % 5) as u8;
            let changed = if x < 4 && y < 4 { timestamp } else { 0 };
            Rgba([
                34_u8.saturating_add(glyph * 18).saturating_add(changed),
                (y / 3) as u8,
                (x / 5) as u8,
                255,
            ])
        })
    };
    let first = frame(10);
    let second = frame(190);
    let mut stitcher = ScrollStitcher::new(first);
    assert!(!stitcher.push(second));
    assert_eq!(stitcher.current_frame().height(), 220);
}

#[test]
fn ignores_a_one_pixel_repaint_as_scroll() {
    let first = RgbaImage::from_fn(180, 220, |x, y| {
        let mut value = u64::from(y).wrapping_add(0x9E37_79B9_7F4A_7C15);
        value = (value ^ (value >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        value ^= u64::from(x).wrapping_mul(0x94D0_49BB_1331_11EB);
        Rgba([value as u8, (value >> 8) as u8, (value >> 16) as u8, 255])
    });
    let one_pixel_shift = RgbaImage::from_fn(180, 220, |x, y| {
        let source_y = y.saturating_add(1).min(219);
        let mut value = u64::from(source_y).wrapping_add(0x9E37_79B9_7F4A_7C15);
        value = (value ^ (value >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        value ^= u64::from(x).wrapping_mul(0x94D0_49BB_1331_11EB);
        Rgba([value as u8, (value >> 8) as u8, (value >> 16) as u8, 255])
    });
    let mut stitcher = ScrollStitcher::new(first.clone());
    assert!(
        !stitcher.push(one_pixel_shift),
        "one-pixel repaint matched as {:?}",
        stitcher.last_match()
    );
    assert_eq!(
        stitcher.finish().expect("static capture").dimensions(),
        first.dimensions()
    );
}

#[test]
fn requires_a_second_frame_before_committing_a_scroll_step() {
    let page = |scroll: u32| {
        RgbaImage::from_fn(180, 220, |x, y| {
            let page_y = y + scroll;
            let mut value = u64::from(page_y).wrapping_add(0x9E37_79B9_7F4A_7C15);
            value = (value ^ (value >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            value ^= u64::from(x).wrapping_mul(0x94D0_49BB_1331_11EB);
            Rgba([value as u8, (value >> 8) as u8, (value >> 16) as u8, 255])
        })
    };
    let mut stitcher = ScrollStitcher::new(page(0));
    assert!(!stitcher.push(page(12)));
    assert_eq!(stitcher.matched_frames(), 0);
    assert!(stitcher.push(page(24)));
    assert_eq!(stitcher.matched_frames(), 2);
    let output = stitcher.finish().expect("confirmed scroll stitches");
    assert_eq!(output.height(), 244);
}

#[test]
fn finish_seals_a_verified_pending_tail() {
    let page = |scroll: u32| {
        RgbaImage::from_fn(180, 220, |x, y| {
            let page_y = y + scroll;
            let mut value = u64::from(page_y).wrapping_add(0x9E37_79B9_7F4A_7C15);
            value = (value ^ (value >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            value ^= u64::from(x).wrapping_mul(0x94D0_49BB_1331_11EB);
            Rgba([value as u8, (value >> 8) as u8, (value >> 16) as u8, 255])
        })
    };
    let mut stitcher = ScrollStitcher::new(page(0));
    assert!(!stitcher.push(page(32)));
    assert_eq!(stitcher.matched_frames(), 0);

    let output = stitcher.finish().expect("pending final frame is sealed");
    assert_eq!(output.height(), 252);
}

#[test]
fn preview_is_bounded_and_does_not_consume_the_stitcher() {
    let frame = RgbaImage::from_fn(240, 320, |x, y| {
        Rgba([(x % 255) as u8, (y % 255) as u8, 130, 255])
    });
    let stitcher = ScrollStitcher::new(frame);
    let preview = stitcher.preview(120, 80).expect("preview renders");
    assert!(preview.width() <= 120);
    assert!(preview.height() <= 80);
    assert_eq!(
        stitcher
            .finish()
            .expect("stitcher remains valid")
            .dimensions(),
        (240, 320)
    );
}

#[test]
fn wrapped_growth_preserves_logical_row_order_and_is_atomic_at_limit() {
    let mut session = ScrollStitcher::with_output_budget(document_page(180), 192 * 4 * 420);
    let bytes = session.output.len();
    session.output.shrink_to_fit();
    session.output.rotate_right(192 * 4 * 17);
    assert!(!session.output.as_slices().1.is_empty());
    let expected: Vec<_> = session.output.iter().copied().collect();
    assert!(session.reserve_appended_rows(1));
    assert!(session.output.capacity() > bytes);
    assert!(session.output.as_slices().1.is_empty());
    assert!(!session.reserve_appended_rows(421));
    assert_eq!(session.output, expected);
}

#[test]
fn byte_budget_stops_before_growing_the_buffer_past_the_limit() {
    let page = |offset| RgbaImage::from_fn(100, 100, |_, y| Rgba([(y + offset) as u8, 0, 0, 255]));
    let budget = 140 * 100 * 4;
    let mut stitcher = ScrollStitcher::with_output_budget(page(0), budget);
    assert!(stitcher.append_with_delta(page(24), 24));
    assert!(!stitcher.reached_output_limit());
    assert!(!stitcher.append_with_delta(page(44), 20));
    assert!(stitcher.reached_output_limit());
    assert!(stitcher.output.capacity() <= budget);
    let full_preview = stitcher.preview(100, 140).unwrap();
    assert_eq!(full_preview.height(), 124);
    let result = stitcher.finish().unwrap();
    assert_eq!(result, full_preview);
    assert_eq!(result.get_pixel(0, 123).0, [123, 0, 0, 255]);
}

#[test]
fn expected_delta_guides_a_large_scroll() {
    let width = 240;
    let height = 360;
    let expected = 132;
    let page = |scroll: u32| {
        RgbaImage::from_fn(width, height, |x, y| {
            let page_y = y + scroll;
            let row = page_y.wrapping_mul(0x9E37_79B9).rotate_left(13);
            let column = x.wrapping_mul(0x85EB_CA77).rotate_left(7);
            Rgba([
                (row ^ column) as u8,
                ((row >> 8) ^ column) as u8,
                (page_y / 5) as u8,
                255,
            ])
        })
    };
    let mut stitcher = ScrollStitcher::new(page(0));
    stitcher.set_expected_delta(-(expected as i32));
    assert!(!stitcher.push(page(expected)));
    stitcher.set_expected_delta(-(expected as i32));
    assert!(stitcher.push(page(expected * 2)));
    assert!(stitcher
        .last_match()
        .is_some_and(|(delta, _)| delta == expected));
    assert_eq!(
        stitcher
            .finish()
            .expect("expected scroll stitches")
            .height(),
        height + expected * 2
    );
}

#[test]
fn expected_travel_recovers_a_shallow_low_overlap_step() {
    let width = 240;
    let height = 360;
    let expected = 280;
    let page = |scroll: u32| {
        RgbaImage::from_fn(width, height, |x, y| {
            let page_y = y + scroll;
            let row = page_y.wrapping_mul(0x9E37_79B9).rotate_left(13);
            let column = x.wrapping_mul(0x85EB_CA77).rotate_left(7);
            let value = row ^ column ^ (page_y / 7);
            Rgba([value as u8, (value >> 8) as u8, (value >> 16) as u8, 255])
        })
    };
    let first = page(0);
    let second = page(expected);
    assert!(minimum_overlap(height) < height - expected);
    let step = find_expected_low_overlap_step(&first, &second, Some(expected), None)
        .expect("expected travel should recover the shallow overlap");
    assert_eq!(step.delta, expected);
}

#[test]
fn can_resynchronize_after_a_large_unmatched_jump() {
    let mut random = 0x1234_5678_u32;
    let unrelated = RgbaImage::from_fn(120, 160, |x, y| {
        random ^= random << 13;
        random ^= random >> 17;
        random ^= random << 5;
        let noise = (random as u8).wrapping_add((x * 17 + y * 31) as u8);
        Rgba([noise, noise.wrapping_mul(3), (x / 4) as u8, 255])
    });
    let page = |offset: u32| {
        RgbaImage::from_fn(120, 160, |x, y| {
            Rgba([
                ((offset + y) * 3) as u8,
                ((x / 5) as u8).wrapping_mul(17),
                90,
                255,
            ])
        })
    };
    let mut stitcher = ScrollStitcher::new(page(0));
    assert!(!stitcher.push(unrelated));
    assert!(stitcher.resync(page(220)));
    assert_eq!(stitcher.resynchronizations(), 1);
    assert!(!stitcher.push(page(250)));
    assert!(stitcher.push(page(280)));
    assert_eq!(
        stitcher.finish().expect("stitch after resync").height(),
        220
    );
}

#[test]
fn appends_a_vision_confirmed_thin_overlap() {
    let page = |offset: u32| {
        RgbaImage::from_fn(64, 120, |x, y| {
            Rgba([((offset + y) * 3) as u8, (x * 5) as u8, 90, 255])
        })
    };
    let mut stitcher = ScrollStitcher::new(page(0));
    assert!(stitcher.append_with_delta(page(100), 100));
    assert_eq!(stitcher.matched_frames(), 1);
    assert_eq!(stitcher.finish().expect("forced append").height(), 220);
}

#[test]
fn a_gap_cannot_splice_unrelated_rows_before_the_user_scrolls_back() {
    let page = document_page(1400);
    let frame = |y| image::imageops::crop_imm(&page, 0, y, 192, 200).to_image();
    let mut stitcher = ScrollStitcher::new(frame(0));
    for y in [80, 160, 840, 905, 970, 1040, 1120] {
        stitcher.push(frame(y));
    }
    assert_eq!(stitcher.output_height(), 360);
    assert!(stitcher.resynchronizations() > 0);
    for y in [
        80, 160, 240, 320, 400, 480, 560, 640, 720, 800, 880, 960, 1040, 1120, 1200,
    ] {
        stitcher.push(frame(y));
    }
    assert_eq!(stitcher.resynchronizations(), 0);
    assert!(stitcher.finish().unwrap() == page);
}

#[test]
fn recovers_later_motion_after_consecutive_frames_miss_the_old_anchor() {
    let width = 240;
    let height = 300;
    let page = |scroll: u32, phase: u8| {
        RgbaImage::from_fn(width, height, |x, y| {
            let page_y = y + scroll;
            let mut value = u64::from(page_y).wrapping_add(0x9E37_79B9_7F4A_7C15);
            value = (value ^ (value >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            value = (value ^ (value >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
            value ^= value >> 31;
            value ^= u64::from(x).wrapping_mul(0x9E37_79B9);
            if x < 3 && y < 3 {
                value ^= u64::from(phase).wrapping_mul(0xD6E8_FEB8_6659_FD93);
            }
            Rgba([value as u8, (value >> 8) as u8, (value >> 16) as u8, 255])
        })
    };

    let first = page(0, 0);
    let jumped = page(620, 1);
    assert_eq!(scanline_translation(&first, &jumped), None);
    assert!(alignment::patch_step(&first, &jumped, None).is_none());
    let mut stitcher = ScrollStitcher::new(first);
    assert!(!stitcher.push(jumped));
    assert!(!stitcher.push(page(640, 2)));
    assert!(!stitcher.push(page(660, 3)));
    assert_eq!(
        stitcher.resynchronizations(),
        1,
        "a non-overlapping initial jump must report the gap"
    );
    assert!(!stitcher.push(page(690, 4)));
    assert!(!stitcher.push(page(720, 5)));
    assert_eq!(stitcher.output_height(), height);
    assert!(!stitcher.push(page(30, 6)));
    assert!(stitcher.push(page(60, 7)));
    assert_eq!(stitcher.resynchronizations(), 0);

    let output = stitcher.finish().expect("later frames recover");
    assert_eq!(output.height(), height + 60);
}

#[test]
#[ignore = "uses real browser screenshots supplied through ETCH_STITCH_TEST_FRAMES"]
fn stitches_real_browser_frames_from_environment() {
    let paths = std::env::var("ETCH_STITCH_TEST_FRAMES")
        .expect("set ETCH_STITCH_TEST_FRAMES to comma-separated image paths");
    // Stream long replays instead of keeping every uncompressed frame.
    let mut frames = paths.split(',').map(|path| {
        let bytes = std::fs::read(path).expect("read browser frame");
        image::load_from_memory(&bytes)
            .expect("decode browser frame")
            .into_rgba8()
    });
    let first = frames.next().expect("initial viewport");
    let initial_height = first.height();
    let expected_delta = std::env::var("ETCH_STITCH_EXPECTED_DELTA")
        .ok()
        .and_then(|value| value.parse::<u32>().ok());
    let mut stitcher = ScrollStitcher::new(first);
    for frame in frames {
        if let Some(expected_delta) = expected_delta {
            stitcher.set_expected_delta(expected_delta as i32);
        }
        stitcher.push(frame);
    }
    let output = stitcher
        .finish()
        .expect("real browser frames should stitch");
    assert!(output.height() > initial_height);
    if let Ok(path) = std::env::var("ETCH_STITCH_REFERENCE") {
        let expected = image::open(path).unwrap().to_rgba8();
        assert_eq!(output.dimensions(), expected.dimensions());
        for (i, (a, b)) in output.rows().zip(expected.rows()).enumerate() {
            assert!(a.eq(b), "first different row: {i}");
        }
    }
    if let Ok(result_path) = std::env::var("ETCH_STITCH_TEST_OUTPUT") {
        output.save(result_path).expect("save stitched output");
    }
}

#[test]
#[ignore = "manual performance regression for a Retina-sized browser viewport"]
fn benchmark_large_frame_matching() {
    let width = 1_600;
    let height = 1_200;
    let frame = |scroll: u32| {
        RgbaImage::from_fn(width, height, |x, y| {
            let page_y = y + scroll;
            let row = page_y.wrapping_mul(0x9E37_79B9).rotate_left(13);
            let column = x.wrapping_mul(0x85EB_CA77).rotate_left(7);
            let value = row ^ column ^ (page_y / 7);
            Rgba([value as u8, (value >> 8) as u8, (value >> 16) as u8, 255])
        })
    };
    let mut stitcher = ScrollStitcher::new(frame(0));
    let first_scroll = frame(180);
    let second_scroll = frame(360);
    let started = std::time::Instant::now();
    assert!(!stitcher.push(first_scroll));
    assert!(stitcher.push(second_scroll));
    assert_eq!(stitcher.output_height(), 1_560);
    eprintln!("1600x1200 two-frame match: {:?}", started.elapsed());
}

#[test]
fn a_partial_refresh_anywhere_along_the_new_edge_cannot_advance_it() {
    let page = document_page(720);
    let crop = |y| image::imageops::crop_imm(&page, 0, y, 192, 600).to_image();
    for (from, to, top, depth) in [
        (0, 120, 508, 92),
        (120, 0, 0, 92),
        (0, 120, 576, 24),
        (120, 0, 0, 24),
    ] {
        for left in [0, 19, 48, 72, 101, 136] {
            let a = crop(from);
            let b = crop(to);
            let mut partial = b.clone();
            for y in top..top + depth {
                for x in left..left + 56 {
                    partial.put_pixel(x, y, *a.get_pixel(x, y));
                }
            }
            let mut stitcher = ScrollStitcher::new(a);
            let delta = to as i32 - from as i32;
            assert_eq!(
                stitcher.match_frame(partial.clone()),
                FrameMatch::Unchanged,
                "x={left} dy={delta}"
            );
            assert!(!stitcher.append_signed(partial, delta));
            stitcher.push(b);
            assert!(stitcher.finish().unwrap() == page);
        }
    }
}

#[test]
fn generated_paths_match_the_union_of_all_reachable_viewports() {
    // Small deterministic walks on different raster sizes. A unit of four
    // pixels is the minimum deliberate motion, including at the endpoints.
    for (w, h) in [(65, 172), (237, 112), (108, 220)] {
        let page = RgbaImage::from_fn(w, 9 * h, |x, y| {
            let n = y.wrapping_mul(0x9e37_79b9) ^ x.wrapping_mul(0x85eb_ca77);
            Rgba([n as u8, (n >> 16) as u8, (n >> 24) as u8, 255])
        });
        let view = |y| image::imageops::crop_imm(&page, 0, y, w, h).to_image();
        for seed in 1..=4 {
            let mut state = seed * 7919_u32;
            let mut y = 4 * h;
            let (mut start, mut end) = (y, y);
            let mut stitcher = ScrollStitcher::new(view(y));
            for i in 0..48 {
                state = state.wrapping_mul(1664525).wrapping_add(1013904223);
                let distance = 4 * (state % (h / 6));
                y = match i % 12 {
                    0 => y,
                    1 => start,
                    2 => end,
                    _ if state & (1 << 29) != 0 => y.saturating_sub(distance),
                    _ => (y + distance).min(8 * h),
                };
                start = start.min(y);
                end = end.max(y);
                stitcher.set_expected_delta(state as i32);
                stitcher.push(view(y));
                if end > start && i % 7 == 0 {
                    // Force the lazy history to outlive both prepends and appends.
                    let _ = stitcher.already_captured(&view(start));
                }
            }
            assert_eq!(stitcher.resynchronizations(), 0);
            let actual = stitcher.finish().unwrap();
            let expected =
                image::imageops::crop_imm(&page, 0, start, w, h + end - start).to_image();
            assert!(
                actual == expected,
                "{w}x{h}, seed={seed}, got {} rows, expected {}",
                actual.height(),
                expected.height()
            );
        }
    }
}

#[test]
fn a_gap_is_reported_even_with_a_pending_tail_and_recovers_at_either_end() {
    let page = document_page(1600);
    let view = |y| image::imageops::crop_imm(&page, 0, y, 192, 200).to_image();
    for (start, end) in [(0, 80), (80, 0)] {
        let mut stitcher = ScrollStitcher::new(view(start));
        assert_eq!(stitcher.match_frame(view(end)), FrameMatch::Pending);
        assert_eq!(stitcher.match_frame(view(900)), FrameMatch::Unmatched);
        assert_eq!(stitcher.match_frame(view(980)), FrameMatch::Unmatched);
        assert_eq!(stitcher.match_frame(view(1060)), FrameMatch::LostOverlap);
        assert_eq!(stitcher.match_frame(view(40)), FrameMatch::Unchanged);
        assert_eq!(stitcher.resynchronizations(), 0);
        assert!(
            stitcher.finish().unwrap()
                == image::imageops::crop_imm(&page, 0, 0, 192, 280).to_image()
        );
    }
}

#[test]
fn identical_card_templates_cannot_hide_disagreeing_identifiers() {
    let frame = |offset: u32| {
        RgbaImage::from_fn(480, 440, |x, y| {
            let row = y + offset;
            let v = match row % 76 {
                5..=25 if x < 380 => ((x * 13 + row % 76 * 5) % 150) as u8,
                40..=62 if (180..210).contains(&x) => {
                    if (row / 76 + x + row % 76).is_multiple_of(2) {
                        0
                    } else {
                        244
                    }
                }
                _ => 248,
            };
            Rgba([v, v, v, 255])
        })
    };
    let old = frame(0);
    let far = frame(76 * 9 + 32);
    // A template alone can give a high structural score at a different record.
    // Recovery proposals from either direction must pass the same proof.
    assert!(verify_step(&old, &far, 32, Evidence::Estimate(0.99)).is_none());
    assert!(verify_step(&old, &frame(32), 32, Evidence::Estimate(0.99)).is_some());
}

#[test]
fn scaled_preview_matches_reference_across_wrapped_rows() {
    let mut session = ScrollStitcher::new(document_page(317));
    session.output.rotate_right(87 * 192 * 4);
    let pixels: Vec<_> = session.output.iter().copied().collect();
    for (w, h) in [(1, 2), (115, 190), (191, 316), (192, 317)] {
        let preview = session.preview(w, h).unwrap();
        for (x, y, px) in preview.enumerate_pixels() {
            let sample = |v: u32, n: u32, limit: u32| {
                [1, 3].map(|q| ((4 * v + q) * n / (4 * limit)) as usize)
            };
            let mut sums = [0u16; 4];
            for sy in sample(y, 317, preview.height()) {
                for sx in sample(x, 192, preview.width()) {
                    for (channel, sum) in sums.iter_mut().enumerate() {
                        *sum += u16::from(pixels[4 * (sy * 192 + sx) + channel]);
                    }
                }
            }
            assert_eq!(px.0, sums.map(|s| (s / 4) as u8));
        }
    }
}

#[test]
fn color_rounding_cannot_double_a_short_final_step() {
    // A few unchanged rows agree on a larger displacement. Most rows have
    // moved by 48 px but have no bit-exact match after color conversion.
    let page = RgbaImage::from_fn(256, 976, |x, y| {
        let v = (x.wrapping_mul(17) + y.wrapping_mul(73)) % 241;
        let ink = if (x ^ (y * 31)) % 19 < 7 { 24 } else { 208 };
        Rgba([ink, ink, (v / 2 + 32) as u8, 255])
    });
    let crop = |offset| image::imageops::crop_imm(&page, 0, offset, 256, 800).to_image();
    let first = crop(0);
    let middle = crop(128);
    let mut last = crop(176);
    for p in last.pixels_mut() {
        p[0] += 1;
    }
    for y in [12, 95, 146, 211, 289, 374, 462, 531, 603, 658] {
        for x in 0..256 {
            last.put_pixel(x, y, *middle.get_pixel(x, y + 96));
        }
    }
    assert_eq!(scanline_translation(&middle, &last), Some(48));
    assert_eq!(scanline_translation(&last, &middle), Some(-48));
    let mut s = ScrollStitcher::new(first);
    s.push(middle);
    assert!(s.push(last));
    assert_eq!(s.finish().unwrap().height(), 976);
}
