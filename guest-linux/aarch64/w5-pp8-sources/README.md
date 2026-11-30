# Source patches for the W5 PyPTO PP8 demo

The launcher checks the public commits recorded by the submodule pointers,
copies their source into the build workspace, and applies the patches below.
The submodule checkouts stay clean. The prepared runtime records the source
revisions and patch checksums in `out/w5-pypto-pp8/workspace/.runtime-ready.json`.

| Patch | Public base | Change |
| --- | --- | --- |
| `qemu.patch` | LL-mixed/qemu at `f2ef54f454` | Arm KVM support for simulated UB memory access |
| `simpler-a2a3sim-tensor-wait.patch` | The runtime pinned by `vendor/w5-pypto` | A 600-second tensor wait for CPU simulation and 15 seconds on hardware |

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
