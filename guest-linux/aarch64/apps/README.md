# AArch64 Guest Apps

Each guest app owns one subdirectory under `apps/`.

Conventions:

- Source lives at `apps/<app_name>/<app_name>.c`, unless the installed binary has
  an established legacy name that must be preserved.
- Shared app-local helpers live next to the app source. Cross-app helpers belong
  in `guest-linux/aarch64/common/` or `guest-linux/aarch64/libs/`.
- `scripts/build_initramfs.sh` is the authoritative build and packaging entry for
  initramfs apps.
- `/bin/run_app <action>` is the guest-side app launcher when an app needs an
  interactive action. Automated runners should prefer `rdinit=/bin/run_app`
  plus an app-specific `linqu_*` kernel-cmdline flag.
- Multi-node validation belongs in a dedicated `scripts/run_ub_*_<app>.sh`
  runner when the app has observable 2-node, 4-node, or 8-node behavior.
- The [`ub_misc` submodule](../../../ub_misc) owns the read-only
  `ub-smi` CLI. `apps/ub_smi/Makefile` builds the pinned source for guest
  packaging. The initramfs installs `/bin/ub-smi` and the legacy openEuler
  launcher installs `/usr/bin/ub-smi` in its per-run overlay.

## App Validation Matrix

Managed old-descriptor validation uses `scripts/run_ub_dual_node_apps.sh`
with `--app mem_service_object_share --config <path>` and a config containing
`MEM_SERVICE_OBJECT_SHARE_BACKEND=obmm`,
`MEM_SERVICE_OBJECT_SHARE_ACCESS=cpu-retired`,
`MEM_SERVICE_OBJECT_SHARE_SIZE=65536`,
`MEM_SERVICE_OBJECT_SHARE_ITERATIONS=1`, and
`MEM_SERVICE_OBJECT_SHARE_FAULT=none`. Two objects run in the same pair of
sessions: capture a verified old allocation, retire it, verify its same-address
replacement, probe the saved descriptor, then recheck the replacement. The
runner checks both guest logs, reader QEMU routes, and final resource drain.
Generic map failures do not pass this diagnostic. Use the designated remote
validation host; this is not a local development-machine test.
The initial actual run r339 fails at the saved-descriptor access check:
reusing a backing export token currently permits the old CPU access. This
scenario is a regression detector, not a claim that retirement isolation is
complete; see `docs/2026-09-11-gva-managed-service-implementation-progress.md`.

Each app must have a reusable CLI validation path. Use stable script entrypoints
instead of env-prefixed one-off shell commands.

Use `scripts/run_ub_app_build_matrix.sh` for app-local compile validation. It
builds every `apps/<app>/Makefile` and cleans successful outputs by default.

The full matrix can be listed or executed through
`scripts/run_ub_app_validation_matrix.sh`; use `--dry-run` to inspect the exact
commands before launching QEMU-backed validation.
For long runs, use `--resume` with the default or an explicit `--status-file`
to skip app/scope pairs that have already recorded `PASS`. The status file is a
cumulative ledger; pass `--reset-status` only when intentionally starting a new
validation ledger.

| App | 2-node validation | Wider validation |
| --- | --- | --- |
| `ub_smi` | `scripts/run_ub_smi_tests.sh` (offline and hardware-shaped fixtures) | n/a |
| `ub_chat` | `scripts/run_ub_dual_node_chat.sh` | `scripts/run_ub_eight_node_chat_matrix.sh` |
| `ub_rpc` | `scripts/run_ub_dual_node_rpc.sh` | `scripts/run_ub_eight_node_rpc_matrix.sh` |
| `ub_tcp_each_server` | `scripts/run_ub_dual_node_tcp_each_server.sh` | `scripts/run_ub_eight_node_tcp_each_server_matrix.sh` |
| `ub_udma` | `scripts/run_ub_dual_node_udma.sh` | `scripts/run_ub_eight_node_udma_matrix.sh` |
| `ub_obmm_pool` | `scripts/run_ub_dual_node_obmm_pool.sh` | `scripts/run_ub_eight_node_obmm_pool.sh` |
| `obmm_queue` | `scripts/run_ub_dual_node_obmm_queue.sh` | `scripts/run_ub_eight_node_obmm_queue.sh` |
| `obmm_dataplane_microbench` | `scripts/run_ub_dual_node_obmm_dataplane_microbench_matrix.sh` | `scripts/run_ub_eight_node_obmm_dataplane_microbench.sh` |
| `obmm_import_stress` | `scripts/run_ub_dual_node_obmm_import_stress.sh` | `scripts/run_ub_eight_node_obmm_import_stress.sh` |
| `obmm_async_coroutine` | `scripts/run_ub_dual_node_apps.sh --app obmm_async_coroutine` | n/a |
| `lingqu_shmem_pto_direct` | `scripts/run_ub_dual_node_lingqu_shmem_pto_direct.sh --manifest /tmp/simpler-host-vector-artifacts/host_vector_manifest.json` | `scripts/run_ub_eight_node_lingqu_shmem_pto_direct.sh --manifest /tmp/simpler-host-vector-artifacts/host_vector_manifest.json` |
| `obmm_gsva` | `scripts/run_ub_dual_node_obmm_gsva.sh` | `scripts/run_ub_eight_node_obmm_gsva_matrix.sh` |
| `obmm_test` | `scripts/run_ub_dual_node_obmm_test.sh` | n/a |
| `obmm_coh_test` | `scripts/run_ub_dual_node_obmm_coh_test.sh` | `scripts/run_ub_eight_node_obmm_coh_test.sh` |
| `gva_direct` | `scripts/run_ub_dual_node_gva_direct_test.sh` | `scripts/run_ub_eight_node_gva_direct_test.sh` |
| `gva_manager` | `scripts/run_ub_dual_node_gsva_manager_bootstrap.sh` | `scripts/run_ub_eight_node_gsva_manager_bootstrap.sh` |
| `gsva_query` | `scripts/run_ub_dual_node_gsva_query.sh` | `scripts/run_ub_eight_node_gsva_query_caps.sh` |
| `gsva_coh_test` | `scripts/run_ub_two_node_gsva_coh_test.sh` | `scripts/run_ub_eight_node_gsva_coh_test.sh` |
| `gsva_lifecycle_test` | `scripts/run_ub_two_node_gsva_lifecycle_test.sh` | `scripts/run_ub_eight_node_gsva_lifecycle_test.sh` |
| `npu_test` | `scripts/run_ub_two_node_npu_test.sh` | `scripts/run_ub_eight_node_npu_test.sh` |
| `npu_gsva_test` | `scripts/run_ub_two_node_npu_gsva_test.sh` | `scripts/run_ub_eight_node_npu_gsva_test.sh` |
| `ssd_test` | `scripts/run_ub_two_node_ssd_test.sh` | `scripts/run_ub_eight_node_ssd_test.sh` |
| `ssd_gsva_test` | `scripts/run_ub_two_node_ssd_gsva_test.sh` | `scripts/run_ub_eight_node_ssd_gsva_test.sh` |
| `mem_service` | `scripts/run_ub_dual_node_mem_service.sh` | `scripts/run_ub_eight_node_mem_service.sh` |
| `llm_infer` | `scripts/run_ub_dual_node_w4_guest.sh` | `scripts/run_ub_eight_node_w4_guest_qwen3_0_6b_2step.sh` |
| `serving_control` | `scripts/run_w5_cluster_config.sh` | n/a |
| `pretraining_client` | `scripts/run_ub_dual_node_apps.sh --app pretraining_client_mem_service` | n/a |

`mem_service` is primarily a link-time component under `components/mem_service`.
The component and its CLI app live in the root-level `mem_service/` submodule,
referenced through `MEM_SERVICE_ROOT`. `../mem_service.lock` pins the accepted
standalone version and Git revision; the app build matrix verifies that the
lock matches the submodule before building the core and Qwen3
adapter binaries. Its app entrypoint is a standalone smoke/inspect CLI for
metadata and packaging validation; W5 end-to-end validation still uses
`scripts/run_w5_cluster_config.sh`.
