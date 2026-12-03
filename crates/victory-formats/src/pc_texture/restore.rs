//! Exact CPU reconstruction from DDS texels plus nonzero tiled padding.
//! Sidecars contain no duplicate texel payload. They are install-local data.

use std::io::{self, Read, Seek, SeekFrom, Write};
use crate::texture::{Dimension, Layout};
use super::{Dds, identity};

const MAGIC: &[u8; 8] = b"ODCPUREC";
const HEADER: usize = 128;
const BLOCK: usize = 4096;
const MAX_TEXTURE: usize = 64 << 20;

fn invalid(why: &'static str) -> io::Error { io::Error::new(io::ErrorKind::InvalidData, why) }

/// One bit per element rather than a second full tiled snapshot. Even R8's
/// worst case uses eight MiB; BC7 at the same tiled size uses 512 KiB.
struct Coverage {
    used: Vec<u64>,
    element: usize,
    base: usize,
}

impl Coverage {
    fn bytes(layout: &Layout, span: usize) -> usize {
        (span / layout.desc.element_bytes as usize).div_ceil(64) * size_of::<u64>()
    }

    fn new(layout: &Layout) -> io::Result<Self> {
        validate_layout(layout)?;
        Self::range(layout, 0..layout.size as usize)
    }

    fn range(layout: &Layout, range: std::ops::Range<usize>) -> io::Result<Self> {
        let mut this = Self::empty(layout, range.clone());
        for slice in touched_slices(layout, range.start as u64..range.end as u64) {
            for mip in 0..layout.mips.len() {
                layout.visit_row_spans(mip as u32, slice, range.start as u64..range.end as u64, |span| {
                    this.mark(span.tiled as usize, span.bytes);
                    true
                }).map_err(|_| invalid("unaddressable CPU texture"))?;
            }
        }
        Ok(this)
    }

    fn empty(layout: &Layout, range: std::ops::Range<usize>) -> Self {
        let element = layout.desc.element_bytes as usize;
        Self { used: vec![0; ((range.end - range.start) / element).div_ceil(64)], element, base: range.start }
    }

    fn mark(&mut self, byte: usize, bytes: usize) {
        let mut from = (byte - self.base) / self.element;
        let end = from + bytes / self.element;
        while from < end {
            let bits = (64 - from % 64).min(end - from);
            let mask = u64::MAX >> (64 - bits);
            self.used[from / 64] |= mask << (from % 64);
            from += bits;
        }
    }

    fn used(&self, byte: usize) -> bool {
        let slot = (byte - self.base) / self.element;
        self.used[slot / 64] & (1 << (slot % 64)) != 0
    }

    fn padding_bytes(&self, block: usize, total: usize) -> usize {
        let first = (block * BLOCK - self.base) / self.element;
        let end = (((block + 1) * BLOCK).min(total) - self.base) / self.element;
        let mut at = first;
        let mut used = 0;
        while at < end {
            let bits = (64 - at % 64).min(end - at);
            let mask = (u64::MAX >> (64 - bits)) << (at % 64);
            used += (self.used[at / 64] & mask).count_ones() as usize;
            at += bits;
        }
        (end - first - used) * self.element
    }

    fn padding(&self, source: &[u8], block: usize, scratch: &mut [u8; BLOCK]) -> usize {
        let (from, end) = (block * BLOCK, ((block + 1) * BLOCK).min(source.len()));
        let mut count = 0;
        for at in (from..end).step_by(self.element) {
            if !self.used(at) {
                scratch[count..count + self.element].copy_from_slice(&source[at..at + self.element]);
                count += self.element;
            }
        }
        count
    }
}

fn validate_layout(layout: &Layout) -> io::Result<usize> {
    if !super::supports_native_layout(&layout.desc) || layout.size == 0 || layout.size > MAX_TEXTURE as u64 {
        return Err(invalid("unsupported CPU reconstruction layout"));
    }
    let element = layout.desc.element_bytes as usize;
    if element == 0 || !BLOCK.is_multiple_of(element) || !(layout.size as usize).is_multiple_of(element) {
        return Err(invalid("invalid CPU reconstruction element size"));
    }
    // Admit the addressing contract before this source can authorize retiring
    // original bytes. The empty visit validates without building column runs.
    layout.visit_row_spans(0, 0, 0..0, |_| true)
        .map_err(|_| invalid("unaddressable CPU reconstruction layout"))?;
    Ok(element)
}

fn touched_slices(layout: &Layout, range: std::ops::Range<u64>) -> std::ops::Range<u32> {
    let depth = if layout.desc.dimension == Dimension::Tex3d { layout.block[2] } else { 1 };
    let first = (range.start / layout.slice_size) as u32 * depth;
    let last = (range.end.div_ceil(layout.slice_size) as u32 * depth).min(layout.desc.depth);
    first..last
}

fn column_scratch_bytes(layout: &Layout) -> usize {
    if layout.desc.swizzle == crate::texture::Swizzle::LINEAR { return 0; }
    let columns = layout.mips.iter().map(|mip| mip.width as usize).max().unwrap_or(0);
    // `column_runs` pushes at most one entry per column into a growing Vec.
    columns.next_power_of_two().max(4) * size_of::<(usize, usize, usize)>()
}

/// Writes bounded padding-only records. Zero padding needs no record. Each
/// nonzero block stores only its unused elements, including zero bytes within
/// that padding. A fixed-size directory makes partial reads seek directly to
/// their blocks; worst-case output is padding bytes + sixteen bytes per block.
pub fn write(mut output: impl Write, layout: &Layout, key: &[u8; 32], tiled: &[u8]) -> io::Result<u64> {
    if tiled.len() as u64 != layout.size { return Err(invalid("incomplete tiled CPU source")); }
    let coverage = Coverage::new(layout)?;
    let mut scratch = [0; BLOCK];
    let mut records = Vec::new();
    let mut payload = 0u64;
    for block in 0..tiled.len().div_ceil(BLOCK) {
        let count = coverage.padding(tiled, block, &mut scratch);
        if scratch[..count].iter().any(|&byte| byte != 0) {
            records.push((block as u32, count as u32));
            payload += count as u64 + 16;
        }
    }
    let mut header = [0u8; HEADER];
    header[..8].copy_from_slice(MAGIC);
    header[8..12].copy_from_slice(&1u32.to_le_bytes());
    header[12..16].copy_from_slice(&(HEADER as u32).to_le_bytes());
    header[16..24].copy_from_slice(&layout.size.to_le_bytes());
    header[24..68].copy_from_slice(&identity(&layout.desc));
    header[68..100].copy_from_slice(key);
    header[100..104].copy_from_slice(&(BLOCK as u32).to_le_bytes());
    header[104..108].copy_from_slice(&(records.len() as u32).to_le_bytes());
    header[108..116].copy_from_slice(&payload.to_le_bytes());
    output.write_all(&header)?;
    let mut at = HEADER as u64 + records.len() as u64 * 16;
    for &(block, count) in &records {
        output.write_all(&block.to_le_bytes())?;
        output.write_all(&count.to_le_bytes())?;
        output.write_all(&at.to_le_bytes())?;
        at += count as u64;
    }
    for (block, _) in records {
        let count = coverage.padding(tiled, block as usize, &mut scratch);
        output.write_all(&scratch[..count])?;
    }
    Ok(HEADER as u64 + payload)
}

/// Materializes an unpublished caller-owned CPU backing. The caller must not
/// expose it until success. The expected content key binds the immutable DDS
/// and padding filenames at package selection. Scratch is coverage bits
/// plus one linear row, not a second whole texture. No original snapshot is read.
pub fn restore(
    layout: &Layout, key: &[u8; 32], dds: impl Read + Seek,
    padding: impl Read + Seek, output: &mut [u8],
) -> io::Result<()> {
    if output.len() as u64 != layout.size { return Err(invalid("CPU reconstruction destination size")); }
    restore_range(layout, key, dds, padding, 0, output)
}

/// Reconstructs a CPU access range. Coverage metadata spans only intersecting
/// padding blocks; DDS reads cover only rows touched by this access. Padding
/// outside the range is skipped without materializing the complete texture.
pub fn restore_range(
    layout: &Layout, key: &[u8; 32], dds: impl Read + Seek,
    padding: impl Read + Seek, offset: u64, output: &mut [u8],
) -> io::Result<()> {
    Reader::open(layout.clone(), key, dds, padding)?.restore_range(offset, output)
}

/// An immutable converted source owned by the backing that may need restoring.
/// Files and directory metadata are admitted once, rather than reopened and
/// reparsed at every CPU fault. No reconstructed texels are retained here.
pub struct Reader<D, P> {
    layout: Layout,
    dds: D,
    padding: P,
    native: Dds,
    directory: Box<[(usize, usize, u64)]>,
}

impl<D: Read + Seek, P: Read + Seek> Reader<D, P> {
    /// Peak temporary coverage and geometry used to admit the sidecar.
    pub fn admission_scratch_bytes(layout: &Layout) -> io::Result<usize> {
        validate_layout(layout)?;
        Ok(Coverage::bytes(layout, layout.size as usize) + column_scratch_bytes(layout))
    }

    pub fn open(layout: Layout, key: &[u8; 32], mut dds: D, mut padding: P) -> io::Result<Self> {
        let element = validate_layout(&layout)?;
        let mut header = [0u8; HEADER];
        padding.read_exact(&mut header)?;
        let word = |at| u32::from_le_bytes(header[at..at + 4].try_into().unwrap());
        let wide = |at| u64::from_le_bytes(header[at..at + 8].try_into().unwrap());
        if &header[..8] != MAGIC || word(8) != 1 || word(12) as usize != HEADER
            || wide(16) != layout.size || header[24..68] != identity(&layout.desc)
            || header[68..100] != *key || word(100) as usize != BLOCK
            || header[116..].iter().any(|&byte| byte != 0) {
            return Err(invalid("incompatible CPU reconstruction sidecar"));
        }
        let records = word(104) as usize;
        let payload = wide(108);
        if records > (layout.size as usize).div_ceil(BLOCK) || payload > layout.size + records as u64 * 16
            || padding.seek(SeekFrom::End(0))? != HEADER as u64 + payload {
            return Err(invalid("CPU reconstruction records exceed backing"));
        }
        padding.seek(SeekFrom::Start(HEADER as u64))?;
        let mut directory = Vec::with_capacity(records);
        let mut previous = None;
        let mut cursor = HEADER as u64 + records as u64 * 16;
        for _ in 0..records {
            let mut entry = [0; 16];
            padding.read_exact(&mut entry)?;
            let block = u32::from_le_bytes(entry[..4].try_into().unwrap()) as usize;
            let count = u32::from_le_bytes(entry[4..8].try_into().unwrap()) as usize;
            let at = u64::from_le_bytes(entry[8..].try_into().unwrap());
            if block >= (layout.size as usize).div_ceil(BLOCK) || previous.is_some_and(|before| block <= before)
                || count == 0 || count > BLOCK || !count.is_multiple_of(element) || at != cursor {
                return Err(invalid("invalid CPU padding directory"));
            }
            cursor += count as u64;
            if cursor > HEADER as u64 + payload { return Err(invalid("CPU padding payload length")); }
            directory.push((block, count, at));
            previous = Some(block);
        }
        if cursor != HEADER as u64 + payload { return Err(invalid("CPU padding payload length")); }
        let bytes = dds.seek(SeekFrom::End(0))?;
        dds.seek(SeekFrom::Start(0))?;
        let mut native = [0u8; 148];
        dds.read_exact(&mut native)?;
        let dds_layout = Dds::parse(&native, &layout.desc, bytes).ok_or_else(|| invalid("incompatible native texture rows"))?;
        // Retirement may rely on this reader, so establish every block's
        // reconstruction geometry at admission, not after discarding bytes.
        // Limit the temporary bitset to blocks that can contain records.
        if let (Some(&(first, _, _)), Some(&(last, _, _))) = (directory.first(), directory.last()) {
            let range = first * BLOCK..((last + 1) * BLOCK).min(layout.size as usize);
            let coverage = Coverage::range(&layout, range)?;
            for &(block, count, _) in &directory {
                if coverage.padding_bytes(block, layout.size as usize) != count {
                    return Err(invalid("CPU padding block length"));
                }
            }
        }
        Ok(Self { layout, dds, padding, native: dds_layout, directory: directory.into_boxed_slice() })
    }

    /// Owned geometry/directory bytes, excluding caller-owned stream buffers.
    pub fn metadata_bytes(&self) -> usize {
        self.directory.len() * std::mem::size_of::<(usize, usize, u64)>()
            + self.layout.mips.capacity() * std::mem::size_of::<crate::texture::Mip>()
    }

    pub fn size(&self) -> u64 { self.layout.size }
    pub fn format(&self) -> u32 { self.native.format }
    pub fn native_geometry(&self) -> Dds { self.native }

    /// Copy packed DDS bytes from this reader's already admitted file.
    pub fn read_native_payload(&mut self, offset: u64, output: &mut [u8]) -> io::Result<()> {
        let end = 148 + self.native.payload_bytes();
        if offset < 148 || offset.checked_add(output.len() as u64).is_none_or(|to| to > end) {
            return Err(invalid("native payload range"));
        }
        self.dds.seek(SeekFrom::Start(offset))?;
        self.dds.read_exact(output)
    }

    /// Copy admitted DDS rows without reconstructing their tiled source.
    pub fn read_native_rows(&mut self, mip: u32, slice: u32, output: &mut [u8], pitch: usize) -> io::Result<()> {
        let part = self.native.part(mip, slice).ok_or_else(|| invalid("invalid native subresource"))?;
        self.read_native_part(part, output, pitch)
    }

    pub fn read_native_part(&mut self, part: super::Part, output: &mut [u8], pitch: usize) -> io::Result<()> {
        let packed = part.rows.checked_mul(part.row_bytes).ok_or_else(|| invalid("invalid native subresource"))?;
        if packed == 0 || part.offset < 148
            || part.offset.checked_add(packed as u64).is_none_or(|to| to > 148 + self.native.payload_bytes())
        {
            return Err(invalid("invalid native subresource range"));
        }
        let bytes = (part.rows - 1).checked_mul(pitch).and_then(|bytes| bytes.checked_add(part.row_bytes));
        if pitch < part.row_bytes || bytes.is_none_or(|bytes| bytes > output.len()) {
            return Err(invalid("native row destination is too small"));
        }
        self.dds.seek(SeekFrom::Start(part.offset))?;
        if pitch == part.row_bytes {
            return self.dds.read_exact(&mut output[..part.rows * pitch]);
        }
        for row in 0..part.rows {
            let at = row * pitch;
            self.dds.read_exact(&mut output[at..at + part.row_bytes])?;
        }
        Ok(())
    }

    fn padding_range(&self, from: usize, to: usize) -> std::ops::Range<usize> {
        let first = self.directory.partition_point(|&(block, _, _)| block < from / BLOCK);
        let last = self.directory.partition_point(|&(block, _, _)| block < to.div_ceil(BLOCK));
        first..last
    }

    /// Heap scratch upper bound for one restore. Column runs exist for only
    /// one subresource at a time and the DDS row buffer is reused per request.
    pub fn restore_scratch_bytes(&self, offset: u64, bytes: usize) -> io::Result<usize> {
        let end = offset.checked_add(bytes as u64)
            .filter(|&end| end <= self.layout.size).ok_or_else(|| invalid("CPU reconstruction destination range"))?;
        if bytes == 0 { return Ok(0); }
        let padding = self.padding_range(offset as usize, end as usize);
        let coverage = if padding.is_empty() { 0 } else {
            let first = self.directory[padding.start].0 * BLOCK;
            let last = ((self.directory[padding.end - 1].0 + 1) * BLOCK).min(self.layout.size as usize);
            Coverage::bytes(&self.layout, last - first)
        };
        let row = self.native.part(0, 0).unwrap().row_bytes;
        Ok(coverage + row + column_scratch_bytes(&self.layout))
    }

    /// The destination remains unpublished until success. Every call owns only
    /// its range-local coverage and row scratch; neither is cached afterwards.
    pub fn restore_range(&mut self, offset: u64, output: &mut [u8]) -> io::Result<()> {
        let end = offset.checked_add(output.len() as u64)
            .filter(|&end| end <= self.layout.size).ok_or_else(|| invalid("CPU reconstruction destination range"))?;
        if output.is_empty() { return Ok(()); }
        let from = offset as usize;
        let to = end as usize;
        let records = self.padding_range(from, to);
        let Self { layout, dds, padding, native: dds_layout, directory } = self;
        let records = &directory[records];
        let scope = records.first().zip(records.last()).map(|(first, last)| {
            first.0 * BLOCK..((last.0 + 1) * BLOCK).min(layout.size as usize)
        });
        let mut coverage = scope.as_ref().map(|scope| Coverage::empty(layout, scope.clone()));
        let visit = scope.as_ref().map_or(offset..end, |scope| offset.min(scope.start as u64)..end.max(scope.end as u64));
        output.fill(0);
        let mut row = Vec::new();
        let mut native_position = None;
        for slice in touched_slices(layout, visit.clone()) {
            for mip in 0..layout.mips.len() {
                let part = dds_layout.part(mip as u32, slice).unwrap();
                let mut loaded = None;
                let mut failure = None;
                layout.visit_row_spans(mip as u32, slice, visit.clone(), |mut span| {
                    if let Some(coverage) = &mut coverage {
                        let scope = scope.as_ref().unwrap();
                        let from = (span.tiled as usize).max(scope.start);
                        let to = (span.tiled as usize + span.bytes).min(scope.end);
                        if from < to { coverage.mark(from, to - from); }
                        // Padding blocks may extend past the request. Record
                        // their coverage without reading irrelevant DDS rows.
                        let left = span.tiled.max(offset);
                        let right = (span.tiled + span.bytes as u64).min(end);
                        if left >= right { return true; }
                        span.linear += (left - span.tiled) as usize;
                        span.tiled = left;
                        span.bytes = (right - left) as usize;
                    }
                    if loaded != Some(span.row) {
                        if row.capacity() < part.row_bytes
                            && let Err(error) = row.try_reserve_exact(part.row_bytes - row.len())
                        {
                            failure = Some(io::Error::other(error));
                            return false;
                        }
                        row.resize(part.row_bytes, 0);
                        let row_at = part.offset + span.row as u64 * part.row_bytes as u64;
                        let read = (|| {
                            if native_position != Some(row_at) {
                                dds.seek(SeekFrom::Start(row_at))?;
                            }
                            dds.read_exact(&mut row)
                        })();
                        if let Err(error) = read { failure = Some(error); return false; }
                        native_position = Some(row_at + part.row_bytes as u64);
                        loaded = Some(span.row);
                    }
                    let at = (span.tiled - offset) as usize;
                    output[at..at + span.bytes].copy_from_slice(&row[span.linear..span.linear + span.bytes]);
                    true
                }).map_err(|_| invalid("unaddressable CPU texture"))?;
                if let Some(error) = failure { return Err(error); }
            }
        }
        let Some(coverage) = coverage else { return Ok(()); };
        // Admission proved that consecutive directory payloads are contiguous.
        padding.seek(SeekFrom::Start(records[0].2))?;
        let mut scratch = [0; BLOCK];
        for &(block, count, _) in records {
            let block_from = block * BLOCK;
            let block_to = ((block + 1) * BLOCK).min(layout.size as usize);
            padding.read_exact(&mut scratch[..count])?;
            let mut cursor = 0;
            for at in (block_from..block_to).step_by(coverage.element) {
                if !coverage.used(at) {
                    let next = cursor + coverage.element;
                    let left = at.max(from);
                    let right = (at + coverage.element).min(to);
                    if left < right {
                        output[left - from..right - from].copy_from_slice(&scratch[cursor + left - at..cursor + right - at]);
                    }
                    cursor = next;
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;
    use crate::texture::{Desc, Swizzle};

    fn fixture(desc: Desc, format: u32, zero_padding: bool) -> (Layout, Vec<u8>, Vec<u8>) {
        let layout = Layout::new(&desc).unwrap();
        let mut tiled: Vec<u8> = (0..layout.size as usize).map(|i| if zero_padding { 0 } else { (i * 73 + i / 251 + 19) as u8 }).collect();
        let mut dds = vec![0u8; 148];
        dds[..4].copy_from_slice(b"DDS ");
        dds[84..88].copy_from_slice(b"DX10");
        for (at, value) in [(4, 124u32), (76, 32), (80, 4), (132, 3), (128, format),
            (16, desc.width), (12, desc.height), (28, desc.mips), (140, desc.depth)] {
            dds[at..at + 4].copy_from_slice(&value.to_le_bytes());
        }
        for slice in 0..desc.depth {
            for (mip, geometry) in layout.mips.iter().enumerate() {
                let row = geometry.width as usize * desc.element_bytes as usize;
                let mut linear = vec![0; row * geometry.height as usize];
                if zero_padding {
                    for (i, byte) in linear.iter_mut().enumerate() { *byte = (i * 37 + mip * 13 + slice as usize * 11 + 1) as u8; }
                    layout.tile(&mut tiled, mip as u32, slice, &linear, row, linear.len()).unwrap();
                } else {
                    layout.detile(&tiled, mip as u32, slice, &mut linear, row, row * geometry.height as usize).unwrap();
                }
                dds.extend_from_slice(&linear);
            }
        }
        (layout, tiled, dds)
    }

    fn desc(width: u32, height: u32, depth: u32, mips: u32, element_bytes: u32, block: u32, swizzle: Swizzle) -> Desc {
        Desc { dimension: Dimension::Tex2d, width, height, depth, mips, element_bytes, block, samples: 1, swizzle }
    }

    #[test]
    fn native_texels_and_nonzero_padding_reconstruct_every_original_byte() {
        for (description, format) in [
            (desc(13, 7, 1, 4, 1, 1, Swizzle::SW_4KB_S), 61),
            (desc(37, 19, 2, 6, 4, 1, Swizzle::SW_64KB_D), 28),
            (desc(31, 17, 2, 5, 16, 4, Swizzle::SW_64KB_D), 99),
        ] {
            let (layout, tiled, dds) = fixture(description, format, false);
            let mut padding = Vec::new();
            let bytes = write(&mut padding, &layout, &[7; 32], &tiled).unwrap();
            assert_eq!(bytes as usize, padding.len());
            assert!(padding.len() <= HEADER + tiled.len() + tiled.len().div_ceil(BLOCK) * 16);
            let mut output = vec![0x99; tiled.len()];
            restore(&layout, &[7; 32], Cursor::new(dds), Cursor::new(padding), &mut output).unwrap();
            assert_eq!(output, tiled, "mips, array slices, texels and padding must all match");
        }
    }

    #[test]
    fn zero_padding_keeps_only_a_header_despite_nonzero_native_pixels() {
        let (layout, tiled, dds) = fixture(desc(13, 7, 1, 4, 1, 1, Swizzle::SW_4KB_S), 61, true);
        let mut padding = Vec::new();
        assert_eq!(write(&mut padding, &layout, &[9; 32], &tiled).unwrap(), HEADER as u64);
        assert!(dds[148..].iter().any(|&b| b != 0));
        let mut output = vec![0x99; tiled.len()];
        restore(&layout, &[9; 32], Cursor::new(dds), Cursor::new(padding), &mut output).unwrap();
        assert_eq!(output, tiled);
    }

    #[test]
    fn mismatched_truncated_extra_and_unordered_padding_cannot_be_published() {
        let (layout, tiled, dds) = fixture(desc(37, 19, 2, 6, 4, 1, Swizzle::SW_64KB_D), 28, false);
        let mut padding = Vec::new();
        write(&mut padding, &layout, &[7; 32], &tiled).unwrap();
        let mut output = vec![0x99; tiled.len()];
        assert!(restore(&layout, &[8; 32], Cursor::new(&dds), Cursor::new(&padding), &mut output).is_err());
        assert!(output.iter().all(|&b| b == 0x99), "wrong package is rejected before materialization");
        assert!(restore(&layout, &[7; 32], Cursor::new(&dds), Cursor::new(&padding[..padding.len() - 1]), &mut output).is_err());
        let mut extra = padding.clone();
        extra.push(0);
        assert!(restore(&layout, &[7; 32], Cursor::new(&dds), Cursor::new(extra), &mut output).is_err());
        let first = u32::from_le_bytes(padding[HEADER..HEADER + 4].try_into().unwrap());
        let second = HEADER + 16;
        assert!(u32::from_le_bytes(padding[104..108].try_into().unwrap()) > 1);
        padding[second..second + 4].copy_from_slice(&first.to_le_bytes());
        assert!(restore(&layout, &[7; 32], Cursor::new(dds), Cursor::new(padding), &mut output).is_err());
    }

    #[test]
    fn partial_cpu_access_restores_only_requested_bytes_across_tiles_and_mips() {
        for (description, format) in [
            (desc(13, 7, 1, 4, 1, 1, Swizzle::SW_4KB_S), 61),
            (desc(37, 19, 2, 6, 4, 1, Swizzle::SW_64KB_D), 28),
            (desc(31, 17, 2, 5, 16, 4, Swizzle::SW_64KB_D), 99),
            (desc(37, 19, 2, 6, 4, 1, Swizzle::LINEAR), 28),
        ] {
            let (layout, tiled, dds) = fixture(description, format, false);
            let mut padding = Vec::new();
            write(&mut padding, &layout, &[3; 32], &tiled).unwrap();
            for from in [0, 1, BLOCK - 3, (64 << 10) - 7, tiled.len() - 1] {
                if from >= tiled.len() { continue; }
                let count = (BLOCK + 19).min(tiled.len() - from);
                let mut storage = vec![0x91; count + 2];
                restore_range(&layout, &[3; 32], Cursor::new(&dds), Cursor::new(&padding), from as u64, &mut storage[1..count + 1]).unwrap();
                assert_eq!(&storage[1..count + 1], &tiled[from..from + count]);
                assert_eq!((storage[0], storage[count + 1]), (0x91, 0x91));
                let scope = from / BLOCK * BLOCK..(from + count).div_ceil(BLOCK).saturating_mul(BLOCK).min(tiled.len());
                let coverage = Coverage::range(&layout, scope.clone()).unwrap();
                assert!(coverage.used.len() * 8 <= ((scope.end - scope.start) / description.element_bytes as usize).div_ceil(64) * 8);
            }
        }
    }

    #[test]
    fn row_spans_match_individual_addresses_even_for_unaligned_access() {
        for swizzle in [Swizzle::LINEAR, Swizzle::SW_4KB_S, Swizzle::SW_64KB_D] {
            let layout = Layout::new(&desc(131, 273, 2, 7, 4, 1, swizzle)).unwrap();
            for slice in 0..layout.desc.depth {
                for (mip, geometry) in layout.mips.iter().enumerate() {
                    let middle = layout.offset(mip as u32, geometry.width / 2, geometry.height / 2, slice).unwrap();
                    for range in [3..layout.size - 1, middle.saturating_sub(3)..middle + 9] {
                        let mut actual = Vec::new();
                        layout.visit_row_spans(mip as u32, slice, range.clone(), |span| {
                            for byte in 0..span.bytes {
                                let linear = span.linear + byte;
                                actual.push(((linear / 4) as u32, span.row, linear % 4, span.tiled + byte as u64));
                            }
                            true
                        }).unwrap();
                        let mut expected = Vec::new();
                        for y in 0..geometry.height {
                            for x in 0..geometry.width {
                                let at = layout.offset(mip as u32, x, y, slice).unwrap();
                                for byte in 0..4 {
                                    let address = at + byte as u64;
                                    if range.contains(&address) { expected.push((x, y, byte, address)); }
                                }
                            }
                        }
                        actual.sort_unstable();
                        expected.sort_unstable();
                        assert_eq!(actual, expected);
                    }
                }
            }
        }
    }

    #[test]
    fn page_access_reads_a_fraction_of_native_payload_and_rejects_broken_directory() {
        use std::{cell::Cell, rc::Rc};

        struct Meter<'a>(Cursor<&'a [u8]>, Rc<Cell<usize>>);
        impl Read for Meter<'_> {
            fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
                let read = self.0.read(output)?;
                self.1.set(self.1.get() + read);
                Ok(read)
            }
        }
        impl Seek for Meter<'_> {
            fn seek(&mut self, to: SeekFrom) -> io::Result<u64> { self.0.seek(to) }
        }

        let (layout, tiled, dds) = fixture(desc(1024, 1024, 1, 11, 4, 1, Swizzle::SW_64KB_D), 28, false);
        let mut padding = Vec::new();
        write(&mut padding, &layout, &[4; 32], &tiled).unwrap();
        let reads = Rc::new(Cell::new(0));
        let from = tiled.len() / (128 << 10) * (64 << 10);
        let mut output = vec![0; 64 << 10];
        let mut reader = Reader::open(layout.clone(), &[4; 32], Meter(Cursor::new(&dds), reads.clone()), Cursor::new(&padding)).unwrap();
        assert_eq!(reader.size(), layout.size);
        assert!(reader.metadata_bytes() < 1 << 20);
        let admission = reads.get();
        reader.restore_range(from as u64, &mut output).unwrap();
        assert_eq!(output, tiled[from..from + output.len()]);
        let first_read = reads.get() - admission;
        assert!(first_read < dds.len() / 2, "a page access must not reread the whole native texture");
        let before = reads.get();
        output.fill(0x91);
        reader.restore_range(from as u64, &mut output).unwrap();
        assert_eq!(output, tiled[from..from + output.len()]);
        assert_eq!(reads.get() - before, first_read, "subsequent restores do not reparse the DDS header");
        output.fill(0x91);
        assert!(reader.restore_range(layout.size, &mut output).is_err());
        assert!(output.iter().all(|&byte| byte == 0x91));
        drop(reader);

        let offset = u64::from_le_bytes(padding[HEADER + 8..HEADER + 16].try_into().unwrap());
        padding[HEADER + 8..HEADER + 16].copy_from_slice(&(offset + 1).to_le_bytes());
        output.fill(0x91);
        assert!(restore_range(&layout, &[4; 32], Cursor::new(&dds), Cursor::new(&padding), from as u64, &mut output).is_err());
        assert!(output.iter().all(|&byte| byte == 0x91), "directory admission precedes materialization");
    }

    #[test]
    fn admission_rejects_geometry_mismatch_even_when_directory_and_file_lengths_agree() {
        let (layout, tiled, dds) = fixture(desc(13, 7, 1, 4, 1, 1, Swizzle::SW_4KB_S), 61, false);
        let mut padding = Vec::new();
        write(&mut padding, &layout, &[5; 32], &tiled).unwrap();
        let records = u32::from_le_bytes(padding[104..108].try_into().unwrap()) as usize;
        let count = u32::from_le_bytes(padding[HEADER + 4..HEADER + 8].try_into().unwrap());
        assert!(records > 0 && count > 1);
        padding[HEADER + 4..HEADER + 8].copy_from_slice(&(count - 1).to_le_bytes());
        for record in 1..records {
            let from = HEADER + record * 16 + 8;
            let offset = u64::from_le_bytes(padding[from..from + 8].try_into().unwrap());
            padding[from..from + 8].copy_from_slice(&(offset - 1).to_le_bytes());
        }
        let payload = u64::from_le_bytes(padding[108..116].try_into().unwrap());
        padding[108..116].copy_from_slice(&(payload - 1).to_le_bytes());
        padding.pop();
        assert!(Reader::open(layout, &[5; 32], Cursor::new(dds), Cursor::new(padding)).is_err());
    }
}
