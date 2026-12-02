//! Execute one real, rank-local PyPTO graph against a packed Qwen3.8 checkpoint.
use anyhow::{bail, ensure, Context, Result};
use serde::Deserialize;
use sim_chipbackend_simpler as sim;
use std::collections::BTreeMap;
use std::ffi::c_void;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;

const WIDTH: usize = 5120;
const ROWS: usize = 16;
const HIDDEN_BYTES: usize = ROWS * WIDTH * 2;
const VOCAB: usize = 248320;
const APERTURE: u64 = 0x7000_0000_0000;
const BACKING: u64 = 0x1_0000_0000;

#[derive(Deserialize)]
struct Bank {
    name: String,
    file: PathBuf,
    dtype: String,
    shape: Vec<u32>,
}
#[derive(Deserialize)]
struct RankBanks {
    rank: usize,
    tensors: Vec<Bank>,
}
#[derive(Deserialize)]
struct Banks {
    ranks: Vec<RankBanks>,
    shared: Vec<Bank>,
}
#[derive(Deserialize)]
struct Program {
    signature: Vec<String>,
    kernel_ids: Vec<i32>,
}
#[derive(Deserialize)]
struct Binary {
    source: PathBuf,
}
#[derive(Deserialize)]
struct NativeRuntime {
    host_runtime_library: Binary,
    aicpu_binary: Binary,
    aicore_binary: Binary,
    runtime_env: BTreeMap<String, String>,
}
#[derive(Deserialize)]
struct RuntimeManifest {
    runtime_variant: String,
    simpler_runtime: NativeRuntime,
}

const STAGE_BANKS: [&str; 22] = [
    "input_norms",
    "post_norms",
    "mlp_gates",
    "mlp_ups",
    "mlp_downs",
    "delta_qkvs",
    "delta_convs",
    "delta_as",
    "delta_bs",
    "delta_zs",
    "delta_a_logs",
    "delta_dt_biases",
    "delta_norms",
    "delta_outs",
    "attn_qs",
    "attn_ks",
    "attn_vs",
    "attn_q_norms",
    "attn_k_norms",
    "attn_outs",
    "cos_table",
    "sin_table",
];

fn json<T: serde::de::DeserializeOwned>(path: &Path) -> Result<T> {
    serde_json::from_slice(&fs::read(path).with_context(|| path.display().to_string())?)
        .with_context(|| path.display().to_string())
}

fn matches_weight_shape(name: &str, compiled: &[i64], packed: &[u32]) -> bool {
    // The pinned logits graph specializes its symbolic final-norm width to the model width.
    if name == "final_norm" && compiled == [1, -1] {
        return packed == [1, WIDTH as u32];
    }
    compiled
        .iter()
        .copied()
        .eq(packed.iter().map(|&n| i64::from(n)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolves_only_the_pinned_dynamic_weight_dimension() {
        assert!(matches_weight_shape("final_norm", &[1, -1], &[1, 5120]));
        assert!(!matches_weight_shape("final_norm", &[1, -1], &[1, 4096]));
        assert!(!matches_weight_shape("lm_head", &[8, -1], &[8, 5120]));
        assert!(matches_weight_shape(
            "input_norms",
            &[8, 1, 5120],
            &[8, 1, 5120]
        ));
    }
}

fn tensor(bytes: &mut [u8], shape: &[u32], dtype: sim::DataType) -> Result<sim::Tensor> {
    let expected = shape
        .iter()
        .try_fold(dtype.element_size(), |n, d| n.checked_mul(*d as usize));
    ensure!(
        expected == Some(bytes.len()),
        "invalid tensor storage {shape:?}"
    );
    // a2a3sim consumes CPU-addressable storage; the caller owns it through wait_run.
    Ok(sim::Tensor::from_shape(
        bytes.as_mut_ptr() as u64,
        bytes.len() as u64,
        shape,
        dtype,
        true,
    )?)
}

struct Input<'a> {
    bytes: &'a [u8],
    calls: AtomicU64,
    transferred: AtomicU64,
    read_ns: AtomicU64,
}

unsafe extern "C" fn read_input(
    context: *mut c_void,
    request: u64,
    binding: u64,
    address: u64,
    dst: *mut c_void,
    len: u64,
) -> i32 {
    if context.is_null() || dst.is_null() || request != 1 || binding != 1 {
        return -1;
    }
    let input = &*context.cast::<Input>();
    let Some(offset) = address.checked_sub(BACKING) else {
        return -1;
    };
    let Some(end) = offset.checked_add(len) else {
        return -1;
    };
    if end > input.bytes.len() as u64 {
        return -1;
    }
    let start = Instant::now();
    std::ptr::copy_nonoverlapping(
        input.bytes.as_ptr().add(offset as usize),
        dst.cast(),
        len as usize,
    );
    input
        .read_ns
        .fetch_add(start.elapsed().as_nanos() as u64, Ordering::Relaxed);
    input.calls.fetch_add(1, Ordering::Relaxed);
    input.transferred.fetch_add(len, Ordering::Relaxed);
    0
}
unsafe extern "C" fn deny_write(
    _: *mut c_void,
    _: u64,
    _: u64,
    _: u64,
    _: *const c_void,
    _: u64,
) -> i32 {
    -1
}
unsafe extern "C" fn deny_fence(_: *mut c_void, _: u64, _: u64, _: u64, _: u64, _: u32) -> i32 {
    -1
}

fn callable(dir: &Path, spec: &Program) -> Result<sim::CallableBuffer> {
    let blobs = spec
        .kernel_ids
        .iter()
        .map(|id| fs::read(dir.join(format!("kernel-{id}.so"))))
        .collect::<std::io::Result<Vec<_>>>()?;
    let kernels = spec
        .kernel_ids
        .iter()
        .zip(&blobs)
        .map(|(&func_id, binary)| sim::KernelCallableInput { func_id, binary })
        .collect::<Vec<_>>();
    let signature = spec
        .signature
        .iter()
        .map(|d| {
            Ok(match d.as_str() {
                "in" => sim::ArgDirection::In,
                "out" => sim::ArgDirection::Out,
                "inout" => sim::ArgDirection::Inout,
                _ => bail!("unsupported tensor direction {d}"),
            })
        })
        .collect::<Result<Vec<_>>>()?;
    Ok(sim::make_chip_callable(
        "aicpu_orchestration_entry",
        &fs::read(dir.join("orchestration.so"))?,
        &kernels,
        &signature,
    )?)
}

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

#[derive(Clone, Copy, Default, PartialEq, Deserialize)]
#[serde(rename_all = "kebab-case")]
enum HiddenInput {
    #[default]
    Direct,
    CopyLocal,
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
        steps > 0
            && steps <= 128
            && !job.token_ids.is_empty()
            && job.token_ids.len() <= 129 - steps,
        "sequence exceeds 128 positions"
    );
    ensure!(
        job.rank < 8 && (1..=128).contains(&job.token_ids.len()),
        "invalid PP8 rank or sequence"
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
    let weights = job.bundle.join("banks");
    let manifest: Banks = json(&weights.join("manifest.json"))?;
    ensure!(
        manifest.ranks.len() == 8 && manifest.ranks[job.rank].rank == job.rank,
        "invalid bank layout"
    );
    let mut storage = Vec::new();
    let mut banks = BTreeMap::new();
    #[derive(Deserialize)]
    struct Parameter {
        name: String,
        shape: Option<Vec<i64>>,
        dtype: String,
    }
    #[derive(Deserialize)]
    struct GraphMeta {
        params: Vec<Parameter>,
    }
    let mut shapes = BTreeMap::new();
    for entry in ["pp_embedding", "pp_stage", "pp_logits"] {
        let meta: GraphMeta = json(&job.bundle.join(entry).join("compiled_meta.json"))?;
        shapes.extend(
            meta.params
                .into_iter()
                .filter(|p| p.dtype == "bfloat16")
                .filter_map(|p| p.shape.map(|s| (p.name, s))),
        );
    }
    for bank in manifest.ranks[job.rank]
        .tensors
        .iter()
        .chain(&manifest.shared)
    {
        ensure!(
            bank.dtype == "BF16"
                && shapes.get(&bank.name).is_some_and(|s| matches_weight_shape(
                    &bank.name,
                    s,
                    &bank.shape
                ))
                && !banks.contains_key(bank.name.as_str()),
            "invalid weight bank {}",
            bank.name
        );
        let mut bytes = fs::read(weights.join(&bank.file))?;
        banks.insert(
            bank.name.as_str(),
            tensor(&mut bytes, &bank.shape, sim::DataType::Bfloat16)?,
        );
        storage.push(bytes);
    }
    let bank = |name: &str| {
        banks
            .get(name)
            .copied()
            .with_context(|| format!("missing {name} bank"))
    };
    let native_dir = job.bundle.join("native");
    let programs: BTreeMap<String, Program> = json(&native_dir.join("manifest.json"))?;
    let runtime: RuntimeManifest = json(&job.runtime_manifest)?;
    ensure!(
        runtime.runtime_variant == "TensorMapAndRingBuffer",
        "Qwen3.8 graphs require the TensorMapAndRingBuffer runtime"
    );
    let rt = runtime.simpler_runtime;
    for (name, value) in rt.runtime_env {
        std::env::set_var(name, value);
    }
    let lib = sim::RuntimeLibrary::load(&rt.host_runtime_library.source)?;
    let ctx = lib.create_context()?;
    let aicpu = fs::read(rt.aicpu_binary.source)?;
    let aicore = fs::read(rt.aicore_binary.source)?;
    lib.initialize_context(
        &ctx,
        0,
        aicpu.as_ptr(),
        aicpu.len(),
        aicore.as_ptr(),
        aicore.len(),
    )?;
    let mut callables = BTreeMap::new();
    for (id, name, needed) in [
        (0, "pp_embedding", job.rank == 0),
        (1, "pp_stage", true),
        (2, "pp_logits", job.rank == 7),
    ] {
        if needed {
            let graph = callable(
                &native_dir.join(name),
                programs.get(name).context("missing stage graph")?,
            )?;
            lib.register_prepared_callable(&ctx, &graph, id)?;
            callables.insert(name, (id, graph));
        }
    }
    let runtime_buffer = sim::RuntimeBuffer::allocate(&lib)?;
    let invoke = |name: &str,
                  tensors: &[sim::Tensor],
                  scalars: &[u64],
                  context: Option<&sim::PtoUbGmRunContext>|
     -> Result<()> {
        let (id, graph) = callables.get(name).context("unregistered graph")?;
        let args = sim::ChipStorageTaskArgs::new(tensors, scalars)?;
        lib.run_prepared_callable(
            &ctx,
            runtime_buffer.handle(),
            graph,
            &args,
            *id,
            false,
            3,
            3,
            context,
        )?;
        Ok(())
    };
    let mut states = Vec::new();
    let mut state_tensors = Vec::new();
    for (shape, dtype) in [
        (vec![6, 16, 10240], sim::DataType::Bfloat16),
        (vec![6, 48, 128, 128], sim::DataType::Float32),
        (vec![2, 128, 1024], sim::DataType::Bfloat16),
        (vec![2, 128, 1024], sim::DataType::Bfloat16),
    ] {
        let mut bytes =
            vec![0u8; shape.iter().map(|&x| x as usize).product::<usize>() * dtype.element_size()];
        state_tensors.push(tensor(&mut bytes, &shape, dtype)?);
        states.push(bytes);
    }
    let hidden_shape = [ROWS as u32, WIDTH as u32];
    let mut ids = vec![0u8; 128 * 8];
    for (i, id) in job.token_ids.iter().enumerate() {
        ids[i * 8..(i + 1) * 8].copy_from_slice(&id.to_ne_bytes());
    }
    let mut output = Vec::new();
    let mut tokens = Vec::new();
    let mut total_reads = 0;
    let mut position = 0;
    for step in 0..steps {
        if job.rank == 0 && step == 0 {
            println!("[w4_guest] stage qwen38_request_start status=ok");
        }
        let count = if step == 0 { job.token_ids.len() } else { 1 };
        let (step_input, previous) = match guest.as_mut() {
            Some(rank) => rank.input(job.rank, step, count * HIDDEN_BYTES)?,
            None => (&input[..], 0),
        };
        if step > 0 {
            ensure!(previous < VOCAB as u64, "invalid previous token");
            ids[position * 8..(position + 1) * 8].copy_from_slice(&previous.to_ne_bytes());
        }
        let ids_tensor = tensor(&mut ids, &[128], sim::DataType::Int64)?;
        let mut step_output = Vec::with_capacity(count * HIDDEN_BYTES);
        let mut step_reads = 0;
        let mut step_bytes = 0;
        let mut read_ns = 0;
        let mut copy_ns = 0;
        let mut copied_bytes = 0;
        let mut checksum = 0;
        let mut sampled = 0;
        for index in 0..count {
            let mut local = vec![0u8; HIDDEN_BYTES];
            let embedded = tensor(&mut local, &hidden_shape, sim::DataType::Bfloat16)?;
            let incoming = if job.rank == 0 {
                invoke(
                    "pp_embedding",
                    &[ids_tensor, bank("embedding")?, embedded],
                    &[position as u64],
                    None,
                )?;
                embedded
            } else {
                sim::Tensor::from_ub_gm(
                    APERTURE,
                    HIDDEN_BYTES as u64,
                    &hidden_shape,
                    &[WIDTH as u32, 1],
                    sim::DataType::Bfloat16,
                )?
            };
            let mut args = vec![incoming];
            for key in STAGE_BANKS {
                args.push(bank(key)?);
            }
            args.extend_from_slice(&state_tensors);
            let mut result = vec![0u8; HIDDEN_BYTES];
            let hidden = tensor(&mut result, &hidden_shape, sim::DataType::Bfloat16)?;
            args.push(hidden);
            let source = if job.rank == 0 {
                &[][..]
            } else {
                &step_input[index * HIDDEN_BYTES..(index + 1) * HIDDEN_BYTES]
            };
            // Both arms use the same generated TLOAD and the same measured read callback.
            let source = if job.rank != 0 && job.hidden_input == HiddenInput::CopyLocal {
                let start = Instant::now();
                local.copy_from_slice(source);
                copy_ns += start.elapsed().as_nanos() as u64;
                copied_bytes += local.len();
                &local[..]
            } else {
                source
            };
            let mut provider = Input {
                bytes: source,
                calls: AtomicU64::new(0),
                transferred: AtomicU64::new(0),
                read_ns: AtomicU64::new(0),
            };
            let bindings = [sim::PtoUbGmBinding {
                request_id: 1,
                binding_id: 1,
                aperture_base: APERTURE,
                aperture_length: HIDDEN_BYTES as u64,
                ub_gm_base: BACKING,
                mapped_length: HIDDEN_BYTES as u64,
                access: 1,
                flags: 0,
                backend_cookie: 1,
            }];
            let ops = sim::PtoUbGmAccessOps {
                read: read_input,
                write: deny_write,
                fence: deny_fence,
            };
            let context = sim::PtoUbGmRunContext::new(
                1,
                &bindings,
                &ops,
                (&mut provider as *mut Input).cast(),
            )?;
            invoke(
                "pp_stage",
                &args,
                &[position as u64],
                (job.rank != 0).then_some(&context),
            )?;
            let reads = provider.calls.load(Ordering::Relaxed);
            ensure!(
                job.rank == 0 || reads > 0,
                "missing downstream TLOAD callbacks"
            );
            step_reads += reads;
            step_bytes += provider.transferred.load(Ordering::Relaxed);
            read_ns += provider.read_ns.load(Ordering::Relaxed);
            if job.rank == 7 && (job.guest_library.is_none() || index + 1 == count) {
                let mut logits = vec![0u8; VOCAB * 4];
                invoke(
                    "pp_logits",
                    &[
                        hidden,
                        bank("final_norm")?,
                        bank("lm_head")?,
                        tensor(&mut logits, &[1, VOCAB as u32], sim::DataType::Float32)?,
                    ],
                    &[],
                    None,
                )?;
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
            step_output.extend_from_slice(&result);
            position += 1;
        }
        total_reads += step_reads;
        if let Some(rank) = guest.as_mut() {
            let mode = if job.hidden_input == HiddenInput::CopyLocal {
                "copy-local"
            } else {
                "direct"
            };
            println!("[w4_guest] stage qwen38_input_timing node={} step={step} mode={mode} copied_bytes={copied_bytes} copy_ns={copy_ns} read_ns={read_ns} status=ok", job.rank + 1);
            let rc = unsafe {
                (rank.publish)(
                    rank.handle,
                    step as u64,
                    step_output.as_ptr(),
                    step_output.len() as u64,
                    sampled,
                    checksum,
                    step_reads,
                    step_bytes,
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
    ctx.shutdown()?;
    if let Some(path) = job.output_hidden {
        fs::write(path, output)?;
    }
    println!(
        "{}",
        serde_json::json!({"rank":job.rank,"positions":position,"top1":tokens,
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
    run(json(Path::new(&args[1]))?)
}
