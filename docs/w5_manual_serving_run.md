# W5 Manual Serving Run

This is the current manual entry for a W5 stream inference run. Use
`run_w5_cluster_config.sh` as the host-side entrypoint; lower-level runtime
scripts remain implementation details.

The same entry supports 2-node, 3-node, and 8-node clusters. Select the active
topology with `--nodes 2`, `--nodes 3`, or `--nodes 8`; the default is 8. The
entry derives the QEMU fabric topology, simulator scenario, port count, active
guest list, layer partition, handoff chain, and validation counts from that
single value. Do not put those derived values in the env file.

## Minimal Config

On a Docker test bed such as `hw-910c`, use the host-side container entry. It
starts Docker, prepares container dependencies, builds QEMU when needed, and
then delegates to `run_w5_cluster_config.sh`:

```sh
./guest-linux/aarch64/scripts/run_w5_in_container.sh w5.env
```

For a smaller pipeline topology:

```sh
./guest-linux/aarch64/scripts/run_w5_in_container.sh \
  -- --nodes 3 w5.deepseek-v4-flash-simpler.env
```

For serving requests:

```sh
./guest-linux/aarch64/scripts/run_w5_in_container.sh \
  -- --serve-requests requests.txt --nodea-ingress w5.env
```

The internal container dependency helper supports openEuler/Fedora/RHEL-like
containers via `dnf`/`yum` and Debian/Ubuntu containers via `apt-get`. It
installs QEMU native build dependencies and ensures the container's current
`python3` can import `distlib`.

For audit-only output of the host-side Docker command:

```sh
./guest-linux/aarch64/scripts/run_w5_in_container.sh --dry-run w5.env
```

Create a config file with runtime values only:

```sh
SIM_UAPI_W5_PROFILE=qwen3_0_6b_decode
SIM_QWEN3_DENSE_WEIGHTS_PATH=/Volumes/repos/qwen3_mlx_run/Qwen3-0.6B
SIM_QWEN3_GUEST_DECODE_STEPS=2
SIM_QWEN3_SAMPLER_TOP_K=1
SIM_QWEN3_SAMPLER_TOP_P_MILLI=1000
SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI=1000
SIM_QWEN3_SAMPLER_SEED=0
SIM_W5_MEMORY_SERVICE=lingqu_memory_service
QEMU_MEM=8G
QEMU_SMP=2
SIM_W5_PROGRESS_INTERVAL_SECS=60
```

Validate it before launching:

```sh
./guest-linux/aarch64/scripts/run_w5_cluster_config.sh --validate-only /path/to/w5.env
```

Prepare only the W5 Memory Service runtime surface:

```sh
./guest-linux/aarch64/scripts/run_w5_memory_service_bootstrap.sh \
  --print-env \
  --env-file /tmp/w5-memory-service.env
```

`run_w5_cluster_config.sh` calls this bootstrap entry automatically when the W5
memory path is enabled. The lower-level
`run_w5_inference_cluster_runtime.sh` does not bootstrap infrastructure; it
expects `SIM_W5_MEMORY_SERVICE_BOOTSTRAPPED=1` and fails fast otherwise. The
bootstrap entry is deliberately separate from infer execution and is owned by
the `mem_service` host binary. It prepares the service runtime surface and emits
sourceable env. W5 infer and serving queue consume that env as clients; request
data, prefix/KV records, and shortpath decisions must be written through
Memory Service APIs or clients rather than by the infer bootstrap path.

Run one-shot W5 stream inference:

```sh
./guest-linux/aarch64/scripts/run_w5_cluster_config.sh /path/to/w5.env
```

The stable entrypoint defaults to Memory Service managed serving. Qwen3-0.6B
and DeepSeek V4 Flash select direct model I/O: callable 3 and callable 5 use
PTO `TLOAD/TSTORE` on managed `UB_GM` hidden, KV and logits objects. The
`--model-io bulk` option explicitly selects callable 4, which materializes
shared payloads at the Rust model boundary. Startup fails when the selected
callable, backend, or fingerprint cannot be prepared. The recorded two-host
2/3/8-node, 4/8-step functional matrix passes; DeepSeek independent-reference
precision alignment remains deferred. See the
[W6 plan](plans/2026-09-22-w6-managed-model-direct-plan.md) for the acceptance
scope and remaining long-history validation.

Use `--numerical-trace` with a single direct request to retain diagnostic
snapshots under a separate `out/w6-pto-numerical-trace/` directory per run.
The entry prints its location. Tracing adds I/O and must be disabled for
performance measurements. Passing `--open-euler-disk-image PATH` selects
the openEuler guest engine as well as the disk image.

Run the same model profile on two or three simulated nodes:

```sh
./guest-linux/aarch64/scripts/run_w5_cluster_config.sh --nodes 2 /path/to/w5.env
./guest-linux/aarch64/scripts/run_w5_cluster_config.sh --nodes 3 /path/to/w5.env
```

### Qwen3-14B PyPTO Serving on eight guests

Start from a checkout of this repository. The PP8 entrypoint initializes the
submodules used by this demo. It builds the PyPTO Python environment in an
openEuler build container and uses the existing guest and QEMU build scripts.
Supply the full checkpoint, an openEuler AArch64 qcow2 image, and an AArch64
GCC 15 toolchain prefix with the `aarch64-conda-linux-gnu-*` executables.
The Linux AArch64 host needs KVM, Docker, the native guest build prerequisites,
and `sudo -n` for Docker, the guest launcher, and the read-only model mount.
Use `--busybox` to supply a static AArch64 BusyBox when the guest builder needs it.

```sh
./guest-linux/aarch64/scripts/run_w5_pypto_pp8.py \
  --model /path/to/Qwen3-14B \
  --open-euler-image /path/to/rootfs.qcow2 \
  --gcc-toolchain /path/to/gcc15
```

The demo uses one rank and five layers per guest and generates two tokens
from `Huawei is`. The W5 result includes the token IDs and completion records
for all eight guests. Guest and launcher logs are written by the existing W5
harness under `guest-linux/aarch64/logs/` and `guest-linux/aarch64/out/`.
Use `--prepare-only` to fetch sources and build the guest Python environment.
The optional `--source-mirror` accepts a directory of Git mirrors named
`OWNER/REPO.git` for restricted networks. The launcher downloads and checks
the official PTOAS 0.67 AArch64 Python 3.12 wheel. Use `--ptoas-wheel` to supply
a local copy of that same wheel. The default build image uses a fixed digest.
The launcher checks out the public dependency pins and applies the
[PP8 source patches](../guest-linux/aarch64/w5-pp8-sources/README.md) in the
build workspace.

### Use an existing PyPTO Serving guest workspace

For Qwen3-14B model execution in PyPTO Serving, use openEuler with
`SIM_W5_PYPTO_WORKER` set to `pypto-worker` inside `SIM_GUEST_WORKSPACE`.
The workspace is mounted at `/work` on each guest. The launcher prepares the
guest-compatible PyPTO/Simpler environment, then dispatches the rank and its
compute worker to the two installed CLI entrypoints:

```sh
if [ "${1:-}" = w5-rank ]; then
    exec pypto-serving "$@"
fi
exec pypto-serving-w5-worker "$@"
```

The openEuler launcher builds and stages `libw5_pypto_rank.so`.
`pypto-serving w5-rank --library /opt/ub_sim/libw5_pypto_rank.so` runs the request
and calls the W5 object and sampling interfaces in-process.
Place `w5-worker.json` in the workspace with `model`
set to the guest-visible full checkpoint and `max_seq_len` set to the context
limit. The rank starts the worker for its assigned layer range, publishes and
resolves hidden, KV and sampled-token objects, and calls the W5 sampler.
The worker converts the FP16 hidden and FP32 KV object payloads to its own
activation and paged BF16 KV layouts using local copies.
KVM deployments require QEMU's Arm MMIO handler to support the
`gsva-cpu-window` region used for imported Memory Service objects.

Use `SIM_W5_PYPTO_RESTART_AFTER_PREFILL=1` for the restart check. The scheduler
closes the worker after publishing the first range, then starts a new worker
for decode. The `stage_complete` and `kv_restored` records expose the worker PID
and the hash of the KV object across the restart. Run the two-token check with:

```sh
./guest-linux/aarch64/scripts/run_w5_cluster_config.sh \
  --nodes 2 --steps 2 --managed-serving --model-io bulk /path/to/w5.env
```

Legacy prefix-cache and GSVA-KV regression matrices must select their old
execution path explicitly:

```bash
./guest-linux/aarch64/scripts/run_w5_cluster_config.sh \
  --legacy-serving --gsva-kv /path/to/w5.env
```

Use `run_w5_cluster_config.sh` directly only when already inside a prepared
container or on a host with QEMU build dependencies installed.

## Serving Queue

For sequential request submission, create a request file:

```text
request_id=req-001 prompt_token_ids=81378,37585,374 decode_steps=2
request_id=req-002 prompt_token_ids=151646,198,9707 decode_steps=2
```

Validate request syntax:

```sh
./guest-linux/aarch64/scripts/run_w5_serving_entry.sh --requests /path/to/requests.txt --validate-only
```

Start the cluster, submit the requests, and wait for completion:

```sh
./guest-linux/aarch64/scripts/run_w5_cluster_config.sh \
  --serve-requests /path/to/requests.txt \
  --nodea-ingress \
  /path/to/w5.env
```

`--nodea-ingress` means the host submits only to nodeA; nodeA publishes the
request to the other nodes through the guest-side serving control path.

## Current Boundary

Use `SIM_W5_TEST_*` only for validation gates, matrix runs, and evidence
collection. The config runner rejects the old non-`TEST` validation names such
as `SIM_W5_MEMORY_DECISION_STORE` and points to the replacement name.

The runtime store variables are still mainline variables and remain valid:

- `SIM_W5_MEMORY_SERVICE`
- `SIM_W5_MEMORY_SERVICE_BOOTSTRAPPED`
- `SIM_W5_MEMORY_BOOTSTRAP_ENV_FILE`
- `SIM_W5_MEMORY_STORE`
- `SIM_W5_MEMORY_OBJECT_STORE`
- `SIM_W5_MEMORY_ENGRAM_STATE`
- `SIM_W5_MEMORY_REGISTRY_DIR`
