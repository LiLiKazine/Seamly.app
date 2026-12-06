use stitch_core::{
    BarAnswer, BarRepair, CaptureOrientation, ChromeInsets, ChromeMeasurement, ChromeOverride,
    FrameId, JoinAnswer, JoinRepair, Keyframe, KeyframeChrome, ManifestFormat, RepairBatch,
    RepairError, SavedStitch, Seam, SegmentBreak, SegmentBreakReason, StitchId, StitchStatus,
};

const HEIGHT: i64 = 1000;

fn frame_id(n: u8) -> FrameId {
    format!("00000000-0000-4000-8000-0000000000{n:02X}")
        .parse()
        .unwrap()
}

fn keyframe(n: u8, index: i64) -> Keyframe {
    Keyframe {
        id: frame_id(n),
        filename: format!("kf-{index:04}.bgra"),
        pixel_width: 600,
        pixel_height: HEIGHT,
        index,
    }
}

fn seam(from_index: i64, dy: i64, dx: i64, confidence: f64, flagged: bool) -> Seam {
    Seam {
        from_index,
        provisional_dy: dy,
        provisional_dx: dx,
        confidence,
        is_low_confidence: flagged,
    }
}

fn automatic(frame: u8, top: i64, bottom: i64) -> KeyframeChrome {
    KeyframeChrome {
        keyframe_id: frame_id(frame),
        automatic: Some(ChromeMeasurement {
            insets: ChromeInsets { top, bottom },
            top_confidence: 0.9,
            bottom_confidence: 0.8,
        }),
        user_override: None,
    }
}

/// Four frames, a gap after frame index 2, and chrome on the first pair so bounds depend on it.
fn stitch() -> SavedStitch {
    SavedStitch {
        id: "7D5E1A0C-2B44-4F3A-9C1E-0123456789AB"
            .parse::<StitchId>()
            .unwrap(),
        manifest_format: ManifestFormat::KeyframeChromePreRelease,
        created_at: "2026-12-06T08:00:00Z".to_owned(),
        status: StitchStatus::Complete,
        device_scale: 3.0,
        orientation: CaptureOrientation::Portrait,
        color_space_name: Some("kCGColorSpaceDisplayP3".to_owned()),
        keyframes: vec![
            keyframe(1, 0),
            keyframe(2, 1),
            keyframe(3, 2),
            keyframe(4, 3),
        ],
        seams: vec![
            seam(0, 5000, 3, 0.41, true),
            seam(1, 400, -2, 0.97, false),
            seam(2, 300, 0, 0.12, true),
        ],
        segment_breaks: vec![SegmentBreak {
            after_keyframe_index: 2,
            reason: SegmentBreakReason::LostLock,
        }],
        keyframe_chrome: vec![automatic(1, 100, 50), automatic(2, 80, 120)],
        top_trim: 7,
        bottom_trim: 11,
        order_assumed: true,
    }
}

fn join(upper: u8, lower: u8, answer: JoinAnswer) -> JoinRepair {
    JoinRepair {
        upper: frame_id(upper),
        lower: frame_id(lower),
        answer,
    }
}

fn bar(frame: u8, top: i64, bottom: i64) -> BarRepair {
    BarRepair {
        frame: frame_id(frame),
        answer: BarAnswer { top, bottom },
    }
}

fn chrome_record(stitch: &SavedStitch, frame: u8) -> &KeyframeChrome {
    let records: Vec<_> = stitch
        .keyframe_chrome
        .iter()
        .filter(|r| r.keyframe_id == frame_id(frame))
        .collect();
    assert_eq!(
        records.len(),
        1,
        "exactly one chrome record for frame {frame}"
    );
    records[0]
}

#[test]
fn frame_ids_round_trip_swift_uuid_strings() {
    let id: FrameId = "a1b2c3d4-e5f6-4789-8abc-def012345678".parse().unwrap();
    assert_eq!(id.to_string(), "A1B2C3D4-E5F6-4789-8ABC-DEF012345678");
    assert!(
        "A1B2C3D4E5F647898ABCDEF012345678"
            .parse::<FrameId>()
            .is_err()
    );
    assert!(
        "A1B2C3D4-E5F6-4789-8ABC-DEF01234567G"
            .parse::<FrameId>()
            .is_err()
    );
    assert!(
        "A1B2C3D4-E5F6-4789-8ABC-DEF0123456789"
            .parse::<FrameId>()
            .is_err()
    );
    assert!(
        "+1B2C3D4-E5F6-4789-8ABC-DEF012345678"
            .parse::<FrameId>()
            .is_err()
    );
}

#[test]
fn repairable_joins_describe_bounds_and_geometry_top_to_bottom() {
    let mut saved = stitch();
    saved.seams.reverse();
    let joins = saved.repairable_joins();

    // The join across the gap after index 2 is not repairable.
    assert_eq!(
        joins
            .iter()
            .map(|j| (j.from_index, j.upper, j.lower))
            .collect::<Vec<_>>(),
        [(0, frame_id(1), frame_id(2)), (1, frame_id(2), frame_id(3))]
    );

    // Upper keeps rows to 1000 - 50; lower's content runs 80..880.
    let first = &joins[0];
    assert_eq!(first.upper_content_bottom, 950);
    assert_eq!(first.lower_content_top, 80);
    assert_eq!(first.lower_content_bottom, 880);
    assert_eq!(first.lower_pixel_height, HEIGHT);
    assert_eq!((first.min_dy, first.max_dy), (70, 870));
    assert_eq!(first.dy, 5000);
    assert_eq!(first.dx, 3);
    assert_eq!(first.confidence, 0.41);
    assert!(first.is_low_confidence);

    // Frame 3 has no chrome record: zero crop.
    let second = &joins[1];
    assert_eq!(second.upper_content_bottom, 880);
    assert_eq!(second.lower_content_top, 0);
    assert_eq!(second.lower_content_bottom, HEIGHT);
    assert_eq!((second.min_dy, second.max_dy), (1, 880));
}

#[test]
fn confirms_unchanged_offset() {
    let saved = stitch();
    let batch = RepairBatch {
        joins: vec![join(1, 2, JoinAnswer::Confirm)],
        bars: vec![],
    };

    let repaired = saved.apply_repair(&batch).unwrap();

    // 5000 lies outside 70...870; confirmation keeps it anyway.
    assert_eq!(repaired.seams[0], seam(0, 5000, 3, 0.41, false));
    assert_eq!(repaired.seams[1..], saved.seams[1..]);
    assert_eq!(repaired.keyframe_chrome, saved.keyframe_chrome);
    assert!(saved.seams[0].is_low_confidence, "input left untouched");
}

#[test]
fn adjusts_to_both_bounds() {
    let saved = stitch();
    let adjust = |upper, lower, dy| {
        saved
            .apply_repair(&RepairBatch {
                joins: vec![join(upper, lower, JoinAnswer::Adjust(dy))],
                bars: vec![],
            })
            .unwrap()
    };

    assert_eq!(adjust(1, 2, 10_000).seams[0], seam(0, 870, 3, 0.41, false));
    assert_eq!(adjust(1, 2, -10_000).seams[0], seam(0, 70, 3, 0.41, false));
    assert_eq!(adjust(1, 2, 300).seams[0], seam(0, 300, 3, 0.41, false));
    assert_eq!(adjust(2, 3, 0).seams[1], seam(1, 1, -2, 0.97, false));
    assert_eq!(adjust(2, 3, 881).seams[1], seam(1, 880, -2, 0.97, false));

    // An implausible combined crop (600 > half of 1000) is no crop at all.
    let mut implausible = stitch();
    implausible.keyframe_chrome[1].user_override = Some(ChromeOverride {
        top: Some(400),
        bottom: Some(200),
    });
    let join = &implausible.repairable_joins()[0];
    assert_eq!(
        (join.lower_content_top, join.lower_content_bottom),
        (0, HEIGHT)
    );
    assert_eq!((join.min_dy, join.max_dy), (1, 950));
    let repaired = implausible
        .apply_repair(&RepairBatch {
            joins: vec![self::join(1, 2, JoinAnswer::Adjust(-5))],
            bars: vec![],
        })
        .unwrap();
    assert_eq!(repaired.seams[0].provisional_dy, 1);
}

#[test]
fn rejects_gap_or_invalid_pair_without_applying_batch() {
    let saved = stitch();
    let valid_join = join(1, 2, JoinAnswer::Adjust(300));
    let valid_bar = bar(1, 10, 10);
    let unknown = frame_id(0x99);

    let cases = [
        (
            join(3, 4, JoinAnswer::Confirm),
            RepairError::NotRepairableJoin {
                upper: frame_id(3),
                lower: frame_id(4),
            },
        ),
        (
            join(1, 3, JoinAnswer::Confirm),
            RepairError::NotRepairableJoin {
                upper: frame_id(1),
                lower: frame_id(3),
            },
        ),
        (
            join(2, 1, JoinAnswer::Confirm),
            RepairError::NotRepairableJoin {
                upper: frame_id(2),
                lower: frame_id(1),
            },
        ),
    ];
    for (bad, error) in cases {
        let batch = RepairBatch {
            joins: vec![valid_join.clone(), bad],
            bars: vec![valid_bar.clone()],
        };
        assert_eq!(saved.apply_repair(&batch), Err(error));
    }

    // A pair whose seam is missing is not a join.
    let mut seamless = stitch();
    seamless.seams.remove(1);
    assert_eq!(
        seamless.apply_repair(&RepairBatch {
            joins: vec![join(2, 3, JoinAnswer::Confirm)],
            bars: vec![],
        }),
        Err(RepairError::NotRepairableJoin {
            upper: frame_id(2),
            lower: frame_id(3),
        })
    );

    let batch = RepairBatch {
        joins: vec![valid_join.clone()],
        bars: vec![valid_bar.clone(), bar(0x99, 1, 1)],
    };
    assert_eq!(
        saved.apply_repair(&batch),
        Err(RepairError::UnknownFrame(unknown))
    );

    let batch = RepairBatch {
        joins: vec![valid_join.clone(), join(1, 2, JoinAnswer::Confirm)],
        bars: vec![],
    };
    assert_eq!(
        saved.apply_repair(&batch),
        Err(RepairError::DuplicateJoin {
            upper: frame_id(1),
            lower: frame_id(2),
        })
    );

    let batch = RepairBatch {
        joins: vec![],
        bars: vec![valid_bar.clone(), bar(1, 0, 0)],
    };
    assert_eq!(
        saved.apply_repair(&batch),
        Err(RepairError::DuplicateBar(frame_id(1)))
    );

    assert_eq!(
        saved,
        stitch(),
        "a rejected batch leaves the Stitch untouched"
    );
}

#[test]
fn applies_joins_before_top_and_bottom_overrides() {
    let saved = stitch();
    let batch = RepairBatch {
        joins: vec![join(1, 2, JoinAnswer::Adjust(10_000))],
        bars: vec![
            // Would widen the join's bounds to 950 if bars were applied first.
            bar(2, 0, 0),
            // Top first: bottom's automatic 50 leaves 450 for top; then bottom has 50 left.
            bar(1, 480, 90),
            // Bar-only answer on a frame with no chrome record; negatives clamp to zero.
            bar(3, -4, 120),
        ],
    };

    let repaired = saved.apply_repair(&batch).unwrap();

    assert_eq!(repaired.seams[0], seam(0, 870, 3, 0.41, false));
    assert_eq!(repaired.seams[1..], saved.seams[1..]);

    let frame_two = chrome_record(&repaired, 2);
    assert_eq!(
        frame_two.user_override,
        Some(ChromeOverride {
            top: Some(0),
            bottom: Some(0),
        }),
        "explicit zero is an override, not an absence"
    );
    assert_eq!(frame_two.automatic, saved.keyframe_chrome[1].automatic);

    let frame_one = chrome_record(&repaired, 1);
    assert_eq!(
        frame_one.user_override,
        Some(ChromeOverride {
            top: Some(450),
            bottom: Some(50),
        })
    );
    assert_eq!(frame_one.automatic, saved.keyframe_chrome[0].automatic);

    assert_eq!(
        chrome_record(&repaired, 3),
        &KeyframeChrome {
            keyframe_id: frame_id(3),
            automatic: None,
            user_override: Some(ChromeOverride {
                top: Some(0),
                bottom: Some(120),
            }),
        }
    );
    assert!(
        repaired
            .keyframe_chrome
            .iter()
            .all(|r| r.keyframe_id != frame_id(4)),
        "frames without an answer gain no record"
    );

    // Everything the batch did not answer is preserved.
    assert_eq!(repaired.id, saved.id);
    assert_eq!(repaired.manifest_format, saved.manifest_format);
    assert_eq!(repaired.created_at, saved.created_at);
    assert_eq!(repaired.status, saved.status);
    assert_eq!(repaired.device_scale, saved.device_scale);
    assert_eq!(repaired.orientation, saved.orientation);
    assert_eq!(repaired.color_space_name, saved.color_space_name);
    assert_eq!(repaired.keyframes, saved.keyframes);
    assert_eq!(repaired.segment_breaks, saved.segment_breaks);
    assert_eq!(repaired.top_trim, saved.top_trim);
    assert_eq!(repaired.bottom_trim, saved.bottom_trim);
    assert_eq!(repaired.order_assumed, saved.order_assumed);

    // Bars now in force widen the first join's bounds for the next batch.
    let join = &repaired.repairable_joins()[0];
    assert_eq!(
        (join.upper_content_bottom, join.lower_content_top),
        (950, 0)
    );
    assert_eq!((join.min_dy, join.max_dy), (1, 950));
}

#[test]
fn chrome_issues_follow_swift_order() {
    use stitch_core::{ChromeEdge, KeyframeChromeIssue};

    let mut saved = stitch();
    assert!(saved.keyframe_chrome_issues().is_empty());

    let mut invalid = automatic(3, 10, 10);
    invalid.automatic.as_mut().unwrap().bottom_confidence = f64::NAN;
    saved.keyframe_chrome.extend([
        invalid,
        automatic(0x99, 0, 0),
        KeyframeChrome::empty(frame_id(2)),
    ]);

    assert_eq!(
        saved.keyframe_chrome_issues(),
        [
            KeyframeChromeIssue::DuplicateRecord(frame_id(2)),
            KeyframeChromeIssue::DanglingRecord(frame_id(0x99)),
            KeyframeChromeIssue::InvalidAutomaticConfidence(frame_id(3), ChromeEdge::Bottom),
        ]
    );
    // Duplicated records resolve to no crop, and a bar answer cannot pick one.
    assert_eq!(saved.resolved_chrome(frame_id(2)), ChromeInsets::ZERO);
    assert_eq!(
        saved.apply_repair(&RepairBatch {
            joins: vec![],
            bars: vec![bar(2, 1, 1)],
        }),
        Err(RepairError::DuplicateChromeRecord(frame_id(2)))
    );
}
