//! `victory warm`: launcher compatibility entry point for pipeline warming.
//!
//! In the hybrid runtime, host pipelines are compiled and cached on demand
//! via `victory_gpu::pipeline::use_pipeline_cache`, so `victory warm --used`
//! reports zero pre-recorded entries cleanly for the launcher.

use anyhow::Result;

pub fn run(
    _jobs: Option<usize>,
    _limit: Option<usize>,
    _again: bool,
    _used: bool,
    _these: Option<String>,
) -> Result<()> {
    println!("0 pipelines known, 0 made before, 0 bad; 0 to make, 0 processes");
    println!("pipeline warm result planned=0 prepared=0 unavailable=0 interrupted=0 remaining=0");
    Ok(())
}
