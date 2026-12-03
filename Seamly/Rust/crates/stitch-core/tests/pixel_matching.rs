use stitch_core::{FrameView, MatchOptions, match_profiles, profile, static_mask};

fn pixels(first: usize, stride: usize) -> Vec<u8> {
    let mut bytes = vec![231; stride * 48];
    for y in 0..48 {
        for x in 0..8 {
            let v = (x * 17 + (y + first) * 89 + x * (y + first) * 3) as u8;
            bytes[y * stride + x * 4..][..4].copy_from_slice(&[v / 2, v / 3, v, 255]);
        }
    }
    bytes
}

#[test]
fn padding_never_contributes_to_luminance() {
    let packed = pixels(0, 32);
    let padded = pixels(0, 37);
    let p = profile(FrameView::new(&packed, 8, 48, 32).unwrap());
    assert_eq!(p, profile(FrameView::new(&padded, 8, 48, 37).unwrap()));
    assert!((p.row(0)[1] - (17. * 0.299 + 5. * 0.587 + 8. * 0.114) / 255.).abs() < 1e-6);
}

#[test]
fn invalid_layouts_are_rejected_before_reading() {
    for (width, height, stride, length) in [(0, 1, 4, 4), (1, 0, 4, 4), (2, 1, 7, 8), (2, 3, 8, 23)]
    {
        assert!(FrameView::new(&vec![0; length], width, height, stride).is_err());
    }
    assert!(FrameView::new(&[], u32::MAX, u32::MAX, usize::MAX).is_err());
}

#[test]
fn downward_motion_is_positive_and_static_rows_are_excluded() {
    let a = pixels(0, 32);
    let mut b = pixels(12, 32);
    b[..32 * 4].copy_from_slice(&a[..32 * 4]);
    let a = profile(FrameView::new(&a, 8, 48, 32).unwrap());
    let b = profile(FrameView::new(&b, 8, 48, 32).unwrap());
    let mask = static_mask(&a, &b).unwrap();
    assert!(mask[..4].iter().all(|&v| !v));
    assert_eq!(
        match_profiles(&a, &b, MatchOptions::weighted(-36..=36)).dy,
        12
    );
}

#[cfg(target_os = "macos")]
mod support;

#[cfg(target_os = "macos")]
#[test]
#[ignore = "requires the downloaded Screenshots3 fixtures and macOS Swift"]
fn full_resolution_profile_and_mask_match_swift_harness() {
    let first = support::screenshot3(1863);
    let second = support::screenshot3(1864);
    let make = |bytes: &[u8]| profile(FrameView::new(bytes, 1320, 2868, 5280).unwrap());
    let (a, b) = (make(&first), make(&second));
    assert_eq!(
        (a.signature_width, a.row_count(), a.row_scale()),
        (64, 640, 4.48125)
    );
    assert!((a.means.iter().map(|&x| x as f64).sum::<f64>() / 640. - 0.43920633038).abs() < 1e-6);
    assert!(
        (a.variances.iter().map(|&x| x as f64).sum::<f64>() / 640. - 0.03327417438).abs() < 1e-6
    );
    let mask = static_mask(&a, &b).unwrap();
    assert_eq!(mask.iter().filter(|&&moving| !moving).count(), 88);
    let mut options = MatchOptions::weighted(-632..=632);
    options.first_mask = Some(&mask);
    options.second_mask = Some(&mask);
    let m = match_profiles(&a, &b, options);
    assert_eq!((m.dy, m.counted_rows, m.countable_rows), (418, 144, 552));
    assert!((m.cost - 0.22601777).abs() < 1e-5);
    assert!((m.confidence - 0.16031957).abs() < 1e-5);
}
