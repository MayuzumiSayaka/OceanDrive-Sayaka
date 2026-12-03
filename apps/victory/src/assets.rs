//! Read-only metadata census for the offline asset conversion path.

use std::collections::BTreeMap;
use std::fs::File;
use std::io::BufReader;
use std::path::PathBuf;

use anyhow::{Context, Result};
use victory_game::ttpf::Store;

pub(crate) fn texture_store_paths(paths: impl IntoIterator<Item = PathBuf>) -> Result<Vec<PathBuf>> {
    let mut files = Vec::new();
    for root in paths {
        if root.is_file() { files.push(root); continue; }
        for item in walkdir::WalkDir::new(&root).follow_links(false) {
            let item = item.with_context(|| format!("walk {}", root.display()))?;
            if item.file_type().is_file()
                && item.path().extension().is_some_and(|e| e.eq_ignore_ascii_case("ttpf")) {
                files.push(item.into_path());
            }
        }
    }
    files.sort();
    files.dedup();
    anyhow::ensure!(!files.is_empty(), "no standalone texture stores found");
    Ok(files)
}

pub fn run(paths: Vec<PathBuf>) -> Result<()> {
    let files = texture_store_paths(paths)?;
    let mut formats = BTreeMap::<(u32, u32), u64>::new();
    let mut codecs = BTreeMap::<u8, (u64, u64, u64)>::new();
    let (mut textures, mut chunks, mut file_bytes) = (0u64, 0u64, 0u64);
    let mut max_chunk_scratch = 0;
    for path in &files {
        let file = File::open(path).with_context(|| format!("open {}", path.display()))?;
        // Buffer only metadata reads; Store never allocates using file counts.
        let mut store = Store::open(BufReader::with_capacity(4096, file))
            .with_context(|| format!("texture-store header {}", path.display()))?;
        file_bytes += store.header.file_bytes;
        let mut found = 0u64;
        store.visit_chunks(|chunk| {
            let counts = codecs.entry(chunk.codec).or_default();
            let encoded = chunk.stored.end - chunk.stored.start;
            let decoded = chunk.virtual_range.end - chunk.virtual_range.start;
            counts.0 += 1;
            counts.1 += encoded;
            counts.2 += decoded;
            max_chunk_scratch = max_chunk_scratch.max(if chunk.codec == 0 { decoded } else { encoded + decoded });
            found += 1;
            Ok(())
        }).with_context(|| format!("chunk table {}", path.display()))?;
        store.visit_textures(|texture| {
            *formats.entry((texture.format(), texture.kind())).or_default() += 1;
            Ok(())
        }).with_context(|| format!("texture index {}", path.display()))?;
        textures += u64::from(store.header.textures);
        chunks += found;
        println!("{}: {} textures, {found} chunks, index version {:#x}",
            path.display(), store.header.textures, store.header.index_version);
    }
    println!("stores {} textures {textures} chunks {chunks} file_bytes {file_bytes}", files.len());
    println!("largest chunk input and decoded payload {max_chunk_scratch} bytes");
    for ((format, kind), count) in formats { println!("format {format} kind {kind}: {count}"); }
    for (codec, (count, stored, virtual_bytes)) in codecs {
        println!("codec {codec:#04x}: {count} chunks, {stored} stored bytes, {virtual_bytes} virtual bytes");
    }
    println!("Metadata only: payloads were not decoded; inferred mip corrections are not applied.");
    Ok(())
}
