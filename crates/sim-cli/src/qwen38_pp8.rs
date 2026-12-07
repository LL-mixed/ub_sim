//! Standalone Qwen3.8 stage diagnostics.
use anyhow::{ensure, Context, Result};
use serde::Deserialize;
use std::ffi::c_void;
use std::fs;
use std::path::{Path, PathBuf};
use w5_qwen38_stage::{HiddenInput, ReadMetrics, Stage, HIDDEN_BYTES, VOCAB};

#[derive(Deserialize)]
struct Job {
    bundle: PathBuf,
    runtime_manifest: PathBuf,
    rank: usize,
    token_ids: Vec<u64>,
    input_hidden: Option<PathBuf>,
    output_hidden: Option<PathBuf>,
    guest_library: Option<PathBuf>,
    decode_steps: Option<usize>,
    #[serde(default)]
    hidden_input: HiddenInput,
}

type Begin = unsafe extern "C" fn(*mut c_void, u32, u64, u64, *mut *const u8, *mut u64) -> i32;
type Publish = unsafe extern "C" fn(*mut c_void, u64, *const u8, u64, u64, u64, u64, u64) -> i32;
type Finish = unsafe extern "C" fn(*mut c_void) -> i32;
type Close = unsafe extern "C" fn(*mut *mut c_void) -> i32;

struct Guest {
    _library: libloading::Library,
    handle: *mut c_void,
    begin: Begin,
    publish: Publish,
    finish: Finish,
    close: Close,
}

impl Guest {
    fn open(path: &Path) -> Result<Self> {
        unsafe {
            let lib = libloading::Library::new(path)?;
            let open =
                *lib.get::<unsafe extern "C" fn(*mut *mut c_void) -> i32>(b"w5_pypto_rank_open")?;
            let mut guest = Self {
                begin: *lib.get(b"w5_qwen38_begin")?,
                publish: *lib.get(b"w5_qwen38_publish")?,
                finish: *lib.get(b"w5_pypto_rank_finish")?,
                close: *lib.get(b"w5_pypto_rank_close")?,
                handle: std::ptr::null_mut(),
                _library: lib,
            };
            let rc = open(&mut guest.handle);
            ensure!(
                rc == 0 && !guest.handle.is_null(),
                "open Memory Service rank: {rc}"
            );
            Ok(guest)
        }
    }

    fn input(&mut self, rank: usize, step: usize, size: usize) -> Result<(&[u8], u64)> {
        let mut ptr = std::ptr::null();
        let mut previous = 0;
        let rc = unsafe {
            (self.begin)(
                self.handle,
                rank as u32,
                step as u64,
                size as u64,
                &mut ptr,
                &mut previous,
            )
        };
        ensure!(
            rc == 0 && (rank == 0) == ptr.is_null(),
            "acquire upstream hidden on rank {rank}, step {step}: {rc}"
        );
        // The C rank owns the imported mapping and holds its read lease until publish/close.
        Ok((
            if ptr.is_null() {
                &[]
            } else {
                unsafe { std::slice::from_raw_parts(ptr, size) }
            },
            previous,
        ))
    }
}

impl Drop for Guest {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            let rc = unsafe { (self.close)(&mut self.handle) };
            if rc != 0 {
                eprintln!("Qwen3.8 rank cleanup returned {rc}");
            }
        }
    }
}

fn run(job: Job) -> Result<()> {
    let steps = job.decode_steps.unwrap_or(1);
    ensure!(
        (1..=128).contains(&steps)
            && !job.token_ids.is_empty()
            && job.token_ids.len() <= 129 - steps,
        "sequence exceeds 128 positions"
    );
    ensure!(
        job.token_ids.iter().all(|&id| id < VOCAB as u64),
        "token outside vocabulary"
    );
    ensure!(
        if job.guest_library.is_some() {
            job.input_hidden.is_none()
        } else {
            steps == 1 && (job.rank == 0) == job.input_hidden.is_none()
        },
        "invalid stage input for selected provider"
    );
    let mut guest = job.guest_library.as_deref().map(Guest::open).transpose()?;
    let input = match &job.input_hidden {
        Some(path) => {
            let bytes = fs::read(path)?;
            ensure!(
                bytes.len() == HIDDEN_BYTES * job.token_ids.len(),
                "invalid incoming hidden length"
            );
            bytes
        }
        None => Vec::new(),
    };
    let mut stage = Stage::open(
        &job.bundle,
        &job.runtime_manifest,
        job.rank,
        job.hidden_input,
    )?;
    let mut output = Vec::new();
    let mut tokens = Vec::new();
    let mut total_reads = 0;
    let mut positions = 0;
    for step in 0..steps {
        if job.rank == 0 && step == 0 {
            println!("[w4_guest] stage qwen38_request_start status=ok");
        }
        let count = if step == 0 { job.token_ids.len() } else { 1 };
        let (step_input, previous) = match guest.as_mut() {
            Some(rank) => rank.input(job.rank, step, count * HIDDEN_BYTES)?,
            None => (&input[..], 0),
        };
        let mut step_output = vec![0u8; count * HIDDEN_BYTES];
        let mut metrics = ReadMetrics::default();
        let mut checksum = 0;
        let mut sampled = 0;
        for (index, hidden) in step_output.chunks_exact_mut(HIDDEN_BYTES).enumerate() {
            let token = if step == 0 {
                job.token_ids[index]
            } else {
                previous
            };
            let source = if job.rank == 0 {
                &[][..]
            } else {
                &step_input[index * HIDDEN_BYTES..(index + 1) * HIDDEN_BYTES]
            };
            let mut logits = (job.rank == 7 && (job.guest_library.is_none() || index + 1 == count))
                .then(|| vec![0u8; VOCAB * 4]);
            let current = stage.run_position(token, source, hidden, logits.as_deref_mut())?;
            metrics.reads += current.reads;
            metrics.read_bytes += current.read_bytes;
            metrics.read_ns += current.read_ns;
            metrics.copy_ns += current.copy_ns;
            metrics.copied_bytes += current.copied_bytes;
            if let Some(logits) = logits {
                let mut best = (0, f32::NEG_INFINITY);
                for (id, word) in logits.chunks_exact(4).enumerate() {
                    let score = f32::from_ne_bytes(word.try_into()?);
                    ensure!(score.is_finite(), "nonfinite logits");
                    if score > best.1 {
                        best = (id, score);
                    }
                }
                tokens.push(best.0);
                sampled = best.0 as u64;
                checksum = logits.iter().fold(0xcbf29ce484222325u64, |h, &v| {
                    (h ^ u64::from(v)).wrapping_mul(0x100000001b3)
                });
            }
        }
        positions += count;
        total_reads += metrics.reads;
        if let Some(rank) = guest.as_mut() {
            let mode = if job.hidden_input == HiddenInput::CopyLocal {
                "copy-local"
            } else {
                "direct"
            };
            println!("[w4_guest] stage qwen38_input_timing node={} step={step} mode={mode} copied_bytes={} copy_ns={} read_ns={} status=ok",
                     job.rank + 1, metrics.copied_bytes, metrics.copy_ns, metrics.read_ns);
            let rc = unsafe {
                (rank.publish)(
                    rank.handle,
                    step as u64,
                    step_output.as_ptr(),
                    step_output.len() as u64,
                    sampled,
                    checksum,
                    metrics.reads,
                    metrics.read_bytes,
                )
            };
            ensure!(rc == 0, "publish rank {} step {step}: {rc}", job.rank);
            if step + 1 < steps {
                println!("[w4_guest] pass");
            }
        }
        if job.output_hidden.is_some() {
            output.extend_from_slice(&step_output);
        }
    }
    if let Some(rank) = guest.as_mut() {
        let rc = unsafe { (rank.finish)(rank.handle) };
        ensure!(rc == 0, "finish PP8 request: {rc}");
        let rc = unsafe { (rank.close)(&mut rank.handle) };
        ensure!(rc == 0, "close PP8 request: {rc}");
        println!("[w4_guest] pass");
    }
    stage.close()?;
    if let Some(path) = job.output_hidden {
        fs::write(path, output)?;
    }
    println!(
        "{}",
        serde_json::json!({"rank":job.rank,"positions":positions,"top1":tokens,
        "input_provider":if guest.is_some() {"obmm"} else {"file-backed diagnostic"},"hidden_reads":total_reads})
    );
    Ok(())
}

pub fn cli() -> Result<()> {
    let args: Vec<_> = std::env::args_os().skip(2).collect();
    ensure!(
        args.len() == 2 && args[0] == "--job",
        "usage: sim-cli qwen38-pp8-run-stage --job <rank-job.json>"
    );
    let path = Path::new(&args[1]);
    let job = serde_json::from_slice(&fs::read(path).with_context(|| path.display().to_string())?)
        .with_context(|| path.display().to_string())?;
    run(job)
}
