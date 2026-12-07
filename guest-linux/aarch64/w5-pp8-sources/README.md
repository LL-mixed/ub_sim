# W5 PyPTO eight-node pipeline

## Qwen3.8-27B BF16

The Qwen3.8-27B PyPTO stage entry lives in `qwen38_pp8.py`. It imports the
BF16 model kernels from the `models/qwen3_8_27b` directory of pypto-lib
revision `1d454a1b8f7af18c9b176d8aeaa60dc565a6a9e9`. Stage weights and
state use local layer indices. Each rank owns two consecutive groups of
three DeltaNet layers and one full-attention layer. Rank A owns the token
embedding and rank H computes the logits and selects the greedy next token.
Fetch the source from `refs/pull/1503/head` in
`https://github.com/hw-native-sys/pypto-lib.git` and check out the revision
above. Pass its model directory to `--qwen38-kernels`.

Run on an AArch64 Linux KVM host with Docker, initialized simulator
submodules, the pinned PyPTO compiler image and eight guests' worth of RAM
(24 GiB per guest by default). The validated compiler image is
`pypto-serving-pd:20261125-ca0ed96-lib9b2cc05-arm64` with image ID
`sha256:9847fd3668f09c02904eb4f78a19bc55fd583c1f90d23580650d63f78008068f`.
Use `--qwen38-compiler-image` to select the image on the build host.
Keep about 51 GiB for packed weights in
addition to the original checkpoint, guest images and build artifacts.

```sh
python3 guest-linux/aarch64/scripts/run_w5_pypto_pp8.py \
  --model /models/Qwen3.8-27B \
  --qwen38-kernels /path/to/pypto-lib/models/qwen3_8_27b \
  --gcc-toolchain /path/to/aarch64-gcc15 \
  --open-euler-image /images/openEuler.qcow2 \
  --prompt-ids 81378 --steps 2 --expected-tokens 11,220
```

The CLI checks the model sources and checkpoint metadata, builds the three
graphs and their native Simpler kernels, checks the generated RMSNorm with
a read-only test provider, and launches eight openEuler guests. Use
`--qwen38-qemu-source` to select an existing W5 KVM-patched QEMU checkout.
`--qwen38-workspace` selects the output directory for graphs, rank-local
weights and the generated-kernel test result (`tload.json`).

Each downstream guest holds a read lease on its predecessor's BF16 hidden
object until its stage completes. The Simpler CPU implementation of TLOAD
reads the imported OBMM mapping as tiles are requested. For each token
position this graph exchanges a padded `[16, 5120]` tensor (160 KiB).
Attention KV, convolution history and recurrent state persist within their
own rank across steps. This entry runs text inference with up to 128
evaluated positions, counting the prompt.

Each guest starts `pypto-serving w5-rank`. The launcher stages the pinned
PyPTO Serving package with `pypto-serving-w5-rank.patch` and installs the
`w5_qwen38_rank.py` adapter in its CLI package. The Python rank schedules
prefill and decode, samples logits, and acquires and publishes objects through
the W5 Memory Service rank library. The in-process backend in
`crates/w5-qwen38-stage/` owns the PyPTO graphs, tensor state and TLOAD callbacks.
Its shared library is built under `target/` and staged with the guest bundle.

Use `--hidden-input direct` to read each tile from the leased mapping or
`--hidden-input copy-local` to copy one entire padded hidden per position
into guest memory before the first stage operator. Both modes use the same
generated kernel and the same timed TLOAD callback. The callback's source
slice changes. The per-boundary evidence records cumulative tile copy time
(`read_ns`) and the separate initial copy size and time. These intervals
measure CPU-simulator payload reads, including the timer overhead.

For a paired experiment on a prepared bundle, run
`compare_qwen38_pp8.py --results-dir <fresh-directory> -- <run-guests options>`
on the simulator host with the guest launch permissions. It runs direct,
copy-local, copy-local, direct in sequence and compares tokens, all output
checksums and TLOAD sizes/counts. Add `--pair` before `--` to run each
mode once. Pass `--steps 16` after `--` for a 16-step request.
Request and token intervals use one host
clock observing the serial logs. Startup, weight loading on rank A and guest
shutdown are outside the request interval. The full launcher duration is also
recorded.

The launcher prints the per-run path to `qwen38-pp8-evidence.json`. Its
boundary records pair the producer's published checksum with the input
reference opened by the consumer and record the actual TLOAD callback
count and bytes. It also checks terminal tokens against `--expected-tokens`
when supplied and requires zero live objects, leases and quarantined bytes
after cleanup. The direct host worker also supports file-backed diagnostics.
Those runs have no guest object leases.

## Qwen3-14B source patches

The launcher checks the public commits recorded by the submodule pointers,
copies their source into the build workspace, and applies the patches below.
The submodule checkouts stay clean. The prepared runtime records the source
revisions and patch checksums in `out/w5-pypto-pp8/workspace/.runtime-ready.json`.

| Patch | Public base | Change |
| --- | --- | --- |
| `qemu.patch` | LL-mixed/qemu at `f2ef54f454` | Arm KVM support for simulated UB memory access |
| `simpler-a2a3sim-tensor-wait.patch` | The runtime pinned by `vendor/pypto` | A 600-second tensor wait for CPU simulation and 15 seconds on hardware |

The Simpler patch targets the Ascend
software stack and retain their upstream notices. See
[`LICENSE-CANN-2.0`](LICENSE-CANN-2.0) for the use and distribution terms.
The QEMU changes retain the source files' licenses. The emulator is distributed
under [GPL version 2](COPYING-QEMU) as described by the pinned QEMU source.

Memory Service uses the public revision recorded by the root `mem_service`
submodule and `guest-linux/aarch64/mem_service.lock`. W5 resolves the published
hidden states, KV state, and sampled tokens through the Memory Service client.

PP8 uses the same `vendor/pto-isa` Gitlink as the other simulator paths, from
the LL-mixed PTO-ISA fork. The launcher builds Simpler against that revision
and records it in the staged runtime's `pto_isa.pin`.

The `vendor/pypto-serving` Gitlink points to the LL-mixed PyPTO Serving fork.
The fork supplies the Qwen3 stage executor, W5 entry point, and a kernel
patch that the launcher applies to its staged copy of the upstream
`pypto-lib` submodule.

Each guest unpacks its own Simpler build directory and PTO-ISA checkout.
This gives each guest its own Git index during Simpler's source validation.
All guests share the read-only model checkpoint and access the runtime
workspace via 9p.
