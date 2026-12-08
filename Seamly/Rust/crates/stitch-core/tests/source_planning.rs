use stitch_core::{FrameView, FrozenPlan, OrderStrategy, PlanError, plan_source};

/// Photos: picker order carries no meaning, so any continuous chain is acceptable.
fn plan_photos(frames: &[FrameView<'_>]) -> Result<FrozenPlan, PlanError> {
    plan_source(frames, OrderStrategy::AnyChain)
}

const WIDTH: usize = 32;
const HEIGHT: usize = 96;

fn frame(first_row: usize, salt: u32) -> Vec<u8> {
    let mut data = Vec::new();
    for y in first_row..first_row + HEIGHT {
        for x in 0..WIDTH {
            let mut v = (y * WIDTH + x) as u32 ^ salt;
            v = (v ^ (v >> 16)).wrapping_mul(0x45d9f3b);
            v = (v ^ (v >> 16)).wrapping_mul(0x45d9f3b);
            let luma = (v ^ (v >> 16)) as u8;
            data.extend([luma, luma, luma, 255]);
        }
    }
    data
}

fn plan(frames: &[Vec<u8>]) -> Result<FrozenPlan, PlanError> {
    plan_with(frames, OrderStrategy::AnyChain)
}

fn plan_with(frames: &[Vec<u8>], strategy: OrderStrategy) -> Result<FrozenPlan, PlanError> {
    let views: Vec<_> = frames
        .iter()
        .map(|f| FrameView::new(f, WIDTH as u32, HEIGHT as u32, WIDTH * 4).unwrap())
        .collect();
    plan_source(&views, strategy)
}

#[test]
fn shuffled_nontransitive_overlap_recovers_order() {
    let result = plan(&[frame(110, 0), frame(0, 0), frame(55, 0)]).unwrap();
    assert_eq!(result.ordered_input_indices, [1, 2, 0]);
    assert!(!result.order_assumed);
    assert_eq!(
        result
            .seams
            .iter()
            .map(|s| (s.from_index, s.dx, s.dy, s.is_low_confidence))
            .collect::<Vec<_>>(),
        [(0, 0, 55, false), (1, 0, 55, false)]
    );
}

#[test]
fn picker_order_chain_keeps_every_input() {
    let result = plan(&[frame(0, 0), frame(55, 0), frame(110, 0)]).unwrap();
    assert_eq!(result.ordered_input_indices, [0, 1, 2]);
    assert_eq!(result.seams.len(), 2);
}

#[test]
fn oversized_automatic_bars_do_not_prevent_a_connected_plan() {
    const STATIC_ROWS: usize = 64;
    const FRAME_ROWS: usize = 128;
    let with_toolbar = |start| {
        let mut image = vec![128; STATIC_ROWS * WIDTH * 4];
        for alpha in image.iter_mut().skip(3).step_by(4) {
            *alpha = 255;
        }
        image.extend_from_slice(&frame(STATIC_ROWS + start, 0)[..STATIC_ROWS * WIDTH * 4]);
        image
    };
    let frames = [with_toolbar(0), with_toolbar(20)];
    let inputs = frames
        .each_ref()
        .map(|image| FrameView::new(image, WIDTH as u32, FRAME_ROWS as u32, WIDTH * 4).unwrap());
    let result = plan_photos(&inputs).unwrap();
    assert_eq!(result.seams[0].dy, 20);
    assert!(
        result
            .automatic_bars
            .iter()
            .all(|bar| bar.top + bar.bottom <= 64)
    );
}

#[test]
fn continuous_noisy_join_is_flagged_for_review() {
    // Half of the second image is independent noise; the common scroll still
    // provides a direction and 76 rows of overlap.
    let noisy = frame(20, 0)
        .into_iter()
        .zip(frame(20, 878))
        .map(|(content, noise)| ((u16::from(content) + u16::from(noise)) / 2) as u8)
        .collect();
    let result = plan(&[frame(0, 0), noisy]).unwrap();
    assert_eq!(result.ordered_input_indices, [0, 1]);
    assert_eq!(result.seams[0].dy, 20);
    assert!(result.seams[0].is_low_confidence);
}

fn repeated_strip() -> Vec<u8> {
    // Three crops of the same 8-pixel-wide strip. Repeated tiles give recovery
    // a plausible shortcut, but its resulting adjacency fails the overlap check.
    let tiles = [1u32, 1, 0, 3, 0, 3, 1, 0, 3, 0, 0, 1, 2, 1];
    let mut strip = Vec::new();
    for tile in tiles {
        for pixel in 0..64 {
            let seed = (tile * 64 + pixel).wrapping_mul(0x45d9f3b);
            let value = (seed ^ (seed >> 16)).wrapping_mul(0x45d9f3b) as u8;
            strip.extend([value, value, value, 255]);
        }
    }
    strip
}

#[test]
fn repeated_content_keeps_a_valid_picker_order_and_marks_the_fallback() {
    let strip = repeated_strip();
    let inputs: Vec<_> = [0, 32, 64]
        .map(|row| FrameView::new(&strip[row * 32..], 8, 48, 32).unwrap())
        .into();
    let result = plan_photos(&inputs).unwrap();
    assert!(result.order_assumed);
    assert_eq!(result.ordered_input_indices, [0, 1, 2]);
    assert_eq!(
        result.seams.iter().map(|s| s.dy).collect::<Vec<_>>(),
        [32, 32]
    );
}

#[test]
fn isolated_third_image_fails_after_picker_order_fallback() {
    assert_eq!(
        plan(&[frame(0, 0), frame(55, 0), frame(3, 182192)]).unwrap_err(),
        PlanError::DisconnectedSet
    );
}

#[test]
fn at_least_two_inputs_required() {
    assert_eq!(
        plan(&[frame(0, 0)]).unwrap_err(),
        PlanError::InsufficientInputs
    );
}

#[cfg(target_os = "macos")]
mod support;

#[cfg(target_os = "macos")]
#[test]
#[ignore = "requires the downloaded Screenshots3 fixtures and macOS Swift"]
fn collapsing_toolbar_and_low_confidence_join_match_swift_at_full_resolution() {
    let data: Vec<_> = (1863..=1867).map(support::screenshot3).collect();
    let views: Vec<_> = data
        .iter()
        .map(|f| FrameView::new(f, 1320, 2868, 5280).unwrap())
        .collect();
    let result = plan_photos(&views).unwrap();
    assert_eq!(result.ordered_input_indices, [0, 1, 2, 3, 4]);
    assert!(!result.order_assumed);
    // Frozen by the app's StitchAssembler.freezeGeometry (delta 16). The
    // coarse Swift planner emits 1864 and 1636 for the two middle joins.
    assert_eq!(
        result.seams.iter().map(|s| s.dy).collect::<Vec<_>>(),
        [1873, 1863, 1635, 1201]
    );
    let expected_confidence = [0.16031957, 0.56160164, 0.73066363, 0.99248874];
    for (i, s) in result.seams.iter().enumerate() {
        assert_eq!(
            (s.from_index, s.dx, s.is_low_confidence),
            (i as u32, 0, i == 0)
        );
        assert!((s.confidence - expected_confidence[i]).abs() < 1e-5);
    }
    let expected = [
        (193, 431, 0.96453428, 1.),
        (202, 166, 1., 1.),
        (193, 166, 0.96453428, 0.98273718),
        (193, 166, 0.96453428, 0.99659864),
        (193, 166, 0.99659864, 0.98273718),
    ];
    assert_eq!(result.automatic_bars.len(), expected.len());
    for bar in result.automatic_bars {
        let (top, bottom, tc, bc) = expected[bar.input_index as usize];
        assert_eq!((bar.top, bar.bottom), (top, bottom));
        assert!(
            (bar.top_confidence - tc).abs() < 1e-6 && (bar.bottom_confidence - bc).abs() < 1e-6
        );
    }
}

#[test]
fn shuffled_repeated_strip_still_has_a_continuous_chain() {
    let strip = repeated_strip();
    for rows in [
        [0, 64, 32],
        [32, 0, 64],
        [32, 64, 0],
        [64, 0, 32],
        [64, 32, 0],
    ] {
        let inputs = rows.map(|row| FrameView::new(&strip[row * 32..], 8, 48, 32).unwrap());
        let result = plan_photos(&inputs).unwrap();
        assert!(!result.order_assumed);
        let mut expected = [0u32, 1, 2];
        expected.sort_by_key(|&i| rows[i as usize]);
        assert_eq!(
            result.ordered_input_indices, expected,
            "picker rows {rows:?}"
        );
        assert_eq!(
            result.seams.iter().map(|s| s.dy).collect::<Vec<_>>(),
            [32, 32]
        );
    }
}

#[test]
fn a_directional_brightness_advantage_without_shared_content_is_disconnected() {
    let mut a = frame(0, 1);
    let mut b = frame(0, 878);
    for (i, pixel) in a.chunks_exact_mut(4).enumerate() {
        let value = pixel[0] / 8 + if i / WIDTH >= HEIGHT / 2 { 168 } else { 0 };
        pixel[..3].fill(value);
    }
    for pixel in b.chunks_exact_mut(4) {
        let value = 222 + pixel[0] / 8;
        pixel[..3].fill(value);
    }
    assert_eq!(plan(&[a, b]).unwrap_err(), PlanError::DisconnectedSet);
}

#[test]
fn different_height_crops_retain_a_common_source_pixel_scale() {
    let width = 64;
    let mut strip = Vec::new();
    for pixel in 0..width * 1550 {
        let seed = (pixel as u32 ^ 19).wrapping_mul(0x45d9f3b);
        let seed = (seed ^ (seed >> 16)).wrapping_mul(0x45d9f3b);
        let value = (seed ^ (seed >> 16)) as u8;
        strip.extend([value, value, value, 255]);
    }
    for (height, dy) in [(900, 650), (450, 1100)] {
        let inputs = [
            FrameView::new(&strip, width as u32, 1350, width * 4).unwrap(),
            FrameView::new(&strip[dy * width * 4..], width as u32, height, width * 4).unwrap(),
        ];
        let p = plan_photos(&inputs).unwrap();
        assert_eq!(p.ordered_input_indices, [0, 1]);
        assert_eq!(p.seams[0].dy, dy as i32);
    }
}

#[test]
fn short_crop_with_too_few_coarse_rows_is_disconnected() {
    // Although these two crops share 16 exact source rows, the 28-pixel crop
    // has fewer than eight observations at the scale of the 7,680-pixel image.
    let width = 16;
    let mut strip = Vec::new();
    for pixel in 0..width * 7692 {
        let seed = (pixel as u32).wrapping_mul(0x45d9f3b);
        let seed = (seed ^ (seed >> 16)).wrapping_mul(0x45d9f3b);
        let value = (seed ^ (seed >> 16)) as u8;
        strip.extend([value, value, value, 255]);
    }
    let inputs = [
        FrameView::new(&strip, width as u32, 7680, width * 4).unwrap(),
        FrameView::new(&strip[7664 * width * 4..], width as u32, 28, width * 4).unwrap(),
    ];
    assert_eq!(
        plan_photos(&inputs).unwrap_err(),
        PlanError::DisconnectedSet
    );
}

#[test]
fn input_order_keeps_decode_order_even_when_recovery_would_reorder() {
    // Recovery takes a repeated-tile shortcut here; decode order is a valid chain.
    // Video trusts decode order, so it is kept and NOT marked as an assumption.
    let strip = repeated_strip();
    let inputs: Vec<_> = [0, 32, 64]
        .map(|row| FrameView::new(&strip[row * 32..], 8, 48, 32).unwrap())
        .into();
    let result = plan_source(&inputs, OrderStrategy::InputOrder).unwrap();
    assert_eq!(result.ordered_input_indices, [0, 1, 2]);
    assert!(!result.order_assumed);
    assert_eq!(
        result.seams.iter().map(|s| s.dy).collect::<Vec<_>>(),
        [32, 32]
    );
}

#[test]
fn input_order_fails_when_any_adjacent_pair_is_disconnected() {
    // Recovery would reorder this set into one chain; decode order never does.
    let shuffled = [frame(110, 0), frame(0, 0), frame(55, 0)];
    assert_eq!(
        plan_with(&shuffled, OrderStrategy::RecoverOrInputOrder)
            .unwrap()
            .ordered_input_indices,
        [1, 2, 0]
    );
    assert_eq!(
        plan_with(&shuffled, OrderStrategy::InputOrder).unwrap_err(),
        PlanError::DisconnectedSet
    );
}

/// A long scroll cut into `count` frames 55 rows apart, with the frames after
/// `gap_after` jumped 400 rows further down: no frame overlaps across the jump.
fn strip_with_a_gap(count: usize, gap_after: usize) -> Vec<Vec<u8>> {
    (0..count)
        .map(|i| frame(i * 55 + if i > gap_after { 400 } else { 0 }, 0))
        .collect()
}

#[test]
fn chain_rescue_is_consistent_across_the_twenty_frame_limit() {
    // The exhaustive chain search only fits 20 frames. Broadcast sets often
    // exceed that, so broadcast never uses it: a set the search rescues for
    // Photos must fail for broadcast at ANY size, not only above 20.
    let strip = repeated_strip();
    for rows in [[0, 64, 32], [64, 0, 32], [64, 32, 0]] {
        let rescued_only_by_search =
            rows.map(|row| FrameView::new(&strip[row * 32..], 8, 48, 32).unwrap());
        assert!(plan_source(&rescued_only_by_search, OrderStrategy::AnyChain).is_ok());
        assert_eq!(
            plan_source(&rescued_only_by_search, OrderStrategy::RecoverOrInputOrder).unwrap_err(),
            PlanError::DisconnectedSet,
            "picker rows {rows:?}"
        );
    }

    // The same broken scroll on either side of the limit fails the same way.
    for count in [19, 25] {
        let frames = strip_with_a_gap(count, count / 2);
        for strategy in [
            OrderStrategy::RecoverOrInputOrder,
            OrderStrategy::InputOrder,
        ] {
            assert_eq!(
                plan_with(&frames, strategy).unwrap_err(),
                PlanError::DisconnectedSet,
                "{count} frames, {strategy:?}"
            );
        }
    }
    assert_eq!(
        plan_with(&strip_with_a_gap(19, 9), OrderStrategy::AnyChain).unwrap_err(),
        PlanError::DisconnectedSet
    );

    // Above the limit the search cannot run, so Photos refuses the set outright
    // rather than silently planning it with a weaker method. (The picker caps at 20.)
    let connected: Vec<_> = (0..21).map(|i| frame(i * 55, 0)).collect();
    assert_eq!(
        plan_with(&connected, OrderStrategy::AnyChain).unwrap_err(),
        PlanError::InvalidInputs
    );
    assert_eq!(
        plan_with(&connected, OrderStrategy::RecoverOrInputOrder)
            .unwrap()
            .ordered_input_indices,
        (0..21).collect::<Vec<u32>>()
    );
}

// Real fixture sets, pinned to what the retired Swift `BatchStitcher` + `freezeGeometry` produced
// (Rust matched it exactly on every set below). Video recordings are pinned in the app's
// `SourcePlanningParityTests`, since decoding one needs AVFoundation and the keyframe selector.

#[cfg(target_os = "macos")]
fn plan_fixture(
    folder: &str,
    prefix: &str,
    strategy: OrderStrategy,
) -> Result<FrozenPlan, PlanError> {
    let set = support::fixture_set(folder, prefix);
    let views: Vec<_> = set
        .iter()
        .map(|f| FrameView::new(&f.bgra, f.width, f.height, f.width as usize * 4).unwrap())
        .collect();
    plan_source(&views, strategy)
}

/// Seams as `(dy, confidence, is_low_confidence)` (every `dx` is 0) and bars as
/// `(input, top, bottom, top_confidence, bottom_confidence)`.
#[cfg(target_os = "macos")]
fn assert_chain(
    plan: &FrozenPlan,
    order: &[u32],
    seams: &[(i32, f64, bool)],
    bars: &[(u32, u32, u32, f64, f64)],
) {
    assert_eq!(plan.ordered_input_indices, order);
    assert!(!plan.order_assumed);
    assert_eq!(plan.seams.len(), seams.len());
    for (i, (seam, &(dy, confidence, low))) in plan.seams.iter().zip(seams).enumerate() {
        assert_eq!(
            (seam.from_index, seam.dx, seam.dy, seam.is_low_confidence),
            (i as u32, 0, dy, low)
        );
        assert!(
            (seam.confidence - confidence).abs() < 1e-5,
            "seam {i} confidence {}",
            seam.confidence
        );
    }
    let mut actual: Vec<_> = plan.automatic_bars.iter().collect();
    actual.sort_by_key(|b| b.input_index);
    assert_eq!(actual.len(), bars.len());
    for (bar, &(input, top, bottom, tc, bc)) in actual.iter().zip(bars) {
        assert_eq!((bar.input_index, bar.top, bar.bottom), (input, top, bottom));
        assert!(
            (bar.top_confidence - tc).abs() < 1e-6 && (bar.bottom_confidence - bc).abs() < 1e-6
        );
    }
}

#[cfg(target_os = "macos")]
#[test]
#[ignore = "requires the downloaded Example fixtures and macOS Swift"]
fn example_recovers_scroll_order_from_shuffled_filenames() {
    let plan = plan_fixture("Example", "", OrderStrategy::AnyChain).unwrap();
    assert_chain(
        &plan,
        &[2, 0, 1],
        &[(1398, 0.92605999, false), (1714, 0.87435232, false)],
        &[
            (0, 242, 238, 0.75, 0.75),
            (1, 242, 238, 0.75, 0.75),
            (2, 242, 238, 0.75, 0.99681529),
        ],
    );
}

#[cfg(target_os = "macos")]
#[test]
#[ignore = "requires the downloaded Screenshots fixtures and macOS Swift"]
fn screenshots_chain_in_picker_order() {
    let plan = plan_fixture("Screenshots", "", OrderStrategy::AnyChain).unwrap();
    assert_chain(
        &plan,
        &[0, 1, 2, 3, 4, 5],
        &[
            (1325, 0.77697210, false),
            (1636, 0.94819645, false),
            (1418, 0.73883343, false),
            (1534, 0.90333323, false),
            (1535, 0.82159024, false),
        ],
        &[
            (0, 242, 238, 0.75, 0.97291275),
            (1, 242, 238, 0.75, 0.97291275),
            (2, 242, 238, 0.75, 0.97972973),
            (3, 242, 238, 0.75, 0.97811468),
            (4, 242, 238, 0.75, 0.97291275),
            (5, 242, 238, 0.75, 0.97291275),
        ],
    );
}

#[cfg(target_os = "macos")]
#[test]
#[ignore = "requires the downloaded Screenshots2 fixtures and macOS Swift"]
fn screenshots_with_a_live_clock_in_the_bar_chain() {
    let plan = plan_fixture("Screenshots2", "", OrderStrategy::AnyChain).unwrap();
    assert_chain(
        &plan,
        &[0, 1, 2, 3, 4],
        &[
            (1427, 0.81954978, false),
            (932, 0.97049749, false),
            (1530, 0.74769044, false),
            (1414, 0.64723325, false),
        ],
        &[
            (0, 377, 238, 0.75, 0.99800205),
            (1, 377, 238, 0.75, 0.99831650),
            (2, 377, 238, 0.75, 1.0),
            (3, 377, 238, 0.99056604, 0.99800205),
            (4, 377, 238, 0.75, 0.99800205),
        ],
    );
}

#[cfg(target_os = "macos")]
#[test]
#[ignore = "requires the downloaded Screenshots4 fixtures and macOS Swift"]
fn very_large_scroll_steps_still_chain() {
    let plan = plan_fixture("Screenshots4", "", OrderStrategy::AnyChain).unwrap();
    assert_chain(
        &plan,
        &[0, 1, 2, 3, 4],
        &[
            (1666, 0.88440782, false),
            (2151, 0.61279798, false),
            (1835, 0.75293881, false),
            (1543, 0.87114836, false),
        ],
        &[
            (0, 377, 238, 0.98574074, 0.99166667),
            (1, 377, 238, 0.99, 0.98825758),
            (2, 377, 238, 0.98574074, 0.98825758),
            (3, 377, 238, 0.98574074, 0.98825758),
            (4, 377, 238, 0.98574074, 0.98825758),
        ],
    );
}

#[cfg(target_os = "macos")]
#[test]
#[ignore = "requires the downloaded RealDevice fixtures and macOS Swift"]
fn youtube_broadcast_keyframes_chain_in_capture_order() {
    let plan = plan_fixture("RealDevice", "youtube", OrderStrategy::RecoverOrInputOrder).unwrap();
    assert_chain(
        &plan,
        &[0, 1, 2, 3, 4, 5],
        &[
            (744, 0.93400797, false),
            (717, 0.93938221, false),
            (726, 0.94171716, false),
            (755, 0.85762067, false),
            (721, 0.77685042, false),
        ],
        &[
            (0, 97, 126, 0.75, 0.97683694),
            (1, 97, 126, 0.75, 0.97683694),
            (2, 97, 126, 0.75, 0.97683694),
            (3, 97, 126, 0.75, 0.97683694),
            (4, 97, 126, 0.96844660, 0.99431818),
            (5, 97, 126, 0.75, 0.97683694),
        ],
    );
}

#[cfg(target_os = "macos")]
#[test]
#[ignore = "requires the downloaded RealDevice fixtures and macOS Swift"]
fn wechat_broadcast_keyframes_are_not_one_chain() {
    assert_eq!(
        plan_fixture("RealDevice", "wechat", OrderStrategy::RecoverOrInputOrder).unwrap_err(),
        PlanError::DisconnectedSet
    );
}

/// KNOWN ISSUE, ported from `RealDeviceStitchTests.cleanDownwardScrollStitchesIntoOneSegment`:
/// a clean downward scroll should plan as one chain, but these are the committed keyframes of a
/// *broken* capture with fast-flick gaps (kf00→01 ≈ 1165 px), so the set is disconnected. The
/// assertion is unchanged; it fails until a dense live-frame oracle replaces these fixtures.
/// docs/logs/2026-07-05-03-real-frame-orientation-and-signal-fix.md — do not relax it. If it
/// passes legitimately, remove `should_panic` and say so.
#[cfg(target_os = "macos")]
#[test]
#[ignore = "requires the downloaded RealDevice fixtures and macOS Swift"]
#[should_panic(expected = "one continuous chain")]
fn baidu_clean_downward_scroll_plans_as_one_chain() {
    let plan = plan_fixture("RealDevice", "baidu", OrderStrategy::RecoverOrInputOrder)
        .expect("one continuous chain");
    assert!(plan.seams.len() >= 2);
}
