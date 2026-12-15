#!/bin/zsh
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
usage: build_initramfs.sh [--w5-guest-link-only]

Builds the guest initramfs by default.

Options:
  --w5-guest-link-only   Link W5 guest binaries and exit. This verifies the
                         llm_infer / serving_control / mem_service_qwen3
                         translation units without packing initramfs or
                         launching QEMU.
USAGE
}

W5_GUEST_LINK_ONLY=0
while (( $# > 0 )); do
  case "$1" in
    --w5-guest-link-only)
      W5_GUEST_LINK_ONLY=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage
      echo "[build_initramfs] unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/qemu_ub_common.sh"
# mem_service sources live in the repository's root-level Git submodule.
# Override MEM_SERVICE_ROOT only to validate another standalone checkout.
MEM_SERVICE_ROOT="${MEM_SERVICE_ROOT:-$ROOT_DIR/../../mem_service}"
if [[ -d "$MEM_SERVICE_ROOT" ]]; then
  MEM_SERVICE_ROOT="$(cd "$MEM_SERVICE_ROOT" && pwd)"
fi
if [[ -n "${UFLOW_CANDIDATE_LOCK:-}" && "$MEM_SERVICE_ROOT" -ef "${ROOT_DIR:h:h}/mem_service" ]]; then
  echo "Use a separate committed MEM_SERVICE_ROOT with UFLOW_CANDIDATE_LOCK" >&2
  exit 2
fi
python3 "$SCRIPT_DIR/verify_mem_service_source.py" \
  --mem-service-root "$MEM_SERVICE_ROOT" \
  --lock-file "${UFLOW_CANDIDATE_LOCK:-$ROOT_DIR/mem_service.lock}"
OUT_DIR="$ROOT_DIR/out"
INITRAMFS_DIR="$OUT_DIR/initramfs"
PROBE_SRC="$ROOT_DIR/probe.c"
PROBE_BIN="$OUT_DIR/linqu_probe"
URMA_DP_SRC="$ROOT_DIR/urma_dp.c"
URMA_DP_BIN="$OUT_DIR/linqu_urma_dp"
INIT_SRC="$ROOT_DIR/init.c"
INIT_BIN="$OUT_DIR/init"
INSMOD_SRC="$ROOT_DIR/insmod.c"
INSMOD_BIN="$OUT_DIR/insmod"
INIT_MANUAL_BIND_SRC="$ROOT_DIR/init_manual_bind.c"
INIT_MANUAL_BIND_BIN="$OUT_DIR/init_manual_bind"
CHAT_SRC="$ROOT_DIR/apps/ub_chat/ub_chat.c"
CHAT_BIN="$OUT_DIR/linqu_ub_chat"
UB_MISC_DIR="$ROOT_DIR/../../ub_misc"
UB_SMI_APP_DIR="$ROOT_DIR/apps/ub_smi"
UB_SMI_SRC="$UB_MISC_DIR/ub_smi/ub_smi.c"
UB_SMI_BIN="$OUT_DIR/ub-smi"
RPC_SRC="$ROOT_DIR/apps/ub_rpc/ub_rpc.c"
RPC_BIN="$OUT_DIR/linqu_ub_rpc"
TCP_EACH_SERVER_SRC="$ROOT_DIR/apps/ub_tcp_each_server/ub_tcp_each_server.c"
TCP_EACH_SERVER_BIN="$OUT_DIR/linqu_ub_tcp_each_server"
UDMA_SRC="$ROOT_DIR/apps/ub_udma/ub_udma.c"
UDMA_BIN="$OUT_DIR/linqu_ub_udma"
OBMM_POOL_SRC="$ROOT_DIR/apps/ub_obmm_pool/ub_obmm_pool.c"
OBMM_POOL_BIN="$OUT_DIR/linqu_ub_obmm_pool"
OBMM_TEST_APP_SRC="$ROOT_DIR/apps/obmm_test/obmm_test.c"
OBMM_TEST_APP_BIN="$OUT_DIR/linqu_obmm_test"
OBMM_QUEUE_SRC="$ROOT_DIR/apps/obmm_queue/obmm_queue.c"
OBMM_QUEUE_BIN="$OUT_DIR/linqu_ub_obmm_queue"
OBMM_IMPORT_STRESS_SRC="$ROOT_DIR/apps/obmm_import_stress/obmm_import_stress.c"
OBMM_IMPORT_STRESS_BIN="$OUT_DIR/linqu_ub_obmm_import_stress"
OBMM_DATAPLANE_MICROBENCH_SRC="$ROOT_DIR/apps/obmm_dataplane_microbench/obmm_dataplane_microbench.c"
OBMM_DATAPLANE_MICROBENCH_BIN="$OUT_DIR/linqu_ub_obmm_dataplane_microbench"
OBMM_ASYNC_COROUTINE_SRC="$ROOT_DIR/apps/obmm_async_coroutine/obmm_async_coroutine.c"
OBMM_ASYNC_COROUTINE_UFFD_MODE_SRC="$ROOT_DIR/apps/obmm_async_coroutine/uffd_mode.c"
OBMM_ASYNC_COROUTINE_UFFD_STATE_SRC="$ROOT_DIR/apps/obmm_async_coroutine/uffd_state.c"
OBMM_ASYNC_COROUTINE_UFFD_WRAPPER_SRC="$ROOT_DIR/common/obmm_uffd.c"
OBMM_ASYNC_COROUTINE_LIB_SRC="$ROOT_DIR/libs/obmm_async/obmm_async.c"
OBMM_ASYNC_COROUTINE_ASM_SRC="$ROOT_DIR/libs/obmm_async/obmm_async_aarch64.S"
OBMM_COROUTINE_SCHEDULER_SRC="$ROOT_DIR/libs/obmm_coroutine_scheduler/obmm_coroutine_scheduler.c"
OBMM_COROUTINE_SCHEDULER_ASM_SRC="$ROOT_DIR/libs/obmm_coroutine_scheduler/obmm_coroutine_scheduler_aarch64.S"
OBMM_ASYNC_COROUTINE_BIN="$OUT_DIR/obmm_async_coroutine/obmm_async_coroutine"
OBMM_ASYNC_COROUTINE_BUILD_DIR="${OBMM_ASYNC_COROUTINE_BIN:h}"
LINGQU_SHMEM_PTO_DIRECT_SRC="$ROOT_DIR/apps/lingqu_shmem_pto_direct/lingqu_shmem_pto_direct.c"
LINGQU_SHMEM_PTO_MANAGED_SRC="$ROOT_DIR/apps/lingqu_shmem_pto_direct/lingqu_shmem_pto_managed.c"
LINGQU_SHMEM_PTO_MANAGED_HDR="$ROOT_DIR/apps/lingqu_shmem_pto_direct/lingqu_shmem_pto_managed.h"
LINGQU_SHMEM_PTO_DIRECT_LIB_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/lingqu_shmem.c"
LINGQU_SHMEM_PTO_DIRECT_WIRE_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/lingqu_shmem_pto_guest.c"
LINGQU_SHMEM_PTO_DIRECT_ENDPOINT_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/lingqu_shmem_pto_endpoint.c"
LINGQU_SHMEM_MEM_SERVICE_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/lingqu_shmem_mem_service.c"
LINGQU_SHMEM_MEM_SERVICE_OBMM_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/lingqu_shmem_mem_service_obmm.c"
QWEN3_PTO_GUEST_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/qwen3_pto_guest.c"
LINGQU_MODEL_DIRECT_GUEST_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/lingqu_model_direct_guest.c"
DEEPSEEK_V4_FLASH_MANAGED_DIRECT_GUEST_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/deepseek_v4_flash_managed_direct_guest.c"
DEEPSEEK_V4_FLASH_MANAGED_SERVING_GUEST_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/deepseek_v4_flash_managed_serving_guest.c"
QWEN3_MANAGED_DIRECT_GUEST_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/qwen3_managed_direct_guest.c"
QWEN3_MANAGED_SERVING_GUEST_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/qwen3_managed_serving_guest.c"
W5_MANAGED_MODEL_GUEST_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/w5_managed_model_guest.c"
W5_MANAGED_OBJECT_GUEST_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/w5_managed_object_guest.c"
W5_MANAGED_REQUEST_GUEST_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/w5_managed_request_guest.c"
W5_MANAGED_RUNTIME_GUEST_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/w5_managed_runtime_obmm.c"
W5_MANAGED_SERVING_GUEST_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/w5_managed_serving_guest.c"
W5_MANAGED_RANK_IO_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/w5_managed_rank_io.c"
W5_MANAGED_RANK_IO_HEADER="$ROOT_DIR/libs/lingqu_shmem_pto/w5_managed_rank_io.h"
W5_MANAGED_TIMING_SRC="$ROOT_DIR/libs/lingqu_shmem_pto/w5_managed_timing.c"
LLM_SAMPLER_SRC="$ROOT_DIR/components/llm_infer/llm_sampler.c"
LLM_SAMPLER_HEADER="$ROOT_DIR/components/llm_infer/llm_sampler.h"
LLM_INFER_MANAGED_CFLAGS="-DLINGQU_SHMEM_MANAGED_MAPPING -pthread"
LINGQU_SHMEM_PTO_DIRECT_BIN="$OUT_DIR/lingqu_shmem_pto_direct"
GVA_DIRECT_SRC="$ROOT_DIR/apps/gva_direct/gva_direct.c"
GVA_DIRECT_BIN="$OUT_DIR/linqu_gva_direct"
OBMM_GSVA_SRC="$ROOT_DIR/apps/obmm_gsva/obmm_gsva.c"
OBMM_GSVA_BIN="$OUT_DIR/linqu_ub_obmm_gsva"
GVA_MANAGER_SRC="$ROOT_DIR/apps/gva_manager/gva_manager.c"
GVA_MANAGER_LIB_DIR="$ROOT_DIR/libs/gva_manager"
GVA_MANAGER_BIN="$OUT_DIR/linqu_gva_manager"
OBMM_COH_TEST_SRC="$ROOT_DIR/apps/obmm_coh_test/obmm_coh_test.c"
OBMM_COH_TEST_BIN="$OUT_DIR/linqu_ub_obmm_coh_test"
GSVA_QUERY_SRC="$ROOT_DIR/apps/gsva_query/gsva_query.c"
GSVA_QUERY_BIN="$OUT_DIR/linqu_ub_gsva_query"
GSVA_COH_TEST_SRC="$ROOT_DIR/apps/gsva_coh_test/gsva_coh_test.c"
GSVA_COH_TEST_BIN="$OUT_DIR/linqu_ub_gsva_coh_test"
GSVA_LIFECYCLE_TEST_SRC="$ROOT_DIR/apps/gsva_lifecycle_test/gsva_lifecycle_test.c"
GSVA_LIFECYCLE_TEST_BIN="$OUT_DIR/linqu_ub_gsva_lifecycle_test"
NPU_TEST_SRC="$ROOT_DIR/apps/npu_test/npu_test.c"
NPU_TEST_BIN="$OUT_DIR/npu_test"
SSD_TEST_SRC="$ROOT_DIR/apps/ssd_test/ssd_test.c"
SSD_TEST_BIN="$OUT_DIR/ssd_test"
NPU_GSVA_TEST_SRC="$ROOT_DIR/apps/npu_gsva_test/npu_gsva_test.c"
NPU_GSVA_TEST_BIN="$OUT_DIR/npu_gsva_test"
SSD_GSVA_TEST_SRC="$ROOT_DIR/apps/ssd_gsva_test/ssd_gsva_test.c"
SSD_GSVA_TEST_BIN="$OUT_DIR/ssd_gsva_test"
# libobmm lives in the ub_sim-level vendor/obmm submodule; apps including
# common/obmm_common.h need its headers plus the sim vendor adaptor sources.
OBMM_SUBMODULE_DIR="$ROOT_DIR/../../vendor/obmm"
KERNEL_UAPI_DIR="${KERNEL_UAPI_DIR:-$OUT_DIR/kernel_uapi/include}"
LIBOBMM_CFLAGS="-D__EXPORTED_HEADERS__ -I$OBMM_SUBMODULE_DIR/src/libobmm -I$KERNEL_UAPI_DIR"
LIBOBMM_SRCS="$OBMM_SUBMODULE_DIR/src/libobmm/libobmm.c $ROOT_DIR/common/obmm_vendor_adaptor_sim.c"
LIBOBMM_LDLIBS="-pthread"
MEM_SERVICE_CLI_SRC="$MEM_SERVICE_ROOT/apps/mem_service/mem_service.c"
LLM_INFER_APP_SRC="$ROOT_DIR/apps/llm_infer/llm_infer.c"
SERVING_CONTROL_APP_SRC="$ROOT_DIR/apps/serving_control/serving_control.c"
PRETRAINING_CLIENT_APP_SRC="$ROOT_DIR/apps/pretraining_client/pretraining_client.c"
MEM_SERVICE_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_module.c"
MEM_SERVICE_CLUSTER_UTILS_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_cluster_utils.c"
MEM_SERVICE_CLUSTER_PAYLOAD_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_cluster_payload.c"
MEM_SERVICE_CLUSTER_READ_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_cluster_read.c"
MEM_SERVICE_CLUSTER_RUNTIME_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_cluster_runtime.c"
MEM_SERVICE_CLUSTER_QUEUE_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_cluster_queue.c"
MEM_SERVICE_CLUSTER_OBSERVE_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_cluster_observe.c"
MEM_SERVICE_OBMM_OBJECT_FLOW_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_obmm_object_flow.c"
MEM_SERVICE_METADATA_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_metadata.c"
MEM_SERVICE_ALLOCATION_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_allocation.c"
MEM_SERVICE_PROVIDER_DIRECTORY_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_provider_directory.c"
MEM_SERVICE_PROVIDER_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_provider.c"
MEM_SERVICE_MAPPING_OWNER_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_mapping_owner.c"
MEM_SERVICE_PROVIDER_OBMM_SRC="$MEM_SERVICE_ROOT/components/mem_service/providers/mem_service_provider_obmm.c"
MEM_SERVICE_OBMM_PROVIDER_CONFORMANCE_SRC="$MEM_SERVICE_ROOT/tests/mem_service_obmm_provider_conformance.c"
MEM_SERVICE_OBMM_PROVIDER_CONFORMANCE_BIN="$OUT_DIR/linqu_mem_service_obmm_provider_conformance"
MEM_SERVICE_OBMM_WORKER_SRC="$MEM_SERVICE_ROOT/components/mem_service/providers/mem_service_provider_obmm_worker.c"
MEM_SERVICE_OBMM_ACTIVATION_SRC="$MEM_SERVICE_ROOT/components/mem_service/providers/mem_service_provider_obmm_activation.c"
MEM_SERVICE_OBMM_CLI_SRC="$MEM_SERVICE_ROOT/components/mem_service/providers/mem_service_provider_obmm_cli.c"
MEM_SERVICE_OBMM_WORKER_BIN="$OUT_DIR/linqu_mem_service_provider_obmm"
MEM_SERVICE_DAEMON_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_daemon.c"
MEM_SERVICE_REPLAY_HISTORY_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_replay_history.c"
MEM_SERVICE_CLIENT_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_client.c"
MEM_SERVICE_WIRE_CLIENT_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_wire_client.c"
MEM_SERVICE_KEYS_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_keys.c"
MEM_SERVICE_OBJECT_REFS_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_object_refs.c"
MEM_SERVICE_OBMM_OBJECTS_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_obmm_objects.c"
MEM_SERVICE_GSVA_ACCESS_HDR="$MEM_SERVICE_ROOT/components/mem_service/mem_service_gsva_access.h"
MEM_SERVICE_UB_SSD_GSVA_BACKEND_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_ub_ssd_gsva_backend.c"
MEM_SERVICE_UB_SSD_GSVA_IO_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_ub_ssd_gsva_io.c"
MEM_SERVICE_RECORDS_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_records.c"
MEM_SERVICE_PROFILE_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_profile.c"
MEM_SERVICE_DEEPSEEK_V4_FLASH_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_deepseek_v4_flash.c"
MEM_SERVICE_EXPERT_ROUTE_FLOW_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_expert_route_flow.c"
MEM_SERVICE_EXPERT_CACHE_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_expert_cache.c"
MEM_SERVICE_QWEN3_RECORDS_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_qwen3_records.c"
MEM_SERVICE_QWEN3_RUNTIME_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_qwen3_runtime.c"
MEM_SERVICE_MODEL_DECODE_BARRIER_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_model_decode_barrier.c"
MEM_SERVICE_MODEL_RANGE_KV_STATE_FLOW_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_model_range_kv_state_flow.c"
MEM_SERVICE_MODEL_TERMINAL_TOKEN_FLOW_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_model_terminal_token_flow.c"
MEM_SERVICE_MODEL_RANGE_WAIT_FLOW_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_model_range_wait_flow.c"
MEM_SERVICE_MODEL_RANGE_PUBLISH_FLOW_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_model_range_publish_flow.c"
MEM_SERVICE_QWEN3_ENGRAM_PUBLISH_FLOW_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_qwen3_engram_publish_flow.c"
MEM_SERVICE_QWEN3_ENGRAM_WAIT_FLOW_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_qwen3_engram_wait_flow.c"
MEM_SERVICE_QWEN3_SRC="$MEM_SERVICE_ROOT/components/mem_service/mem_service_qwen3.c"
LLM_INFER_SRC="$ROOT_DIR/components/llm_infer/llm_infer.c"
MEM_SERVICE_CLI_BIN="$OUT_DIR/linqu_mem_service"
MEM_SERVICE_QWEN3_CLI_BIN="$OUT_DIR/linqu_mem_service_qwen3"
LLM_INFER_APP_BIN="$OUT_DIR/linqu_llm_infer"
SERVING_CONTROL_APP_BIN="$OUT_DIR/linqu_w5_serving_control"
PRETRAINING_CLIENT_APP_BIN="$OUT_DIR/linqu_pretraining_client"
RUN_APP_SRC="$ROOT_DIR/initramfs/run_app"
RUN_APP_BIN="$INITRAMFS_DIR/bin/run_app"
INIT_SCRIPT_SRC="$ROOT_DIR/initramfs/init"
INIT_SCRIPT_BIN="$INITRAMFS_DIR/init"
LINQU_INIT_BIN="$INITRAMFS_DIR/bin/linqu_init"
RDINIT_INTERACTIVE_SRC="$ROOT_DIR/initramfs/rdinit_interactive"
RDINIT_INTERACTIVE_BIN="$INITRAMFS_DIR/bin/rdinit_interactive"
INIT_BIN_TO_USE="${INIT_TO_USE:-$INIT_BIN}"
INITRAMFS_IMG="$OUT_DIR/initramfs.cpio.gz"
INITRAMFS_STAMP_FILE="$OUT_DIR/.initramfs.inputs.stamp"
KERNEL_STAMP_FILE="$OUT_DIR/.kernel_image.kernel_ub_head"

LINQU_MODULE="${LINQU_UB_GUEST_MODULE:-}"
HISI_UBUS_MODULE="${HISI_UBUS_GUEST_MODULE:-}"
UBUS_MODULE="${UB_UBUS_GUEST_MODULE:-}"
UB_SIM_DECODER_MODULE="${UB_SIM_DECODER_GUEST_MODULE:-}"
OBMM_MODULE="${UB_OBMM_GUEST_MODULE:-}"
UBASE_MODULE="${UB_UBASE_GUEST_MODULE:-}"
UBCORE_MODULE="${UB_UBCORE_GUEST_MODULE:-}"
UDMA_MODULE="${UB_UDMA_GUEST_MODULE:-}"
IPOURMA_MODULE="${UB_IPOURMA_GUEST_MODULE:-}"
UBURMA_MODULE="${UB_URMA_GUEST_MODULE:-}"
UMMU_CORE_MODULE="${UB_UMMU_CORE_GUEST_MODULE:-}"
UMMU_MODULE="${UB_UMMU_GUEST_MODULE:-}"

COPY_ALL_KO="${COPY_ALL_KO:-0}"
ALLOW_OUT_DIR_MODULE_FALLBACK="${ALLOW_OUT_DIR_MODULE_FALLBACK:-0}"

: "${AARCH64_LINUX_CC:=}"
: "${BUSYBOX:=}"
if [[ -z "$BUSYBOX" ]] && [[ -x "$ROOT_DIR/busybox-aarch64" ]]; then
  BUSYBOX="$ROOT_DIR/busybox-aarch64"
fi

detect_make_jobs() {
  local jobs
  jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 8)"
  if (( jobs > 32 )); then
    jobs=32
  fi
  echo "$jobs"
}

hash_file() {
  local file_path="$1"
  if [[ -x /usr/bin/shasum ]]; then
    /usr/bin/shasum -a 256 "$file_path" | /usr/bin/awk '{print $1}'
    return 0
  fi
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file_path" | awk '{print $1}'
    return 0
  fi
  sha256sum "$file_path" | awk '{print $1}'
}

write_signature_line() {
  local label="$1"
  local file_path="$2"
  if [[ -e "$file_path" ]]; then
    printf '%s=%s:%s\n' "$label" "$file_path" "$(hash_file "$file_path")"
  else
    printf '%s=%s:MISSING\n' "$label" "$file_path"
  fi
}

current_kernel_signature() {
  if [[ -f "$KERNEL_STAMP_FILE" ]]; then
    cat "$KERNEL_STAMP_FILE"
    return 0
  fi
  git -C "$ROOT_DIR/../kernel_ub" rev-parse HEAD 2>/dev/null || echo ""
}

current_initramfs_signature() {
  local applet=""
  printf 'kernel_head=%s\n' "$(current_kernel_signature)"
  printf 'mem_service_head=%s\n' \
    "$(git -C "$MEM_SERVICE_ROOT" rev-parse HEAD 2>/dev/null || echo "")"
  printf 'cc=%s\n' "$AARCH64_LINUX_CC"
  write_signature_line "build_initramfs_script" "$SCRIPT_DIR/build_initramfs.sh"
  write_signature_line "mem_service_lock" "$ROOT_DIR/mem_service.lock"
  if [[ -n "${UFLOW_CANDIDATE_LOCK:-}" ]]; then
    write_signature_line "uflow_candidate_lock" "$UFLOW_CANDIDATE_LOCK"
    write_signature_line "uflow_range_test" "$MEM_SERVICE_ROOT/tests/mem_service_range.c"
  fi
  write_signature_line "busybox" "$BUSYBOX"
  write_signature_line "probe_src" "$PROBE_SRC"
  write_signature_line "urma_dp_src" "$URMA_DP_SRC"
  write_signature_line "init_src" "$INIT_SRC"
  write_signature_line "insmod_src" "$INSMOD_SRC"
  write_signature_line "init_manual_bind_src" "$INIT_MANUAL_BIND_SRC"
  write_signature_line "chat_src" "$CHAT_SRC"
  write_signature_line "rpc_src" "$RPC_SRC"
  write_signature_line "tcp_each_server_src" "$TCP_EACH_SERVER_SRC"
  write_signature_line "udma_src" "$UDMA_SRC"
  write_signature_line "obmm_pool_src" "$OBMM_POOL_SRC"
  write_signature_line "obmm_test_app_src" "$OBMM_TEST_APP_SRC"
  write_signature_line "obmm_queue_src" "$OBMM_QUEUE_SRC"
  write_signature_line "obmm_import_stress_src" "$OBMM_IMPORT_STRESS_SRC"
  write_signature_line "obmm_dataplane_microbench_src" "$OBMM_DATAPLANE_MICROBENCH_SRC"
  write_signature_line "obmm_async_coroutine_src" "$OBMM_ASYNC_COROUTINE_SRC"
  write_signature_line "obmm_async_coroutine_uffd_mode_src" "$OBMM_ASYNC_COROUTINE_UFFD_MODE_SRC"
  write_signature_line "obmm_async_coroutine_uffd_state_src" "$OBMM_ASYNC_COROUTINE_UFFD_STATE_SRC"
  write_signature_line "obmm_async_coroutine_uffd_wrapper_src" "$OBMM_ASYNC_COROUTINE_UFFD_WRAPPER_SRC"
  write_signature_line "obmm_async_coroutine_lib_src" "$OBMM_ASYNC_COROUTINE_LIB_SRC"
  write_signature_line "obmm_async_coroutine_asm_src" "$OBMM_ASYNC_COROUTINE_ASM_SRC"
  write_signature_line "obmm_coroutine_scheduler_src" "$OBMM_COROUTINE_SCHEDULER_SRC"
  write_signature_line \
    "obmm_coroutine_scheduler_asm_src" \
    "$OBMM_COROUTINE_SCHEDULER_ASM_SRC"
  write_signature_line \
    "lingqu_shmem_pto_direct_src" \
    "$LINGQU_SHMEM_PTO_DIRECT_SRC"
  write_signature_line "lingqu_shmem_pto_managed_src" "$LINGQU_SHMEM_PTO_MANAGED_SRC"
  write_signature_line "lingqu_shmem_pto_managed_hdr" "$LINGQU_SHMEM_PTO_MANAGED_HDR"
  write_signature_line \
    "lingqu_shmem_pto_direct_lib_src" \
    "$LINGQU_SHMEM_PTO_DIRECT_LIB_SRC"
  write_signature_line \
    "lingqu_shmem_pto_direct_wire_src" \
    "$LINGQU_SHMEM_PTO_DIRECT_WIRE_SRC"
  write_signature_line \
    "lingqu_shmem_pto_direct_endpoint_src" \
    "$LINGQU_SHMEM_PTO_DIRECT_ENDPOINT_SRC"
  write_signature_line \
    "lingqu_shmem_mem_service_src" \
    "$LINGQU_SHMEM_MEM_SERVICE_SRC"
  write_signature_line \
    "lingqu_shmem_mem_service_obmm_src" \
    "$LINGQU_SHMEM_MEM_SERVICE_OBMM_SRC"
  for applet in "$ROOT_DIR"/libs/lingqu_shmem_pto/*.h(N); do
    write_signature_line "lingqu_shmem_pto_header" "$applet"
  done
  write_signature_line "qwen3_pto_guest_src" "$QWEN3_PTO_GUEST_SRC"
  write_signature_line "lingqu_model_direct_guest_src" "$LINGQU_MODEL_DIRECT_GUEST_SRC"
  write_signature_line \
    "deepseek_v4_flash_managed_direct_guest_src" \
    "$DEEPSEEK_V4_FLASH_MANAGED_DIRECT_GUEST_SRC"
  write_signature_line \
    "deepseek_v4_flash_managed_serving_guest_src" \
    "$DEEPSEEK_V4_FLASH_MANAGED_SERVING_GUEST_SRC"
  write_signature_line "qwen3_managed_direct_guest_src" "$QWEN3_MANAGED_DIRECT_GUEST_SRC"
  write_signature_line "qwen3_managed_serving_guest_src" "$QWEN3_MANAGED_SERVING_GUEST_SRC"
  write_signature_line "w5_managed_model_guest_src" "$W5_MANAGED_MODEL_GUEST_SRC"
  write_signature_line "w5_managed_object_guest_src" "$W5_MANAGED_OBJECT_GUEST_SRC"
  write_signature_line "w5_managed_request_guest_src" "$W5_MANAGED_REQUEST_GUEST_SRC"
  write_signature_line "w5_managed_runtime_guest_src" "$W5_MANAGED_RUNTIME_GUEST_SRC"
  write_signature_line "w5_managed_serving_guest_src" "$W5_MANAGED_SERVING_GUEST_SRC"
  write_signature_line "w5_managed_rank_io_src" "$W5_MANAGED_RANK_IO_SRC"
  write_signature_line "w5_managed_rank_io_header" "$W5_MANAGED_RANK_IO_HEADER"
  write_signature_line "w5_managed_timing_src" "$W5_MANAGED_TIMING_SRC"
  write_signature_line "llm_sampler_src" "$LLM_SAMPLER_SRC"
  write_signature_line "llm_sampler_header" "$LLM_SAMPLER_HEADER"
  write_signature_line "gva_direct_src" "$GVA_DIRECT_SRC"
  write_signature_line "obmm_coh_test_src" "$OBMM_COH_TEST_SRC"
  write_signature_line "obmm_gsva_src" "$OBMM_GSVA_SRC"
  write_signature_line "gva_manager_src" "$GVA_MANAGER_SRC"
  write_signature_line "gva_manager_lib_src" "$GVA_MANAGER_LIB_DIR/gva_manager.c"
  write_signature_line "gva_manager_lib_header" "$GVA_MANAGER_LIB_DIR/gva_manager.h"
  write_signature_line "gsva_query_src" "$GSVA_QUERY_SRC"
  write_signature_line "ub_smi_src" "$UB_SMI_SRC"
  write_signature_line "ub_smi_makefile" "$UB_MISC_DIR/Makefile"
  write_signature_line "ub_smi_guest_makefile" "$UB_SMI_APP_DIR/Makefile"
  write_signature_line "gsva_coh_test_src" "$GSVA_COH_TEST_SRC"
  write_signature_line "gsva_lifecycle_test_src" "$GSVA_LIFECYCLE_TEST_SRC"
  write_signature_line "npu_test_src" "$NPU_TEST_SRC"
  write_signature_line "ssd_test_src" "$SSD_TEST_SRC"
  write_signature_line "npu_gsva_test_src" "$NPU_GSVA_TEST_SRC"
  write_signature_line "npu_matrix" "${NPU_GSVA_TEST_SRC:h}/uflow_matrix.h"
  write_signature_line "ssd_gsva_test_src" "$SSD_GSVA_TEST_SRC"
  write_signature_line "mem_service_cli_src" "$MEM_SERVICE_CLI_SRC"
  write_signature_line "uflow_grant_src" "$ROOT_DIR/common/uflow_grant.c"
  if [[ -n "${UFLOW_POLICY_BIN:-}" ]]; then
    write_signature_line "uflow_policy" "$UFLOW_POLICY_BIN"
  fi
  write_signature_line "virtio_console" "$OUT_DIR/modules/virtio_console.ko"
  write_signature_line "llm_infer_app_src" "$LLM_INFER_APP_SRC"
  write_signature_line "serving_control_app_src" "$SERVING_CONTROL_APP_SRC"
  write_signature_line "pretraining_client_app_src" "$PRETRAINING_CLIENT_APP_SRC"
  write_signature_line "mem_service_src" "$MEM_SERVICE_SRC"
  write_signature_line "mem_service_cluster_utils_src" "$MEM_SERVICE_CLUSTER_UTILS_SRC"
  write_signature_line "mem_service_cluster_payload_src" "$MEM_SERVICE_CLUSTER_PAYLOAD_SRC"
  write_signature_line "mem_service_cluster_read_src" "$MEM_SERVICE_CLUSTER_READ_SRC"
  write_signature_line "mem_service_cluster_runtime_src" "$MEM_SERVICE_CLUSTER_RUNTIME_SRC"
  write_signature_line "mem_service_cluster_queue_src" "$MEM_SERVICE_CLUSTER_QUEUE_SRC"
  write_signature_line "mem_service_cluster_observe_src" "$MEM_SERVICE_CLUSTER_OBSERVE_SRC"
  write_signature_line "mem_service_obmm_object_flow_src" "$MEM_SERVICE_OBMM_OBJECT_FLOW_SRC"
  write_signature_line "mem_service_metadata_src" "$MEM_SERVICE_METADATA_SRC"
  write_signature_line "mem_service_allocation_src" "$MEM_SERVICE_ALLOCATION_SRC"
  write_signature_line "mem_service_provider_directory_src" "$MEM_SERVICE_PROVIDER_DIRECTORY_SRC"
  write_signature_line "mem_service_provider_src" "$MEM_SERVICE_PROVIDER_SRC"
  write_signature_line "mem_service_mapping_owner_src" "$MEM_SERVICE_MAPPING_OWNER_SRC"
  write_signature_line "mem_service_mapping_owner_header" "$MEM_SERVICE_ROOT/components/mem_service/mem_service_mapping_owner.h"
  write_signature_line "mem_service_provider_obmm_src" "$MEM_SERVICE_PROVIDER_OBMM_SRC"
  write_signature_line "mem_service_obmm_provider_conformance_src" "$MEM_SERVICE_OBMM_PROVIDER_CONFORMANCE_SRC"
  write_signature_line "mem_service_obmm_worker_src" "$MEM_SERVICE_OBMM_WORKER_SRC"
  write_signature_line "mem_service_obmm_activation_src" "$MEM_SERVICE_OBMM_ACTIVATION_SRC"
  write_signature_line "mem_service_obmm_activation_header" "${MEM_SERVICE_OBMM_ACTIVATION_SRC%.c}.h"
  write_signature_line "mem_service_obmm_cli_src" "$MEM_SERVICE_OBMM_CLI_SRC"
  write_signature_line "mem_service_daemon_src" "$MEM_SERVICE_DAEMON_SRC"
  write_signature_line "mem_service_replay_history_src" "$MEM_SERVICE_REPLAY_HISTORY_SRC"
  write_signature_line "mem_service_replay_history_header" "$MEM_SERVICE_ROOT/components/mem_service/mem_service_replay_history.h"
  write_signature_line "mem_service_client_src" "$MEM_SERVICE_CLIENT_SRC"
  write_signature_line "mem_service_wire_client_src" "$MEM_SERVICE_WIRE_CLIENT_SRC"
  write_signature_line "mem_service_keys_src" "$MEM_SERVICE_KEYS_SRC"
  write_signature_line "mem_service_object_refs_src" "$MEM_SERVICE_OBJECT_REFS_SRC"
  write_signature_line "mem_service_obmm_objects_src" "$MEM_SERVICE_OBMM_OBJECTS_SRC"
  write_signature_line "mem_service_gsva_access_hdr" "$MEM_SERVICE_GSVA_ACCESS_HDR"
  write_signature_line "mem_service_ub_ssd_gsva_backend_src" "$MEM_SERVICE_UB_SSD_GSVA_BACKEND_SRC"
  write_signature_line "mem_service_ub_ssd_gsva_io_src" "$MEM_SERVICE_UB_SSD_GSVA_IO_SRC"
  write_signature_line "mem_service_records_src" "$MEM_SERVICE_RECORDS_SRC"
  write_signature_line "mem_service_profile_src" "$MEM_SERVICE_PROFILE_SRC"
  write_signature_line "mem_service_deepseek_v4_flash_src" "$MEM_SERVICE_DEEPSEEK_V4_FLASH_SRC"
  write_signature_line "mem_service_expert_route_flow_src" "$MEM_SERVICE_EXPERT_ROUTE_FLOW_SRC"
  write_signature_line "mem_service_expert_cache_src" "$MEM_SERVICE_EXPERT_CACHE_SRC"
  write_signature_line "mem_service_qwen3_records_src" "$MEM_SERVICE_QWEN3_RECORDS_SRC"
  write_signature_line "mem_service_qwen3_runtime_src" "$MEM_SERVICE_QWEN3_RUNTIME_SRC"
  write_signature_line "mem_service_model_decode_barrier_src" "$MEM_SERVICE_MODEL_DECODE_BARRIER_SRC"
  write_signature_line "mem_service_model_range_kv_state_flow_src" "$MEM_SERVICE_MODEL_RANGE_KV_STATE_FLOW_SRC"
  write_signature_line "mem_service_model_terminal_token_flow_src" "$MEM_SERVICE_MODEL_TERMINAL_TOKEN_FLOW_SRC"
  write_signature_line "mem_service_model_range_wait_flow_src" "$MEM_SERVICE_MODEL_RANGE_WAIT_FLOW_SRC"
  write_signature_line "mem_service_model_range_publish_flow_src" "$MEM_SERVICE_MODEL_RANGE_PUBLISH_FLOW_SRC"
  write_signature_line "mem_service_qwen3_engram_publish_flow_src" "$MEM_SERVICE_QWEN3_ENGRAM_PUBLISH_FLOW_SRC"
  write_signature_line "mem_service_qwen3_engram_wait_flow_src" "$MEM_SERVICE_QWEN3_ENGRAM_WAIT_FLOW_SRC"
  write_signature_line "mem_service_qwen3_src" "$MEM_SERVICE_QWEN3_SRC"
  write_signature_line "llm_infer_src" "$LLM_INFER_SRC"
  write_signature_line "llm_infer_header" "$ROOT_DIR/components/llm_infer/llm_infer.h"
  write_signature_line "run_app_src" "$RUN_APP_SRC"
  write_signature_line "init_script_src" "$INIT_SCRIPT_SRC"
  write_signature_line "rdinit_interactive_src" "$RDINIT_INTERACTIVE_SRC"
  write_signature_line "libobmm_src" "$OBMM_SUBMODULE_DIR/src/libobmm/libobmm.c"
  write_signature_line "obmm_vendor_adaptor_sim_src" "$ROOT_DIR/common/obmm_vendor_adaptor_sim.c"
  for applet in "$ROOT_DIR"/common/*.h(N); do
    write_signature_line "common_header" "$applet"
  done
  for applet in "$ROOT_DIR"/*.h(N); do
    write_signature_line "header" "$applet"
  done
  for applet in "$OUT_DIR/modules"/*.ko(N) "$OUT_DIR"/*.ko(N); do
    write_signature_line "module" "$applet"
  done
}

initramfs_stamp_matches() {
  [[ -f "$INITRAMFS_STAMP_FILE" && -f "$INITRAMFS_IMG" ]] || return 1
  [[ "$(cat "$INITRAMFS_STAMP_FILE" 2>/dev/null)" == "$(current_initramfs_signature)" ]]
}

write_initramfs_stamp() {
  current_initramfs_signature > "$INITRAMFS_STAMP_FILE"
}

ensure_busybox_static_config() {
  local src_dir="$1"
  local cc_path="$2"
  local cc_prefix=""

  if ! cc_prefix="$(aarch64_linux_cross_prefix "$cc_path")"; then
    echo "[build_initramfs] error: cannot derive CROSS_COMPILER_PREFIX from $cc_path" >&2
    return 1
  fi

  run_gnu_make -C "$src_dir" defconfig >/dev/null

  perl -0pi -e 's/^# CONFIG_STATIC is not set$/CONFIG_STATIC=y/m' "$src_dir/.config"
  perl -0pi -e 's/^CONFIG_STATIC=.*$/CONFIG_STATIC=y/m' "$src_dir/.config"
  perl -0pi -e 's/^CONFIG_CROSS_COMPILER_PREFIX=.*\n//mg' "$src_dir/.config"
  perl -0pi -e 's/^CONFIG_EXTRA_CFLAGS=.*\n//mg' "$src_dir/.config"
  printf 'CONFIG_CROSS_COMPILER_PREFIX="%s"\n' "$cc_prefix" >> "$src_dir/.config"
  printf 'CONFIG_EXTRA_CFLAGS="-static"\n' >> "$src_dir/.config"
}

build_busybox_from_source_dir() {
  local src_dir="$1"
  local out_bin="$2"
  local cc_path="$3"
  local jobs

  jobs="$(detect_make_jobs)"
  echo "[build_initramfs] building busybox from source: $src_dir" >&2

  ensure_busybox_static_config "$src_dir" "$cc_path"
  run_gnu_make -C "$src_dir" -j"$jobs" >/dev/null

  if [[ ! -x "$src_dir/busybox" ]]; then
    echo "[build_initramfs] error: busybox build did not produce $src_dir/busybox" >&2
    return 1
  fi

  cp "$src_dir/busybox" "$out_bin"
  chmod +x "$out_bin"
}

ensure_busybox_binary() {
  local third_party_dir="$ROOT_DIR/third_party"
  local local_bin="$ROOT_DIR/busybox-aarch64"
  local third_party_bin="$third_party_dir/busybox-aarch64"
  local src_dir="$third_party_dir/busybox-src"
  local extracted_dir=""
  local tarball=""

  if [[ -n "$BUSYBOX" ]]; then
    if [[ ! -x "$BUSYBOX" ]]; then
      echo "[build_initramfs] error: BUSYBOX is set but not executable: $BUSYBOX" >&2
      return 1
    fi
    return 0
  fi

  if [[ -x "$local_bin" ]]; then
    BUSYBOX="$local_bin"
    return 0
  fi

  if [[ -x "$third_party_bin" ]]; then
    cp "$third_party_bin" "$local_bin"
    chmod +x "$local_bin"
    BUSYBOX="$local_bin"
    return 0
  fi

  if [[ -z "$AARCH64_LINUX_CC" ]]; then
    echo "[build_initramfs] error: AARCH64_LINUX_CC is required to build busybox" >&2
    return 1
  fi

  mkdir -p "$third_party_dir"

  if [[ -d "$src_dir" ]]; then
    build_busybox_from_source_dir "$src_dir" "$local_bin" "$AARCH64_LINUX_CC"
    BUSYBOX="$local_bin"
    return 0
  fi

  tarball="$(find "$third_party_dir" -maxdepth 1 -type f -name 'busybox-*.tar.bz2' | head -n 1)"
  if [[ -n "$tarball" ]]; then
    echo "[build_initramfs] extracting busybox source from $tarball" >&2
    tar -xf "$tarball" -C "$third_party_dir"
    extracted_dir="$(find "$third_party_dir" -maxdepth 1 -type d -name 'busybox-*' ! -name 'busybox-src' | head -n 1)"
    if [[ -z "$extracted_dir" ]]; then
      echo "[build_initramfs] error: failed to locate extracted busybox source under $third_party_dir" >&2
      return 1
    fi
    rm -rf "$src_dir"
    mv "$extracted_dir" "$src_dir"
    build_busybox_from_source_dir "$src_dir" "$local_bin" "$AARCH64_LINUX_CC"
    BUSYBOX="$local_bin"
    return 0
  fi

  echo "[build_initramfs] error: missing ARM64 busybox binary and no local busybox source/tarball available" >&2
  echo "[build_initramfs] expected one of:" >&2
  echo "[build_initramfs]   - BUSYBOX=/path/to/busybox-aarch64" >&2
  echo "[build_initramfs]   - $ROOT_DIR/busybox-aarch64" >&2
  echo "[build_initramfs]   - $third_party_bin" >&2
  echo "[build_initramfs]   - $src_dir" >&2
  echo "[build_initramfs]   - $third_party_dir/busybox-*.tar.bz2" >&2
  return 1
}

build_w5_guest_link_check() {
  local link_dir="$OUT_DIR/w5_guest_link_check"
  local mem_service_qwen3_link_bin="$link_dir/linqu_mem_service_qwen3.linkcheck"
  local llm_infer_link_bin="$link_dir/linqu_llm_infer.linkcheck"
  local serving_control_link_bin="$link_dir/linqu_w5_serving_control.linkcheck"
  local common_include_args=(
    -I"$ROOT_DIR"
    -I"$ROOT_DIR/.."
    -I"$ROOT_DIR/libs/obmm_queue"
    -I"$ROOT_DIR/apps/obmm_queue"
    -I"$MEM_SERVICE_ROOT"
    -I"$MEM_SERVICE_ROOT/libs/obmm_queue"
  )
  local llm_infer_pto_include_args=(
    -I"$ROOT_DIR/libs/lingqu_shmem_pto"
    -I"$ROOT_DIR/libs/obmm_async"
    -I"$ROOT_DIR/../../crates/sim-qemu/include"
  )
  local llm_infer_pto_sources=(
    "$QWEN3_PTO_GUEST_SRC"
    "$LINGQU_MODEL_DIRECT_GUEST_SRC"
    "$DEEPSEEK_V4_FLASH_MANAGED_DIRECT_GUEST_SRC"
    "$DEEPSEEK_V4_FLASH_MANAGED_SERVING_GUEST_SRC"
    "$QWEN3_MANAGED_DIRECT_GUEST_SRC"
    "$QWEN3_MANAGED_SERVING_GUEST_SRC"
    "$W5_MANAGED_MODEL_GUEST_SRC"
    "$W5_MANAGED_OBJECT_GUEST_SRC"
    "$W5_MANAGED_REQUEST_GUEST_SRC"
    "$W5_MANAGED_RUNTIME_GUEST_SRC"
    "$W5_MANAGED_SERVING_GUEST_SRC"
    "$W5_MANAGED_RANK_IO_SRC"
    "$W5_MANAGED_TIMING_SRC"
    "$LLM_SAMPLER_SRC"
    "$MEM_SERVICE_MAPPING_OWNER_SRC"
    "$MEM_SERVICE_PROVIDER_OBMM_SRC"
    "$LINGQU_SHMEM_PTO_DIRECT_LIB_SRC"
    "$LINGQU_SHMEM_PTO_DIRECT_WIRE_SRC"
    "$LINGQU_SHMEM_PTO_DIRECT_ENDPOINT_SRC"
    "$LINGQU_SHMEM_MEM_SERVICE_SRC"
    "$LINGQU_SHMEM_MEM_SERVICE_OBMM_SRC"
    "$OBMM_ASYNC_COROUTINE_LIB_SRC"
    "$OBMM_ASYNC_COROUTINE_ASM_SRC"
  )
  local common_mem_service_sources=(
    "$MEM_SERVICE_SRC"
    "$MEM_SERVICE_CLUSTER_UTILS_SRC"
    "$MEM_SERVICE_CLUSTER_PAYLOAD_SRC"
    "$MEM_SERVICE_CLUSTER_READ_SRC"
    "$MEM_SERVICE_CLUSTER_RUNTIME_SRC"
    "$MEM_SERVICE_CLUSTER_QUEUE_SRC"
    "$MEM_SERVICE_CLUSTER_OBSERVE_SRC"
    "$MEM_SERVICE_OBMM_OBJECT_FLOW_SRC"
    "$MEM_SERVICE_CLIENT_SRC"
    "$MEM_SERVICE_WIRE_CLIENT_SRC"
    "$MEM_SERVICE_METADATA_SRC"
    "$MEM_SERVICE_ALLOCATION_SRC"
    "$MEM_SERVICE_PROVIDER_DIRECTORY_SRC"
    "$MEM_SERVICE_PROVIDER_SRC"
    "$MEM_SERVICE_KEYS_SRC"
    "$MEM_SERVICE_OBJECT_REFS_SRC"
    "$MEM_SERVICE_OBMM_OBJECTS_SRC"
    "$MEM_SERVICE_UB_SSD_GSVA_BACKEND_SRC"
    "$MEM_SERVICE_UB_SSD_GSVA_IO_SRC"
    "$MEM_SERVICE_RECORDS_SRC"
    "$MEM_SERVICE_PROFILE_SRC"
    "$MEM_SERVICE_DEEPSEEK_V4_FLASH_SRC"
    "$MEM_SERVICE_EXPERT_ROUTE_FLOW_SRC"
    "$MEM_SERVICE_EXPERT_CACHE_SRC"
  )
  local qwen3_flow_sources=(
    "$MEM_SERVICE_QWEN3_RECORDS_SRC"
    "$MEM_SERVICE_QWEN3_RUNTIME_SRC"
    "$MEM_SERVICE_MODEL_DECODE_BARRIER_SRC"
    "$MEM_SERVICE_MODEL_RANGE_KV_STATE_FLOW_SRC"
    "$MEM_SERVICE_MODEL_TERMINAL_TOKEN_FLOW_SRC"
    "$MEM_SERVICE_MODEL_RANGE_WAIT_FLOW_SRC"
    "$MEM_SERVICE_MODEL_RANGE_PUBLISH_FLOW_SRC"
    "$MEM_SERVICE_QWEN3_ENGRAM_PUBLISH_FLOW_SRC"
    "$MEM_SERVICE_QWEN3_ENGRAM_WAIT_FLOW_SRC"
    "$MEM_SERVICE_QWEN3_SRC"
  )

  mkdir -p "$link_dir"
  "$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra \
    -DMEM_SERVICE_ENABLE_QWEN3_INSPECT \
    "${common_include_args[@]}" \
    ${=LIBOBMM_CFLAGS} \
    "$MEM_SERVICE_CLI_SRC" \
    "${common_mem_service_sources[@]}" \
    "$MEM_SERVICE_DAEMON_SRC" \
    "$MEM_SERVICE_REPLAY_HISTORY_SRC" \
    "${qwen3_flow_sources[@]}" \
    "$LLM_INFER_SRC" \
    ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} \
    -lm -o "$mem_service_qwen3_link_bin"
  "$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra \
    ${=LLM_INFER_MANAGED_CFLAGS} \
    "${common_include_args[@]}" \
    "${llm_infer_pto_include_args[@]}" \
    ${=LIBOBMM_CFLAGS} \
    "$LLM_INFER_APP_SRC" \
    "${common_mem_service_sources[@]}" \
    "${qwen3_flow_sources[@]}" \
    "$LLM_INFER_SRC" \
    "${llm_infer_pto_sources[@]}" \
    ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} \
    -lm -o "$llm_infer_link_bin"
  "$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra \
    "${common_include_args[@]}" \
    ${=LIBOBMM_CFLAGS} \
    "$SERVING_CONTROL_APP_SRC" \
    "${common_mem_service_sources[@]}" \
    "${qwen3_flow_sources[@]}" \
    "$LLM_INFER_SRC" \
    ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} \
    -lm -o "$serving_control_link_bin"

  echo "[build_initramfs] W5 guest link check passed"
  echo "[build_initramfs]   $mem_service_qwen3_link_bin"
  echo "[build_initramfs]   $llm_infer_link_bin"
  echo "[build_initramfs]   $serving_control_link_bin"
}

resolve_module_path() {
  local explicit_path="$1"
  local module_name="$2"
  local candidate=""

  if [[ -n "$explicit_path" ]]; then
    echo "$explicit_path"
    return 0
  fi

  candidate="$OUT_DIR/modules/$module_name"
  if [[ -f "$candidate" ]]; then
    echo "$candidate"
    return 0
  fi

  if [[ "$ALLOW_OUT_DIR_MODULE_FALLBACK" == "1" ]]; then
    candidate="$OUT_DIR/$module_name"
    if [[ -f "$candidate" ]]; then
      echo "$candidate"
      return 0
    fi
  fi

  echo ""
}

copy_module_if_present() {
  local src="$1"
  local dst_name="$2"
  local required="$3"
  local resolved=""

  resolved="$(resolve_module_path "$src" "$dst_name")"
  if [[ -z "$resolved" ]]; then
    if [[ "$required" == "1" ]]; then
      echo "[build_initramfs] warn: missing required module $dst_name" >&2
    fi
    return 0
  fi

  if [[ ! -f "$resolved" ]]; then
    echo "[build_initramfs] warn: module path not found: $resolved" >&2
    return 0
  fi

  cp "$resolved" "$INITRAMFS_DIR/lib/modules/$dst_name"
}

link_busybox_applet() {
  local applet="$1"
  ln -sf busybox "$INITRAMFS_DIR/bin/$applet"
}

if [[ -z "$AARCH64_LINUX_CC" ]]; then
  echo "AARCH64_LINUX_CC is required" >&2
  echo "example: export AARCH64_LINUX_CC=/path/to/aarch64-*-gnu-gcc" >&2
  exit 1
fi

mkdir -p "$OUT_DIR"

if [[ ! -f "$KERNEL_UAPI_DIR/ub/obmm.h" ]]; then
  echo "[build_initramfs] missing installed kernel UAPI: $KERNEL_UAPI_DIR" >&2
  echo "[build_initramfs] run scripts/build_guest_artifacts.sh first" >&2
  exit 1
fi

if (( W5_GUEST_LINK_ONLY )); then
  build_w5_guest_link_check
  exit 0
fi

rm -rf "$INITRAMFS_DIR"
mkdir -p \
  "$INITRAMFS_DIR/bin" \
  "$INITRAMFS_DIR/dev" \
  "$INITRAMFS_DIR/proc" \
  "$INITRAMFS_DIR/sys" \
  "$INITRAMFS_DIR/tmp" \
  "$INITRAMFS_DIR/lib/modules"

if [[ ! -f "$UB_MISC_DIR/Makefile" || ! -f "$UB_SMI_SRC" ]]; then
  echo '[build_initramfs] run git submodule update --init -- ub_misc from the repository root' >&2
  exit 1
fi

ensure_busybox_binary

if initramfs_stamp_matches; then
  echo "[build_initramfs] initramfs is up to date: $INITRAMFS_IMG" >&2
  echo "$INITRAMFS_IMG"
  exit 0
fi

if [[ -L "$OBMM_ASYNC_COROUTINE_BUILD_DIR" ]]; then
  echo "[build_initramfs] error: refusing symlinked output directory: $OBMM_ASYNC_COROUTINE_BUILD_DIR" >&2
  exit 1
elif [[ -f "$OBMM_ASYNC_COROUTINE_BUILD_DIR" ]]; then
  echo "[build_initramfs] migrating legacy output file: $OBMM_ASYNC_COROUTINE_BUILD_DIR" >&2
  rm -f "$OBMM_ASYNC_COROUTINE_BUILD_DIR"
elif [[ -e "$OBMM_ASYNC_COROUTINE_BUILD_DIR" && ! -d "$OBMM_ASYNC_COROUTINE_BUILD_DIR" ]]; then
  echo "[build_initramfs] error: output path is not a directory: $OBMM_ASYNC_COROUTINE_BUILD_DIR" >&2
  exit 1
fi
mkdir -p "$OBMM_ASYNC_COROUTINE_BUILD_DIR"

make -B -C "$UB_SMI_APP_DIR" CC="$AARCH64_LINUX_CC" OUTPUT="$UB_SMI_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra "$PROBE_SRC" -o "$PROBE_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra "$URMA_DP_SRC" -o "$URMA_DP_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra "$INIT_SRC" -o "$INIT_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra "$INSMOD_SRC" -o "$INSMOD_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra "$INIT_MANUAL_BIND_SRC" -o "$INIT_MANUAL_BIND_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra "$CHAT_SRC" -o "$CHAT_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra "$RPC_SRC" -o "$RPC_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra "$TCP_EACH_SERVER_SRC" -o "$TCP_EACH_SERVER_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR" -I"$ROOT_DIR/.." "$UDMA_SRC" -o "$UDMA_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR" -I"$ROOT_DIR/.." "$OBMM_POOL_SRC" -o "$OBMM_POOL_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR/common" ${=LIBOBMM_CFLAGS} "$OBMM_TEST_APP_SRC" ${=LIBOBMM_SRCS} -o "$OBMM_TEST_APP_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR/libs/obmm_queue" -I"$ROOT_DIR/apps/obmm_queue" "$OBMM_QUEUE_SRC" -o "$OBMM_QUEUE_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR/kernel_ub/include/uapi" -I"$ROOT_DIR/common" -I"$ROOT_DIR/apps/obmm_queue" ${=LIBOBMM_CFLAGS} "$OBMM_IMPORT_STRESS_SRC" ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -o "$OBMM_IMPORT_STRESS_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR/kernel_ub/include/uapi" -I"$ROOT_DIR/common" ${=LIBOBMM_CFLAGS} "$OBMM_DATAPLANE_MICROBENCH_SRC" ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -o "$OBMM_DATAPLANE_MICROBENCH_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -Werror \
  -I"$ROOT_DIR/libs/obmm_async" -I"$ROOT_DIR/libs/obmm_coroutine_scheduler" \
  -I"$ROOT_DIR/common" ${=LIBOBMM_CFLAGS} \
  -idirafter "$ROOT_DIR/../kernel_ub/include/uapi" \
  "$OBMM_ASYNC_COROUTINE_SRC" "$OBMM_ASYNC_COROUTINE_LIB_SRC" \
  "$OBMM_ASYNC_COROUTINE_ASM_SRC" "$OBMM_COROUTINE_SCHEDULER_SRC" \
  "$OBMM_COROUTINE_SCHEDULER_ASM_SRC" \
  "$OBMM_ASYNC_COROUTINE_UFFD_MODE_SRC" \
  "$OBMM_ASYNC_COROUTINE_UFFD_STATE_SRC" \
  "$OBMM_ASYNC_COROUTINE_UFFD_WRAPPER_SRC" ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} \
  -o "$OBMM_ASYNC_COROUTINE_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -Werror -std=gnu11 \
  -DLINGQU_SHMEM_MANAGED_MAPPING -ffunction-sections -fdata-sections \
  -Wl,--gc-sections -pthread -I"$ROOT_DIR" -I"$MEM_SERVICE_ROOT" \
  -I"$ROOT_DIR/common" \
  -I"$ROOT_DIR/libs/lingqu_shmem_pto" \
  -I"$ROOT_DIR/libs/obmm_async" \
  -I"$ROOT_DIR/../../crates/sim-qemu/include" \
  ${=LIBOBMM_CFLAGS} \
  "$LINGQU_SHMEM_PTO_DIRECT_SRC" \
  "$LINGQU_SHMEM_PTO_DIRECT_LIB_SRC" \
  "$LINGQU_SHMEM_PTO_DIRECT_WIRE_SRC" \
  "$LINGQU_SHMEM_PTO_DIRECT_ENDPOINT_SRC" \
  "$LINGQU_SHMEM_PTO_MANAGED_SRC" \
  "$LLM_INFER_SRC" \
  "$W5_MANAGED_MODEL_GUEST_SRC" \
  "$MEM_SERVICE_MAPPING_OWNER_SRC" \
  "$LINGQU_SHMEM_MEM_SERVICE_SRC" "$LINGQU_SHMEM_MEM_SERVICE_OBMM_SRC" \
  "$MEM_SERVICE_CLIENT_SRC" "$MEM_SERVICE_WIRE_CLIENT_SRC" \
  "$MEM_SERVICE_PROVIDER_SRC" "$MEM_SERVICE_PROVIDER_OBMM_SRC" \
  "$OBMM_ASYNC_COROUTINE_LIB_SRC" \
  "$OBMM_ASYNC_COROUTINE_ASM_SRC" \
  ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} \
  -o "$LINGQU_SHMEM_PTO_DIRECT_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR/common" ${=LIBOBMM_CFLAGS} "$GVA_DIRECT_SRC" ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -o "$GVA_DIRECT_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR/common" ${=LIBOBMM_CFLAGS} "$OBMM_GSVA_SRC" ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -o "$OBMM_GSVA_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR/common" -I"$ROOT_DIR/libs/obmm_queue" ${=LIBOBMM_CFLAGS} "$GVA_MANAGER_SRC" "$GVA_MANAGER_LIB_DIR/gva_manager.c" ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -o "$GVA_MANAGER_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR/common" ${=LIBOBMM_CFLAGS} "$OBMM_COH_TEST_SRC" ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -o "$OBMM_COH_TEST_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR/kernel_ub/include/uapi" -I"$ROOT_DIR/common" ${=LIBOBMM_CFLAGS} "$GSVA_QUERY_SRC" ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -o "$GSVA_QUERY_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR/common" ${=LIBOBMM_CFLAGS} "$GSVA_COH_TEST_SRC" ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -o "$GSVA_COH_TEST_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR/common" ${=LIBOBMM_CFLAGS} "$GSVA_LIFECYCLE_TEST_SRC" ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -o "$GSVA_LIFECYCLE_TEST_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra "$NPU_TEST_SRC" -o "$NPU_TEST_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra "$SSD_TEST_SRC" -o "$SSD_TEST_BIN"
matrix_args=()
if [[ -n "${UFLOW_CANDIDATE_LOCK:-}" ]] &&
   grep -q '^#define MEM_SERVICE_TRANSFER_SLOTS ' "${MEM_SERVICE_ALLOCATION_SRC:r}.h"; then
  matrix_args=(-DUFLOW_MATRIX -I"${MEM_SERVICE_ALLOCATION_SRC:h}" "$MEM_SERVICE_ALLOCATION_SRC")
fi
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR/common" ${=LIBOBMM_CFLAGS} "$NPU_GSVA_TEST_SRC" "${matrix_args[@]}" ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -o "$NPU_GSVA_TEST_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR/common" ${=LIBOBMM_CFLAGS} "$SSD_GSVA_TEST_SRC" ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -o "$SSD_GSVA_TEST_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -DMEM_SERVICE_OBJECT_SESSION_OBMM -I"$ROOT_DIR" -I"$ROOT_DIR/.." -I"$ROOT_DIR/libs/obmm_queue" -I"$ROOT_DIR/apps/obmm_queue" -I"$MEM_SERVICE_ROOT" -I"$MEM_SERVICE_ROOT/libs/obmm_queue" ${=LIBOBMM_CFLAGS} "$ROOT_DIR/common/uflow_grant.c" \
  -Wl,--wrap=mem_service_client_map_managed_allocation \
  -Wl,--wrap=mem_service_client_unmap_managed_allocation \
  "$MEM_SERVICE_CLI_SRC" "$MEM_SERVICE_DAEMON_SRC" "$MEM_SERVICE_REPLAY_HISTORY_SRC" "$MEM_SERVICE_CLIENT_SRC" "$MEM_SERVICE_WIRE_CLIENT_SRC" "$MEM_SERVICE_METADATA_SRC" "$MEM_SERVICE_ALLOCATION_SRC" "$MEM_SERVICE_PROVIDER_DIRECTORY_SRC" "$MEM_SERVICE_PROVIDER_SRC" "$MEM_SERVICE_PROVIDER_OBMM_SRC" "$MEM_SERVICE_KEYS_SRC" "$MEM_SERVICE_OBJECT_REFS_SRC" "$MEM_SERVICE_UB_SSD_GSVA_BACKEND_SRC" "$MEM_SERVICE_UB_SSD_GSVA_IO_SRC" "$MEM_SERVICE_RECORDS_SRC" ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -lm -o "$MEM_SERVICE_CLI_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$MEM_SERVICE_ROOT" -I"$MEM_SERVICE_ROOT/components/mem_service" -I"$MEM_SERVICE_ROOT/components/mem_service/providers" ${=LIBOBMM_CFLAGS} "$MEM_SERVICE_OBMM_PROVIDER_CONFORMANCE_SRC" "$MEM_SERVICE_PROVIDER_OBMM_SRC" "$MEM_SERVICE_PROVIDER_SRC" ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -o "$MEM_SERVICE_OBMM_PROVIDER_CONFORMANCE_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -DMEM_SERVICE_ENABLE_QWEN3_INSPECT -I"$ROOT_DIR" -I"$ROOT_DIR/.." -I"$ROOT_DIR/libs/obmm_queue" -I"$ROOT_DIR/apps/obmm_queue" -I"$MEM_SERVICE_ROOT" -I"$MEM_SERVICE_ROOT/libs/obmm_queue" "$MEM_SERVICE_CLI_SRC" "$MEM_SERVICE_SRC" "$MEM_SERVICE_CLUSTER_UTILS_SRC" "$MEM_SERVICE_CLUSTER_PAYLOAD_SRC" "$MEM_SERVICE_CLUSTER_READ_SRC" "$MEM_SERVICE_CLUSTER_RUNTIME_SRC" "$MEM_SERVICE_CLUSTER_QUEUE_SRC" "$MEM_SERVICE_CLUSTER_OBSERVE_SRC" "$MEM_SERVICE_OBMM_OBJECT_FLOW_SRC" "$MEM_SERVICE_DAEMON_SRC" "$MEM_SERVICE_REPLAY_HISTORY_SRC" "$MEM_SERVICE_CLIENT_SRC" "$MEM_SERVICE_WIRE_CLIENT_SRC" "$MEM_SERVICE_METADATA_SRC" "$MEM_SERVICE_ALLOCATION_SRC" "$MEM_SERVICE_PROVIDER_DIRECTORY_SRC" "$MEM_SERVICE_PROVIDER_SRC" "$MEM_SERVICE_KEYS_SRC" "$MEM_SERVICE_OBJECT_REFS_SRC" "$MEM_SERVICE_OBMM_OBJECTS_SRC" "$MEM_SERVICE_UB_SSD_GSVA_BACKEND_SRC" "$MEM_SERVICE_UB_SSD_GSVA_IO_SRC" "$MEM_SERVICE_RECORDS_SRC" "$MEM_SERVICE_PROFILE_SRC" "$MEM_SERVICE_DEEPSEEK_V4_FLASH_SRC" "$MEM_SERVICE_EXPERT_ROUTE_FLOW_SRC" "$MEM_SERVICE_EXPERT_CACHE_SRC" "$MEM_SERVICE_QWEN3_RECORDS_SRC" "$MEM_SERVICE_QWEN3_RUNTIME_SRC" "$MEM_SERVICE_MODEL_DECODE_BARRIER_SRC" "$MEM_SERVICE_MODEL_RANGE_KV_STATE_FLOW_SRC" "$MEM_SERVICE_MODEL_TERMINAL_TOKEN_FLOW_SRC" "$MEM_SERVICE_MODEL_RANGE_WAIT_FLOW_SRC" "$MEM_SERVICE_MODEL_RANGE_PUBLISH_FLOW_SRC" "$MEM_SERVICE_QWEN3_ENGRAM_PUBLISH_FLOW_SRC" "$MEM_SERVICE_QWEN3_ENGRAM_WAIT_FLOW_SRC" "$MEM_SERVICE_QWEN3_SRC" "$LLM_INFER_SRC" ${=LIBOBMM_CFLAGS} ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -lm -o "$MEM_SERVICE_QWEN3_CLI_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra ${=LLM_INFER_MANAGED_CFLAGS} -I"$ROOT_DIR" -I"$ROOT_DIR/.." -I"$ROOT_DIR/libs/obmm_queue" -I"$ROOT_DIR/apps/obmm_queue" -I"$ROOT_DIR/libs/lingqu_shmem_pto" -I"$ROOT_DIR/libs/obmm_async" -I"$ROOT_DIR/../../crates/sim-qemu/include" -I"$MEM_SERVICE_ROOT" -I"$MEM_SERVICE_ROOT/libs/obmm_queue" "$LLM_INFER_APP_SRC" "$QWEN3_PTO_GUEST_SRC" "$LINGQU_MODEL_DIRECT_GUEST_SRC" "$DEEPSEEK_V4_FLASH_MANAGED_DIRECT_GUEST_SRC" "$DEEPSEEK_V4_FLASH_MANAGED_SERVING_GUEST_SRC" "$QWEN3_MANAGED_DIRECT_GUEST_SRC" "$QWEN3_MANAGED_SERVING_GUEST_SRC" "$W5_MANAGED_MODEL_GUEST_SRC" "$W5_MANAGED_OBJECT_GUEST_SRC" "$W5_MANAGED_REQUEST_GUEST_SRC" "$W5_MANAGED_RUNTIME_GUEST_SRC" "$W5_MANAGED_SERVING_GUEST_SRC" "$W5_MANAGED_RANK_IO_SRC" "$LLM_SAMPLER_SRC" "$W5_MANAGED_TIMING_SRC" "$MEM_SERVICE_SRC" "$MEM_SERVICE_CLUSTER_UTILS_SRC" "$MEM_SERVICE_CLUSTER_PAYLOAD_SRC" "$MEM_SERVICE_CLUSTER_READ_SRC" "$MEM_SERVICE_CLUSTER_RUNTIME_SRC" "$MEM_SERVICE_CLUSTER_QUEUE_SRC" "$MEM_SERVICE_CLUSTER_OBSERVE_SRC" "$MEM_SERVICE_OBMM_OBJECT_FLOW_SRC" "$MEM_SERVICE_CLIENT_SRC" "$MEM_SERVICE_WIRE_CLIENT_SRC" "$MEM_SERVICE_METADATA_SRC" "$MEM_SERVICE_ALLOCATION_SRC" "$MEM_SERVICE_PROVIDER_DIRECTORY_SRC" "$MEM_SERVICE_PROVIDER_SRC" "$MEM_SERVICE_MAPPING_OWNER_SRC" "$MEM_SERVICE_PROVIDER_OBMM_SRC" "$MEM_SERVICE_KEYS_SRC" "$MEM_SERVICE_OBJECT_REFS_SRC" "$MEM_SERVICE_OBMM_OBJECTS_SRC" "$MEM_SERVICE_UB_SSD_GSVA_BACKEND_SRC" "$MEM_SERVICE_UB_SSD_GSVA_IO_SRC" "$MEM_SERVICE_RECORDS_SRC" "$MEM_SERVICE_PROFILE_SRC" "$MEM_SERVICE_DEEPSEEK_V4_FLASH_SRC" "$MEM_SERVICE_EXPERT_ROUTE_FLOW_SRC" "$MEM_SERVICE_EXPERT_CACHE_SRC" "$MEM_SERVICE_QWEN3_RECORDS_SRC" "$MEM_SERVICE_QWEN3_RUNTIME_SRC" "$MEM_SERVICE_MODEL_DECODE_BARRIER_SRC" "$MEM_SERVICE_MODEL_RANGE_KV_STATE_FLOW_SRC" "$MEM_SERVICE_MODEL_TERMINAL_TOKEN_FLOW_SRC" "$MEM_SERVICE_MODEL_RANGE_WAIT_FLOW_SRC" "$MEM_SERVICE_MODEL_RANGE_PUBLISH_FLOW_SRC" "$MEM_SERVICE_QWEN3_ENGRAM_PUBLISH_FLOW_SRC" "$MEM_SERVICE_QWEN3_ENGRAM_WAIT_FLOW_SRC" "$MEM_SERVICE_QWEN3_SRC" "$LLM_INFER_SRC" "$LINGQU_SHMEM_PTO_DIRECT_LIB_SRC" "$LINGQU_SHMEM_PTO_DIRECT_WIRE_SRC" "$LINGQU_SHMEM_PTO_DIRECT_ENDPOINT_SRC" "$LINGQU_SHMEM_MEM_SERVICE_SRC" "$LINGQU_SHMEM_MEM_SERVICE_OBMM_SRC" "$OBMM_ASYNC_COROUTINE_LIB_SRC" "$OBMM_ASYNC_COROUTINE_ASM_SRC" ${=LIBOBMM_CFLAGS} ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -lm -o "$LLM_INFER_APP_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR" -I"$ROOT_DIR/.." -I"$ROOT_DIR/libs/obmm_queue" -I"$ROOT_DIR/apps/obmm_queue" -I"$MEM_SERVICE_ROOT" -I"$MEM_SERVICE_ROOT/libs/obmm_queue" "$SERVING_CONTROL_APP_SRC" "$MEM_SERVICE_SRC" "$MEM_SERVICE_CLUSTER_UTILS_SRC" "$MEM_SERVICE_CLUSTER_PAYLOAD_SRC" "$MEM_SERVICE_CLUSTER_READ_SRC" "$MEM_SERVICE_CLUSTER_RUNTIME_SRC" "$MEM_SERVICE_CLUSTER_QUEUE_SRC" "$MEM_SERVICE_CLUSTER_OBSERVE_SRC" "$MEM_SERVICE_OBMM_OBJECT_FLOW_SRC" "$MEM_SERVICE_CLIENT_SRC" "$MEM_SERVICE_WIRE_CLIENT_SRC" "$MEM_SERVICE_METADATA_SRC" "$MEM_SERVICE_ALLOCATION_SRC" "$MEM_SERVICE_PROVIDER_DIRECTORY_SRC" "$MEM_SERVICE_PROVIDER_SRC" "$MEM_SERVICE_KEYS_SRC" "$MEM_SERVICE_OBJECT_REFS_SRC" "$MEM_SERVICE_OBMM_OBJECTS_SRC" "$MEM_SERVICE_UB_SSD_GSVA_BACKEND_SRC" "$MEM_SERVICE_UB_SSD_GSVA_IO_SRC" "$MEM_SERVICE_RECORDS_SRC" "$MEM_SERVICE_PROFILE_SRC" "$MEM_SERVICE_DEEPSEEK_V4_FLASH_SRC" "$MEM_SERVICE_EXPERT_ROUTE_FLOW_SRC" "$MEM_SERVICE_EXPERT_CACHE_SRC" "$MEM_SERVICE_QWEN3_RECORDS_SRC" "$MEM_SERVICE_QWEN3_RUNTIME_SRC" "$MEM_SERVICE_MODEL_DECODE_BARRIER_SRC" "$MEM_SERVICE_MODEL_RANGE_KV_STATE_FLOW_SRC" "$MEM_SERVICE_MODEL_TERMINAL_TOKEN_FLOW_SRC" "$MEM_SERVICE_MODEL_RANGE_WAIT_FLOW_SRC" "$MEM_SERVICE_MODEL_RANGE_PUBLISH_FLOW_SRC" "$MEM_SERVICE_QWEN3_ENGRAM_PUBLISH_FLOW_SRC" "$MEM_SERVICE_QWEN3_ENGRAM_WAIT_FLOW_SRC" "$MEM_SERVICE_QWEN3_SRC" "$LLM_INFER_SRC" ${=LIBOBMM_CFLAGS} ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} -lm -o "$SERVING_CONTROL_APP_BIN"
"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -I"$ROOT_DIR" -I"$ROOT_DIR/.." -I"$MEM_SERVICE_ROOT" -I"$MEM_SERVICE_ROOT/libs/obmm_queue" "$PRETRAINING_CLIENT_APP_SRC" "$MEM_SERVICE_CLIENT_SRC" "$MEM_SERVICE_WIRE_CLIENT_SRC" "$MEM_SERVICE_PROVIDER_SRC" "$MEM_SERVICE_ALLOCATION_SRC" "$MEM_SERVICE_KEYS_SRC" "$MEM_SERVICE_OBJECT_REFS_SRC" "$MEM_SERVICE_PROVIDER_DIRECTORY_SRC" "$MEM_SERVICE_RECORDS_SRC" -lm -o "$PRETRAINING_CLIENT_APP_BIN"

"$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -Werror \
  -DMEM_SERVICE_OBMM_MANAGED_WORKER -I"$MEM_SERVICE_ROOT" -I"$GVA_MANAGER_LIB_DIR" \
  ${=LIBOBMM_CFLAGS} "$MEM_SERVICE_OBMM_CLI_SRC" "$MEM_SERVICE_OBMM_WORKER_SRC" \
  "$MEM_SERVICE_OBMM_ACTIVATION_SRC" "$MEM_SERVICE_PROVIDER_OBMM_SRC" "$MEM_SERVICE_PROVIDER_SRC" \
  "$MEM_SERVICE_CLIENT_SRC" "$MEM_SERVICE_WIRE_CLIENT_SRC" \
  "$GVA_MANAGER_LIB_DIR/gva_manager.c" ${=LIBOBMM_SRCS} ${=LIBOBMM_LDLIBS} \
  -o "$MEM_SERVICE_OBMM_WORKER_BIN"

if [[ -f "$INIT_SCRIPT_SRC" ]]; then
  cp "$INIT_SCRIPT_SRC" "$INIT_SCRIPT_BIN"
  chmod +x "$INIT_SCRIPT_BIN"
else
  echo "[build_initramfs] error: missing init script template: $INIT_SCRIPT_SRC" >&2
  exit 1
fi

cp "$INIT_BIN_TO_USE" "$LINQU_INIT_BIN"
chmod +x "$LINQU_INIT_BIN"
cp "$PROBE_BIN" "$INITRAMFS_DIR/bin/linqu_probe"
cp "$URMA_DP_BIN" "$INITRAMFS_DIR/bin/linqu_urma_dp"
cp "$INSMOD_BIN" "$INITRAMFS_DIR/bin/insmod"
cp "$CHAT_BIN" "$INITRAMFS_DIR/bin/linqu_ub_chat"
cp "$UB_SMI_BIN" "$INITRAMFS_DIR/bin/ub-smi"
cp "$RPC_BIN" "$INITRAMFS_DIR/bin/linqu_ub_rpc"
cp "$TCP_EACH_SERVER_BIN" "$INITRAMFS_DIR/bin/linqu_ub_tcp_each_server"
cp "$UDMA_BIN" "$INITRAMFS_DIR/bin/linqu_ub_udma"
cp "$OBMM_POOL_BIN" "$INITRAMFS_DIR/bin/linqu_ub_obmm_pool"
cp "$OBMM_TEST_APP_BIN" "$INITRAMFS_DIR/bin/linqu_obmm_test"
cp "$OBMM_QUEUE_BIN" "$INITRAMFS_DIR/bin/linqu_ub_obmm_queue"
cp "$OBMM_IMPORT_STRESS_BIN" "$INITRAMFS_DIR/bin/linqu_ub_obmm_import_stress"
cp "$OBMM_DATAPLANE_MICROBENCH_BIN" "$INITRAMFS_DIR/bin/linqu_ub_obmm_dataplane_microbench"
cp "$OBMM_ASYNC_COROUTINE_BIN" "$INITRAMFS_DIR/bin/obmm_async_coroutine"
cp "$LINGQU_SHMEM_PTO_DIRECT_BIN" \
  "$INITRAMFS_DIR/bin/lingqu_shmem_pto_direct"
cp "$GVA_DIRECT_BIN" "$INITRAMFS_DIR/bin/linqu_gva_direct"
cp "$OBMM_GSVA_BIN" "$INITRAMFS_DIR/bin/linqu_ub_obmm_gsva"
cp "$GVA_MANAGER_BIN" "$INITRAMFS_DIR/bin/linqu_gva_manager"
cp "$OBMM_COH_TEST_BIN" "$INITRAMFS_DIR/bin/linqu_ub_obmm_coh_test"
cp "$GSVA_QUERY_BIN" "$INITRAMFS_DIR/bin/linqu_ub_gsva_query"
cp "$GSVA_COH_TEST_BIN" "$INITRAMFS_DIR/bin/linqu_ub_gsva_coh_test"
cp "$GSVA_LIFECYCLE_TEST_BIN" "$INITRAMFS_DIR/bin/linqu_ub_gsva_lifecycle_test"
cp "$NPU_TEST_BIN" "$INITRAMFS_DIR/bin/npu_test"
cp "$SSD_TEST_BIN" "$INITRAMFS_DIR/bin/ssd_test"
cp "$NPU_GSVA_TEST_BIN" "$INITRAMFS_DIR/bin/npu_gsva_test"
cp "$SSD_GSVA_TEST_BIN" "$INITRAMFS_DIR/bin/ssd_gsva_test"
cp "$MEM_SERVICE_CLI_BIN" "$INITRAMFS_DIR/bin/linqu_mem_service"
if [[ -n "${UFLOW_CANDIDATE_LOCK:-}" ]]; then
  "$AARCH64_LINUX_CC" -static -O2 -Wall -Wextra -Werror \
    -I"$MEM_SERVICE_ROOT/components/mem_service" \
    "$MEM_SERVICE_ROOT/tests/mem_service_range.c" "$MEM_SERVICE_ALLOCATION_SRC" \
    -o "$INITRAMFS_DIR/bin/range-lease"
fi
if [[ -n "${UFLOW_POLICY_BIN:-}" ]]; then
  install -m 755 "$UFLOW_POLICY_BIN" "$INITRAMFS_DIR/bin/uf-policy"
fi
cp "$MEM_SERVICE_OBMM_PROVIDER_CONFORMANCE_BIN" "$INITRAMFS_DIR/bin/linqu_mem_service_obmm_provider_conformance"
cp "$MEM_SERVICE_OBMM_WORKER_BIN" "$INITRAMFS_DIR/bin/linqu_mem_service_provider_obmm"
cp "$MEM_SERVICE_QWEN3_CLI_BIN" "$INITRAMFS_DIR/bin/linqu_mem_service_qwen3"
cp "$LLM_INFER_APP_BIN" "$INITRAMFS_DIR/bin/linqu_llm_infer"
cp "$SERVING_CONTROL_APP_BIN" "$INITRAMFS_DIR/bin/linqu_w5_serving_control"
cp "$PRETRAINING_CLIENT_APP_BIN" "$INITRAMFS_DIR/bin/linqu_pretraining_client"
chmod +x \
  "$INITRAMFS_DIR/bin/linqu_probe" \
  "$INITRAMFS_DIR/bin/linqu_urma_dp" \
  "$INITRAMFS_DIR/bin/insmod" \
  "$INITRAMFS_DIR/bin/linqu_ub_chat" \
  "$INITRAMFS_DIR/bin/linqu_ub_rpc" \
  "$INITRAMFS_DIR/bin/linqu_ub_tcp_each_server" \
  "$INITRAMFS_DIR/bin/linqu_ub_udma" \
  "$INITRAMFS_DIR/bin/linqu_ub_obmm_pool" \
  "$INITRAMFS_DIR/bin/linqu_ub_obmm_queue" \
  "$INITRAMFS_DIR/bin/linqu_ub_obmm_dataplane_microbench" \
  "$INITRAMFS_DIR/bin/obmm_async_coroutine" \
  "$INITRAMFS_DIR/bin/lingqu_shmem_pto_direct" \
  "$INITRAMFS_DIR/bin/linqu_gva_direct" \
  "$INITRAMFS_DIR/bin/linqu_ub_obmm_gsva" \
  "$INITRAMFS_DIR/bin/linqu_gva_manager" \
  "$INITRAMFS_DIR/bin/linqu_ub_obmm_coh_test" \
  "$INITRAMFS_DIR/bin/linqu_ub_gsva_query" \
  "$INITRAMFS_DIR/bin/linqu_ub_gsva_coh_test" \
  "$INITRAMFS_DIR/bin/linqu_ub_gsva_lifecycle_test" \
  "$INITRAMFS_DIR/bin/linqu_mem_service" \
  "$INITRAMFS_DIR/bin/linqu_mem_service_obmm_provider_conformance" \
  "$INITRAMFS_DIR/bin/linqu_mem_service_qwen3" \
  "$INITRAMFS_DIR/bin/linqu_llm_infer" \
  "$INITRAMFS_DIR/bin/linqu_w5_serving_control" \
  "$INITRAMFS_DIR/bin/linqu_pretraining_client" \
  "$INITRAMFS_DIR/bin/npu_test" \
  "$INITRAMFS_DIR/bin/ssd_test" \
  "$INITRAMFS_DIR/bin/npu_gsva_test" \
  "$INITRAMFS_DIR/bin/ssd_gsva_test"

cp "$BUSYBOX" "$INITRAMFS_DIR/bin/busybox"
chmod +x "$INITRAMFS_DIR/bin/busybox"
link_busybox_applet sh
link_busybox_applet ls
link_busybox_applet mount
link_busybox_applet mkdir
link_busybox_applet cat
link_busybox_applet rm
link_busybox_applet sleep
link_busybox_applet dmesg
link_busybox_applet head
link_busybox_applet tail
link_busybox_applet grep
link_busybox_applet ps
link_busybox_applet uname
link_busybox_applet ifconfig
link_busybox_applet route
link_busybox_applet netstat
link_busybox_applet ip
link_busybox_applet arp
link_busybox_applet ping
link_busybox_applet ping6

if [[ -f "$RUN_APP_SRC" ]]; then
  cp "$RUN_APP_SRC" "$RUN_APP_BIN"
  chmod +x "$RUN_APP_BIN"
else
  echo "[build_initramfs] warn: missing run_app script template: $RUN_APP_SRC" >&2
fi

if [[ -f "$RDINIT_INTERACTIVE_SRC" ]]; then
  cp "$RDINIT_INTERACTIVE_SRC" "$RDINIT_INTERACTIVE_BIN"
  chmod +x "$RDINIT_INTERACTIVE_BIN"
else
  echo "[build_initramfs] warn: missing interactive rdinit template: $RDINIT_INTERACTIVE_SRC" >&2
fi

if [[ "$COPY_ALL_KO" == "1" ]] && [[ -d "$OUT_DIR" ]]; then
  for ko_file in "$OUT_DIR"/*.ko; do
    if [[ -f "$ko_file" ]]; then
      cp "$ko_file" "$INITRAMFS_DIR/lib/modules/"
    fi
  done
fi

copy_module_if_present "$LINQU_MODULE" "linqu_ub_drv.ko" 0
copy_module_if_present "$HISI_UBUS_MODULE" "hisi_ubus.ko" 0
copy_module_if_present "$UBUS_MODULE" "ubus.ko" 0
copy_module_if_present "$UB_SIM_DECODER_MODULE" "ub-sim-decoder.ko" 0
copy_module_if_present "$OBMM_MODULE" "obmm.ko" 0
copy_module_if_present "$UBASE_MODULE" "ubase.ko" 0
copy_module_if_present "$UBCORE_MODULE" "ubcore.ko" 0
copy_module_if_present "$UDMA_MODULE" "udma.ko" 0
copy_module_if_present "$IPOURMA_MODULE" "ipourma.ko" 0
copy_module_if_present "$UBURMA_MODULE" "uburma.ko" 0
copy_module_if_present "$UMMU_CORE_MODULE" "ummu-core.ko" 0
copy_module_if_present "$UMMU_MODULE" "ummu.ko" 0

for module_name in netfs fscache 9pnet 9pnet_virtio 9p failover net_failover virtio_net virtio_console; do
  copy_module_if_present "" "${module_name}.ko" 0
done

echo "[build_initramfs] packaged modules:"
ls -1 "$INITRAMFS_DIR/lib/modules" | sed 's/^/[build_initramfs]   /'

(
  cd "$INITRAMFS_DIR"
  printf 'console\0' | cpio -o --null -H newc --quiet > /dev/null 2>&1 || true
)

(
  cd "$INITRAMFS_DIR"
  find . -print | cpio -o -H newc --quiet | gzip -9 > "$INITRAMFS_IMG"
)

write_initramfs_stamp

echo "$INITRAMFS_IMG"
echo "built $INITRAMFS_IMG"
