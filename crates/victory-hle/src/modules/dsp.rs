//! The console's audio DSP (`chad.dll`): streams that convolve blocks of
//! float samples with an impulse response (reverb), or run other block
//! transforms, on a coprocessor.
//!
//! A title connects once with a memory block for the DSP, activates
//! streams, and submits one command per block (gains, an input and an
//! output buffer). Activation hands back a status block whose second word is
//! the ticket of the last completed command and whose fourth is its result;
//! the title checks it one block later and treats a late command as an
//! overrun. Commands complete when submitted here.
//!
//! Mono convolutions of 1024-frame blocks are computed on the CPU ([`conv`]):
//! the only streams the title activates (one wet-only convolution on each
//! channel of its two reverb submixes; four 256-frame mixer blocks make one
//! command, gains 1 and 1, input and output apart). The impulse response is
//! the title's wave asset as stored, in the coprocessor's own layout:
//! 2048-float partitions of interleaved complex bins (a last partition
//! starting with the word 0xFFFFACE1 is a marker, not response), convolved
//! with a ring of the input blocks' spectra. The title's code computes no
//! transform, so the layout is read off the assets, not off the code.
// shortcut: stereo and 512-frame convolutions, and the other block
// transforms, are not computed (the title activates none); their outputs
// are zeros. A command is computed where it is submitted, on the title's
// mixer thread.
#![allow(non_snake_case)]
#![allow(clippy::not_unsafe_ptr_arg_deref)]

use std::ffi::c_void;
use std::sync::Mutex;

use super::xasync::E_INVALIDARG;
use super::xgameruntime::{HRESULT, S_OK};
use crate::{HleModule, hle_export};

const E_POINTER: HRESULT = 0x8000_4003_u32 as i32;
const E_OUTOFMEMORY: HRESULT = 0x8007_000E_u32 as i32;

const CONVOLUTION: u32 = 1;
/// Option bits that need a stereo stream, and one convolution refuses.
const STEREO_OPTIONS: u32 = 2 | 8;
const NOT_FOR_CONVOLUTION: u32 = 4;

pub struct Dsp {
    max_streams: u32,
    active: Mutex<u32>,
}

/// What activation describes.
#[repr(C, packed)]
pub struct StreamDesc {
    kind: u32,
    options: u32,
    frames: u32,
    channels: u32,
    ir_floats: u32,
    ir: *const f32,
}

/// The status block a stream's owner polls.
#[repr(C)]
pub struct Status {
    submitted: u32,
    completed: u32,
    reserved: u32,
    result: HRESULT,
}

pub struct Stream {
    dsp: *mut Dsp,
    frames: u32,
    channels: u32,
    status: Box<Status>,
    /// A mono convolution of 1024-frame blocks, computed here ([`conv`]);
    /// `None` for every other stream, whose output is silence.
    conv: Option<conv::Convolver>,
}

/// CPU convolution of mono 1024-frame blocks with a partitioned
/// frequency-domain impulse response.
pub mod conv {
    use std::sync::OnceLock;

    /// Frames in one block.
    pub const BLOCK: usize = 1024;
    /// The transform's size, and the floats in one impulse response
    /// partition (bins 0..1024, interleaved re/im).
    const N: usize = 2 * BLOCK;
    /// The first word of a trailing partition that is not response.
    const MARKER: u32 = 0xFFFF_ACE1;

    type C = (f32, f32);

    struct Fft {
        /// `(cos, sin)` of 2πk/N for k in 0..N/2.
        twiddles: Vec<C>,
        reversed: Vec<u32>,
    }

    fn fft() -> &'static Fft {
        static FFT: OnceLock<Fft> = OnceLock::new();
        FFT.get_or_init(|| {
            let bits = N.trailing_zeros();
            Fft {
                twiddles: (0..N / 2)
                    .map(|k| {
                        let a = 2.0 * std::f64::consts::PI * k as f64 / N as f64;
                        (a.cos() as f32, a.sin() as f32)
                    })
                    .collect(),
                reversed: (0..N as u32).map(|i| i.reverse_bits() >> (32 - bits)).collect(),
            }
        })
    }

    impl Fft {
        /// In place, unnormalized: forward with e^(-2πi kn/N), inverse
        /// with e^(+2πi kn/N).
        fn run(&self, buf: &mut [C], inverse: bool) {
            for i in 0..N {
                let j = self.reversed[i] as usize;
                if i < j {
                    buf.swap(i, j);
                }
            }
            let mut len = 2;
            while len <= N {
                let half = len / 2;
                let step = N / len;
                for start in (0..N).step_by(len) {
                    for j in 0..half {
                        let (c, s) = self.twiddles[j * step];
                        let (wr, wi) = if inverse { (c, s) } else { (c, -s) };
                        let (br, bi) = buf[start + j + half];
                        let t = (br * wr - bi * wi, br * wi + bi * wr);
                        let a = buf[start + j];
                        buf[start + j] = (a.0 + t.0, a.1 + t.1);
                        buf[start + j + half] = (a.0 - t.0, a.1 - t.1);
                    }
                }
                len *= 2;
            }
        }
    }

    pub struct Convolver {
        /// The response's partitions in Structure-of-Arrays layout (`BLOCK` floats per partition).
        ir_re: Vec<f32>,
        ir_im: Vec<f32>,
        /// The last `partitions` input spectra in SoA layout, newest at `pos`.
        ring_re: Vec<f32>,
        ring_im: Vec<f32>,
        pos: usize,
        partitions: usize,
        work: Vec<C>,
        acc_re: Vec<f32>,
        acc_im: Vec<f32>,
    }

    impl Convolver {
        /// From the title's impulse response; `None` if it holds no whole
        /// partition of response.
        pub fn new(ir: &[f32]) -> Option<Self> {
            let mut partitions = ir.len() / N;
            if partitions > 0 && ir[(partitions - 1) * N].to_bits() == MARKER {
                partitions -= 1;
            }
            if partitions == 0 {
                return None;
            }
            let total = partitions * BLOCK;
            let mut ir_re = Vec::with_capacity(total);
            let mut ir_im = Vec::with_capacity(total);
            for k in 0..partitions {
                let part = &ir[k * N..][..N];
                for b in 0..BLOCK {
                    ir_re.push(part[2 * b]);
                    ir_im.push(part[2 * b + 1]);
                }
            }
            Some(Self {
                ir_re,
                ir_im,
                ring_re: vec![0.0; total],
                ring_im: vec![0.0; total],
                pos: 0,
                partitions,
                work: vec![(0.0, 0.0); N],
                acc_re: vec![0.0; BLOCK],
                acc_im: vec![0.0; BLOCK],
            })
        }

        /// One block: `output` is the convolution's newest 1024 samples,
        /// scaled by the gain ramping from `gains[0]` to `gains[1]`.
        pub fn process(&mut self, input: &[f32; BLOCK], gains: [f32; 2], output: &mut [f32]) {
            let fft = fft();
            let work = &mut self.work;
            for (w, &x) in work[..BLOCK].iter_mut().zip(input) {
                *w = (x, 0.0);
            }
            work[BLOCK..].fill((0.0, 0.0));
            fft.run(work, false);
            let slot_re = &mut self.ring_re[self.pos * BLOCK..][..BLOCK];
            let slot_im = &mut self.ring_im[self.pos * BLOCK..][..BLOCK];
            for (b, &(re, im)) in work[..BLOCK].iter().enumerate() {
                slot_re[b] = re;
                slot_im[b] = im;
            }

            let acc_re = &mut self.acc_re[..BLOCK];
            let acc_im = &mut self.acc_im[..BLOCK];
            acc_re.fill(0.0);
            acc_im.fill(0.0);
            for k in 0..self.partitions {
                let t = (self.pos + self.partitions - k) % self.partitions;
                let xr = &self.ring_re[t * BLOCK..][..BLOCK];
                let xi = &self.ring_im[t * BLOCK..][..BLOCK];
                let hr = &self.ir_re[k * BLOCK..][..BLOCK];
                let hi = &self.ir_im[k * BLOCK..][..BLOCK];
                for b in 0..BLOCK {
                    let (x_r, x_i, h_r, h_i) = (xr[b], xi[b], hr[b], hi[b]);
                    acc_re[b] += x_r * h_r - x_i * h_i;
                    acc_im[b] += x_r * h_i + x_i * h_r;
                }
            }

            for b in 0..BLOCK {
                work[b] = (acc_re[b], acc_im[b]);
            }
            work[BLOCK] = (0.0, 0.0);
            for b in 1..BLOCK {
                work[N - b] = (acc_re[b], -acc_im[b]);
            }
            fft.run(work, true);

            let scale = 2.0 / N as f32;
            let [g0, g1] = gains;
            for (i, out) in output[..BLOCK].iter_mut().enumerate() {
                let g = g0 + (g1 - g0) * i as f32 / BLOCK as f32;
                *out = work[BLOCK + i].0 * scale * g;
            }
            self.pos = (self.pos + 1) % self.partitions;
        }
    }
}

/// One block of work.
#[repr(C)]
pub struct Command {
    gains: [f32; 2],
    input: *const f32,
    output: *mut f32,
    reserved: u64,
}

pub extern "system" fn XDspConnectWithMaximumStreamLimit(
    base: *mut c_void,
    base_length: u32,
    ir_seconds: u32,
    max_streams: u32,
    max_channels: u32,
    out: *mut *mut Dsp,
) -> HRESULT {
    if base.is_null()
        || !(0x1_0000..=0x1F40_0000).contains(&base_length)
        || ir_seconds > 0x80
        || max_streams > 0x100
        || max_channels > 2
    {
        return E_INVALIDARG;
    }
    if out.is_null() {
        return E_POINTER;
    }
    tracing::debug!(
        base_length,
        ir_seconds,
        max_streams,
        max_channels,
        "audio DSP: connected"
    );
    let dsp = Box::new(Dsp {
        max_streams,
        active: Mutex::new(0),
    });
    // SAFETY: checked non-null.
    unsafe { out.write(Box::into_raw(dsp)) };
    S_OK
}

pub extern "system" fn XDspDisconnect(dsp: *mut Dsp) -> HRESULT {
    if dsp.is_null() {
        return E_INVALIDARG;
    }
    // SAFETY: made by `XDspConnectWithMaximumStreamLimit`; disconnected
    // once, after its streams.
    drop(unsafe { Box::from_raw(dsp) });
    S_OK
}

fn valid(desc: &StreamDesc) -> bool {
    let (kind, options, frames, channels) = (desc.kind, desc.options, desc.frames, desc.channels);
    let shape = if kind == CONVOLUTION {
        (1..=2).contains(&channels)
            && matches!(frames, 0x200 | 0x400)
            && options & NOT_FOR_CONVOLUTION == 0
    } else {
        channels == 1 && matches!(frames, 0x200 | 0x400 | 0x800)
    };
    shape && (options & STEREO_OPTIONS == 0 || channels == 2)
}

pub extern "system" fn XDspActivate(
    dsp: *mut Dsp,
    desc: *const StreamDesc,
    status: *mut *const Status,
    stream: *mut *mut Stream,
) -> HRESULT {
    if status.is_null() || stream.is_null() {
        return E_POINTER;
    }
    if dsp.is_null() || desc.is_null() {
        return E_INVALIDARG;
    }
    // SAFETY: checked non-null; the title passes its description.
    let desc = unsafe { &*desc };
    if !valid(desc) {
        return E_INVALIDARG;
    }
    let (kind, options, frames, channels) = (desc.kind, desc.options, desc.frames, desc.channels);
    tracing::trace!(
        kind,
        options,
        frames,
        channels,
        "audio DSP stream: activated"
    );
    {
        // SAFETY: a connection from `XDspConnectWithMaximumStreamLimit`.
        let dsp = unsafe { &*dsp };
        let mut active = dsp.active.lock().unwrap_or_else(|e| e.into_inner());
        if *active >= dsp.max_streams {
            return E_OUTOFMEMORY;
        }
        *active += 1;
    }
    let conv = if kind == CONVOLUTION && channels == 1 && frames == conv::BLOCK as u32 {
        let (ir, ir_floats) = (desc.ir, desc.ir_floats);
        // SAFETY: the title's impulse response, `ir_floats` floats, read
        // (copied) here at activation as the hardware takes it.
        let ir = (!ir.is_null() && ir_floats != 0)
            .then(|| unsafe { std::slice::from_raw_parts(ir, ir_floats as usize) });
        ir.and_then(conv::Convolver::new)
    } else {
        None
    };
    let new = Box::new(Stream {
        dsp,
        conv,
        frames: desc.frames,
        channels: desc.channels,
        status: Box::new(Status {
            submitted: 0,
            completed: 0,
            reserved: 0,
            result: S_OK,
        }),
    });
    // SAFETY: checked non-null.
    unsafe {
        status.write(&*new.status);
        stream.write(Box::into_raw(new));
    }
    S_OK
}

pub extern "system" fn XDspDeactivate(stream: *mut Stream) -> HRESULT {
    if stream.is_null() {
        return E_INVALIDARG;
    }
    // SAFETY: made by `XDspActivate`; deactivated once.
    let stream = unsafe { Box::from_raw(stream) };
    // SAFETY: the connection outlives its streams.
    let dsp = unsafe { &*stream.dsp };
    *dsp.active.lock().unwrap_or_else(|e| e.into_inner()) -= 1;
    S_OK
}

/// Completes the command at once: a mono 1024-frame convolution's output is
/// computed ([`conv`]); any other stream's is silence.
pub extern "system" fn XDspSubmitCommand(
    stream: *mut Stream,
    command: *const Command,
    ticket: *mut u32,
) -> HRESULT {
    super::audio::boost_current_audio_thread();
    if stream.is_null() || command.is_null() {
        return E_INVALIDARG;
    }
    // SAFETY: a stream from `XDspActivate`, the title's command.
    let (stream, command) = unsafe { (&mut *stream, &*command) };
    if !command.output.is_null() {
        if let (Some(c), false) = (stream.conv.as_mut(), command.input.is_null()) {
            // SAFETY: the title's input and output buffers each hold one
            // block of the stream (1024 mono frames) and are apart.
            let (input, output) = unsafe {
                (
                    &*command.input.cast::<[f32; conv::BLOCK]>(),
                    std::slice::from_raw_parts_mut(command.output, conv::BLOCK),
                )
            };
            c.process(input, command.gains, output);
        } else {
            let samples = (stream.frames * stream.channels) as usize;
            // SAFETY: the title's output buffer holds one block of the stream.
            unsafe { std::ptr::write_bytes(command.output, 0, samples) };
        }
    }
    // The output is written before the status says the command completed.
    std::sync::atomic::fence(std::sync::atomic::Ordering::Release);
    let status = &mut *stream.status;
    let next = status.submitted.wrapping_add(1);
    // SAFETY: the status block is read by title code on other threads.
    unsafe {
        std::ptr::write_volatile(&mut status.submitted, next);
        std::ptr::write_volatile(&mut status.result, S_OK);
        std::ptr::write_volatile(&mut status.completed, next);
    }
    if !ticket.is_null() {
        // SAFETY: optional out parameter.
        unsafe { ticket.write(next) };
    }
    S_OK
}

pub(crate) fn module() -> HleModule {
    HleModule {
        name: "dsp",
        dlls: &["chad.dll"],
        exports: vec![
            hle_export!(XDspConnectWithMaximumStreamLimit),
            hle_export!(XDspDisconnect),
            hle_export!(XDspActivate),
            hle_export!(XDspDeactivate),
            hle_export!(XDspSubmitCommand),
        ],
    }
}

#[cfg(test)]
mod tests {
    use super::conv::{BLOCK, Convolver};

    #[test]
    fn conv_soa_matches_naive_reference() {
        let n = 2 * BLOCK;
        let partitions = 3;
        let mut ir = vec![0.0f32; partitions * n];
        for k in 0..partitions {
            for b in 0..BLOCK {
                let phase = ((k * 37 + b * 13) % 100) as f32 * 0.01;
                ir[k * n + 2 * b] = phase - 0.5;
                ir[k * n + 2 * b + 1] = (phase * 0.5) - 0.25;
            }
        }
        let mut convolver = Convolver::new(&ir).expect("valid IR");

        // Naive reference: forward DFT -> AoS complex MAC over partitions -> inverse DFT + gain ramp.
        let inv_n = 1.0f64 / n as f64;
        let mut ref_ring = vec![(0.0f32, 0.0f32); partitions * BLOCK];
        let mut ref_pos = 0usize;

        for step in 0..4 {
            let mut input = [0.0f32; BLOCK];
            for (i, s) in input.iter_mut().enumerate() {
                *s = ((i + step * 19) as f32 * 0.07).sin() * 0.25;
            }
            let gains = [0.8, 1.0];
            let mut out = [0.0f32; BLOCK];
            convolver.process(&input, gains, &mut out);

            // Reference forward DFT on bins 0..BLOCK (matches overlap-save 2*BLOCK FFT).
            let slot = &mut ref_ring[ref_pos * BLOCK..][..BLOCK];
            for b in 0..BLOCK {
                let mut re = 0.0f64;
                let mut im = 0.0f64;
                for (i, &x) in input.iter().enumerate() {
                    let a = -2.0 * std::f64::consts::PI * (b * i) as f64 * inv_n;
                    re += x as f64 * a.cos();
                    im += x as f64 * a.sin();
                }
                slot[b] = (re as f32, im as f32);
            }

            // Reference AoS complex multiply across partitions.
            let mut acc = vec![(0.0f32, 0.0f32); BLOCK];
            for k in 0..partitions {
                let t = (ref_pos + partitions - k) % partitions;
                for b in 0..BLOCK {
                    let (xr, xi) = ref_ring[t * BLOCK + b];
                    let hr = ir[k * n + 2 * b];
                    let hi = ir[k * n + 2 * b + 1];
                    acc[b].0 += xr * hr - xi * hi;
                    acc[b].1 += xr * hi + xi * hr;
                }
            }

            // Reference inverse DFT for upper half (BLOCK..N) using Hermitian symmetry.
            let scale = 2.0 / n as f32;
            for i in 0..BLOCK {
                let idx = BLOCK + i;
                let mut re = acc[0].0 as f64;
                for b in 1..BLOCK {
                    let a = 2.0 * std::f64::consts::PI * (b * idx) as f64 * inv_n;
                    let (ar, ai) = (acc[b].0 as f64, acc[b].1 as f64);
                    // X[b]*e^(+i*a) + conj(X[b])*e^(-i*a) = 2 * Re(X[b] * e^(i*a))
                    re += 2.0 * (ar * a.cos() - ai * a.sin());
                }
                let g = gains[0] + (gains[1] - gains[0]) * i as f32 / BLOCK as f32;
                let expected = (re as f32) * scale * g;
                assert!(
                    (out[i] - expected).abs() < 1e-4,
                    "step {step} sample {i}: got {}, expected {expected}",
                    out[i]
                );
            }
            ref_pos = (ref_pos + 1) % partitions;
        }
    }
}
