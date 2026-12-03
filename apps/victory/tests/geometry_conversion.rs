use std::fmt::Write;
use std::process::Command;

use victory_formats::pc_geometry;

#[test]
fn verified_archive_conversion_distinguishes_raw_linear_and_mixed_payloads() {
    let fixture = tempfile::tempdir().unwrap();
    let game = fixture.path().join("game");
    std::fs::create_dir(&game).unwrap();
    let raw = b"0123456789abcdef";
    let linear = b"AAAABBBBCCCCDDDD";
    let mixed = b"geometryandother";
    let packed_linear = [120, 156, 115, 116, 116, 116, 116, 2, 2, 103, 32, 112, 1, 2, 0, 35, 20, 4, 41];
    let packed_mixed = [120, 156, 75, 79, 205, 207, 77, 45, 41, 170, 76, 204, 75, 201, 47, 201, 72, 45, 2, 0, 57, 68, 6, 194];
    let mut archive = Vec::new();
    let mut capture = String::from("GF\t1\tarchive.bin\n");
    for (codec, encoded, decoded, binding) in [
        (0, raw.as_slice(), raw.as_slice(), raw.as_slice()),
        (1, packed_linear.as_slice(), linear.as_slice(), linear.as_slice()),
        (1, packed_mixed.as_slice(), mixed.as_slice(), &mixed[..8]),
    ] {
        writeln!(capture, "GB\t1\t{}\t{}\t0\t{}\t{codec:02x}\t0\t{}\t0\t4\t{}",
            archive.len(), encoded.len(), decoded.len(), binding.len(), blake3::hash(binding)).unwrap();
        archive.extend_from_slice(encoded);
    }
    std::fs::write(game.join("archive.bin"), archive).unwrap();
    let log = fixture.path().join("capture.tsv");
    std::fs::write(&log, capture).unwrap();
    let package = fixture.path().join("package");
    let run = Command::new(env!("CARGO_BIN_EXE_victory"))
        .arg("convert-geometry").args([log, game, package.clone()]).arg("--verify").output().unwrap();
    assert!(run.status.success(), "{}\n{}", String::from_utf8_lossy(&run.stdout), String::from_utf8_lossy(&run.stderr));
    let marker = std::fs::read_to_string(package.join(pc_geometry::COMPLETE)).unwrap();
    assert!(marker.contains("verified 3\nrejected 0\ncomplete_requests 2\n"));
    assert!(marker.contains("mixed_decoded_requests 1\nreadback_payloads 2\n"));
    assert_eq!(std::fs::read(package.join(pc_geometry::PAYLOAD_FILE)).unwrap(), [linear.as_slice(), mixed.as_slice()].concat());
}
