//! In-process Qwen3.8 stage backend for PyPTO Serving and diagnostics.
use anyhow::{bail, ensure, Context, Result};
use serde::Deserialize;
use sim_chipbackend_simpler as sim;
use std::collections::BTreeMap;
use std::ffi::{c_char, c_void, CStr, OsStr};
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Instant;

const WIDTH: usize = 5120;
const ROWS: usize = 16;
pub const HIDDEN_BYTES: usize = ROWS * WIDTH * 2;
pub const VOCAB: usize = 248320;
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

#[derive(Clone, Copy, Default, PartialEq, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum HiddenInput {
    #[default]
    Direct,
    CopyLocal,
}

#[derive(Default)]
#[repr(C)]
pub struct ReadMetrics {
    pub reads: u64,
    pub read_bytes: u64,
    pub read_ns: u64,
    pub copied_bytes: u64,
    pub copy_ns: u64,
}

pub struct Stage {
    ctx: sim::DeviceContext<'static>,
    lib: Arc<sim::RuntimeLibrary>,
    runtime_buffer: sim::RuntimeBuffer,
    callables: BTreeMap<&'static str, (i32, sim::CallableBuffer)>,
    banks: BTreeMap<String, sim::Tensor>,
    _storage: Vec<Vec<u8>>,
    state_tensors: Vec<sim::Tensor>,
    _states: Vec<Vec<u8>>,
    ids: Vec<u8>,
    rank: usize,
    position: usize,
    hidden_input: HiddenInput,
}

impl Stage {
    pub fn open(
        bundle: &Path,
        runtime_manifest: &Path,
        rank: usize,
        hidden_input: HiddenInput,
    ) -> Result<Self> {
        ensure!(rank < 8, "invalid PP8 rank");
        let weights = bundle.join("banks");
        let manifest: Banks = json(&weights.join("manifest.json"))?;
        ensure!(
            manifest.ranks.len() == 8 && manifest.ranks[rank].rank == rank,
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
            let meta: GraphMeta = json(&bundle.join(entry).join("compiled_meta.json"))?;
            shapes.extend(
                meta.params
                    .into_iter()
                    .filter(|p| p.dtype == "bfloat16")
                    .filter_map(|p| p.shape.map(|s| (p.name, s))),
            );
        }
        for bank in manifest.ranks[rank].tensors.iter().chain(&manifest.shared) {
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
                bank.name.clone(),
                tensor(&mut bytes, &bank.shape, sim::DataType::Bfloat16)?,
            );
            storage.push(bytes);
        }
        let native_dir = bundle.join("native");
        let programs: BTreeMap<String, Program> = json(&native_dir.join("manifest.json"))?;
        let runtime: RuntimeManifest = json(runtime_manifest)?;
        ensure!(
            runtime.runtime_variant == "TensorMapAndRingBuffer",
            "Qwen3.8 graphs require the TensorMapAndRingBuffer runtime"
        );
        let rt = runtime.simpler_runtime;
        for (name, value) in rt.runtime_env {
            std::env::set_var(name, value);
        }
        let lib = Arc::new(sim::RuntimeLibrary::load(&rt.host_runtime_library.source)?);
        let ctx = lib.create_owned_context()?;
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
            (0, "pp_embedding", rank == 0),
            (1, "pp_stage", true),
            (2, "pp_logits", rank == 7),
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
        let mut states = Vec::new();
        let mut state_tensors = Vec::new();
        for (shape, dtype) in [
            (vec![6, 16, 10240], sim::DataType::Bfloat16),
            (vec![6, 48, 128, 128], sim::DataType::Float32),
            (vec![2, 128, 1024], sim::DataType::Bfloat16),
            (vec![2, 128, 1024], sim::DataType::Bfloat16),
        ] {
            let mut bytes = vec![
                0u8;
                shape.iter().map(|&x| x as usize).product::<usize>()
                    * dtype.element_size()
            ];
            state_tensors.push(tensor(&mut bytes, &shape, dtype)?);
            states.push(bytes);
        }
        Ok(Self {
            ctx,
            lib,
            runtime_buffer,
            callables,
            banks,
            _storage: storage,
            state_tensors,
            _states: states,
            ids: vec![0; 128 * 8],
            rank,
            position: 0,
            hidden_input,
        })
    }

    fn bank(&self, name: &str) -> Result<sim::Tensor> {
        self.banks
            .get(name)
            .copied()
            .with_context(|| format!("missing {name} bank"))
    }

    fn invoke(
        &self,
        name: &str,
        tensors: &[sim::Tensor],
        scalars: &[u64],
        context: Option<&sim::PtoUbGmRunContext>,
    ) -> Result<()> {
        let (id, graph) = self.callables.get(name).context("unregistered graph")?;
        let args = sim::ChipStorageTaskArgs::new(tensors, scalars)?;
        self.lib.run_prepared_callable(
            &self.ctx,
            self.runtime_buffer.handle(),
            graph,
            &args,
            *id,
            false,
            3,
            3,
            context,
        )?;
        Ok(())
    }

    pub fn run_position(
        &mut self,
        token: u64,
        input: &[u8],
        output: &mut [u8],
        logits: Option<&mut [u8]>,
    ) -> Result<ReadMetrics> {
        ensure!(
            self.position < 128 && token < VOCAB as u64,
            "invalid Qwen3.8 position or token"
        );
        ensure!(
            input.len() == if self.rank == 0 { 0 } else { HIDDEN_BYTES },
            "invalid stage input size"
        );
        ensure!(
            logits.is_none() || self.rank == 7,
            "logits are only available on the terminal rank"
        );
        let shape = [ROWS as u32, WIDTH as u32];
        let mut local = vec![0u8; HIDDEN_BYTES];
        let incoming = if self.rank == 0 {
            self.ids[self.position * 8..(self.position + 1) * 8]
                .copy_from_slice(&token.to_ne_bytes());
            let ids = tensor(&mut self.ids, &[128], sim::DataType::Int64)?;
            let embedded = tensor(&mut local, &shape, sim::DataType::Bfloat16)?;
            self.invoke(
                "pp_embedding",
                &[ids, self.bank("embedding")?, embedded],
                &[self.position as u64],
                None,
            )?;
            embedded
        } else {
            sim::Tensor::from_ub_gm(
                APERTURE,
                HIDDEN_BYTES as u64,
                &shape,
                &[WIDTH as u32, 1],
                sim::DataType::Bfloat16,
            )?
        };
        let mut args = vec![incoming];
        for key in STAGE_BANKS {
            args.push(self.bank(key)?);
        }
        args.extend_from_slice(&self.state_tensors);
        let hidden = tensor(output, &shape, sim::DataType::Bfloat16)?;
        args.push(hidden);

        let mut metrics = ReadMetrics::default();
        let source = if self.rank != 0 && self.hidden_input == HiddenInput::CopyLocal {
            let start = Instant::now();
            local.copy_from_slice(input);
            metrics.copy_ns = start.elapsed().as_nanos() as u64;
            metrics.copied_bytes = local.len() as u64;
            &local[..]
        } else {
            input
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
        let context =
            sim::PtoUbGmRunContext::new(1, &bindings, &ops, (&mut provider as *mut Input).cast())?;
        self.invoke(
            "pp_stage",
            &args,
            &[self.position as u64],
            (self.rank != 0).then_some(&context),
        )?;
        metrics.reads = provider.calls.load(Ordering::Relaxed);
        metrics.read_bytes = provider.transferred.load(Ordering::Relaxed);
        metrics.read_ns = provider.read_ns.load(Ordering::Relaxed);
        ensure!(
            self.rank == 0 || metrics.reads > 0,
            "missing downstream TLOAD callbacks"
        );

        if let Some(logits) = logits {
            self.invoke(
                "pp_logits",
                &[
                    hidden,
                    self.bank("final_norm")?,
                    self.bank("lm_head")?,
                    tensor(logits, &[1, VOCAB as u32], sim::DataType::Float32)?,
                ],
                &[],
                None,
            )?;
        }
        self.position += 1;
        Ok(metrics)
    }

    pub fn close(self) -> Result<()> {
        self.ctx.shutdown()?;
        Ok(())
    }
}

fn ffi_result(work: impl FnOnce() -> Result<()>) -> i32 {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(work)) {
        Ok(Ok(())) => 0,
        Ok(Err(err)) => {
            eprintln!("Qwen3.8 stage: {err:#}");
            -1
        }
        Err(_) => {
            eprintln!("Qwen3.8 stage panicked");
            -1
        }
    }
}

/// # Safety
/// Paths must be valid C strings. `handle` must point to a writable null stage handle.
#[no_mangle]
pub unsafe extern "C" fn w5_qwen38_stage_open(
    bundle: *const c_char,
    runtime: *const c_char,
    rank: usize,
    copy_local: bool,
    handle: *mut *mut Stage,
) -> i32 {
    ffi_result(|| {
        ensure!(
            !bundle.is_null() && !runtime.is_null() && !handle.is_null(),
            "missing stage configuration"
        );
        ensure!((*handle).is_null(), "stage handle is already open");
        let bundle = Path::new(OsStr::from_bytes(CStr::from_ptr(bundle).to_bytes()));
        let runtime = Path::new(OsStr::from_bytes(CStr::from_ptr(runtime).to_bytes()));
        let mode = if copy_local {
            HiddenInput::CopyLocal
        } else {
            HiddenInput::Direct
        };
        *handle = Box::into_raw(Box::new(Stage::open(bundle, runtime, rank, mode)?));
        Ok(())
    })
}

/// # Safety
/// The caller owns a live, exclusively accessed stage. Input has `input_bytes` readable bytes,
/// and output and optional logits have `HIDDEN_BYTES` and `VOCAB * 4` writable bytes respectively.
/// All buffers and the metrics slot must be disjoint and valid for this call.
#[no_mangle]
pub unsafe extern "C" fn w5_qwen38_stage_run(
    handle: *mut Stage,
    token: u64,
    input: *const u8,
    input_bytes: usize,
    output: *mut u8,
    logits: *mut u8,
    metrics: *mut ReadMetrics,
) -> i32 {
    ffi_result(|| {
        let stage = handle.as_mut().context("missing stage handle")?;
        ensure!(
            !output.is_null() && !metrics.is_null(),
            "missing stage output"
        );
        ensure!(
            input_bytes == if stage.rank == 0 { 0 } else { HIDDEN_BYTES },
            "invalid stage input size"
        );
        let input = if input_bytes == 0 {
            &[]
        } else {
            ensure!(!input.is_null(), "missing stage input");
            std::slice::from_raw_parts(input, input_bytes)
        };
        let output = std::slice::from_raw_parts_mut(output, HIDDEN_BYTES);
        let logits = (!logits.is_null()).then(|| std::slice::from_raw_parts_mut(logits, VOCAB * 4));
        metrics.write(stage.run_position(token, input, output, logits)?);
        Ok(())
    })
}

/// # Safety
/// `handle` must be a writable slot containing a null pointer or a live, exclusively owned stage.
#[no_mangle]
pub unsafe extern "C" fn w5_qwen38_stage_close(handle: *mut *mut Stage) -> i32 {
    ffi_result(|| {
        let handle = handle.as_mut().context("missing stage handle slot")?;
        let stage = std::mem::replace(handle, std::ptr::null_mut());
        if !stage.is_null() {
            Box::from_raw(stage).close()?;
        }
        Ok(())
    })
}
