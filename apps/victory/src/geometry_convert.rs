//! Convert archive ranges corroborated by local vertex/index binding logs.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::{File, OpenOptions};
use std::io::{BufRead, BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, ensure};
use victory_formats::{bcpack, pc_geometry::{self, Location, MAX_BINDINGS, MAX_FILES, MAX_VIEW, Payload, Record, Shape}};
use victory_game::ttpf::decode_zlib_member;

const MAX_LINE: usize = 64 << 10;
const MAX_PATH_BYTES: usize = 4 << 20;
const DECODE_BUDGET: u64 = 64 << 20;

/// Bring the verified geometry package into a launch bundle without copying
/// its payloads or running conversion again. The completion marker goes last.
pub(crate) fn reuse_verified(source: &Path, output: &Path) -> Result<()> {
    let marker = source.join(pc_geometry::COMPLETE);
    let mut stamp = String::new();
    File::open(&marker)?.take(4096).read_to_string(&mut stamp)?;
    ensure!(stamp.starts_with("Ocean Drive geometry format 2\n")
        && stamp.lines().any(|line| line.strip_prefix("readback_payloads ")
            .is_some_and(|count| count.parse::<usize>().is_ok())),
        "geometry package has no verified readback marker: {}", source.display());

    std::fs::create_dir(output)?;
    let link = |name: &str| -> Result<()> {
        let from = source.join(name);
        let to = output.join(name);
        std::fs::hard_link(&from, &to)
            .with_context(|| format!("link {} into {} (use an output on the same volume)", from.display(), output.display()))
    };
    for name in [pc_geometry::INDEX, pc_geometry::LOCATIONS, pc_geometry::PAYLOAD_INDEX, pc_geometry::PAYLOAD_FILE] {
        link(name)?;
    }
    for name in [pc_geometry::MIXED_INDEX, "archives.tsv", "geometry.tsv", "rejected.tsv"] {
        if source.join(name).is_file() { link(name)?; }
    }
    #[cfg(windows)]
    {
        let (linear, mixed) = victory_hle::verify_geometry_package_indexes(output).context("admit linked geometry indexes")?;
        ensure!(linear != 0 || mixed != 0, "geometry package has no runtime recipes");
    }
    link(pc_geometry::COMPLETE)?;
    Ok(())
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
struct ArchiveRead {
    file: u64,
    offset: u64,
    shape: Shape,
}

struct Binding {
    offset: u32,
    bytes: u32,
    index: bool,
    layout: u32,
    digest: blake3::Hash,
}

#[derive(Default)]
struct Capture {
    files: BTreeMap<u64, PathBuf>,
    reads: BTreeMap<ArchiveRead, Vec<Binding>>,
}

impl Capture {
    fn collect(input: &Path, root: &Path) -> Result<Self> {
        if !input.is_dir() {
            let capture = Self::open(input)?;
            ensure!(!capture.reads.is_empty(), "capture contains no complete geometry bindings");
            return Ok(capture);
        }
        let mut paths = Vec::new();
        for entry in std::fs::read_dir(input)? {
            let entry = entry?;
            let path = entry.path();
            let extension = path.extension().and_then(|extension| extension.to_str()).unwrap_or_default();
            if entry.file_type()?.is_file()
                && ["tsv", "log", "txt"].iter().any(|kind| extension.eq_ignore_ascii_case(kind))
            {
                ensure!(paths.len() < pc_geometry::MAX_CAPTURE_LOGS,
                    "capture directory exceeds {} logs", pc_geometry::MAX_CAPTURE_LOGS);
                paths.push(path);
            }
        }
        paths.sort_unstable();
        let mut combined = Self::default();
        let mut archives = BTreeMap::new();
        let mut path_bytes = 0;
        for path in paths {
            let capture = Self::open(&path).with_context(|| format!("read capture {}", path.display()))?;
            let mut local = BTreeMap::new();
            for (mut read, bindings) in capture.reads {
                read.file = if let Some(&id) = local.get(&read.file) {
                    id
                } else {
                    let original = capture.files.get(&read.file)
                        .with_context(|| format!("unknown file ID {} in {}", read.file, path.display()))?;
                    // Canonical names merge relative and absolute spellings of
                    // a real archive. Failed paths still reach rejected.tsv.
                    let archive = archive_path(root, original).unwrap_or_else(|_| original.clone());
                    let id = if let Some(&id) = archives.get(&archive) {
                        id
                    } else {
                        path_bytes += archive.as_os_str().len();
                        ensure!(archives.len() < MAX_FILES && path_bytes <= MAX_PATH_BYTES, "combined archive index exceeds its limit");
                        let id = archives.len() as u64 + 1;
                        archives.insert(archive.clone(), id);
                        combined.files.insert(id, archive);
                        id
                    };
                    local.insert(read.file, id);
                    id
                };
                combined.reads.entry(read).or_default().extend(bindings);
            }
        }
        ensure!(!combined.reads.is_empty(), "capture directory contains no complete geometry bindings");
        for bindings in combined.reads.values_mut() {
            let key = |binding: &Binding| (binding.offset, binding.bytes, binding.index, binding.layout, *binding.digest.as_bytes());
            bindings.sort_unstable_by_key(key);
            bindings.dedup_by_key(|binding| key(binding));
        }
        Ok(combined)
    }

    fn open(path: &Path) -> Result<Self> {
        let mut capture = Self::default();
        let mut reader = BufReader::new(File::open(path)?);
        let mut line = Vec::new();
        let mut bindings = 0;
        let mut number = 0;
        let mut path_bytes = 0;
        loop {
            line.clear();
            let n = Read::by_ref(&mut reader).take(MAX_LINE as u64 + 1).read_until(b'\n', &mut line)?;
            if n == 0 { break; }
            number += 1;
            ensure!(n <= MAX_LINE, "capture line {number} exceeds the line limit");
            // A process stopped while flushing may leave one incomplete row.
            if line.last() != Some(&b'\n') { break; }
            let row = std::str::from_utf8(&line)?.trim_end_matches(['\r', '\n']);
            if let Some(row) = row.strip_prefix("GF\t") {
                let (id, path) = row.split_once('\t').context("geometry file row needs an ID and path")?;
                path_bytes += path.len();
                ensure!(!path.is_empty() && capture.files.len() < MAX_FILES && path_bytes <= MAX_PATH_BYTES,
                    "invalid geometry file row {number}");
                ensure!(capture.files.insert(id.parse()?, PathBuf::from(path)).is_none(), "duplicate file ID at row {number}");
            } else if let Some(row) = row.strip_prefix("GB\t") {
                bindings += 1;
                ensure!(bindings <= MAX_BINDINGS, "capture exceeds {MAX_BINDINGS} geometry bindings");
                let (read, binding) = parse_binding(row).with_context(|| format!("geometry binding row {number}"))?;
                capture.reads.entry(read).or_default().push(binding);
            }
        }
        Ok(capture)
    }
}

fn parse_binding(row: &str) -> Result<(ArchiveRead, Binding)> {
    let fields: Vec<_> = row.split('\t').collect();
    let [file, archive_offset, encoded, intermediate, decoded, codec, offset, bytes, index, layout, digest] = fields.as_slice() else {
        anyhow::bail!("expected 11 binding fields");
    };
    let codec = u8::from_str_radix(codec, 16)?;
    let encoded = encoded.parse()?;
    let shape = Shape {
        codec, encoded,
        intermediate: if codec & 1 != 0 && codec & 0x1e != 0 { intermediate.parse()? } else { 0 },
        decoded: if codec == 0 { encoded } else { decoded.parse()? },
    };
    ensure!(Shape::decode(&shape.encode()).is_some(), "unsupported request shape");
    let binding = Binding {
        offset: offset.parse()?, bytes: bytes.parse()?,
        index: match *index { "0" => false, "1" => true, _ => anyhow::bail!("invalid binding kind") },
        layout: layout.parse()?, digest: blake3::Hash::from_hex(digest.as_bytes())?,
    };
    ensure!(binding.bytes != 0 && binding.bytes <= MAX_VIEW
        && binding.offset.checked_add(binding.bytes).is_some_and(|end| end <= shape.decoded), "binding range outside decoded request");
    ensure!(if binding.index {
        match binding.layout {
            42 => binding.bytes % 4 == 0,
            57 => binding.bytes % 2 == 0,
            _ => false,
        }
    } else { (1..=2048).contains(&binding.layout) }, "unsupported index format or vertex stride");
    Ok((ArchiveRead { file: file.parse()?, offset: archive_offset.parse()?, shape }, binding))
}

fn archive_path(root: &Path, name: &Path) -> Result<PathBuf> {
    let candidate = if name.is_absolute() { name.to_path_buf() } else { root.join(name) };
    let path = candidate.canonicalize().context("resolve captured archive")?;
    ensure!(path.starts_with(root) && path.is_file(), "archive is outside the supplied game directory");
    Ok(path)
}

fn decode(file: &mut File, read: ArchiveRead, tables: &bcpack::Tables) -> Result<(blake3::Hash, Vec<u8>)> {
    let shape = read.shape;
    let bc = (shape.codec & 0x1e) >> 1;
    let zlib = shape.codec & 1 != 0;
    let [encoded, intermediate, decoded] = [shape.encoded, shape.intermediate, shape.decoded].map(u64::from);
    let scratch = if bc == 0 { 0 } else { bcpack::scratch_bytes(bc, decoded as usize)? as u64 };
    let peak = if shape.codec == 0 { encoded } else if intermediate != 0 {
        (encoded + intermediate).max(intermediate + decoded + scratch)
    } else { encoded + decoded + scratch };
    ensure!(peak <= DECODE_BUDGET, "archive request exceeds the decode budget");
    let archive_bytes = file.metadata()?.len();
    ensure!(read.offset.checked_add(encoded).is_some_and(|end| end <= archive_bytes),
        "encoded range outside the archive");
    file.seek(SeekFrom::Start(read.offset))?;
    let mut input = vec![0; encoded as usize];
    file.read_exact(&mut input)?;
    let mut digest = blake3::Hasher::new();
    digest.update(pc_geometry::HASH_DOMAIN);
    digest.update(&shape.encode());
    digest.update(&input);
    let digest = digest.finalize();
    if shape.codec == 0 { return Ok((digest, input)); }
    if intermediate != 0 {
        let mut inflated = vec![0; intermediate as usize];
        let (_, used) = decode_zlib_member(&input, &mut inflated)?;
        inflated.truncate(used);
        input = inflated;
    }
    let mut output = vec![0; decoded as usize];
    if bc != 0 { bcpack::decode(bc, &input, &mut output, tables)?; }
    else if zlib {
        let (_, used) = decode_zlib_member(&input, &mut output)?;
        output.truncate(used);
    }
    Ok((digest, output))
}

struct PayloadWriter {
    file: File,
    records: BTreeMap<[u8; 32], Payload>,
    end: u64,
}

impl PayloadWriter {
    fn open(root: &Path) -> Result<Self> {
        let file = OpenOptions::new().read(true).write(true).create_new(true).open(root.join(pc_geometry::PAYLOAD_FILE))?;
        Ok(Self { file, records: BTreeMap::new(), end: 0 })
    }

    fn put(&mut self, key: blake3::Hash, bytes: &[u8]) -> Result<u64> {
        let len = bytes.len() as u64;
        let digest = *key.as_bytes();
        if let Some(record) = self.records.get(&digest) {
            ensure!(record.len == len, "conflicting lengths for geometry payload {key}");
            return Ok(record.offset);
        }
        let offset = self.end;
        let end = offset.checked_add(len).context("geometry pack exceeds file offset space")?;
        self.file.write_all(bytes)?;
        self.records.insert(digest, Payload { digest, offset, len });
        self.end = end;
        Ok(offset)
    }

    fn finish(&mut self, root: &Path, verify: bool) -> Result<()> {
        self.file.sync_all()?;
        let mut index = BufWriter::new(OpenOptions::new().write(true).create_new(true).open(root.join(pc_geometry::PAYLOAD_INDEX))?);
        index.write_all(&pc_geometry::PAYLOAD_HEADER)?;
        for record in self.records.values() { index.write_all(&record.encode())?; }
        index.flush()?;
        index.get_ref().sync_all()?;
        if !verify { return Ok(()); }
        ensure!(self.file.metadata()?.len() == self.end, "geometry pack size changed");
        let mut scratch = vec![0; 64 << 10];
        for record in self.records.values() {
            self.file.seek(SeekFrom::Start(record.offset))?;
            let mut hash = blake3::Hasher::new();
            let mut left = record.len as usize;
            while left != 0 {
                let n = left.min(scratch.len());
                self.file.read_exact(&mut scratch[..n])?;
                hash.update(&scratch[..n]);
                left -= n;
            }
            ensure!(hash.finalize().as_bytes() == &record.digest, "geometry payload differs from source bytes");
        }
        verify_index(&root.join(pc_geometry::PAYLOAD_INDEX), pc_geometry::PAYLOAD_HEADER,
            self.records.values().map(|record| record.encode()))?;
        Ok(())
    }
}

fn verify_index<const N: usize>(path: &Path, header: [u8; 16], records: impl IntoIterator<Item = [u8; N]>) -> Result<()> {
    let mut input = BufReader::new(File::open(path)?);
    let mut actual = [0; 16];
    input.read_exact(&mut actual)?;
    ensure!(actual == header, "geometry index header differs at {}", path.display());
    let mut actual = [0; N];
    for expected in records {
        input.read_exact(&mut actual)?;
        ensure!(actual == expected, "geometry index entry differs at {}", path.display());
    }
    ensure!(input.fill_buf()?.is_empty(), "unexpected geometry index entries at {}", path.display());
    Ok(())
}

pub fn run(capture: PathBuf, game_dir: PathBuf, output: PathBuf, verify: bool) -> Result<()> {
    victory_core::ensure_outside_repo(&output)?;
    let game_dir = game_dir.canonicalize().context("resolve game directory")?;
    ensure!(game_dir.is_dir(), "game directory must be a directory");
    let Capture { files, reads } = Capture::collect(&capture, &game_dir)?;
    let tables = bcpack::Tables::builtin()?;
    std::fs::create_dir(&output).context("create a new geometry output directory")?;
    let create = |name| OpenOptions::new().write(true).create_new(true).open(output.join(name)).map(BufWriter::new);
    let mut archives = create("archives.tsv")?;
    let mut manifest = create("geometry.tsv")?;
    let mut rejected = create("rejected.tsv")?;
    writeln!(archives, "file\trelative_path")?;
    writeln!(manifest, "file\tarchive_offset\tdecoded_offset\tbytes\tkind\tlayout\tblake3\tbacking\tbacking_offset")?;
    writeln!(rejected, "file\tarchive_offset\tdecoded_offset\treason")?;
    let mut payloads = PayloadWriter::open(&output)?;
    let mut records = BTreeSet::new();
    let mut mixed = BTreeSet::new();
    let mut locations = BTreeSet::new();
    let mut input: Option<(u64, File)> = None;
    let (mut verified, mut failures) = (0u64, 0u64);
    let (mut padded_requests, mut partial_requests) = (0u64, 0u64);
    for (read, mut bindings) in reads {
        let result = (|| {
            if input.as_ref().is_none_or(|(id, _)| *id != read.file) {
                let name = files.get(&read.file).context("read refers to an unknown file ID")?;
                let path = archive_path(&game_dir, name)?;
                let file = File::open(&path)?;
                writeln!(archives, "{}\t{}", read.file, path.strip_prefix(&game_dir)?.display())?;
                input = Some((read.file, file));
            }
            decode(&mut input.as_mut().unwrap().1, read, &tables)
        })();
        let (source, decoded) = match result {
            Ok(result) => result,
            Err(error) => {
                failures += bindings.len() as u64;
                let error = error.to_string().replace(['\t', '\r', '\n'], " ");
                writeln!(rejected, "{}\t{}\t-\t{error}", read.file, read.offset)?;
                continue;
            }
        };
        bindings.sort_by_key(|binding| binding.offset);
        let mut verified_end = 0;
        let mut gap_bytes = 0;
        let mut nonzero_gap = false;
        let mut mismatched = false;
        let mut accepted = Vec::with_capacity(bindings.len());
        for binding in bindings {
            let end = binding.offset + binding.bytes;
            let bytes = decoded.get(binding.offset as usize..end as usize);
            if !bytes.is_some_and(|bytes| blake3::hash(bytes) == binding.digest) {
                failures += 1;
                mismatched = true;
                writeln!(rejected, "{}\t{}\t{}\tdigest mismatch or short output", read.file, read.offset, binding.offset)?;
                continue;
            }
            if binding.offset > verified_end {
                let gap = &decoded[verified_end as usize..binding.offset as usize];
                nonzero_gap |= gap.iter().any(|&byte| byte != 0);
                gap_bytes += gap.len();
            }
            verified_end = verified_end.max(end);
            verified += 1;
            accepted.push(binding);
        }
        let tail = &decoded[verified_end as usize..];
        gap_bytes += tail.len();
        nonzero_gap |= tail.iter().any(|&byte| byte != 0);
        let full_backing = if verified_end != 0 && decoded.len() == read.shape.decoded as usize
            && (gap_bytes == 0 || (!mismatched && !nonzero_gap))
        {
            let key = blake3::hash(&decoded);
            // The original immutable archive already is the linear backing
            // for raw requests. The index identifies it without another blob.
            let offset = if read.shape.codec == 0 { read.offset } else { payloads.put(key, &decoded)? };
            records.insert(Record { shape: read.shape, source: *source.as_bytes(), payload: *key.as_bytes() });
            locations.insert(Location { shape: read.shape, offset: read.offset });
            padded_requests += u64::from(gap_bytes != 0);
            Some(offset)
        } else {
            partial_requests += u64::from(verified_end != 0);
            // The independently decoded bytes are safe to replay through
            // DirectStorage even when only some ranges are verified meshes.
            // Keep these separate from recipes that defer linear backing.
            if read.shape.codec != 0 && verified_end != 0 && !mismatched
                && decoded.len() == read.shape.decoded as usize
            {
                let key = blake3::hash(&decoded);
                let offset = payloads.put(key, &decoded)?;
                mixed.insert(Record { shape: read.shape, source: *source.as_bytes(), payload: *key.as_bytes() });
                locations.insert(Location { shape: read.shape, offset: read.offset });
                Some(offset)
            } else { None }
        };
        for binding in accepted {
            let start = binding.offset as usize;
            let (backing, backing_offset) = match full_backing {
                Some(offset) if read.shape.codec == 0 => ("archive", offset + u64::from(binding.offset)),
                Some(offset) => (pc_geometry::PAYLOAD_FILE, offset + u64::from(binding.offset)),
                None => {
                    let offset = payloads.put(binding.digest, &decoded[start..start + binding.bytes as usize])?;
                    (pc_geometry::PAYLOAD_FILE, offset)
                }
            };
            writeln!(manifest, "{}\t{}\t{}\t{}\t{}\t{}\t{}\t{backing}\t{backing_offset}", read.file, read.offset,
                binding.offset, binding.bytes, if binding.index { "index" } else { "vertex" }, binding.layout, binding.digest)?;
        }
    }
    for log in [&mut archives, &mut manifest, &mut rejected] {
        log.flush()?;
        log.get_ref().sync_all()?;
    }
    ensure!(verified != 0, "no geometry binding matched the archive; see rejected.tsv");
    let mut index = create(pc_geometry::INDEX)?;
    index.write_all(&pc_geometry::HEADER)?;
    for record in &records { index.write_all(&record.encode())?; }
    index.flush()?;
    index.get_ref().sync_all()?;
    drop(index);
    if !mixed.is_empty() {
        let mut index = create(pc_geometry::MIXED_INDEX)?;
        index.write_all(&pc_geometry::MIXED_HEADER)?;
        for record in &mixed { index.write_all(&record.encode())?; }
        index.flush()?;
        index.get_ref().sync_all()?;
    }
    let mut locations_index = create(pc_geometry::LOCATIONS)?;
    locations_index.write_all(&pc_geometry::LOCATIONS_HEADER)?;
    for location in &locations { locations_index.write_all(&location.encode())?; }
    locations_index.flush()?;
    locations_index.get_ref().sync_all()?;
    drop(locations_index);
    payloads.finish(&output, verify)?;
    let readback_payloads = payloads.records.len();
    drop(payloads);
    if verify {
        verify_index(&output.join(pc_geometry::INDEX), pc_geometry::HEADER, records.iter().map(|record| record.encode()))?;
        verify_index(&output.join(pc_geometry::LOCATIONS), pc_geometry::LOCATIONS_HEADER, locations.iter().map(|location| location.encode()))?;
        if !mixed.is_empty() {
            verify_index(&output.join(pc_geometry::MIXED_INDEX), pc_geometry::MIXED_HEADER, mixed.iter().map(|record| record.encode()))?;
        }
        #[cfg(windows)]
        {
            let counts = victory_hle::verify_geometry_package_indexes(&output).context("admit the finished geometry indexes")?;
            ensure!(counts == (records.len(), mixed.len()), "geometry index record count differs after opening");
        }
        println!("Read back {readback_payloads} geometry payloads and their runtime indexes");
    }
    let mut marker = create(pc_geometry::COMPLETE)?;
    writeln!(marker, "Ocean Drive geometry format 2\nverified {verified}\nrejected {failures}\ncomplete_requests {}\nzero_gap_requests {padded_requests}\npartial_requests {partial_requests}", records.len())?;
    writeln!(marker, "mixed_decoded_requests {}", mixed.len())?;
    if verify { writeln!(marker, "readback_payloads {readback_payloads}")?; }
    marker.flush()?;
    marker.get_ref().sync_all()?;
    println!("{verified} verified geometry bindings, {failures} rejected, {} unique complete recipes, {padded_requests} requests admitted with zero-filled gaps, {partial_requests} partial requests", records.len());
    Ok(())
}
