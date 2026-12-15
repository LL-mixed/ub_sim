#!/bin/zsh
set -euo pipefail
setopt null_glob

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="$ROOT_DIR/out"
LOG_DIR="$ROOT_DIR/logs"
SIM_UAPI_W5_PROFILE="${SIM_UAPI_W5_PROFILE:-}"
SIM_DEEPSEEK_V4_FLASH="${SIM_DEEPSEEK_V4_FLASH:-}"
SIM_W5_CLUSTER_NODE_COUNT="${SIM_W5_CLUSTER_NODE_COUNT:-8}"
TEE_BIN="${TEE_BIN:-/usr/bin/tee}"

case "$SIM_W5_CLUSTER_NODE_COUNT" in
  2)
    NODE_IDS=(nodeA nodeB)
    NODE_IPS=(10.0.0.1 10.0.0.2)
    DEFAULT_PORT_NUM=2
    ;;
  3)
    NODE_IDS=(nodeA nodeB nodeC)
    NODE_IPS=(10.0.0.1 10.0.0.2 10.0.0.3)
    DEFAULT_PORT_NUM=2
    ;;
  4)
    NODE_IDS=(nodeA nodeB nodeC nodeD)
    NODE_IPS=(10.0.0.1 10.0.0.2 10.0.0.3 10.0.0.4)
    DEFAULT_PORT_NUM=3
    ;;
  8)
    NODE_IDS=(nodeA nodeB nodeC nodeD nodeE nodeF nodeG nodeH)
    NODE_IPS=(10.0.0.1 10.0.0.2 10.0.0.3 10.0.0.4 10.0.0.5 10.0.0.6 10.0.0.7 10.0.0.8)
    DEFAULT_PORT_NUM=7
    ;;
  *)
    echo "SIM_W5_CLUSTER_NODE_COUNT must be 2, 3, 4, or 8: $SIM_W5_CLUSTER_NODE_COUNT" >&2
    exit 2
    ;;
esac
SIM_W5_GUEST_ENGINE="${SIM_W5_GUEST_ENGINE:-busybox}"
case "$SIM_W5_GUEST_ENGINE" in
  busybox|openEuler)
    ;;
  *)
    echo "SIM_W5_GUEST_ENGINE must be busybox or openEuler: $SIM_W5_GUEST_ENGINE" >&2
    exit 2
    ;;
esac
if [[ "$SIM_W5_GUEST_ENGINE" == "openEuler" ]]; then
  if [[ -z "${SIM_W5_OE_DISK_IMAGE:-}" ]]; then
    echo "openEuler guest engine requires SIM_W5_OE_DISK_IMAGE (openEuler qcow2 disk image)" >&2
    exit 2
  fi
  if [[ ! -f "$SIM_W5_OE_DISK_IMAGE" ]]; then
    echo "SIM_W5_OE_DISK_IMAGE not found: $SIM_W5_OE_DISK_IMAGE" >&2
    exit 2
  fi
fi
SIM_MEM_SERVICE_LAZY_REMOTE_ACTIVATION="${SIM_MEM_SERVICE_LAZY_REMOTE_ACTIVATION:-0}"
# QEMU defaults experimental features off (vendor/qemu_8.2.0_ub "Default
# experimental NPU and GSVA off"). The W4/W5 memory-service data plane
# publishes model range records through the ub-ssd GSVA backend, which relies
# on the implicit OBMM GSVA bootstrap routes, so always opt in to gsva here
# unless the caller already listed it.
if [[ ",${UB_SIM_EXPERIMENTAL_FEATURES:-}," != *",gsva,"* ]]; then
  UB_SIM_EXPERIMENTAL_FEATURES="${UB_SIM_EXPERIMENTAL_FEATURES:+${UB_SIM_EXPERIMENTAL_FEATURES},}gsva"
fi

w5_profile_default_w4_backend() {
  case "$1" in
    qwen3_8_27b_pypto)
      echo qwen38_pypto
      ;;
    ""|qwen3_0_6b_decode|qwen3_14b_decode|qwen3_0_6b_engram_decode|qwen3_14b_engram_decode)
      echo qwen3_dense
      ;;
    deepseek_v4_flash_decode)
      echo deepseek-v4-flash
      ;;
    *)
      echo ""
      ;;
  esac
}

w5_profile_default_engram() {
  case "$1" in
    qwen3_0_6b_engram_decode|qwen3_14b_engram_decode)
      echo 1
      ;;
    *)
      echo 0
      ;;
  esac
}

if [[ -n "$SIM_UAPI_W5_PROFILE" && -z "$(w5_profile_default_w4_backend "$SIM_UAPI_W5_PROFILE")" ]]; then
  echo "unsupported SIM_UAPI_W5_PROFILE=$SIM_UAPI_W5_PROFILE" >&2
  exit 2
fi

if [[ -n "$SIM_UAPI_W5_PROFILE" ]]; then
  TRACE_FILE="${TRACE_FILE:-$OUT_DIR/eight_node_w5_inference_cluster.trace.latest.txt}"
  RUN_ID_BASE="${RUN_ID:-$(date +%Y-%m-%d_%H-%M-%S)_w5_${SIM_UAPI_W5_PROFILE}_${RANDOM}}"
else
  TRACE_FILE="${TRACE_FILE:-$OUT_DIR/eight_node_w4_guest.trace.latest.txt}"
  RUN_ID_BASE="${RUN_ID:-$(date +%Y-%m-%d_%H-%M-%S)_w4guest8_${RANDOM}}"
fi
if [[ "${SIM_W5_TEST_NUMERICAL_TRACE:-0}" == "1" ]]; then
  case "$SIM_UAPI_W5_PROFILE" in
    qwen3_0_6b_decode|qwen3_14b_decode|deepseek_v4_flash_decode) ;;
    *) echo "numerical trace requires a supported decode profile" >&2; exit 2 ;;
  esac
  if [[ "${SIM_W5_MODEL_IO:-bulk}" != "direct" ]] ||
     [[ "${SIM_W5_SERVING_QUEUE:-0}" == "1" ]] ||
     [[ "${SIM_W5_SERVING_QUEUE:-0}" == "true" ]] ||
     [[ "${SIM_W5_SERVING_QUEUE:-0}" == "TRUE" ]] ||
     [[ "${SIM_W5_SERVING_QUEUE:-0}" == "yes" ]] ||
     [[ "${SIM_W5_SERVING_QUEUE:-0}" == "YES" ]] ||
     [[ -n "${SIM_W5_TEST_PTO_TRACE_DIR:-}" ]]; then
    echo "numerical trace requires single-request direct I/O and no preset trace directory" >&2
    exit 2
  fi
  trace_parent="$OUT_DIR/w6-pto-numerical-trace"
  mkdir -p "$trace_parent"
  export SIM_W5_TEST_PTO_TRACE_DIR="$trace_parent/$RUN_ID_BASE"
  mkdir -m 0700 "$SIM_W5_TEST_PTO_TRACE_DIR"
  echo "[w6_trace] output=$SIM_W5_TEST_PTO_TRACE_DIR" >&2
fi
RUN_DIR="$LOG_DIR/${RUN_ID_BASE}_headless8"
if [[ -n "$SIM_UAPI_W5_PROFILE" ]]; then
  RUN_SUMMARY_FILE="${RUN_SUMMARY_FILE:-$OUT_DIR/eight_node_w5_inference_cluster_summary.${RUN_ID_BASE}.txt}"
else
  RUN_SUMMARY_FILE="${RUN_SUMMARY_FILE:-$OUT_DIR/eight_node_w4_guest_summary.${RUN_ID_BASE}.txt}"
fi
RUN_INITRAMFS_DIR="$OUT_DIR/initramfs.${RUN_ID_BASE}"
RUN_INITRAMFS_IMAGE="$OUT_DIR/initramfs.${RUN_ID_BASE}.cpio.gz"
RUN_ENV_FILE=""
# Use a short unique suffix for the shared dir to stay under macOS 104-byte UNIX socket path limit.
_SHORT_SHARED_SUFFIX="$(printf '%s' "$RUN_ID_BASE" | cksum | cut -d' ' -f1)_${RANDOM}"
UB_FM_SHARED_DIR="${UB_FM_SHARED_DIR:-/tmp/ubqe_${_SHORT_SHARED_SUFFIX}}"
BOOT_WAIT_SECS="${BOOT_WAIT_SECS:-180}"
APP_WAIT_SECS="${APP_WAIT_SECS:-600}"
if [[ -n "$SIM_UAPI_W5_PROFILE" ]]; then
  W4_GUEST_PROGRESS_INTERVAL_SECS="${SIM_W5_PROGRESS_INTERVAL_SECS:-${W4_GUEST_PROGRESS_INTERVAL_SECS:-180}}"
else
  W4_GUEST_PROGRESS_INTERVAL_SECS="${W4_GUEST_PROGRESS_INTERVAL_SECS:-180}"
fi
PROGRESS_INTERVAL_ENV_NAME="W4_GUEST_PROGRESS_INTERVAL_SECS"
if [[ -n "$SIM_UAPI_W5_PROFILE" && -n "${SIM_W5_PROGRESS_INTERVAL_SECS:-}" ]]; then
  PROGRESS_INTERVAL_ENV_NAME="SIM_W5_PROGRESS_INTERVAL_SECS"
fi
APPEND_BASE="${APPEND_EXTRA:-linqu_probe_skip=1 linqu_probe_load_helper=1}"
QEMU_MEM="${QEMU_MEM:-8G}"
PORT_NUM="${UB_SIM_PORT_NUM:-$DEFAULT_PORT_NUM}"
SIMPLER_HOST_VECTOR_MANIFEST="${SIMPLER_HOST_VECTOR_MANIFEST:-/tmp/simpler-host-vector-artifacts/host_vector_manifest.json}"
SIMPLER_HOST_MATMUL_MANIFEST="${SIMPLER_HOST_MATMUL_MANIFEST:-/tmp/simpler-host-matmul-artifacts/host_matmul_manifest.json}"
SIMPLER_HOST_ENGRAM_CONTEXT_MANIFEST="${SIMPLER_HOST_ENGRAM_CONTEXT_MANIFEST:-/tmp/simpler-host-engram-context-artifacts/host_engram_context_manifest.json}"
SIM_W5_PTO_UB_GM_PROBE="${SIM_W5_PTO_UB_GM_PROBE:-0}"
SIM_W5_QWEN3_PTO="${SIM_W5_QWEN3_PTO:-0}"
SIM_W5_MANAGED_SERVING="${SIM_W5_MANAGED_SERVING:-0}"
SIM_W5_UFLOW_POLICY="${SIM_W5_UFLOW_POLICY:-0}"
SIM_W5_MODEL_IO="${SIM_W5_MODEL_IO:-bulk}"
SIM_W6_TEST_DEEPSEEK_HISTORY_DIR="${SIM_W6_TEST_DEEPSEEK_HISTORY_DIR:-}"
SIM_W5_MANAGED_CONNECT="${SIM_W5_MANAGED_CONNECT:-tcp:10.0.0.1:9700}"
SIM_W5_MANAGED_ARTIFACT_FINGERPRINT="${SIM_W5_MANAGED_ARTIFACT_FINGERPRINT:-}"
SIM_W5_MANAGED_OUTPUT_CAPACITY_BYTES="${SIM_W5_MANAGED_OUTPUT_CAPACITY_BYTES:-33554432}"
SIM_W5_MANAGED_IMPORT_REGION_BYTES="${SIM_W5_MANAGED_IMPORT_REGION_BYTES:-268435456}"
SIM_W5_MANAGED_MAX_MAPPINGS="${SIM_W5_MANAGED_MAX_MAPPINGS:-8}"
SIM_W5_MANAGED_APERTURE_BASE="${SIM_W5_MANAGED_APERTURE_BASE:-0x700000000000}"
SIM_W5_MANAGED_APERTURE_SIZE="${SIM_W5_MANAGED_APERTURE_SIZE:-0x200000000}"
SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES="${SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES:-67108864}"
SIM_W5_MANAGED_PROVIDER_INCARNATION_BASE="${SIM_W5_MANAGED_PROVIDER_INCARNATION_BASE:-1000000}"
SIM_W5_MANAGED_BOOTSTRAP_GENERATION="${SIM_W5_MANAGED_BOOTSTRAP_GENERATION:-$SIM_W5_MANAGED_PROVIDER_INCARNATION_BASE}"
SIM_W5_MANAGED_TIMEOUT_MS="${SIM_W5_MANAGED_TIMEOUT_MS:-300000}"
SIM_W5_MANAGED_PROVIDER_LEASE_MS="${SIM_W5_MANAGED_PROVIDER_LEASE_MS:-120000}"
export SIMPLER_QWEN3_PTO_RANGE_MANIFEST="${SIMPLER_QWEN3_PTO_RANGE_MANIFEST:-}"
export SIMPLER_DEEPSEEK_V4_FLASH_PTO_RANGE_MANIFEST="${SIMPLER_DEEPSEEK_V4_FLASH_PTO_RANGE_MANIFEST:-}"
SIM_W5_PTO_UB_GM_PUBLISH_OUTPUT="${SIM_W5_PTO_UB_GM_PUBLISH_OUTPUT:-0}"
SIM_W5_PTO_UB_GM_PROGRAM="${SIM_W5_PTO_UB_GM_PROGRAM:-quadratic}"
SIM_W5_PTO_UB_GM_ARTIFACT_FINGERPRINT="${SIM_W5_PTO_UB_GM_ARTIFACT_FINGERPRINT:-}"
SIM_W5_PTO_UB_GM_TIMEOUT_MS="${SIM_W5_PTO_UB_GM_TIMEOUT_MS:-300000}"
if [[ "$SIM_W5_MODEL_IO" == "direct" ]]; then
  SIMPLER_SCHEDULER_TIMEOUT_MS="${SIMPLER_SCHEDULER_TIMEOUT_MS:-$SIM_W5_PTO_UB_GM_TIMEOUT_MS}"
  export SIMPLER_SCHEDULER_TIMEOUT_MS
fi
SIM_W5_PTO_UB_GM_ACCESS_BYTES="${SIM_W5_PTO_UB_GM_ACCESS_BYTES:-4096}"
SIM_W5_PTO_UB_GM_DISABLE_EXPERIMENTAL_GSVA="${SIM_W5_PTO_UB_GM_DISABLE_EXPERIMENTAL_GSVA:-0}"
SIM_LINGQU_SHMEM_PTO_ENABLE="${SIM_LINGQU_SHMEM_PTO_ENABLE:-0}"
SIM_LINGQU_SHMEM_PTO_CNA_BASE="${SIM_LINGQU_SHMEM_PTO_CNA_BASE:-0xf001}"
SIM_UAPI_W4_CHIPBACKEND_PROFILE="${SIM_UAPI_W4_CHIPBACKEND_PROFILE:-$(w5_profile_default_w4_backend "$SIM_UAPI_W5_PROFILE")}"
SIM_UAPI_W4_CHIPBACKEND_PROFILE="${SIM_UAPI_W4_CHIPBACKEND_PROFILE:-qwen3_dense}"
SIM_QWEN3_GUEST_DECODE_STEPS="${SIM_QWEN3_GUEST_DECODE_STEPS:-1}"
SIM_LLM_INFER_PROMPT_TOKEN_IDS="${SIM_LLM_INFER_PROMPT_TOKEN_IDS:-${SIM_QWEN3_GUEST_PROMPT_TOKEN_IDS:-81378,37585,374}}"
SIM_QWEN3_SAMPLER_TOP_K="${SIM_QWEN3_SAMPLER_TOP_K:-1}"
SIM_QWEN3_SAMPLER_TOP_P_MILLI="${SIM_QWEN3_SAMPLER_TOP_P_MILLI:-1000}"
SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI="${SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI:-1000}"
SIM_QWEN3_SAMPLER_SEED="${SIM_QWEN3_SAMPLER_SEED:-0}"
SIM_QWEN3_GUEST_ENGRAM="${SIM_QWEN3_GUEST_ENGRAM:-$(w5_profile_default_engram "$SIM_UAPI_W5_PROFILE")}"
SIM_QWEN3_GUEST_ENGRAM_MODE="${SIM_QWEN3_GUEST_ENGRAM_MODE:-cpu}"
SIM_QWEN3_GUEST_ENGRAM_OWNER_NODE="${SIM_QWEN3_GUEST_ENGRAM_OWNER_NODE:-$SIM_W5_CLUSTER_NODE_COUNT}"
SIM_QWEN3_GUEST_ENGRAM_NO_REPEAT_NGRAM_SIZE="${SIM_QWEN3_GUEST_ENGRAM_NO_REPEAT_NGRAM_SIZE:-3}"
SIM_QWEN3_GUEST_ENGRAM_REPETITION_PENALTY_MILLI="${SIM_QWEN3_GUEST_ENGRAM_REPETITION_PENALTY_MILLI:-1000}"
SIM_QWEN3_GUEST_ENGRAM_HISTORY_WINDOW="${SIM_QWEN3_GUEST_ENGRAM_HISTORY_WINDOW:-0}"
SIM_QWEN3_GUEST_ENGRAM_BLOCK_TOKEN_IDS="${SIM_QWEN3_GUEST_ENGRAM_BLOCK_TOKEN_IDS:-}"
SIM_QWEN3_GUEST_ENGRAM_TOKENIZER_PROJECTION="${SIM_QWEN3_GUEST_ENGRAM_TOKENIZER_PROJECTION:-}"
SIM_QWEN3_GUEST_ENGRAM_CONTEXT_OP="${SIM_QWEN3_GUEST_ENGRAM_CONTEXT_OP:-disabled}"
SIM_QWEN3_GUEST_ENGRAM_CONTEXT_CHUNK_ELEMS="${SIM_QWEN3_GUEST_ENGRAM_CONTEXT_CHUNK_ELEMS:-}"
SIM_QWEN3_GUEST_ENGRAM_STATE_REF="${SIM_QWEN3_GUEST_ENGRAM_STATE_REF:-}"
SIM_QWEN3_GUEST_ENGRAM_ROW_PREFETCH_REF="${SIM_QWEN3_GUEST_ENGRAM_ROW_PREFETCH_REF:-}"
SIM_QWEN3_GUEST_ENGRAM_CONTEXT_TABLE_REF="${SIM_QWEN3_GUEST_ENGRAM_CONTEXT_TABLE_REF:-}"
SIM_QWEN3_GUEST_ENGRAM_CONTEXT_INDICES_REF="${SIM_QWEN3_GUEST_ENGRAM_CONTEXT_INDICES_REF:-}"
SIM_QWEN3_GUEST_ENGRAM_CONTEXT_GATE_WEIGHT_REF="${SIM_QWEN3_GUEST_ENGRAM_CONTEXT_GATE_WEIGHT_REF:-}"
SIM_UAPI_QWEN3_OBJECT_REGISTRY_DIR="${SIM_UAPI_QWEN3_OBJECT_REGISTRY_DIR:-}"
SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT="${SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT:-}"
SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT_GUEST="$SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT"
SIM_W5_FLASH_WEIGHT_CATALOG="${SIM_W5_FLASH_WEIGHT_CATALOG:-${SIM_W5_TEST_FLASH_WEIGHT_CATALOG:-}}"
SIM_W5_FLASH_WEIGHT_CATALOG_GUEST="$SIM_W5_FLASH_WEIGHT_CATALOG"
SIM_W5_MEMORY_SERVICE="${SIM_W5_MEMORY_SERVICE:-}"
SIM_W5_SERVING_REQUEST_ID="${SIM_W5_SERVING_REQUEST_ID:-}"
SIM_W5_SERVING_REQUESTS_FILE="${SIM_W5_SERVING_REQUESTS_FILE:-}"
SIM_W5_SERVING_REQUESTS_FILE_GUEST="$SIM_W5_SERVING_REQUESTS_FILE"
SIM_W5_SERVING_REQUEST_COUNT="${SIM_W5_SERVING_REQUEST_COUNT:-}"
SIM_W5_SERVING_DECODE_STEPS_TOTAL="${SIM_W5_SERVING_DECODE_STEPS_TOTAL:-}"
SIM_W5_SERVING_QUEUE="${SIM_W5_SERVING_QUEUE:-0}"
SIM_W5_SERVING_INGRESS="${SIM_W5_SERVING_INGRESS:-cluster}"
if [[ -n "$SIM_UAPI_W5_PROFILE" &&
      "$SIM_W5_SERVING_QUEUE" == "1" &&
      -z "$SIM_UAPI_QWEN3_OBJECT_REGISTRY_DIR" &&
      -z "$SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT" ]]; then
  SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT="$OUT_DIR/w5_serving_object_service_store.${RUN_ID_BASE}.json"
  SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT_GUEST="$SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT"
fi
SIM_W5_SERVING_SUBMIT_REQUESTS_FILE="${SIM_W5_SERVING_SUBMIT_REQUESTS_FILE:-}"
SIM_W5_SERVING_SUBMIT_WAIT_SECS="${SIM_W5_SERVING_SUBMIT_WAIT_SECS:-900}"
SIM_W5_MEMORY_STORE="${SIM_W5_MEMORY_STORE:-}"
SIM_W5_MEMORY_OBJECT_STORE="${SIM_W5_MEMORY_OBJECT_STORE:-}"
SIM_W5_MEMORY_ENGRAM_STATE="${SIM_W5_MEMORY_ENGRAM_STATE:-}"
SIM_W5_MEMORY_REGISTRY_DIR="${SIM_W5_MEMORY_REGISTRY_DIR:-}"
SIM_W5_TEST_MEMORY_DECISION_STORE="${SIM_W5_TEST_MEMORY_DECISION_STORE:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_LOOKUP_MODE="${SIM_W5_TEST_MEMORY_SHORTPATH_LOOKUP_MODE:-}"
SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND="${SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_DECISION_ID="${SIM_W5_TEST_MEMORY_SHORTPATH_DECISION_ID:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_SUPPORT_ID="${SIM_W5_TEST_MEMORY_SHORTPATH_SUPPORT_ID:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_ACTION="${SIM_W5_TEST_MEMORY_SHORTPATH_ACTION:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_ID="${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_ID:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_START="${SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_START:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_END="${SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_END:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_KIND="${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_KIND:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_CHECKSUM="${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_CHECKSUM:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_REF="${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_REF:-}"
SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_REF="${SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_REF:-}"
SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_COUNT="${SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_COUNT:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_START="${SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_START:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_END="${SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_END:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_POSITION="${SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_POSITION:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_PROOF_CHECKSUM="${SIM_W5_TEST_MEMORY_SHORTPATH_PROOF_CHECKSUM:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_EXECUTE="${SIM_W5_TEST_MEMORY_SHORTPATH_EXECUTE:-}"
SIM_W5_TEST_REQUIRE_PREFIX_CACHE="${SIM_W5_TEST_REQUIRE_PREFIX_CACHE:-0}"
SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT="${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_STREAM="${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH="${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH_GUEST="$SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH"
SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT="${SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH="${SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH_GUEST="$SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH"
SIM_W5_TEST_MEMORY_PREFETCH_PLAN_ID="${SIM_W5_TEST_MEMORY_PREFETCH_PLAN_ID:-}"
SIM_W5_TEST_MEMORY_PREFETCH_SCOPE="${SIM_W5_TEST_MEMORY_PREFETCH_SCOPE:-}"
SIM_W5_TEST_MEMORY_PREFETCH_TARGET_STEP_INDEX="${SIM_W5_TEST_MEMORY_PREFETCH_TARGET_STEP_INDEX:-}"
SIM_W5_TEST_MEMORY_PREFETCH_CHECKSUM="${SIM_W5_TEST_MEMORY_PREFETCH_CHECKSUM:-}"
SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_IDS="${SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_IDS:-}"
SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_CHECKSUMS="${SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_CHECKSUMS:-}"
SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_REFS="${SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_REFS:-}"
SIM_W5_TEST_MEMORY_PREFIX_CACHE_REUSE_PLAN_ID="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_REUSE_PLAN_ID:-}"
SIM_W5_TEST_MEMORY_PREFIX_CACHE_ACTION="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ACTION:-}"
SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_ID="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_ID:-}"
SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_CHECKSUM="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_CHECKSUM:-}"
SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_REF="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_REF:-}"
SIM_W5_TEST_MEMORY_PREFIX_CACHE_PROOF_CHECKSUM="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_PROOF_CHECKSUM:-}"
SIM_W5_TEST_MEMORY_PREFIX_CACHE_MATCHED_TOKENS="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_MATCHED_TOKENS:-}"
SIM_W5_TEST_MEMORY_PREFIX_CACHE_REPLAY_SUFFIX_TOKENS="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_REPLAY_SUFFIX_TOKENS:-}"
SIM_W5_TEST_MEMORY_PREFIX_CACHE_SERVICE_ADDR="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_SERVICE_ADDR:-}"
SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT:-}"
SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH:-}"
SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH_GUEST="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH"
SIM_W5_TEST_MEMORY_GSVA_KV="${SIM_W5_TEST_MEMORY_GSVA_KV:-}"
SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH="${SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH:-}"
SIM_QWEN3_DECODE_ROUND_BARRIER_TIMEOUT_MS="${SIM_QWEN3_DECODE_ROUND_BARRIER_TIMEOUT_MS:-}"
SIM_QWEN3_RUNTIME_RANGE_WAIT_MS="${SIM_QWEN3_RUNTIME_RANGE_WAIT_MS:-}"
SIM_W4_UAPI_COMPLETION_TIMEOUT_MS="${SIM_W4_UAPI_COMPLETION_TIMEOUT_MS:-900000}"
SIM_W4_RESOURCE_ASSERTIONS="${SIM_W4_RESOURCE_ASSERTIONS:-0}"
FATAL_GUEST_PATTERN="rcu_preempt|RCU grace-period|self-detected stall|detected stalls on CPUs/tasks|rx msg plen invalid|poller rx msg failed, ret=-22|timeout waiting completions|qwen3 .*missing|qwen3 .*mismatch|dispatch payload mismatch|linqu_llm_infer failed|pypto-serving failed|Kernel panic|\\[w4_guest\\] fail"
FATAL_QEMU_PATTERN="SIM_DEC: cpu read failed|ub_link write failed|bounded write timed out|rx msg plen invalid|poller rx msg failed"

ALL_IPS_CSV="${(j:,:)NODE_IPS}"

stage_qwen3_object_service_snapshot() {
  local snapshot_path="$SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT"
  local payload_index_src=""
  local payload_index_guest_json="/tmp/lingqu_object_service_snapshot.json"
  local payload_index_guest_bin="$RUN_INITRAMFS_DIR/tmp/lingqu_object_service_snapshot.bin"

  if [[ -z "$snapshot_path" || "$snapshot_path" == hex:* ]]; then
    return 0
  fi
  if [[ "$snapshot_path" == *.json ]]; then
    payload_index_src="${snapshot_path%.json}.bin"
  else
    payload_index_src="${snapshot_path}.bin"
  fi
  if [[ ! -f "$payload_index_src" ]]; then
    if [[ ! -e "$snapshot_path" ]] ||
       { [[ "$snapshot_path" == "$SIM_W5_MEMORY_OBJECT_STORE" &&
            "${SIM_W5_MEMORY_SERVICE_BOOTSTRAPPED:-0}" == "1" ]] &&
         grep -q '"records": \[\]' "$snapshot_path"; }; then
      trace "prepare: model Object Service snapshot will be created by runtime path=$snapshot_path"
      return 0
    fi
    trace "FAIL: qwen3 Object Service payload index is missing source=$payload_index_src snapshot=$snapshot_path"
    return 1
  fi
  mkdir -p "$RUN_INITRAMFS_DIR/tmp"
  cp "$payload_index_src" "$payload_index_guest_bin"
  SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT_GUEST="$payload_index_guest_json"
  trace "prepare: staged qwen3 Object Service payload index source=$payload_index_src guest=$payload_index_guest_bin"
}

stage_flash_weight_catalog() {
  local catalog_path="$SIM_W5_FLASH_WEIGHT_CATALOG"
  local catalog_guest_path="/tmp/deepseek_v4_flash_weight.catalog"
  local catalog_guest_file="$RUN_INITRAMFS_DIR$catalog_guest_path"

  if [[ -z "$catalog_path" ]]; then
    return 0
  fi
  if [[ ! -f "$catalog_path" ]]; then
    trace "FAIL: DeepSeek V4 Flash weight catalog is missing path=$catalog_path"
    return 1
  fi
  mkdir -p "$(dirname "$catalog_guest_file")"
  cp "$catalog_path" "$catalog_guest_file"
  SIM_W5_FLASH_WEIGHT_CATALOG_GUEST="$catalog_guest_path"
  trace "prepare: staged DeepSeek V4 Flash weight catalog source=$catalog_path guest=$catalog_guest_path"
}

stage_w5_memory_shortpath_stream() {
  local stream_path="$SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH"
  local stream_guest_path="/tmp/w5_memory_shortpath_stream.txt"
  local stream_guest_file="$RUN_INITRAMFS_DIR$stream_guest_path"

  if [[ -z "$stream_path" ]]; then
    return 0
  fi
  if [[ ! -f "$stream_path" ]]; then
    trace "FAIL: W5 Memory shortpath stream file is missing path=$stream_path"
    return 1
  fi
  mkdir -p "$(dirname "$stream_guest_file")"
  cp "$stream_path" "$stream_guest_file"
  SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH_GUEST="$stream_guest_path"
  trace "prepare: staged W5 Memory shortpath stream source=$stream_path guest=$stream_guest_path"
}

stage_w5_memory_shortpath_kv_stream() {
  local stream_path="$SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH"
  local stream_guest_path="/tmp/w5_memory_shortpath_kv_stream.txt"
  local stream_guest_file="$RUN_INITRAMFS_DIR$stream_guest_path"

  if [[ -z "$stream_path" ]]; then
    return 0
  fi
  if [[ ! -f "$stream_path" ]]; then
    trace "FAIL: W5 Memory shortpath KV stream file is missing path=$stream_path"
    return 1
  fi
  mkdir -p "$(dirname "$stream_guest_file")"
  cp "$stream_path" "$stream_guest_file"
  SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH_GUEST="$stream_guest_path"
  trace "prepare: staged W5 Memory shortpath KV stream source=$stream_path guest=$stream_guest_path"
}

stage_w5_memory_prefix_cache_kv_stream() {
  local stream_path="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH"
  local stream_guest_path="/tmp/w5_memory_prefix_cache_kv_stream.txt"
  local stream_guest_file="$RUN_INITRAMFS_DIR$stream_guest_path"

  if [[ -z "$stream_path" ]]; then
    return 0
  fi
  if [[ ! -f "$stream_path" ]]; then
    trace "FAIL: W5 Memory prefix-cache KV stream file is missing path=$stream_path"
    return 1
  fi
  mkdir -p "$(dirname "$stream_guest_file")"
  cp "$stream_path" "$stream_guest_file"
  SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH_GUEST="$stream_guest_path"
  trace "prepare: staged W5 Memory prefix-cache KV stream source=$stream_path guest=$stream_guest_path"
}

resolve_w5_serving_requests_config() {
  local requests_path="$SIM_W5_SERVING_REQUESTS_FILE"

  if [[ -z "$requests_path" ]]; then
    return 0
  fi
  if [[ ! -f "$requests_path" ]]; then
    trace "FAIL: W5 serving request file is missing path=$requests_path"
    return 1
  fi
  if ! "$SCRIPT_DIR/w5_serving_entry.py" --requests "$requests_path" --validate-only >/dev/null; then
    trace "FAIL: W5 serving request file is invalid path=$requests_path"
    return 1
  fi
  if [[ -z "$SIM_W5_SERVING_REQUEST_COUNT" ]]; then
    SIM_W5_SERVING_REQUEST_COUNT="$("$SCRIPT_DIR/w5_serving_entry.py" --requests "$requests_path" --print-request-count)"
  fi
  if [[ -z "$SIM_W5_SERVING_DECODE_STEPS_TOTAL" ]]; then
    SIM_W5_SERVING_DECODE_STEPS_TOTAL="$("$SCRIPT_DIR/w5_serving_entry.py" --requests "$requests_path" --print-total-decode-steps)"
  fi
  trace "prepare: W5 serving requests requests=$SIM_W5_SERVING_REQUEST_COUNT total_decode_steps=$SIM_W5_SERVING_DECODE_STEPS_TOTAL path=$requests_path"
}

stage_w5_serving_requests_file() {
  local requests_path="$SIM_W5_SERVING_REQUESTS_FILE"
  local requests_guest_path="/tmp/w5_serving_requests.txt"
  local requests_guest_file="$RUN_INITRAMFS_DIR$requests_guest_path"

  if [[ -z "$requests_path" ]]; then
    return 0
  fi
  resolve_w5_serving_requests_config || return 1
  mkdir -p "$(dirname "$requests_guest_file")"
  cp "$requests_path" "$requests_guest_file"
  SIM_W5_SERVING_REQUESTS_FILE_GUEST="$requests_guest_path"
  trace "prepare: staged W5 serving requests source=$requests_path guest=$requests_guest_path requests=$SIM_W5_SERVING_REQUEST_COUNT total_decode_steps=$SIM_W5_SERVING_DECODE_STEPS_TOTAL"
}

source "$SCRIPT_DIR/qemu_ub_common.sh"

append_kernel_arg_if_missing() {
  local arg="$1"
  local key="${arg%%=*}"

  if [[ "$APPEND_BASE" != *"$key="* ]]; then
    APPEND_BASE="${APPEND_BASE} ${arg}"
  fi
}

append_kernel_arg_if_missing "pmd_mapping=25%"
append_kernel_arg_if_missing "obmm.skip_cache_maintain=1"
if [[ "$SIM_W5_MANAGED_SERVING" != "0" ]]; then
  append_kernel_arg_if_missing \
    "obmm.mem_allocator_granu=$SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES"
fi
case "$SIM_UAPI_W4_CHIPBACKEND_PROFILE" in
  deepseek-v4-flash-simpler|deepseek_v4_flash_simpler|deepseek-v4-flash-official|deepseek_v4_flash_official)
    # The synchronous simulator backend intentionally holds the only guest
    # vCPU while a real simpler range executes. Operation deadlines still
    # detect a hung dispatch; an RCU wall-clock warning is not actionable here.
    append_kernel_arg_if_missing "rcupdate.rcu_cpu_stall_suppress=1"
    ;;
  *)
    append_kernel_arg_if_missing "rcupdate.rcu_cpu_stall_timeout=300"
    ;;
esac

trace() {
  local msg="$1"
  printf '[w4guest8] %s\n' "$msg" | "$TEE_BIN" -a "$TRACE_FILE" >&2
}

is_qwen3_dense_profile() {
  local profile="$1"
  [[ "$profile" == "qwen3_dense_reference" || "$profile" == "qwen3_dense" ]]
}

is_deepseek_v4_flash_profile() {
  local profile="$1"
  [[ "$profile" == "deepseek-v4-flash" ||
     "$profile" == "deepseek_v4_flash" ||
     "$profile" == "deepseek-v4-flash-simpler" ||
     "$profile" == "deepseek_v4_flash_simpler" ||
     "$profile" == "deepseek-v4-flash-official" ||
     "$profile" == "deepseek_v4_flash_official" ]]
}

is_model_range_profile() {
  is_qwen3_dense_profile "$1" || is_deepseek_v4_flash_profile "$1"
}

validate_w5_profile_runtime() {
  case "$SIM_UAPI_W5_PROFILE" in
    qwen3_8_27b_pypto)
      if [[ "$SIM_W5_CLUSTER_NODE_COUNT" != 8 || "$SIM_UAPI_W4_CHIPBACKEND_PROFILE" != qwen38_pypto ||
            "$SIM_W5_MODEL_IO" != pypto_mapped || "$SIM_W5_GUEST_ENGINE" != openEuler ||
            "$SIM_W5_MANAGED_SERVING" != 1 || -z "${SIM_W5_PYPTO_WORKER:-}" ]]; then
        trace "FAIL: Qwen3.8-27B requires eight managed openEuler PyPTO ranks with mapped hidden input"
        return 1
      fi
      ;;
    "")
      return 0
      ;;
    qwen3_0_6b_decode|qwen3_0_6b_engram_decode)
      if [[ "${SIM_QWEN3_DENSE_MODEL_KEY:-}" == "qwen3-14b" ]]; then
        trace "FAIL: SIM_UAPI_W5_PROFILE=$SIM_UAPI_W5_PROFILE requires Qwen3-0.6B-compatible weights, got model_key=${SIM_QWEN3_DENSE_MODEL_KEY:-unknown}"
        return 1
      fi
      ;;
    qwen3_14b_decode|qwen3_14b_engram_decode)
      if [[ "${SIM_QWEN3_DENSE_MODEL_KEY:-}" != "qwen3-14b" ]]; then
        trace "FAIL: SIM_UAPI_W5_PROFILE=$SIM_UAPI_W5_PROFILE requires Qwen3-14B weights, got model_key=${SIM_QWEN3_DENSE_MODEL_KEY:-unknown}"
        return 1
      fi
      ;;
    deepseek_v4_flash_decode)
      if ! is_deepseek_v4_flash_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
        trace "FAIL: SIM_UAPI_W5_PROFILE=$SIM_UAPI_W5_PROFILE requires DeepSeek V4 Flash backend, got SIM_UAPI_W4_CHIPBACKEND_PROFILE=$SIM_UAPI_W4_CHIPBACKEND_PROFILE"
        return 1
      fi
      ;;
    *)
      trace "FAIL: unsupported SIM_UAPI_W5_PROFILE=$SIM_UAPI_W5_PROFILE"
      return 1
      ;;
  esac

  case "$SIM_UAPI_W5_PROFILE" in
    qwen3_0_6b_engram_decode|qwen3_14b_engram_decode)
      if [[ "$SIM_QWEN3_GUEST_ENGRAM" != "1" ]]; then
        trace "FAIL: SIM_UAPI_W5_PROFILE=$SIM_UAPI_W5_PROFILE requires SIM_QWEN3_GUEST_ENGRAM=1"
        return 1
      fi
      ;;
    qwen3_0_6b_decode|qwen3_14b_decode|deepseek_v4_flash_decode)
      if [[ "$SIM_QWEN3_GUEST_ENGRAM" == "1" ]]; then
        trace "FAIL: SIM_UAPI_W5_PROFILE=$SIM_UAPI_W5_PROFILE requires SIM_QWEN3_GUEST_ENGRAM=0"
        return 1
      fi
      ;;
  esac
  return 0
}

validate_w5_pto_ub_gm_probe() {
  if [[ "$SIM_W5_QWEN3_PTO" == "1" ]]; then
    if [[ "$SIM_W5_PTO_UB_GM_PROBE" != "0" || "$SIM_W5_PTO_UB_GM_PUBLISH_OUTPUT" != "0" ||
          "$SIM_LINGQU_SHMEM_PTO_ENABLE" != "1" || -z "$SIM_UAPI_W5_PROFILE" ||
          -z "$SIM_W5_PTO_UB_GM_ARTIFACT_FINGERPRINT" ||
          ! -f "$SIMPLER_QWEN3_PTO_RANGE_MANIFEST" ]]; then
      trace "FAIL: model PTO requires callable-3 manifest/fingerprint, direct access and no callable-1 probe"
      return 1
    fi
    return 0
  fi
  if [[ "$SIM_W5_PTO_UB_GM_PROBE" != "1" ]]; then
    return 0
  fi
  if [[ -z "$SIM_UAPI_W5_PROFILE" ]]; then
    trace "FAIL: W5 PTO UB_GM probe requires SIM_UAPI_W5_PROFILE"
    return 1
  fi
  if [[ "$SIM_LINGQU_SHMEM_PTO_ENABLE" != "1" ]]; then
    trace "FAIL: W5 PTO UB_GM probe requires SIM_LINGQU_SHMEM_PTO_ENABLE=1"
    return 1
  fi
  if [[ -z "$SIM_W5_PTO_UB_GM_ARTIFACT_FINGERPRINT" ]]; then
    trace "FAIL: W5 PTO UB_GM probe requires artifact fingerprint"
    return 1
  fi
  if [[ ! -f "$SIMPLER_HOST_VECTOR_MANIFEST" ]]; then
    trace "FAIL: W5 PTO UB_GM probe manifest missing path=$SIMPLER_HOST_VECTOR_MANIFEST"
    return 1
  fi
  if [[ "$SIM_W5_PTO_UB_GM_ACCESS_BYTES" != "4096" ]]; then
    trace "FAIL: W5 PTO UB_GM probe requires the callable-1 4096-byte layout, got access_bytes=$SIM_W5_PTO_UB_GM_ACCESS_BYTES"
    return 1
  fi
  if [[ "$SIM_W5_PTO_UB_GM_PUBLISH_OUTPUT" != "0" &&
        "$SIM_W5_PTO_UB_GM_PUBLISH_OUTPUT" != "1" ]]; then
    trace "FAIL: SIM_W5_PTO_UB_GM_PUBLISH_OUTPUT must be 0 or 1"
    return 1
  fi
  if [[ "$SIM_W5_PTO_UB_GM_PUBLISH_OUTPUT" == "1" ]]; then
    if [[ "$SIM_W5_PTO_UB_GM_PROGRAM" != "pipeline_double" ]]; then
      trace "FAIL: W5 PTO UB_GM publish requires program=pipeline_double, got program=$SIM_W5_PTO_UB_GM_PROGRAM"
      return 1
    fi
    if [[ ! "$SIM_QWEN3_DENSE_HIDDEN_RANGE_BYTES" =~ '^[1-9][0-9]*$' ]]; then
      trace "FAIL: W5 PTO UB_GM publish requires positive hidden range bytes"
      return 1
    fi
    if (( SIM_QWEN3_DENSE_HIDDEN_RANGE_BYTES % SIM_W5_PTO_UB_GM_ACCESS_BYTES != 0 )); then
      trace "FAIL: W5 hidden bytes must be divisible by callable tile bytes hidden=$SIM_QWEN3_DENSE_HIDDEN_RANGE_BYTES tile=$SIM_W5_PTO_UB_GM_ACCESS_BYTES"
      return 1
    fi
  fi
  trace "prepare: W5 PTO UB_GM probe manifest=$SIMPLER_HOST_VECTOR_MANIFEST fingerprint=$SIM_W5_PTO_UB_GM_ARTIFACT_FINGERPRINT cna_base=$SIM_LINGQU_SHMEM_PTO_CNA_BASE timeout_ms=$SIM_W5_PTO_UB_GM_TIMEOUT_MS access_bytes=$SIM_W5_PTO_UB_GM_ACCESS_BYTES publish_output=$SIM_W5_PTO_UB_GM_PUBLISH_OUTPUT program=$SIM_W5_PTO_UB_GM_PROGRAM"
  return 0
}

validate_w5_managed_serving() {
  if [[ "$SIM_W5_UFLOW_POLICY" != 0 &&
        ( "$SIM_W5_UFLOW_POLICY" != 1 || "$SIM_W5_MANAGED_SERVING" != 1 ) ]]; then
    trace "FAIL: UFlow policy requires managed serving"
    return 1
  fi
  case "$SIM_W5_MANAGED_SERVING" in
    0)
      return 0
      ;;
    1)
      ;;
    *)
      trace "FAIL: SIM_W5_MANAGED_SERVING must be 0 or 1"
      return 1
      ;;
  esac
  if [[ -z "$SIM_UAPI_W5_PROFILE" ||
        "$SIM_LINGQU_SHMEM_PTO_ENABLE" != "1" ||
        "$SIM_W5_QWEN3_PTO" != "0" ||
        "$SIM_W5_PTO_UB_GM_PROBE" != "0" ||
        "$SIM_W5_PTO_UB_GM_PUBLISH_OUTPUT" != "0" ||
        "$SIM_QWEN3_GUEST_ENGRAM" != "0" ||
        "$SIM_QWEN3_SAMPLER_TOP_K" != "1" ]]; then
    trace "FAIL: managed serving requires a W5 profile, managed UB_GM I/O, top_k=1, and disables probe/legacy callable-3/engram"
    return 1
  fi
  case "$SIM_W5_MODEL_IO" in
    bulk)
      ;;
    pypto_mapped)
      [[ "$SIM_UAPI_W5_PROFILE" == qwen3_8_27b_pypto ]] || return 1
      ;;
    direct)
      if is_qwen3_dense_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
        if [[ -z "$SIMPLER_QWEN3_PTO_RANGE_MANIFEST" ||
              ! -f "$SIMPLER_QWEN3_PTO_RANGE_MANIFEST" ]]; then
          trace "FAIL: direct managed Qwen I/O requires callable-3 artifacts"
          return 1
        fi
      elif is_deepseek_v4_flash_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
        if [[ -z "$SIMPLER_DEEPSEEK_V4_FLASH_PTO_RANGE_MANIFEST" ||
              ! -f "$SIMPLER_DEEPSEEK_V4_FLASH_PTO_RANGE_MANIFEST" ]]; then
          trace "FAIL: direct managed DeepSeek I/O requires callable-5 artifacts"
          return 1
        fi
      else
        trace "FAIL: direct managed model I/O requires a supported model backend"
        return 1
      fi
      if [[ ! "$SIMPLER_SCHEDULER_TIMEOUT_MS" =~ '^[1-9][0-9]*$' ]] ||
         (( SIMPLER_SCHEDULER_TIMEOUT_MS > SIM_W5_PTO_UB_GM_TIMEOUT_MS )); then
        trace "FAIL: direct model I/O requires a positive Simpler scheduler timeout within the PTO deadline"
        return 1
      fi
      trace "prepare: direct model Simpler scheduler timeout ms=$SIMPLER_SCHEDULER_TIMEOUT_MS"
      if [[ -z "$SIM_W5_PTO_UB_GM_ARTIFACT_FINGERPRINT" ]]; then
        trace "FAIL: direct managed model I/O requires an artifact fingerprint"
        return 1
      fi
      ;;
    *)
      trace "FAIL: SIM_W5_MODEL_IO must be bulk or direct"
      return 1
      ;;
  esac
  if [[ "$SIM_W5_MODEL_IO" != pypto_mapped ]] && [[ -z "$SIM_W5_MANAGED_ARTIFACT_FINGERPRINT" ||
        "$SIM_W5_MANAGED_ARTIFACT_FINGERPRINT" == "0" ||
        "$SIM_W5_MANAGED_ARTIFACT_FINGERPRINT" == "0x0" ]]; then
    trace "FAIL: managed serving requires a nonzero SIM_W5_MANAGED_ARTIFACT_FINGERPRINT from sim-cli managed-model-provider-fingerprint"
    return 1
  fi
  if [[ "$SIM_W5_MANAGED_CONNECT" != tcp:10.0.0.1:* ]]; then
    trace "FAIL: managed serving control endpoint must use nodeA IPv4, got $SIM_W5_MANAGED_CONNECT"
    return 1
  fi
  local numeric
  for numeric in \
      "$SIM_W5_MANAGED_OUTPUT_CAPACITY_BYTES" \
      "$SIM_W5_MANAGED_IMPORT_REGION_BYTES" \
      "$SIM_W5_MANAGED_MAX_MAPPINGS" \
      "$SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES" \
      "$SIM_W5_MANAGED_PROVIDER_INCARNATION_BASE" \
      "$SIM_W5_MANAGED_BOOTSTRAP_GENERATION" \
      "$SIM_W5_MANAGED_TIMEOUT_MS" \
      "$SIM_W5_MANAGED_PROVIDER_LEASE_MS"; do
    if [[ ! "$numeric" =~ '^[1-9][0-9]*$' ]]; then
      trace "FAIL: managed serving numeric configuration must be positive decimal, got $numeric"
      return 1
    fi
  done
  if (( SIM_W5_MANAGED_OUTPUT_CAPACITY_BYTES < 65536 ||
        SIM_W5_MANAGED_OUTPUT_CAPACITY_BYTES % 4096 != 0 ||
        SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES < 2097152 ||
        (SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES &
          (SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES - 1)) != 0 ||
        SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES <
          SIM_W5_MANAGED_OUTPUT_CAPACITY_BYTES + 4096 ||
        SIM_W5_MANAGED_IMPORT_REGION_BYTES <
          SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES ||
        SIM_W5_MANAGED_MAX_MAPPINGS > 8 ||
        SIM_W5_MANAGED_PROVIDER_LEASE_MS < 100 ||
        SIM_W5_MANAGED_PROVIDER_LEASE_MS > 86400000 )); then
    trace "FAIL: managed serving output/allocator/import/mapping capacity is invalid"
    return 1
  fi
  trace "prepare: managed serving connect=$SIM_W5_MANAGED_CONNECT nodes=$SIM_W5_CLUSTER_NODE_COUNT timeout_ms=$SIM_W5_MANAGED_TIMEOUT_MS provider_lease_ms=$SIM_W5_MANAGED_PROVIDER_LEASE_MS aperture_base=$SIM_W5_MANAGED_APERTURE_BASE aperture_size=$SIM_W5_MANAGED_APERTURE_SIZE allocation_policy=node-partitioned-kernel-probed"
  return 0
}

validate_qwen3_weights_path() {
  if ! is_qwen3_dense_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
    return 0
  fi
  local weights_path="${SIM_QWEN3_DENSE_WEIGHTS_PATH:-}"
  local required

  if [[ -z "$weights_path" ]]; then
    trace "FAIL: $SIM_UAPI_W4_CHIPBACKEND_PROFILE requires SIM_QWEN3_DENSE_WEIGHTS_PATH"
    return 1
  fi
  if [[ ! -d "$weights_path" ]]; then
    trace "FAIL: qwen3 weights path is not a directory path=$weights_path"
    return 1
  fi
  for required in config.json tokenizer.json; do
    if [[ ! -f "$weights_path/$required" ]]; then
      trace "FAIL: qwen3 weights path missing $required path=$weights_path"
      return 1
    fi
  done
  if [[ ! -f "$weights_path/model.safetensors" && ! -f "$weights_path/model.safetensors.index.json" ]]; then
    trace "FAIL: qwen3 weights path missing model.safetensors or model.safetensors.index.json path=$weights_path"
    return 1
  fi
  trace "prepare: qwen3 weights path ok path=$weights_path"
  return 0
}

validate_qwen3_runtime_object_view_source() {
  return 0
}

log_matches() {
  local pattern="$1"
  local file="${2:-}"

  if [[ -n "$file" ]]; then
    grep -Eq -- "$pattern" < <(tr -d '\r' < "$file")
  else
    grep -Eq -- "$pattern" < <(tr -d '\r')
  fi
}

log_match_count() {
  local pattern="$1"
  local file="${2:-}"

  if [[ -n "$file" ]]; then
    tr -d '\r' < "$file" | grep -Ec -- "$pattern"
  else
    tr -d '\r' | grep -Ec -- "$pattern"
  fi
}

log_matching_lines() {
  local pattern="$1"
  local file="${2:-}"

  if [[ -n "$file" ]]; then
    tr -d '\r' < "$file" | grep -E -- "$pattern"
  else
    tr -d '\r' | grep -E -- "$pattern"
  fi
}

wait_for_log_pattern() {
  local file="$1"
  local pattern="$2"
  local timeout_s="$3"
  local deadline=$((SECONDS + timeout_s))
  while (( SECONDS < deadline )); do
    if [[ -f "$file" ]] && log_matches "$pattern" "$file"; then
      return 0
    fi
    sleep 0.2
  done
  return 1
}

wait_for_log_pass_or_fail_since() {
  local file="$1"
  local start_line="$2"
  local pass_pattern="$3"
  local fail_pattern="$4"
  local timeout_s="$5"
  local pass_count="${6:-1}"
  local deadline=$((SECONDS + timeout_s))
  local tmp
  local count

  while (( SECONDS < deadline )); do
    if [[ -f "$file" ]]; then
      tmp="$(tail -n "+$((start_line + 1))" "$file" 2>/dev/null || true)"
      count=0
      if [[ -n "$tmp" ]]; then
        count="$(printf '%s\n' "$tmp" | log_match_count "$pass_pattern" || true)"
      fi
      if (( count >= pass_count )); then
        return 0
      fi
      if [[ -n "$tmp" ]] && printf '%s\n' "$tmp" | log_matches "$fail_pattern"; then
        return 1
      fi
    fi
    sleep 0.2
  done
  return 2
}

wait_for_all_logs_pass_or_fail_since() {
  local pass_pattern="$1"
  local fail_pattern="$2"
  local timeout_s="$3"
  local pass_count="${4:-1}"
  local deadline=$((SECONDS + timeout_s))
  local wait_start="$SECONDS"
  local progress_interval="$W4_GUEST_PROGRESS_INTERVAL_SECS"
  local next_progress=0
  local node_id guest_log qemu_log pid_var pid_file qemu_pid start_line tmp count all_pass

  if [[ ! "$progress_interval" =~ '^[0-9]+$' ]]; then
    trace "progress: invalid ${PROGRESS_INTERVAL_ENV_NAME}=$progress_interval; using 180"
    progress_interval=180
  fi
  if (( progress_interval > 0 )); then
    trace "progress: reporting_interval_s=$progress_interval expected_decode_steps=$pass_count"
    next_progress=$((SECONDS + progress_interval))
  else
    trace "progress: reporting disabled ${PROGRESS_INTERVAL_ENV_NAME}=0"
  fi

  while (( SECONDS < deadline )); do
    all_pass=1
    for node_id in "${NODE_IDS[@]}"; do
      guest_log="$RUN_DIR/${node_id}_guest.log"
      qemu_log="$RUN_DIR/${node_id}_qemu.log"
      pid_var="${node_id:u}_QEMU_PID_FILE"
      pid_file="${(P)pid_var:-}"
      if [[ -n "$pid_file" && -f "$pid_file" ]]; then
        qemu_pid="$(cat "$pid_file" 2>/dev/null || true)"
        if [[ -n "$qemu_pid" ]] && ! kill -0 "$qemu_pid" 2>/dev/null; then
          trace "FAIL: qemu process exited while waiting node=$node_id pid=$qemu_pid"
          if [[ -f "$qemu_log" ]]; then
            trace "qemu log tail follows path=$qemu_log"
            tail -n 40 "$qemu_log" | sed "s/^/[w4guest8] ${node_id} qemu: /" | tee -a "$TRACE_FILE" >&2
          fi
          return 1
        fi
      fi
      start_line="${START_LINES[$node_id]}"
      count=0
      if [[ -f "$guest_log" ]]; then
        tmp="$(tail -n "+$((start_line + 1))" "$guest_log" 2>/dev/null || true)"
        if [[ -n "$tmp" ]]; then
          if printf '%s\n' "$tmp" | log_matches "$fail_pattern"; then
            trace "FAIL: w4 guest fatal marker on $node_id"
            printf '%s\n' "$tmp" | log_matching_lines "$fail_pattern" | tail -n 5 >&2 || true
            return 1
          fi
          count="$(printf '%s\n' "$tmp" | log_match_count "$pass_pattern" || true)"
        fi
      fi
      if (( count < pass_count )); then
        all_pass=0
      fi
    done
    if (( all_pass )); then
      return 0
    fi
    if (( progress_interval > 0 && SECONDS >= next_progress )); then
      emit_w4_wait_progress "$wait_start" "$pass_count" || true
      next_progress=$((SECONDS + progress_interval))
    fi
    sleep 0.2
  done
  return 2
}

emit_w4_wait_progress() {
  local wait_start="$1"
  local pass_count="$2"
  local elapsed_s=$((SECONDS - wait_start))
  local line
  local summary_parser="$SCRIPT_DIR/w4_guest_run_summary.py"

  if [[ -n "$SIM_UAPI_W5_PROFILE" && -f "$SCRIPT_DIR/w5_inference_cluster_summary.py" ]]; then
    summary_parser="$SCRIPT_DIR/w5_inference_cluster_summary.py"
  fi

  if ! command -v python3 >/dev/null 2>&1; then
    trace "progress: unavailable reason=python3_not_found"
    return 1
  fi

  if ! python3 "$summary_parser" \
    --progress "$RUN_DIR" "$pass_count" "$elapsed_s" "${NODE_IDS[@]}" | while IFS= read -r line; do
      trace "$line"
    done; then
    trace "progress: unavailable reason=progress_parser_failed"
    return 1
  fi
  return 0
}

assert_log_has() {
  local file="$1"
  local pattern="$2"
  local label="$3"
  if ! log_matches "$pattern" "$file"; then
    echo "missing log marker: $label in $file" >&2
    return 1
  fi
}

assert_log_absent() {
  local file="$1"
  local pattern="$2"
  local label="$3"
  if log_matches "$pattern" "$file"; then
    echo "unexpected log marker: $label in $file" >&2
    return 1
  fi
}

assert_log_count() {
  local file="$1"
  local pattern="$2"
  local expected="$3"
  local label="$4"
  local count

  count="$(log_match_count "$pattern" "$file" || true)"
  if [[ -z "$count" ]]; then
    count="0"
  fi
  if [[ "$count" != "$expected" ]]; then
    echo "unexpected log marker count: $label expected=$expected actual=$count in $file" >&2
    return 1
  fi
}

assert_no_fatal_runtime_logs() {
  local node_id guest_log qemu_log

  for node_id in "${NODE_IDS[@]}"; do
    guest_log="$RUN_DIR/${node_id}_guest.log"
    qemu_log="$RUN_DIR/${node_id}_qemu.log"
    assert_log_absent "$guest_log" "$FATAL_GUEST_PATTERN" "$node_id fatal guest runtime marker" || return 1
    assert_log_absent "$qemu_log" "$FATAL_QEMU_PATTERN" "$node_id fatal qemu runtime marker" || return 1
  done
  return 0
}

node_index() {
  case "$1" in
    nodeA) echo 1 ;;
    nodeB) echo 2 ;;
    nodeC) echo 3 ;;
    nodeD) echo 4 ;;
    nodeE) echo 5 ;;
    nodeF) echo 6 ;;
    nodeG) echo 7 ;;
    nodeH) echo 8 ;;
    *) return 1 ;;
  esac
}

node_ip() {
  local idx="$(node_index "$1")"
  echo "${NODE_IPS[$idx]}"
}

cleanup_headless_env() {
  local cleanup_script="$1"
  if [[ -x "$cleanup_script" ]]; then
    "$cleanup_script" >/dev/null 2>&1 || true
  fi
}

trace_run_artifact_paths() {
  local node_id

  if [[ -n "$SIM_UAPI_W5_PROFILE" ]]; then
    trace "w5_profile: $SIM_UAPI_W5_PROFILE"
  fi
  trace "run_dir: $RUN_DIR"
  trace "control_log: $RUN_DIR/control.log"
  trace "cleanup_script: ${CLEANUP_SCRIPT:-}"
  trace "summary_file: $RUN_SUMMARY_FILE"
  for node_id in "${NODE_IDS[@]}"; do
    trace "${node_id}_guest_log: $RUN_DIR/${node_id}_guest.log"
    trace "${node_id}_qemu_log: $RUN_DIR/${node_id}_qemu.log"
  done
}

write_w4_initramfs_runner() {
  local runner="$RUN_INITRAMFS_DIR/bin/run_app"
  local token_table_dir="/tmp"
  local pypto_entry="/work/pypto-worker"

  if [[ "$SIM_UAPI_W5_PROFILE" == qwen3_8_27b_pypto ]]; then
    pypto_entry="/work/serving-rank/pypto-serving"
  fi

  if [[ "$SIM_W5_GUEST_ENGINE" == "openEuler" ]]; then
    token_table_dir="/opt/ub_sim"
  fi

  cat > "$runner" <<EOF
#!/bin/busybox sh
set -u

log() {
  echo "[w4guest8:initramfs] \$*"
}

mount_fs() {
  local fstype="\$1"
  local target="\$2"
  /bin/busybox mkdir -p "\$target" >/dev/null 2>&1 || true
  /bin/busybox mount -t "\$fstype" none "\$target" >/dev/null 2>&1 || true
}

bootstrap_fs() {
  mount_fs proc /proc
  mount_fs sysfs /sys
  mount_fs devtmpfs /dev
  mount_fs devpts /dev/pts
}

cmdline_value() {
  local key="\$1"
  local arg
  for arg in \$(/bin/busybox cat /proc/cmdline 2>/dev/null || true); do
    case "\$arg" in
      "\$key"=*)
        echo "\${arg#*=}"
        return 0
        ;;
    esac
  done
  return 1
}

enter_shell() {
  if [ -x /bin/busybox ]; then
    exec /bin/busybox sh
  fi
  if [ -x /bin/sh ]; then
    exec /bin/sh
  fi
  return 1
}

node_role_from_ip() {
  case "\$1" in
    10.0.0.1) echo nodeA ;;
    10.0.0.2) echo nodeB ;;
    10.0.0.3) echo nodeC ;;
    10.0.0.4) echo nodeD ;;
    10.0.0.5) echo nodeE ;;
    10.0.0.6) echo nodeF ;;
    10.0.0.7) echo nodeG ;;
    10.0.0.8) echo nodeH ;;
    *) return 1 ;;
  esac
}

bootstrap_fs

if [ "\${UB_RUN_APP_FROM_INIT:-0}" != "1" ] && [ "\${1-}" != "--resume" ]; then
  log "bootstrap phase: launching /bin/linqu_init"
  UB_RUN_APP_FROM_INIT=1
  export UB_RUN_APP_FROM_INIT
  exec /bin/linqu_init "\$@"
fi

if [ "\${1-}" = "--resume" ]; then
  shift
fi

LINQU_UB_LOCAL_IP="\$(cmdline_value linqu_ipourma_ipv4 || true)"
if [ -z "\$LINQU_UB_LOCAL_IP" ]; then
  log "FAIL: missing linqu_ipourma_ipv4 on kernel cmdline"
  enter_shell
fi

LINQU_UB_ROLE="\$(node_role_from_ip "\$LINQU_UB_LOCAL_IP" || true)"
if [ -z "\$LINQU_UB_ROLE" ]; then
  log "FAIL: unknown linqu_ipourma_ipv4=\$LINQU_UB_LOCAL_IP"
  enter_shell
fi

export LINQU_UB_ROLE
export LINQU_UB_LOCAL_IP
export LINQU_UB_ALL_IPS="$ALL_IPS_CSV"
export LINQU_UB_NODE_COUNT=$SIM_W5_CLUSTER_NODE_COUNT
export SIM_W5_CLUSTER_NODE_COUNT=$SIM_W5_CLUSTER_NODE_COUNT
export LINQU_MEM_SERVICE_CLUSTER=1
export LINQU_W4_REQUIRE_UAPI_RESOURCE=1
export SIM_MEM_SERVICE_LAZY_REMOTE_ACTIVATION="$SIM_MEM_SERVICE_LAZY_REMOTE_ACTIVATION"
export SIM_UAPI_W5_PROFILE="$SIM_UAPI_W5_PROFILE"
export SIM_UAPI_W4_CHIPBACKEND_PROFILE="$SIM_UAPI_W4_CHIPBACKEND_PROFILE"
export SIM_W5_RUN_ID="$RUN_ID_BASE"
export SIM_W5_PTO_UB_GM_PROBE="$SIM_W5_PTO_UB_GM_PROBE"
export SIM_W5_QWEN3_PTO="$SIM_W5_QWEN3_PTO"
export SIM_W5_MANAGED_SERVING="$SIM_W5_MANAGED_SERVING"
export SIM_W5_UFLOW_POLICY="$SIM_W5_UFLOW_POLICY"
export SIM_W5_MODEL_IO="$SIM_W5_MODEL_IO"
export SIM_W5_PYPTO_WORKER="${SIM_W5_PYPTO_WORKER:+$pypto_entry}"
export SIM_W5_PYPTO_CONFIG="${SIM_W5_PYPTO_WORKER:+/work/w5-worker.json}"
export SIM_W5_PYPTO_RESTART_AFTER_PREFILL="${SIM_W5_PYPTO_RESTART_AFTER_PREFILL:-0}"
export SIM_W6_TEST_DEEPSEEK_HISTORY_DIR="${SIM_W6_TEST_DEEPSEEK_HISTORY_DIR:+/opt/ub_sim/deepseek_history}"
export SIM_W5_MANAGED_CONNECT="$SIM_W5_MANAGED_CONNECT"
export SIM_W5_MANAGED_ARTIFACT_FINGERPRINT="$SIM_W5_MANAGED_ARTIFACT_FINGERPRINT"
export SIM_W5_MANAGED_OUTPUT_CAPACITY_BYTES="$SIM_W5_MANAGED_OUTPUT_CAPACITY_BYTES"
export SIM_W5_MANAGED_IMPORT_REGION_BYTES="$SIM_W5_MANAGED_IMPORT_REGION_BYTES"
export SIM_W5_MANAGED_MAX_MAPPINGS="$SIM_W5_MANAGED_MAX_MAPPINGS"
export SIM_W5_MANAGED_APERTURE_BASE="$SIM_W5_MANAGED_APERTURE_BASE"
export SIM_W5_MANAGED_APERTURE_SIZE="$SIM_W5_MANAGED_APERTURE_SIZE"
export SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES="$SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES"
export SIM_W5_MANAGED_PROVIDER_INCARNATION_BASE="$SIM_W5_MANAGED_PROVIDER_INCARNATION_BASE"
export SIM_W5_MANAGED_BOOTSTRAP_GENERATION="$SIM_W5_MANAGED_BOOTSTRAP_GENERATION"
export SIM_W5_MANAGED_TIMEOUT_MS="$SIM_W5_MANAGED_TIMEOUT_MS"
export SIM_W5_MANAGED_PROVIDER_LEASE_MS="$SIM_W5_MANAGED_PROVIDER_LEASE_MS"
export SIM_W5_QWEN3_PTO_TOKEN_TABLE="$token_table_dir/qwen3_pto_token_table.bin"
export SIM_W5_DEEPSEEK_V4_FLASH_PTO_TOKEN_TABLE="$token_table_dir/deepseek_v4_flash_pto_token_table.bin"
export SIM_W5_PTO_UB_GM_PUBLISH_OUTPUT="$SIM_W5_PTO_UB_GM_PUBLISH_OUTPUT"
export SIM_W5_PTO_UB_GM_PROGRAM="$SIM_W5_PTO_UB_GM_PROGRAM"
export SIM_W5_PTO_UB_GM_ARTIFACT_FINGERPRINT="$SIM_W5_PTO_UB_GM_ARTIFACT_FINGERPRINT"
export SIM_W5_PTO_UB_GM_TIMEOUT_MS="$SIM_W5_PTO_UB_GM_TIMEOUT_MS"
export SIM_W5_PTO_UB_GM_ACCESS_BYTES="$SIM_W5_PTO_UB_GM_ACCESS_BYTES"
export SIM_W5_PTO_UB_GM_DISABLE_EXPERIMENTAL_GSVA="$SIM_W5_PTO_UB_GM_DISABLE_EXPERIMENTAL_GSVA"
export SIM_QWEN3_DENSE_MODEL_ID="${SIM_QWEN3_DENSE_MODEL_ID:-}"
export SIM_QWEN3_DENSE_MODEL_KEY="${SIM_QWEN3_DENSE_MODEL_KEY:-}"
export SIM_QWEN3_DENSE_VOCAB_SIZE="${SIM_QWEN3_DENSE_VOCAB_SIZE:-}"
export SIM_QWEN3_DENSE_HIDDEN_SIZE="${SIM_QWEN3_DENSE_HIDDEN_SIZE:-}"
export SIM_QWEN3_DENSE_INTERMEDIATE_SIZE="${SIM_QWEN3_DENSE_INTERMEDIATE_SIZE:-}"
export SIM_QWEN3_DENSE_NUM_HIDDEN_LAYERS="${SIM_QWEN3_DENSE_NUM_HIDDEN_LAYERS:-}"
export SIM_QWEN3_DENSE_NUM_ATTENTION_HEADS="${SIM_QWEN3_DENSE_NUM_ATTENTION_HEADS:-}"
export SIM_QWEN3_DENSE_NUM_KEY_VALUE_HEADS="${SIM_QWEN3_DENSE_NUM_KEY_VALUE_HEADS:-}"
export SIM_QWEN3_DENSE_HEAD_DIM="${SIM_QWEN3_DENSE_HEAD_DIM:-}"
export SIM_QWEN3_DENSE_PREFILL_TOKENS="${SIM_QWEN3_DENSE_PREFILL_TOKENS:-}"
export SIM_QWEN3_DENSE_DECODE_TOKENS="${SIM_QWEN3_DENSE_DECODE_TOKENS:-}"
export SIM_QWEN3_DENSE_TP_NODES="${SIM_QWEN3_DENSE_TP_NODES:-}"
export SIM_QWEN3_DENSE_HIDDEN_RANGE_BYTES="${SIM_QWEN3_DENSE_HIDDEN_RANGE_BYTES:-}"
export SIM_QWEN3_DENSE_DECODE_HIDDEN_BYTES="${SIM_QWEN3_DENSE_DECODE_HIDDEN_BYTES:-}"
export SIM_QWEN3_DENSE_KV_STATE_BYTES="${SIM_QWEN3_DENSE_KV_STATE_BYTES:-}"
export SIM_QWEN3_GUEST_DECODE_STEP=0
export SIM_QWEN3_GUEST_DECODE_STEPS="$SIM_QWEN3_GUEST_DECODE_STEPS"
export SIM_LLM_INFER_PROMPT_TOKEN_IDS="$SIM_LLM_INFER_PROMPT_TOKEN_IDS"
export SIM_QWEN3_SAMPLER_TOP_K="$SIM_QWEN3_SAMPLER_TOP_K"
export SIM_QWEN3_SAMPLER_TOP_P_MILLI="$SIM_QWEN3_SAMPLER_TOP_P_MILLI"
export SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI="$SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI"
export SIM_QWEN3_SAMPLER_SEED="$SIM_QWEN3_SAMPLER_SEED"
export SIM_QWEN3_GUEST_ENGRAM="$SIM_QWEN3_GUEST_ENGRAM"
export SIM_QWEN3_GUEST_ENGRAM_MODE="$SIM_QWEN3_GUEST_ENGRAM_MODE"
export SIM_QWEN3_GUEST_ENGRAM_SESSION_ID="${SIM_QWEN3_GUEST_ENGRAM_SESSION_ID:-guest}"
export SIM_QWEN3_GUEST_ENGRAM_OWNER_NODE="$SIM_QWEN3_GUEST_ENGRAM_OWNER_NODE"
export SIM_QWEN3_GUEST_ENGRAM_NO_REPEAT_NGRAM_SIZE="$SIM_QWEN3_GUEST_ENGRAM_NO_REPEAT_NGRAM_SIZE"
export SIM_QWEN3_GUEST_ENGRAM_REPETITION_PENALTY_MILLI="$SIM_QWEN3_GUEST_ENGRAM_REPETITION_PENALTY_MILLI"
export SIM_QWEN3_GUEST_ENGRAM_HISTORY_WINDOW="$SIM_QWEN3_GUEST_ENGRAM_HISTORY_WINDOW"
export SIM_QWEN3_GUEST_ENGRAM_BLOCK_TOKEN_IDS="$SIM_QWEN3_GUEST_ENGRAM_BLOCK_TOKEN_IDS"
export SIM_QWEN3_GUEST_ENGRAM_TOKENIZER_PROJECTION="$SIM_QWEN3_GUEST_ENGRAM_TOKENIZER_PROJECTION"
export SIM_QWEN3_GUEST_ENGRAM_CONTEXT_OP="$SIM_QWEN3_GUEST_ENGRAM_CONTEXT_OP"
export SIM_QWEN3_GUEST_ENGRAM_CONTEXT_CHUNK_ELEMS="$SIM_QWEN3_GUEST_ENGRAM_CONTEXT_CHUNK_ELEMS"
export SIM_QWEN3_GUEST_ENGRAM_STATE_REF="$SIM_QWEN3_GUEST_ENGRAM_STATE_REF"
export SIM_QWEN3_GUEST_ENGRAM_ROW_PREFETCH_REF="$SIM_QWEN3_GUEST_ENGRAM_ROW_PREFETCH_REF"
export SIM_UAPI_QWEN3_OBJECT_REGISTRY_DIR="$SIM_UAPI_QWEN3_OBJECT_REGISTRY_DIR"
export SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT="$SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT_GUEST"
export SIM_W5_FLASH_WEIGHT_CATALOG="$SIM_W5_FLASH_WEIGHT_CATALOG_GUEST"
export SIM_W5_MEMORY_SERVICE="$SIM_W5_MEMORY_SERVICE"
export SIM_W5_SERVING_REQUEST_ID="$SIM_W5_SERVING_REQUEST_ID"
export SIM_W5_SERVING_REQUESTS_FILE="$SIM_W5_SERVING_REQUESTS_FILE_GUEST"
export SIM_W5_SERVING_REQUEST_COUNT="$SIM_W5_SERVING_REQUEST_COUNT"
export SIM_W5_SERVING_DECODE_STEPS_TOTAL="$SIM_W5_SERVING_DECODE_STEPS_TOTAL"
export SIM_W5_SERVING_QUEUE="$SIM_W5_SERVING_QUEUE"
export SIM_W5_SERVING_INGRESS="$SIM_W5_SERVING_INGRESS"
export SIM_W5_TEST_REQUIRE_PREFIX_CACHE="$SIM_W5_TEST_REQUIRE_PREFIX_CACHE"
export SIM_W5_MEMORY_STORE="$SIM_W5_MEMORY_STORE"
export SIM_W5_MEMORY_OBJECT_STORE="$SIM_W5_MEMORY_OBJECT_STORE"
export SIM_W5_MEMORY_ENGRAM_STATE="$SIM_W5_MEMORY_ENGRAM_STATE"
export SIM_W5_MEMORY_REGISTRY_DIR="$SIM_W5_MEMORY_REGISTRY_DIR"
export SIM_W5_TEST_MEMORY_DECISION_STORE="$SIM_W5_TEST_MEMORY_DECISION_STORE"
export SIM_W5_TEST_MEMORY_SHORTPATH_LOOKUP_MODE="$SIM_W5_TEST_MEMORY_SHORTPATH_LOOKUP_MODE"
export SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND="$SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND"
export SIM_W5_TEST_MEMORY_SHORTPATH_DECISION_ID="$SIM_W5_TEST_MEMORY_SHORTPATH_DECISION_ID"
export SIM_W5_TEST_MEMORY_SHORTPATH_SUPPORT_ID="$SIM_W5_TEST_MEMORY_SHORTPATH_SUPPORT_ID"
export SIM_W5_TEST_MEMORY_SHORTPATH_ACTION="$SIM_W5_TEST_MEMORY_SHORTPATH_ACTION"
export SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_ID="$SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_ID"
export SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_START="$SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_START"
export SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_END="$SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_END"
export SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_KIND="$SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_KIND"
export SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_CHECKSUM="$SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_CHECKSUM"
export SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_REF="$SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_REF"
export SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_REF="$SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_REF"
export SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_COUNT="$SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_COUNT"
export SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_START="$SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_START"
export SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_END="$SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_END"
export SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_POSITION="$SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_POSITION"
export SIM_W5_TEST_MEMORY_SHORTPATH_PROOF_CHECKSUM="$SIM_W5_TEST_MEMORY_SHORTPATH_PROOF_CHECKSUM"
export SIM_W5_TEST_MEMORY_SHORTPATH_EXECUTE="$SIM_W5_TEST_MEMORY_SHORTPATH_EXECUTE"
export SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT="$SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT"
export SIM_W5_TEST_MEMORY_SHORTPATH_STREAM="$SIM_W5_TEST_MEMORY_SHORTPATH_STREAM"
export SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH="$SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH_GUEST"
export SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT="$SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT"
export SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH="$SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH_GUEST"
export SIM_W5_TEST_MEMORY_PREFETCH_PLAN_ID="$SIM_W5_TEST_MEMORY_PREFETCH_PLAN_ID"
export SIM_W5_TEST_MEMORY_PREFETCH_SCOPE="$SIM_W5_TEST_MEMORY_PREFETCH_SCOPE"
export SIM_W5_TEST_MEMORY_PREFETCH_TARGET_STEP_INDEX="$SIM_W5_TEST_MEMORY_PREFETCH_TARGET_STEP_INDEX"
export SIM_W5_TEST_MEMORY_PREFETCH_CHECKSUM="$SIM_W5_TEST_MEMORY_PREFETCH_CHECKSUM"
export SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_IDS="$SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_IDS"
export SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_CHECKSUMS="$SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_CHECKSUMS"
export SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_REFS="$SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_REFS"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_REUSE_PLAN_ID="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_REUSE_PLAN_ID"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_ACTION="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_ACTION"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_ID="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_ID"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_CHECKSUM="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_CHECKSUM"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_REF="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_REF"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_PROOF_CHECKSUM="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_PROOF_CHECKSUM"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_MATCHED_TOKENS="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_MATCHED_TOKENS"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_REPLAY_SUFFIX_TOKENS="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_REPLAY_SUFFIX_TOKENS"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_SERVICE_ADDR="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_SERVICE_ADDR"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH_GUEST"
export SIM_W5_TEST_MEMORY_GSVA_KV="$SIM_W5_TEST_MEMORY_GSVA_KV"
export SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH="$SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH"
export SIM_QWEN3_DECODE_ROUND_BARRIER_TIMEOUT_MS="$SIM_QWEN3_DECODE_ROUND_BARRIER_TIMEOUT_MS"
export SIM_QWEN3_RUNTIME_RANGE_WAIT_MS="$SIM_QWEN3_RUNTIME_RANGE_WAIT_MS"
export SIM_W4_UAPI_COMPLETION_TIMEOUT_MS="$SIM_W4_UAPI_COMPLETION_TIMEOUT_MS"
export SIM_W4_RESOURCE_ASSERTIONS="$SIM_W4_RESOURCE_ASSERTIONS"

DEFAULT_SIM_W5_RUN_ID="\$SIM_W5_RUN_ID"
DEFAULT_SIM_QWEN3_GUEST_DECODE_STEPS="\$SIM_QWEN3_GUEST_DECODE_STEPS"
DEFAULT_SIM_LLM_INFER_PROMPT_TOKEN_IDS="\$SIM_LLM_INFER_PROMPT_TOKEN_IDS"
DEFAULT_SIM_QWEN3_SAMPLER_TOP_K="\$SIM_QWEN3_SAMPLER_TOP_K"
DEFAULT_SIM_QWEN3_SAMPLER_TOP_P_MILLI="\$SIM_QWEN3_SAMPLER_TOP_P_MILLI"
DEFAULT_SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI="\$SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI"
DEFAULT_SIM_QWEN3_SAMPLER_SEED="\$SIM_QWEN3_SAMPLER_SEED"
DEFAULT_SIM_W5_TEST_REQUIRE_PREFIX_CACHE="\$SIM_W5_TEST_REQUIRE_PREFIX_CACHE"
export SIM_W5_SERVING_BASE_RUN_ID="\$DEFAULT_SIM_W5_RUN_ID"

is_positive_uint() {
  case "\$1" in
    ""|0|*[!0-9]*)
      return 1
      ;;
  esac
  return 0
}

is_token_csv() {
  case "\$1" in
    ""|,*|*,|*,,*|*[!0-9,]*)
      return 1
      ;;
  esac
  return 0
}

reset_serving_request_env() {
  SIM_W5_RUN_ID="\$DEFAULT_SIM_W5_RUN_ID"
  SIM_W5_SERVING_REQUEST_ID=""
  SIM_QWEN3_GUEST_DECODE_STEPS="\$DEFAULT_SIM_QWEN3_GUEST_DECODE_STEPS"
  SIM_LLM_INFER_PROMPT_TOKEN_IDS="\$DEFAULT_SIM_LLM_INFER_PROMPT_TOKEN_IDS"
  SIM_QWEN3_SAMPLER_TOP_K="\$DEFAULT_SIM_QWEN3_SAMPLER_TOP_K"
  SIM_QWEN3_SAMPLER_TOP_P_MILLI="\$DEFAULT_SIM_QWEN3_SAMPLER_TOP_P_MILLI"
  SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI="\$DEFAULT_SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI"
  SIM_QWEN3_SAMPLER_SEED="\$DEFAULT_SIM_QWEN3_SAMPLER_SEED"
  SIM_W5_TEST_REQUIRE_PREFIX_CACHE="\$DEFAULT_SIM_W5_TEST_REQUIRE_PREFIX_CACHE"
}

apply_serving_request_line() {
  local line="\$1"
  local field key value

  reset_serving_request_env
  for field in \$line; do
    case "\$field" in
      \#*)
        break
        ;;
      *=*)
        key="\${field%%=*}"
        value="\${field#*=}"
        ;;
      *)
        log "FAIL: invalid serving request token token=\$field"
        return 1
        ;;
    esac
    case "\$key" in
      request_id)
        SIM_W5_SERVING_REQUEST_ID="\$value"
        ;;
      prompt_token_ids)
        SIM_LLM_INFER_PROMPT_TOKEN_IDS="\$value"
        ;;
      decode_steps)
        SIM_QWEN3_GUEST_DECODE_STEPS="\$value"
        ;;
      sampler_top_k)
        SIM_QWEN3_SAMPLER_TOP_K="\$value"
        ;;
      sampler_top_p_milli)
        SIM_QWEN3_SAMPLER_TOP_P_MILLI="\$value"
        ;;
      sampler_temperature_milli)
        SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI="\$value"
        ;;
      sampler_seed)
        SIM_QWEN3_SAMPLER_SEED="\$value"
        ;;
      prefix_cache_required)
        SIM_W5_TEST_REQUIRE_PREFIX_CACHE="\$value"
        ;;
      *)
        log "FAIL: unsupported serving request field key=\$key"
        return 1
        ;;
    esac
  done
  if [ -z "\$SIM_W5_SERVING_REQUEST_ID" ]; then
    log "FAIL: serving request missing request_id"
    return 1
  fi
  if ! is_token_csv "\$SIM_LLM_INFER_PROMPT_TOKEN_IDS"; then
    log "FAIL: serving request has invalid prompt_token_ids request_id=\$SIM_W5_SERVING_REQUEST_ID"
    return 1
  fi
  if ! is_positive_uint "\$SIM_QWEN3_GUEST_DECODE_STEPS"; then
    log "FAIL: serving request has invalid decode_steps request_id=\$SIM_W5_SERVING_REQUEST_ID value=\$SIM_QWEN3_GUEST_DECODE_STEPS"
    return 1
  fi
  case "\$SIM_W5_TEST_REQUIRE_PREFIX_CACHE" in
    0|1)
      ;;
    *)
      log "FAIL: serving request has invalid prefix_cache_required request_id=\$SIM_W5_SERVING_REQUEST_ID value=\$SIM_W5_TEST_REQUIRE_PREFIX_CACHE"
      return 1
      ;;
  esac
  SIM_W5_RUN_ID="\$DEFAULT_SIM_W5_RUN_ID"
  export SIM_W5_RUN_ID
  export SIM_W5_SERVING_REQUEST_ID
  export SIM_QWEN3_GUEST_DECODE_STEPS
  export SIM_LLM_INFER_PROMPT_TOKEN_IDS
  export SIM_QWEN3_SAMPLER_TOP_K
  export SIM_QWEN3_SAMPLER_TOP_P_MILLI
  export SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI
  export SIM_QWEN3_SAMPLER_SEED
  export SIM_W5_TEST_REQUIRE_PREFIX_CACHE
  return 0
}

managed_node_index() {
  case "\$LINQU_UB_ROLE" in
    nodeA) echo 0 ;;
    nodeB) echo 1 ;;
    nodeC) echo 2 ;;
    nodeD) echo 3 ;;
    nodeE) echo 4 ;;
    nodeF) echo 5 ;;
    nodeG) echo 6 ;;
    nodeH) echo 7 ;;
    *) return 1 ;;
  esac
}

wait_managed_service_command() {
  local operation="\$1"
  local attempts=0

  while [ "\$attempts" -lt 120 ]; do
    if /bin/busybox timeout 2 /bin/linqu_mem_service "\$operation" \
        --connect "\$SIM_W5_MANAGED_CONNECT" >/dev/null 2>&1; then
      return 0
    fi
    attempts=\$((attempts + 1))
    /bin/busybox sleep 1
  done
  return 1
}

start_w5_managed_service() {
  local node incarnation ordinal i

  if [ "\$SIM_W5_MANAGED_SERVING" != "1" ]; then
    return 0
  fi
  node="\$(managed_node_index)" || return 1
  incarnation=\$((SIM_W5_MANAGED_PROVIDER_INCARNATION_BASE + node))
  /bin/busybox ip link set lo up || return 1
  if [ "\$node" = "0" ]; then
    /bin/busybox rm -f /tmp/w5-managed.store \
      /tmp/w5-managed.store.journal /tmp/w5-managed.daemon.conf
    {
      echo "listen=\$SIM_W5_MANAGED_CONNECT"
      echo "store=/tmp/w5-managed.store"
      echo "node_id=guest-node-0"
      echo "cluster_id=w5-managed-serving"
      echo "auth_mode=trusted-guest-network"
      i=0
      while [ "\$i" -lt "\$LINQU_UB_NODE_COUNT" ]; do
        ordinal=\$((i + 1))
        echo "network_peer=guest-node-\$i@10.0.0.\$ordinal"
        echo "required_provider=guest-node-\$i"
        i=\$((i + 1))
      done
      echo "allocation_home_provider=guest-node-0"
      echo "provider_lease_ms=\$SIM_W5_MANAGED_PROVIDER_LEASE_MS"
    } >/tmp/w5-managed.daemon.conf
    /bin/linqu_mem_service serve --config /tmp/w5-managed.daemon.conf &
    W5_MANAGED_DAEMON_PID=\$!
    export W5_MANAGED_DAEMON_PID
  fi
  if ! /bin/linqu_gva_manager --bootstrap --node-id "\$node" \
      --node-count "\$LINQU_UB_NODE_COUNT" \
      --generation "\$SIM_W5_MANAGED_BOOTSTRAP_GENERATION" \
      --aperture-base "\$SIM_W5_MANAGED_APERTURE_BASE" \
      --aperture-size "\$SIM_W5_MANAGED_APERTURE_SIZE" \
      --manager-region-size "\$SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES"; then
    log "FAIL: managed GVA bootstrap node=\$node"
    return 1
  fi
  if ! wait_managed_service_command health; then
    log "FAIL: managed service health timeout connect=\$SIM_W5_MANAGED_CONNECT"
    return 1
  fi
  if ! /bin/linqu_mem_service provider-register \
      --connect "\$SIM_W5_MANAGED_CONNECT" \
      --node-id "guest-node-\$node" --incarnation "\$incarnation" \
      --readiness-generation "\$incarnation" --capabilities 1; then
    log "FAIL: managed provider registration node=\$node"
    return 1
  fi
  /bin/busybox rm -f "/tmp/w5-managed.worker.\$node.state"
  {
    echo "connect=\$SIM_W5_MANAGED_CONNECT"
    echo "node_id=guest-node-\$node"
    echo "state_file=/tmp/w5-managed.worker.\$node.state"
    echo "incarnation=\$incarnation"
    echo "readiness_generation=\$incarnation"
    echo "allocation_granularity_bytes=\$SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES"
    echo "fast_allocation=1"
  } >"/tmp/w5-managed.worker.\$node.conf"
  /bin/linqu_mem_service_provider_obmm serve-allocations \
    --config "/tmp/w5-managed.worker.\$node.conf" &
  W5_MANAGED_WORKER_PID=\$!
  export W5_MANAGED_WORKER_PID
  if ! wait_managed_service_command ready; then
    log "FAIL: managed service readiness timeout node=\$node"
    return 1
  fi
  if ! kill -0 "\$W5_MANAGED_WORKER_PID" >/dev/null 2>&1; then
    log "FAIL: managed OBMM provider worker exited node=\$node"
    return 1
  fi
  if [ "\$SIM_W5_UFLOW_POLICY" = 1 ]; then
    /bin/uf-policy admit-serving "\$SIM_W5_MANAGED_CONNECT" \
      "\$LINQU_UB_NODE_COUNT" "\$SIM_W5_MANAGED_PROVIDER_INCARNATION_BASE" || return 1
  fi
  log "managed_service ready node=\$node incarnation=\$incarnation bootstrap_generation=\$SIM_W5_MANAGED_BOOTSTRAP_GENERATION connect=\$SIM_W5_MANAGED_CONNECT aperture_base=\$SIM_W5_MANAGED_APERTURE_BASE aperture_size=\$SIM_W5_MANAGED_APERTURE_SIZE allocation_policy=node-partitioned-kernel-probed"
  return 0
}

run_llm_infer_once() {
  local request_index="\${1:-0}"
  local request_step_base="\${2:-\$request_index}"
  local import_pa_bias_mb
  local rc

  import_pa_bias_mb=\$(((request_index + 2) * 4096))
  SIM_W5_SERVING_REQUEST_INDEX="\$request_index"
  SIM_W5_SERVING_DECODE_STEP_BASE="\$request_step_base"
  OBMM_POOL_IMPORT_PA_BIAS_MB="\$import_pa_bias_mb"
  SIM_MEM_SERVICE_IMPORT_PA_BIAS_MB="\$import_pa_bias_mb"
  export SIM_W5_SERVING_REQUEST_INDEX
  export SIM_W5_SERVING_DECODE_STEP_BASE
  export OBMM_POOL_IMPORT_PA_BIAS_MB
  export SIM_MEM_SERVICE_IMPORT_PA_BIAS_MB
  log "start step=0 \$LINQU_UB_ROLE local_ip=\$LINQU_UB_LOCAL_IP request_id=\${SIM_W5_SERVING_REQUEST_ID:-none} run_id=\${SIM_W5_RUN_ID:-none} request_index=\$request_index decode_step_base=\$request_step_base import_pa_bias_mb=\$import_pa_bias_mb"
  if [ -n "\$SIM_W5_PYPTO_WORKER" ]; then
    mkdir -p /work || return 1
    if [ ! -x "\$SIM_W5_PYPTO_WORKER" ]; then
      if ! mount -t 9p -o trans=virtio,version=9p2000.L,msize=512000,cache=mmap ubwork /work; then
        log "FAIL: cannot mount the PyPTO worker workspace"
        return 1
      fi
    fi
  fi
  if [ "\$SIM_W5_PTO_UB_GM_DISABLE_EXPERIMENTAL_GSVA" = "1" ]; then
    rm -f /dev/ub_ssd0
    log "stage w5_pto_ub_gm_optional_backend backend=ub_ssd_gsva enabled=0 primary_backing=obmm_shmem status=ok"
  fi
  set +e
  local rank_app=linqu_llm_infer
  if [ -n "\$SIM_W5_PYPTO_WORKER" ]; then
    rank_app=pypto-serving
    if [ "\$SIM_UAPI_W5_PROFILE" = qwen3_8_27b_pypto ]; then
      set -a
      . /work/runtime.env
      set +a
      "\$SIM_W5_PYPTO_WORKER" w5-rank --job "/work/jobs/\$LINQU_UB_ROLE.json" \
        --library /opt/ub_sim/libw5_pypto_rank.so --stage-library /work/lib/libw5_qwen38_stage.so
    else
      "\$SIM_W5_PYPTO_WORKER" w5-rank --library /opt/ub_sim/libw5_pypto_rank.so
    fi
  else
    /bin/linqu_llm_infer
  fi
  rc=\$?
  set -e
  if [ "\$rc" = "0" ]; then
    log "\$rank_app completed \$LINQU_UB_ROLE request_id=\${SIM_W5_SERVING_REQUEST_ID:-none}"
    return 0
  fi
  log "FAIL: \$rank_app failed \$LINQU_UB_ROLE request_id=\${SIM_W5_SERVING_REQUEST_ID:-none} rc=\$rc"
  return "\$rc"
}

publish_serving_request_line_to_workers() {
  local line="\$1"
  local request_index="\$2"

  if [ "\$SIM_W5_SERVING_INGRESS" != "nodeA" ] || [ "\$LINQU_UB_ROLE" != "nodeA" ]; then
    return 0
  fi
  log "serving_entry request_publish source=nodeA request_id=\$SIM_W5_SERVING_REQUEST_ID transport=obmm_spsc"
  if ! SIM_MEM_SERVICE_BOOTSTRAP_GENERATION=17 SIM_MEM_SERVICE_IMPORT_PA_BIAS_MB=4096 /bin/linqu_w5_serving_control publish --request-line "\$line" --request-index "\$request_index"; then
    log "FAIL: serving_entry request_publish_failed request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE"
    return 1
  fi
  log "serving_entry request_published source=nodeA request_id=\$SIM_W5_SERVING_REQUEST_ID transport=obmm_spsc"
  return 0
}

run_serving_requests_file() {
  local request_file="\$1"
  local line request_index request_step_base rc

  request_index=0
  request_step_base=0
  if [ ! -f "\$request_file" ]; then
    log "FAIL: serving request file missing path=\$request_file"
    return 1
  fi
  while IFS= read -r line || [ -n "\$line" ]; do
    case "\$line" in
      ""|\#*)
        continue
        ;;
    esac
    if ! apply_serving_request_line "\$line"; then
      return 1
    fi
    if ! publish_serving_request_line_to_workers "\$line" "\$request_index"; then
      return 1
    fi
    log "serving_entry request_start index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID entry=nodeA role=\$LINQU_UB_ROLE decode_steps=\$SIM_QWEN3_GUEST_DECODE_STEPS prompt_token_ids=\$SIM_LLM_INFER_PROMPT_TOKEN_IDS run_id=\$SIM_W5_RUN_ID"
    run_llm_infer_once "\$request_index" "\$request_step_base"
    rc=\$?
    if [ "\$rc" != "0" ]; then
      log "FAIL: serving_entry request_failed index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE rc=\$rc"
      return "\$rc"
    fi
    log "serving_entry request_done index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE"
    request_step_base=\$((request_step_base + SIM_QWEN3_GUEST_DECODE_STEPS))
    request_index=\$((request_index + 1))
  done < "\$request_file"
  if [ "\$request_index" = "0" ]; then
    log "FAIL: serving request file had no runnable requests path=\$request_file"
    return 1
  fi
  log "serving_entry completed requests=\$request_index role=\$LINQU_UB_ROLE"
  return 0
}

run_serving_stdin_queue() {
  local line request_index request_step_base rc

  request_index=0
  request_step_base=0
  log "serving_entry ready mode=serial-line role=\$LINQU_UB_ROLE entry=nodeA"
  while IFS= read -r line; do
    case "\$line" in
      ""|\#*)
        continue
        ;;
      __W5_SERVING_STOP__)
        log "serving_entry stop requests=\$request_index role=\$LINQU_UB_ROLE"
        return 0
        ;;
    esac
    if ! apply_serving_request_line "\$line"; then
      return 1
    fi
    if ! publish_serving_request_line_to_workers "\$line" "\$request_index"; then
      return 1
    fi
    log "serving_entry request_start index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID entry=nodeA role=\$LINQU_UB_ROLE decode_steps=\$SIM_QWEN3_GUEST_DECODE_STEPS prompt_token_ids=\$SIM_LLM_INFER_PROMPT_TOKEN_IDS run_id=\$SIM_W5_RUN_ID"
    run_llm_infer_once "\$request_index" "\$request_step_base"
    rc=\$?
    if [ "\$rc" != "0" ]; then
      log "FAIL: serving_entry request_failed index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE rc=\$rc"
      return "\$rc"
    fi
    log "serving_entry request_done index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE"
    request_step_base=\$((request_step_base + SIM_QWEN3_GUEST_DECODE_STEPS))
    request_index=\$((request_index + 1))
  done < /dev/ttyAMA0
  log "serving_entry queue_closed requests=\$request_index role=\$LINQU_UB_ROLE"
  return 0
}

run_serving_nodea_worker_queue() {
  local request_file
  local line
  local rc
  local request_index
  local request_step_base

  request_index=0
  request_step_base=0
  log "serving_entry ready mode=nodeA-worker role=\$LINQU_UB_ROLE entry=nodeA"
  while :; do
    request_file="/tmp/w5_serving_request.\$LINQU_UB_ROLE.\$request_index"
    rm -f "\$request_file"
    log "serving_entry worker_wait index=\$request_index role=\$LINQU_UB_ROLE source=nodeA transport=obmm_spsc"
    if ! SIM_MEM_SERVICE_BOOTSTRAP_GENERATION=17 SIM_MEM_SERVICE_IMPORT_PA_BIAS_MB=4096 /bin/linqu_w5_serving_control wait --source-node nodeA --request-index "\$request_index" --out "\$request_file"; then
      log "FAIL: serving_entry worker_wait_failed index=\$request_index role=\$LINQU_UB_ROLE source=nodeA"
      return 1
    fi
    if ! IFS= read -r line < "\$request_file"; then
      log "FAIL: serving_entry worker_request_missing index=\$request_index role=\$LINQU_UB_ROLE source=nodeA path=\$request_file"
      return 1
    fi
    if ! apply_serving_request_line "\$line"; then
      return 1
    fi
    log "serving_entry worker_received index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE source=nodeA transport=obmm_spsc decode_steps=\$SIM_QWEN3_GUEST_DECODE_STEPS prompt_token_ids=\$SIM_LLM_INFER_PROMPT_TOKEN_IDS"
    run_llm_infer_once "\$request_index" "\$request_step_base"
    rc=\$?
    if [ "\$rc" != "0" ]; then
      log "FAIL: serving_entry request_failed index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE rc=\$rc"
      return "\$rc"
    fi
    log "serving_entry request_done index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE"
    request_step_base=\$((request_step_base + SIM_QWEN3_GUEST_DECODE_STEPS))
    request_index=\$((request_index + 1))
  done
}

if ! start_w5_managed_service; then
  log "FAIL: managed service startup role=\$LINQU_UB_ROLE"
  enter_shell
fi

if [ "\$SIM_W5_SERVING_QUEUE" = "1" ]; then
  if [ "\$SIM_W5_SERVING_INGRESS" = "nodeA" ] && [ "\$LINQU_UB_ROLE" != "nodeA" ]; then
    run_serving_nodea_worker_queue
  else
    run_serving_stdin_queue
  fi
elif [ -n "\$SIM_W5_SERVING_REQUESTS_FILE" ]; then
  run_serving_requests_file "\$SIM_W5_SERVING_REQUESTS_FILE"
else
  run_llm_infer_once
fi

log "entering shell after w4 guest runner"
enter_shell
EOF
  chmod +x "$runner"
}

stage_deepseek_history_checkpoint() {
  if [[ -z "$SIM_W6_TEST_DEEPSEEK_HISTORY_DIR" ]]; then
    return 0
  fi
  if [[ "$SIM_W5_MODEL_IO" != "direct" || "$SIM_W5_MANAGED_SERVING" != "1" ]] ||
     ! is_deepseek_v4_flash_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE" ||
     [[ "${SIM_W5_SERVING_QUEUE:-0}" != "0" || -n "${SIM_W5_SERVING_REQUESTS_FILE:-}" ]]; then
    trace "FAIL: history fixture requires a single DeepSeek managed-direct request"
    return 1
  fi
  python3 "$ROOT_DIR/scripts/prepare_deepseek_history_checkpoint.py" validate \
    --directory "$SIM_W6_TEST_DEEPSEEK_HISTORY_DIR" \
    --nodes "$SIM_W5_CLUSTER_NODE_COUNT" || return 1
  mkdir -p "$RUN_INITRAMFS_DIR/opt/ub_sim/deepseek_history" || return 1
  for (( node = 0; node < SIM_W5_CLUSTER_NODE_COUNT; node++ )); do
    cp "$SIM_W6_TEST_DEEPSEEK_HISTORY_DIR/node${node}.bin" \
      "$RUN_INITRAMFS_DIR/opt/ub_sim/deepseek_history/" || return 1
  done
  cp "$SIM_W6_TEST_DEEPSEEK_HISTORY_DIR/receipt.json" \
    "$RUN_INITRAMFS_DIR/opt/ub_sim/deepseek_history/" || return 1
}

stage_model_direct_token_table() {
  local cargo_bin repo_dir target_dir token_table_bin

  if [[ "$SIM_W5_QWEN3_PTO" != "1" && "$SIM_W5_MODEL_IO" != "direct" ]]; then
    return 0
  fi
  mkdir -p "$RUN_INITRAMFS_DIR/tmp"
  if [[ "$SIM_W5_MODEL_IO" == "direct" ]] &&
     is_deepseek_v4_flash_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
    if [[ ! -f "$SIM_DEEPSEEK_V4_FLASH" ]]; then
      trace "FAIL: DeepSeek direct token table requires a GGUF model file: $SIM_DEEPSEEK_V4_FLASH"
      return 1
    fi
    repo_dir="$ROOT_DIR/../.."
    cargo_bin="$(command -v cargo 2>/dev/null || true)"
    if [[ -z "$cargo_bin" && -x "$HOME/.cargo/bin/cargo" ]]; then
      cargo_bin="$HOME/.cargo/bin/cargo"
    fi
    if [[ -z "$cargo_bin" ]]; then
      trace "FAIL: DeepSeek direct token table requires Cargo"
      return 1
    fi
    if ! (cd "$repo_dir" && "$cargo_bin" build --release -p sim-models \
          --bin deepseek_v4_flash_pto_token_table); then
      trace "FAIL: DeepSeek direct token table builder compilation failed"
      return 1
    fi
    target_dir="$(cd "$repo_dir" && "$cargo_bin" metadata \
      --format-version=1 --no-deps | \
      python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')" || return 1
    token_table_bin="$target_dir/release/deepseek_v4_flash_pto_token_table"
    if [[ ! -x "$token_table_bin" ]]; then
      trace "FAIL: DeepSeek direct token table builder is missing: $token_table_bin"
      return 1
    fi
    "$token_table_bin" \
      --model "$SIM_DEEPSEEK_V4_FLASH" \
      --output "$RUN_INITRAMFS_DIR/tmp/deepseek_v4_flash_pto_token_table.bin"
    return $?
  fi
  python3 "$ROOT_DIR/scripts/prepare_qwen3_pto_token_table.py" \
    --weights "$SIM_QWEN3_DENSE_WEIGHTS_PATH" \
    --output "$RUN_INITRAMFS_DIR/tmp/qwen3_pto_token_table.bin"
}

# write_w4_openeuler_env: write a sourced env file for the openEuler guest
# backend. The file is mounted into the guest at /run/w5/env/env.sh via 9p,
# and linqu-w5-guest.service's ExecStart=/bin/run_app_wrapper sources it before
# exec'ing run_app. Same exports as write_w4_initramfs_runner, minus the
# node_role_from_ip / cmdline_value shell functions (run_app computes those
# at boot time from /proc/cmdline's linqu_ipourma_ipv4).
write_w4_openeuler_env() {
  local env_sh="$1"
  cat >"$env_sh" <<EOF
# Auto-generated by write_w4_openeuler_env at $(date -u +%Y-%m-%dT%H:%M:%SZ)
# Sourced by /bin/run_app_wrapper inside the openEuler guest.
# Same env as the busybox runner writes inline into the initramfs runner.

export LINQU_UB_ALL_IPS="$ALL_IPS_CSV"
export LINQU_UB_NODE_COUNT=$SIM_W5_CLUSTER_NODE_COUNT
export LINQU_MEM_SERVICE_CLUSTER=1
export LINQU_W4_REQUIRE_UAPI_RESOURCE=1
export SIM_MEM_SERVICE_LAZY_REMOTE_ACTIVATION="$SIM_MEM_SERVICE_LAZY_REMOTE_ACTIVATION"
export SIM_UAPI_W5_PROFILE="$SIM_UAPI_W5_PROFILE"
export SIM_UAPI_W4_CHIPBACKEND_PROFILE="$SIM_UAPI_W4_CHIPBACKEND_PROFILE"
export SIM_W5_RUN_ID="$RUN_ID_BASE"
export SIM_QWEN3_DENSE_MODEL_ID="${SIM_QWEN3_DENSE_MODEL_ID:-}"
export SIM_QWEN3_DENSE_MODEL_KEY="${SIM_QWEN3_DENSE_MODEL_KEY:-}"
export SIM_QWEN3_DENSE_VOCAB_SIZE="${SIM_QWEN3_DENSE_VOCAB_SIZE:-}"
export SIM_QWEN3_DENSE_HIDDEN_SIZE="${SIM_QWEN3_DENSE_HIDDEN_SIZE:-}"
export SIM_QWEN3_DENSE_INTERMEDIATE_SIZE="${SIM_QWEN3_DENSE_INTERMEDIATE_SIZE:-}"
export SIM_QWEN3_DENSE_NUM_HIDDEN_LAYERS="${SIM_QWEN3_DENSE_NUM_HIDDEN_LAYERS:-}"
export SIM_QWEN3_DENSE_NUM_ATTENTION_HEADS="${SIM_QWEN3_DENSE_NUM_ATTENTION_HEADS:-}"
export SIM_QWEN3_DENSE_NUM_KEY_VALUE_HEADS="${SIM_QWEN3_DENSE_NUM_KEY_VALUE_HEADS:-}"
export SIM_QWEN3_DENSE_HEAD_DIM="${SIM_QWEN3_DENSE_HEAD_DIM:-}"
export SIM_QWEN3_DENSE_PREFILL_TOKENS="${SIM_QWEN3_DENSE_PREFILL_TOKENS:-}"
export SIM_QWEN3_DENSE_DECODE_TOKENS="${SIM_QWEN3_DENSE_DECODE_TOKENS:-}"
export SIM_QWEN3_DENSE_TP_NODES="${SIM_QWEN3_DENSE_TP_NODES:-}"
export SIM_QWEN3_DENSE_HIDDEN_RANGE_BYTES="${SIM_QWEN3_DENSE_HIDDEN_RANGE_BYTES:-}"
export SIM_QWEN3_DENSE_DECODE_HIDDEN_BYTES="${SIM_QWEN3_DENSE_DECODE_HIDDEN_BYTES:-}"
export SIM_QWEN3_DENSE_KV_STATE_BYTES="${SIM_QWEN3_DENSE_KV_STATE_BYTES:-}"
export SIM_QWEN3_GUEST_DECODE_STEP=0
export SIM_QWEN3_GUEST_DECODE_STEPS="$SIM_QWEN3_GUEST_DECODE_STEPS"
export SIM_LLM_INFER_PROMPT_TOKEN_IDS="$SIM_LLM_INFER_PROMPT_TOKEN_IDS"
export SIM_QWEN3_SAMPLER_TOP_K="$SIM_QWEN3_SAMPLER_TOP_K"
export SIM_QWEN3_SAMPLER_TOP_P_MILLI="$SIM_QWEN3_SAMPLER_TOP_P_MILLI"
export SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI="$SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI"
export SIM_QWEN3_SAMPLER_SEED="$SIM_QWEN3_SAMPLER_SEED"
export SIM_QWEN3_GUEST_ENGRAM="$SIM_QWEN3_GUEST_ENGRAM"
export SIM_QWEN3_GUEST_ENGRAM_MODE="$SIM_QWEN3_GUEST_ENGRAM_MODE"
export SIM_QWEN3_GUEST_ENGRAM_SESSION_ID="${SIM_QWEN3_GUEST_ENGRAM_SESSION_ID:-guest}"
export SIM_QWEN3_GUEST_ENGRAM_OWNER_NODE="$SIM_QWEN3_GUEST_ENGRAM_OWNER_NODE"
export SIM_QWEN3_GUEST_ENGRAM_NO_REPEAT_NGRAM_SIZE="$SIM_QWEN3_GUEST_ENGRAM_NO_REPEAT_NGRAM_SIZE"
export SIM_QWEN3_GUEST_ENGRAM_REPETITION_PENALTY_MILLI="$SIM_QWEN3_GUEST_ENGRAM_REPETITION_PENALTY_MILLI"
export SIM_QWEN3_GUEST_ENGRAM_HISTORY_WINDOW="$SIM_QWEN3_GUEST_ENGRAM_HISTORY_WINDOW"
export SIM_QWEN3_GUEST_ENGRAM_BLOCK_TOKEN_IDS="$SIM_QWEN3_GUEST_ENGRAM_BLOCK_TOKEN_IDS"
export SIM_QWEN3_GUEST_ENGRAM_TOKENIZER_PROJECTION="$SIM_QWEN3_GUEST_ENGRAM_TOKENIZER_PROJECTION"
export SIM_QWEN3_GUEST_ENGRAM_CONTEXT_OP="$SIM_QWEN3_GUEST_ENGRAM_CONTEXT_OP"
export SIM_QWEN3_GUEST_ENGRAM_CONTEXT_CHUNK_ELEMS="$SIM_QWEN3_GUEST_ENGRAM_CONTEXT_CHUNK_ELEMS"
export SIM_QWEN3_GUEST_ENGRAM_STATE_REF="$SIM_QWEN3_GUEST_ENGRAM_STATE_REF"
export SIM_QWEN3_GUEST_ENGRAM_ROW_PREFETCH_REF="$SIM_QWEN3_GUEST_ENGRAM_ROW_PREFETCH_REF"
export SIM_UAPI_QWEN3_OBJECT_REGISTRY_DIR="$SIM_UAPI_QWEN3_OBJECT_REGISTRY_DIR"
export SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT="$SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT_GUEST"
export SIM_W5_FLASH_WEIGHT_CATALOG="$SIM_W5_FLASH_WEIGHT_CATALOG_GUEST"
export SIM_W5_MEMORY_SERVICE="$SIM_W5_MEMORY_SERVICE"
export SIM_W5_SERVING_REQUEST_ID="$SIM_W5_SERVING_REQUEST_ID"
export SIM_W5_SERVING_REQUESTS_FILE="$SIM_W5_SERVING_REQUESTS_FILE_GUEST"
export SIM_W5_SERVING_REQUEST_COUNT="$SIM_W5_SERVING_REQUEST_COUNT"
export SIM_W5_SERVING_DECODE_STEPS_TOTAL="$SIM_W5_SERVING_DECODE_STEPS_TOTAL"
export SIM_W5_SERVING_QUEUE="$SIM_W5_SERVING_QUEUE"
export SIM_W5_SERVING_INGRESS="$SIM_W5_SERVING_INGRESS"
export SIM_W5_TEST_REQUIRE_PREFIX_CACHE="$SIM_W5_TEST_REQUIRE_PREFIX_CACHE"
export SIM_W5_MEMORY_STORE="$SIM_W5_MEMORY_STORE"
export SIM_W5_MEMORY_OBJECT_STORE="$SIM_W5_MEMORY_OBJECT_STORE"
export SIM_W5_MEMORY_ENGRAM_STATE="$SIM_W5_MEMORY_ENGRAM_STATE"
export SIM_W5_MEMORY_REGISTRY_DIR="$SIM_W5_MEMORY_REGISTRY_DIR"
export SIM_W5_TEST_MEMORY_DECISION_STORE="$SIM_W5_TEST_MEMORY_DECISION_STORE"
export SIM_W5_TEST_MEMORY_SHORTPATH_LOOKUP_MODE="$SIM_W5_TEST_MEMORY_SHORTPATH_LOOKUP_MODE"
export SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND="$SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND"
export SIM_W5_TEST_MEMORY_SHORTPATH_DECISION_ID="$SIM_W5_TEST_MEMORY_SHORTPATH_DECISION_ID"
export SIM_W5_TEST_MEMORY_SHORTPATH_SUPPORT_ID="$SIM_W5_TEST_MEMORY_SHORTPATH_SUPPORT_ID"
export SIM_W5_TEST_MEMORY_SHORTPATH_ACTION="$SIM_W5_TEST_MEMORY_SHORTPATH_ACTION"
export SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_ID="$SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_ID"
export SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_START="$SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_START"
export SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_END="$SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_END"
export SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_KIND="$SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_KIND"
export SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_CHECKSUM="$SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_CHECKSUM"
export SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_REF="$SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_REF"
export SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_REF="$SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_REF"
export SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_COUNT="$SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_COUNT"
export SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_START="$SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_START"
export SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_END="$SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_END"
export SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_POSITION="$SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_POSITION"
export SIM_W5_TEST_MEMORY_SHORTPATH_PROOF_CHECKSUM="$SIM_W5_TEST_MEMORY_SHORTPATH_PROOF_CHECKSUM"
export SIM_W5_TEST_MEMORY_SHORTPATH_EXECUTE="$SIM_W5_TEST_MEMORY_SHORTPATH_EXECUTE"
export SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT="$SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT"
export SIM_W5_TEST_MEMORY_SHORTPATH_STREAM="$SIM_W5_TEST_MEMORY_SHORTPATH_STREAM"
export SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH="$SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH_GUEST"
export SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT="$SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT"
export SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH="$SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH_GUEST"
export SIM_W5_TEST_MEMORY_PREFETCH_PLAN_ID="$SIM_W5_TEST_MEMORY_PREFETCH_PLAN_ID"
export SIM_W5_TEST_MEMORY_PREFETCH_SCOPE="$SIM_W5_TEST_MEMORY_PREFETCH_SCOPE"
export SIM_W5_TEST_MEMORY_PREFETCH_TARGET_STEP_INDEX="$SIM_W5_TEST_MEMORY_PREFETCH_TARGET_STEP_INDEX"
export SIM_W5_TEST_MEMORY_PREFETCH_CHECKSUM="$SIM_W5_TEST_MEMORY_PREFETCH_CHECKSUM"
export SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_IDS="$SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_IDS"
export SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_CHECKSUMS="$SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_CHECKSUMS"
export SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_REFS="$SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_REFS"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_REUSE_PLAN_ID="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_REUSE_PLAN_ID"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_ACTION="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_ACTION"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_ID="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_ID"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_CHECKSUM="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_CHECKSUM"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_REF="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_REF"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_PROOF_CHECKSUM="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_PROOF_CHECKSUM"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_MATCHED_TOKENS="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_MATCHED_TOKENS"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_REPLAY_SUFFIX_TOKENS="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_REPLAY_SUFFIX_TOKENS"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_SERVICE_ADDR="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_SERVICE_ADDR"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH_GUEST"
export SIM_W5_TEST_MEMORY_GSVA_KV="$SIM_W5_TEST_MEMORY_GSVA_KV"
export SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH="$SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH"
export SIM_QWEN3_DECODE_ROUND_BARRIER_TIMEOUT_MS="$SIM_QWEN3_DECODE_ROUND_BARRIER_TIMEOUT_MS"
export SIM_QWEN3_RUNTIME_RANGE_WAIT_MS="$SIM_QWEN3_RUNTIME_RANGE_WAIT_MS"
export SIM_W4_UAPI_COMPLETION_TIMEOUT_MS="$SIM_W4_UAPI_COMPLETION_TIMEOUT_MS"
export SIM_W4_RESOURCE_ASSERTIONS="$SIM_W4_RESOURCE_ASSERTIONS"
export SIM_W5_TEST_MEMORY_RUNTIME_BOUNDARY_LOOKUP="$SIM_W5_TEST_MEMORY_RUNTIME_BOUNDARY_LOOKUP"
export SIM_W5_TEST_MEMORY_ONLINE_BOUNDARY_LOOKUP="$SIM_W5_TEST_MEMORY_ONLINE_BOUNDARY_LOOKUP"
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_LOOKUP="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_LOOKUP"
export SIM_W5_TEST_REQUIRE_PREFIX_CACHE="$SIM_W5_TEST_REQUIRE_PREFIX_CACHE"
export SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND="$SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND"
EOF

  # Also write a runner.sh next to env.sh. The run_app_wrapper baked into the
  # openEuler rootfs sources env.sh then execs runner.sh — the runner contains
  # the same dispatch logic as the busybox path's per-run initramfs runner
  # (node_role_from_ip from /proc/cmdline, then run_llm_infer_once / serving
  # queue handlers). This is needed because /bin/run_app in the rootfs uses
  # has_flag("linqu_llm_infer=1") on /proc/cmdline, and we don't put that flag
  # on the kernel cmdline for openEuler (it would conflict with systemd's own
  # cmdline parsing). The runner does its own dispatch.
  local env_dir
  env_dir="$(dirname "$env_sh")"
  local runner="$env_dir/runner.sh"
  cat >"$runner" <<EOF
#!/bin/sh
set -u

log() {
  echo "[w4guest8:openeuler] \$*"
}

cmdline_value() {
  local key="\$1"
  local arg
  for arg in \$(cat /proc/cmdline 2>/dev/null || true); do
    case "\$arg" in
      "\$key"=*)
        echo "\${arg#*=}"
        return 0
        ;;
    esac
  done
  return 1
}

enter_shell() {
  if [ -x /bin/sh ]; then
    exec /bin/sh
  fi
  return 1
}

node_role_from_ip() {
  case "\$1" in
    10.0.0.1) echo nodeA ;;
    10.0.0.2) echo nodeB ;;
    10.0.0.3) echo nodeC ;;
    10.0.0.4) echo nodeD ;;
    10.0.0.5) echo nodeE ;;
    10.0.0.6) echo nodeF ;;
    10.0.0.7) echo nodeG ;;
    10.0.0.8) echo nodeH ;;
    *) return 1 ;;
  esac
}

# configure_ipourma_network: bring ipourma0 up with the local IPv4 (from
# /proc/cmdline linqu_ipourma_ipv4) before linqu_ub_obmm_pool runs. The
# busybox /init path does this at init.c:2719 (configure_ipourma_network);
# openEuler's systemd init skips it because the pool binary calls
# set_ipv4_addr itself. Doing it here early lets the ipourma kernel
# driver's set_ip/set_route workqueues drain and ipourma_open_dev (IFF_UP)
# complete before the first HELLO packet flows, so early-sender HELLOs are
# not dropped by a not-yet-armed rx_jfc. See [[w5-openeuler-migration]].
configure_ipourma_network() {
  local local_ip="\$1"
  local ifname=""
  local i

  for i in \$(seq 1 60); do
    ifname="\$(ip -o link show | awk -F': ' '/ipourma[0-9]/ {print \$2; exit}' 2>/dev/null || true)"
    [ -n "\$ifname" ] && break
    sleep 0.5
  done
  if [ -z "\$ifname" ]; then
    log "FAIL: ipourma interface not found after 30s"
    return 1
  fi

  # Skip if address is already configured (idempotent re-runs).
  if ip -o addr show dev "\$ifname" 2>/dev/null | grep -q "inet \$local_ip/"; then
    log "ipourma already configured iface=\$ifname local=\$local_ip"
  else
    ip addr flush dev "\$ifname" 2>/dev/null || true
    ip addr add "\$local_ip/24" dev "\$ifname" 2>/dev/null || true
    log "ipourma addr add iface=\$ifname local=\$local_ip/24"
  fi
  ip link set "\$ifname" up 2>/dev/null || true
  sleep 1
  log "ipourma ready iface=\$ifname local=\$local_ip state=up"
  return 0
}

is_positive_uint() {
  case "\$1" in
    ""|0|*[!0-9]*)
      return 1
      ;;
  esac
  return 0
}

is_token_csv() {
  case "\$1" in
    ""|,*|*,|*,,*|*[!0-9,]*)
      return 1
      ;;
  esac
  return 0
}

reset_serving_request_env() {
  SIM_W5_RUN_ID="\$DEFAULT_SIM_W5_RUN_ID"
  SIM_W5_SERVING_REQUEST_ID=""
  SIM_QWEN3_GUEST_DECODE_STEPS="\$DEFAULT_SIM_QWEN3_GUEST_DECODE_STEPS"
  SIM_LLM_INFER_PROMPT_TOKEN_IDS="\$DEFAULT_SIM_LLM_INFER_PROMPT_TOKEN_IDS"
  SIM_QWEN3_SAMPLER_TOP_K="\$DEFAULT_SIM_QWEN3_SAMPLER_TOP_K"
  SIM_QWEN3_SAMPLER_TOP_P_MILLI="\$DEFAULT_SIM_QWEN3_SAMPLER_TOP_P_MILLI"
  SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI="\$DEFAULT_SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI"
  SIM_QWEN3_SAMPLER_SEED="\$DEFAULT_SIM_QWEN3_SAMPLER_SEED"
  SIM_W5_TEST_REQUIRE_PREFIX_CACHE="\$DEFAULT_SIM_W5_TEST_REQUIRE_PREFIX_CACHE"
}

apply_serving_request_line() {
  local line="\$1"
  local field key value

  reset_serving_request_env
  for field in \$line; do
    case "\$field" in
      \#*)
        break
        ;;
      *=*)
        key="\${field%%=*}"
        value="\${field#*=}"
        ;;
      *)
        log "FAIL: invalid serving request token token=\$field"
        return 1
        ;;
    esac
    case "\$key" in
      request_id)
        SIM_W5_SERVING_REQUEST_ID="\$value"
        ;;
      prompt_token_ids)
        SIM_LLM_INFER_PROMPT_TOKEN_IDS="\$value"
        ;;
      decode_steps)
        SIM_QWEN3_GUEST_DECODE_STEPS="\$value"
        ;;
      sampler_top_k)
        SIM_QWEN3_SAMPLER_TOP_K="\$value"
        ;;
      sampler_top_p_milli)
        SIM_QWEN3_SAMPLER_TOP_P_MILLI="\$value"
        ;;
      sampler_temperature_milli)
        SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI="\$value"
        ;;
      sampler_seed)
        SIM_QWEN3_SAMPLER_SEED="\$value"
        ;;
      prefix_cache_required)
        SIM_W5_TEST_REQUIRE_PREFIX_CACHE="\$value"
        ;;
      *)
        log "FAIL: unsupported serving request field key=\$key"
        return 1
        ;;
    esac
  done
  if [ -z "\$SIM_W5_SERVING_REQUEST_ID" ]; then
    log "FAIL: serving request missing request_id"
    return 1
  fi
  if ! is_token_csv "\$SIM_LLM_INFER_PROMPT_TOKEN_IDS"; then
    log "FAIL: serving request has invalid prompt_token_ids request_id=\$SIM_W5_SERVING_REQUEST_ID"
    return 1
  fi
  if ! is_positive_uint "\$SIM_QWEN3_GUEST_DECODE_STEPS"; then
    log "FAIL: serving request has invalid decode_steps request_id=\$SIM_W5_SERVING_REQUEST_ID value=\$SIM_QWEN3_GUEST_DECODE_STEPS"
    return 1
  fi
  case "\$SIM_W5_TEST_REQUIRE_PREFIX_CACHE" in
    0|1)
      ;;
    *)
      log "FAIL: serving request has invalid prefix_cache_required request_id=\$SIM_W5_SERVING_REQUEST_ID value=\$SIM_W5_TEST_REQUIRE_PREFIX_CACHE"
      return 1
      ;;
  esac
  export SIM_W5_SERVING_REQUEST_ID
  export SIM_LLM_INFER_PROMPT_TOKEN_IDS
  export SIM_QWEN3_GUEST_DECODE_STEPS
  export SIM_QWEN3_SAMPLER_TOP_K
  export SIM_QWEN3_SAMPLER_TOP_P_MILLI
  export SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI
  export SIM_QWEN3_SAMPLER_SEED
  export SIM_W5_TEST_REQUIRE_PREFIX_CACHE
  return 0
}

run_llm_infer_once() {
  local request_index="\${1:-0}"
  local request_step_base="\${2:-\$request_index}"
  local import_pa_bias_mb
  local rc

  import_pa_bias_mb=\$(((request_index + 2) * 4096))
  SIM_W5_SERVING_REQUEST_INDEX="\$request_index"
  SIM_W5_SERVING_DECODE_STEP_BASE="\$request_step_base"
  OBMM_POOL_IMPORT_PA_BIAS_MB="\$import_pa_bias_mb"
  SIM_MEM_SERVICE_IMPORT_PA_BIAS_MB="\$import_pa_bias_mb"
  export SIM_W5_SERVING_REQUEST_INDEX
  export SIM_W5_SERVING_DECODE_STEP_BASE
  export OBMM_POOL_IMPORT_PA_BIAS_MB
  export SIM_MEM_SERVICE_IMPORT_PA_BIAS_MB
  log "start step=0 \$LINQU_UB_ROLE local_ip=\$LINQU_UB_LOCAL_IP request_id=\${SIM_W5_SERVING_REQUEST_ID:-none} run_id=\${SIM_W5_RUN_ID:-none} request_index=\$request_index decode_step_base=\$request_step_base import_pa_bias_mb=\$import_pa_bias_mb"

  set +e
  /bin/linqu_llm_infer
  rc=\$?
  set -e

  if [ "\$rc" = "0" ]; then
    log "linqu_llm_infer completed \$LINQU_UB_ROLE request_id=\${SIM_W5_SERVING_REQUEST_ID:-none}"
    return 0
  fi
  log "FAIL: linqu_llm_infer failed \$LINQU_UB_ROLE request_id=\${SIM_W5_SERVING_REQUEST_ID:-none} rc=\$rc"
  return "\$rc"
}

publish_serving_request_line_to_workers() {
  local line="\$1"
  local request_index="\$2"

  if [ "\$SIM_W5_SERVING_INGRESS" != "nodeA" ] || [ "\$LINQU_UB_ROLE" != "nodeA" ]; then
    return 0
  fi
  log "serving_entry request_publish source=nodeA request_id=\$SIM_W5_SERVING_REQUEST_ID transport=obmm_spsc"
  if ! SIM_MEM_SERVICE_BOOTSTRAP_GENERATION=17 SIM_MEM_SERVICE_IMPORT_PA_BIAS_MB=4096 /bin/linqu_w5_serving_control publish --request-line "\$line" --request-index "\$request_index"; then
    log "FAIL: serving_entry request_publish_failed request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE"
    return 1
  fi
  log "serving_entry request_published source=nodeA request_id=\$SIM_W5_SERVING_REQUEST_ID transport=obmm_spsc"
  return 0
}

run_serving_requests_file() {
  local request_file="\$1"
  local line request_index request_step_base rc

  request_index=0
  request_step_base=0
  if [ ! -f "\$request_file" ]; then
    log "FAIL: serving request file missing path=\$request_file"
    return 1
  fi
  while IFS= read -r line || [ -n "\$line" ]; do
    case "\$line" in
      ""|\#*)
        continue
        ;;
    esac
    if ! apply_serving_request_line "\$line"; then
      return 1
    fi
    if ! publish_serving_request_line_to_workers "\$line" "\$request_index"; then
      return 1
    fi
    log "serving_entry request_start index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID entry=nodeA role=\$LINQU_UB_ROLE decode_steps=\$SIM_QWEN3_GUEST_DECODE_STEPS prompt_token_ids=\$SIM_LLM_INFER_PROMPT_TOKEN_IDS run_id=\$SIM_W5_RUN_ID"
    run_llm_infer_once "\$request_index" "\$request_step_base"
    rc=\$?
    if [ "\$rc" != "0" ]; then
      log "FAIL: serving_entry request_failed index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE rc=\$rc"
      return "\$rc"
    fi
    log "serving_entry request_done index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE"
    request_step_base=\$((request_step_base + SIM_QWEN3_GUEST_DECODE_STEPS))
    request_index=\$((request_index + 1))
  done < "\$request_file"
  if [ "\$request_index" = "0" ]; then
    log "FAIL: serving request file had no runnable requests path=\$request_file"
    return 1
  fi
  log "serving_entry completed requests=\$request_index role=\$LINQU_UB_ROLE"
  return 0
}

run_serving_stdin_queue() {
  local line request_index request_step_base rc

  request_index=0
  request_step_base=0
  log "serving_entry ready mode=serial-line role=\$LINQU_UB_ROLE entry=nodeA"
  while IFS= read -r line; do
    case "\$line" in
      ""|\#*)
        continue
        ;;
      __W5_SERVING_STOP__)
        log "serving_entry stop requests=\$request_index role=\$LINQU_UB_ROLE"
        return 0
        ;;
    esac
    if ! apply_serving_request_line "\$line"; then
      return 1
    fi
    if ! publish_serving_request_line_to_workers "\$line" "\$request_index"; then
      return 1
    fi
    log "serving_entry request_start index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID entry=nodeA role=\$LINQU_UB_ROLE decode_steps=\$SIM_QWEN3_GUEST_DECODE_STEPS prompt_token_ids=\$SIM_LLM_INFER_PROMPT_TOKEN_IDS run_id=\$SIM_W5_RUN_ID"
    run_llm_infer_once "\$request_index" "\$request_step_base"
    rc=\$?
    if [ "\$rc" != "0" ]; then
      log "FAIL: serving_entry request_failed index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE rc=\$rc"
      return "\$rc"
    fi
    log "serving_entry request_done index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE"
    request_step_base=\$((request_step_base + SIM_QWEN3_GUEST_DECODE_STEPS))
    request_index=\$((request_index + 1))
  done < /dev/ttyAMA0
  log "serving_entry queue_closed requests=\$request_index role=\$LINQU_UB_ROLE"
  return 0
}

run_serving_nodea_worker_queue() {
  local request_file
  local line
  local rc
  local request_index
  local request_step_base

  request_index=0
  request_step_base=0
  log "serving_entry ready mode=nodeA-worker role=\$LINQU_UB_ROLE entry=nodeA"
  while :; do
    request_file="/tmp/w5_serving_request.\$LINQU_UB_ROLE.\$request_index"
    rm -f "\$request_file"
    log "serving_entry worker_wait index=\$request_index role=\$LINQU_UB_ROLE source=nodeA transport=obmm_spsc"
    if ! SIM_MEM_SERVICE_BOOTSTRAP_GENERATION=17 SIM_MEM_SERVICE_IMPORT_PA_BIAS_MB=4096 /bin/linqu_w5_serving_control wait --source-node nodeA --request-index "\$request_index" --out "\$request_file"; then
      log "FAIL: serving_entry worker_wait_failed index=\$request_index role=\$LINQU_UB_ROLE source=nodeA"
      return 1
    fi
    if ! IFS= read -r line < "\$request_file"; then
      log "FAIL: serving_entry worker_request_missing index=\$request_index role=\$LINQU_UB_ROLE source=nodeA path=\$request_file"
      return 1
    fi
    if ! apply_serving_request_line "\$line"; then
      return 1
    fi
    log "serving_entry worker_received index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE source=nodeA transport=obmm_spsc decode_steps=\$SIM_QWEN3_GUEST_DECODE_STEPS prompt_token_ids=\$SIM_LLM_INFER_PROMPT_TOKEN_IDS"
    run_llm_infer_once "\$request_index" "\$request_step_base"
    rc=\$?
    if [ "\$rc" != "0" ]; then
      log "FAIL: serving_entry request_failed index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE rc=\$rc"
      return "\$rc"
    fi
    log "serving_entry request_done index=\$request_index request_id=\$SIM_W5_SERVING_REQUEST_ID role=\$LINQU_UB_ROLE"
    request_step_base=\$((request_step_base + SIM_QWEN3_GUEST_DECODE_STEPS))
    request_index=\$((request_index + 1))
  done
}

DEFAULT_SIM_W5_RUN_ID="\$SIM_W5_RUN_ID"
DEFAULT_SIM_QWEN3_GUEST_DECODE_STEPS="\$SIM_QWEN3_GUEST_DECODE_STEPS"
DEFAULT_SIM_LLM_INFER_PROMPT_TOKEN_IDS="\$SIM_LLM_INFER_PROMPT_TOKEN_IDS"
DEFAULT_SIM_QWEN3_SAMPLER_TOP_K="\$SIM_QWEN3_SAMPLER_TOP_K"
DEFAULT_SIM_QWEN3_SAMPLER_TOP_P_MILLI="\$SIM_QWEN3_SAMPLER_TOP_P_MILLI"
DEFAULT_SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI="\$SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI"
DEFAULT_SIM_QWEN3_SAMPLER_SEED="\$SIM_QWEN3_SAMPLER_SEED"
DEFAULT_SIM_W5_TEST_REQUIRE_PREFIX_CACHE="\$SIM_W5_TEST_REQUIRE_PREFIX_CACHE"
export SIM_W5_SERVING_BASE_RUN_ID="\$DEFAULT_SIM_W5_RUN_ID"

LINQU_UB_LOCAL_IP="\$(cmdline_value linqu_ipourma_ipv4 || true)"
if [ -z "\$LINQU_UB_LOCAL_IP" ]; then
  log "FAIL: missing linqu_ipourma_ipv4 on kernel cmdline"
  enter_shell
fi

LINQU_UB_ROLE="\$(node_role_from_ip "\$LINQU_UB_LOCAL_IP" || true)"
if [ -z "\$LINQU_UB_ROLE" ]; then
  log "FAIL: unknown linqu_ipourma_ipv4=\$LINQU_UB_LOCAL_IP"
  enter_shell
fi

export LINQU_UB_ROLE
export LINQU_UB_LOCAL_IP

configure_ipourma_network "\$LINQU_UB_LOCAL_IP" || log "WARN: configure_ipourma_network failed, pool binary will retry"

if [ "\$SIM_W5_SERVING_QUEUE" = "1" ]; then
  if [ "\$SIM_W5_SERVING_INGRESS" = "nodeA" ] && [ "\$LINQU_UB_ROLE" != "nodeA" ]; then
    run_serving_nodea_worker_queue
  else
    run_serving_stdin_queue
  fi
elif [ -n "\$SIM_W5_SERVING_REQUESTS_FILE" ]; then
  run_serving_requests_file "\$SIM_W5_SERVING_REQUESTS_FILE"
else
  run_llm_infer_once
fi

log "entering shell after w4 guest runner"
enter_shell
EOF
  chmod +x "$runner"
}

build_w4_initramfs() {
  local base_initramfs="${INITRAMFS_IMAGE:-$OUT_DIR/initramfs.cpio.gz}"

  trace "prepare: build per-run initramfs image=$RUN_INITRAMFS_IMAGE"
  ensure_ub_guest_artifacts "$ROOT_DIR" "$OUT_DIR/Image" "$base_initramfs" || return 1
  rm -rf "$RUN_INITRAMFS_DIR" "$RUN_INITRAMFS_IMAGE"
  mkdir -p "$RUN_INITRAMFS_DIR"
  (
    cd "$RUN_INITRAMFS_DIR"
    gzip -dc "$base_initramfs" | cpio -id --quiet
  )
  stage_qwen3_object_service_snapshot || return 1
  stage_flash_weight_catalog || return 1
  stage_w5_memory_shortpath_stream || return 1
  stage_w5_memory_shortpath_kv_stream || return 1
  stage_w5_memory_prefix_cache_kv_stream || return 1
  stage_w5_serving_requests_file || return 1
  stage_model_direct_token_table || return 1
  stage_deepseek_history_checkpoint || return 1
  if [[ "$SIM_W5_UFLOW_POLICY" == 1 ]]; then
    local policy_root="${UFLOW_ROOT:-${ROOT_DIR:h:h:h}/UFlow}"
    local policy_bin="${UFLOW_POLICY_BIN:-}"
    if [[ -z "$policy_bin" && "$(uname -sm)" == "Linux aarch64" &&
          -f "$policy_root/Cargo.toml" ]]; then
      (cd "$policy_root" && cargo rustc --locked --release -p uf-ub-sim-agent \
        --bin uf-policy --target-dir "$OUT_DIR/uflow" -- -C target-feature=+crt-static) || return 1
      policy_bin="$OUT_DIR/uflow/release/uf-policy"
    fi
    if [[ ! -x "$policy_bin" ]]; then
      trace "FAIL: set UFLOW_ROOT or supply a static AArch64 UFLOW_POLICY_BIN"
      return 1
    fi
    install -m 755 "$policy_bin" "$RUN_INITRAMFS_DIR/bin/uf-policy" || return 1
  fi
  write_w4_initramfs_runner || return 1
  (
    cd "$RUN_INITRAMFS_DIR"
    find . -print | cpio -o -H newc --quiet | gzip -9 > "$RUN_INITRAMFS_IMAGE"
  )
}

write_w5_openEuler_systemd_unit() {
  # $1 = target dir (…/etc/systemd/system); replace the canonical guest unit
  # so an image carrying the legacy launcher cannot start run_app a second time.
  local unit_dir="$1"
  cat > "$unit_dir/linqu-w5-guest.service" <<'UNIT'
[Unit]
Description=UB SIM W5 guest runner (openEuler engine)
After=network.target

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=0
ExecStartPre=-/usr/bin/systemctl stop firewalld
StandardOutput=tty
StandardError=tty
TTYPath=/dev/ttyAMA0
ExecStart=/bin/busybox sh /bin/run_app

[Install]
WantedBy=multi-user.target
UNIT
}

build_w4_openEuler_initramfs() {
  local base_initramfs="${INITRAMFS_IMAGE:-$OUT_DIR/initramfs.cpio.gz}"
  local overlay_dir

  trace "prepare: build per-run openEuler initramfs image=$RUN_INITRAMFS_IMAGE"
  ensure_ub_guest_artifacts "$ROOT_DIR" "$OUT_DIR/Image" "$base_initramfs"
  oe_ensure_lvm2_staging "$SIM_W5_OE_DISK_IMAGE" || return 1
  rm -rf "$RUN_INITRAMFS_DIR" "$RUN_INITRAMFS_IMAGE"
  mkdir -p "$RUN_INITRAMFS_DIR"
  (
    cd "$RUN_INITRAMFS_DIR"
    gzip -dc "$base_initramfs" | cpio -id --quiet
  )
  if [[ -n "${SIM_W5_PYPTO_WORKER:-}" ]]; then
    if [[ "$SIM_UAPI_W5_PROFILE" == qwen3_8_27b_pypto ]]; then
      validate_w5_profile_runtime || return 1
      if [[ "$SIM_W5_PYPTO_WORKER" != "${SIM_GUEST_WORKSPACE:-}/serving-rank/pypto-serving" ||
            ! -x "$SIM_W5_PYPTO_WORKER" || ! -s "$SIM_GUEST_WORKSPACE/jobs/nodeH.json" ||
            ! -s "$SIM_GUEST_WORKSPACE/runtime.env" || ! -s "$SIM_GUEST_WORKSPACE/lib/libw5_qwen38_stage.so" ]]; then
        trace "FAIL: incomplete Qwen3.8 PP8 workspace"
        return 1
      fi
    elif [[ "$SIM_W5_MANAGED_SERVING" != 1 || "$SIM_W5_MODEL_IO" != bulk ||
            "$SIM_UAPI_W5_PROFILE" != qwen3_14b_decode ||
            "${SIM_W5_PYPTO_WORKER}" != "${SIM_GUEST_WORKSPACE:-}/pypto-worker" ||
            ! -x "$SIM_W5_PYPTO_WORKER" || ! -s "${SIM_GUEST_WORKSPACE:-}/w5-worker.json" ]]; then
      trace "FAIL: PyPTO needs managed bulk Qwen3-14B and a workspace containing pypto-worker and w5-worker.json"
      return 1
    fi
  fi
  stage_qwen3_object_service_snapshot || return 1
  stage_flash_weight_catalog || return 1
  stage_w5_memory_shortpath_stream || return 1
  stage_w5_memory_shortpath_kv_stream || return 1
  stage_w5_memory_prefix_cache_kv_stream || return 1
  stage_w5_serving_requests_file || return 1
  stage_model_direct_token_table || return 1
  stage_deepseek_history_checkpoint || return 1
  write_w4_initramfs_runner || return 1
  # openEuler boot half: /init becomes init_switch_root; add LVM2 userland and
  # the UB modules that ship as =m on top of the unpacked base tree.
  oe_build_boot_skeleton "$ROOT_DIR" "$RUN_INITRAMFS_DIR/bin/busybox" "$RUN_INITRAMFS_DIR" || return 1
  # Root overlay deployed by init_switch_root before systemd mounts /tmp.
  # Model token tables must live outside /tmp to survive that mount.
  overlay_dir="$RUN_INITRAMFS_DIR/ub_root_overlay"
  mkdir -p "$overlay_dir/bin" "$overlay_dir/tmp" \
    "$overlay_dir/lib/modules" \
    "$overlay_dir/etc/systemd/system/multi-user.target.wants"
  cp -a "$RUN_INITRAMFS_DIR/bin/busybox" "$overlay_dir/bin/busybox"
  ln -sf busybox "$overlay_dir/bin/insmod"
  if [[ -f "$RUN_INITRAMFS_DIR/lib/modules/linqu_ub_drv.ko" ]]; then
    cp -a "$RUN_INITRAMFS_DIR/lib/modules/linqu_ub_drv.ko" \
      "$overlay_dir/lib/modules/linqu_ub_drv.ko"
  else
    echo "[w4guest8] FAIL: openEuler managed serving requires linqu_ub_drv.ko" >&2
    return 1
  fi
  for app_bin in "$RUN_INITRAMFS_DIR"/bin/linqu_*; do
    [[ -f "$app_bin" ]] || continue
    cp -a "$app_bin" "$overlay_dir/bin/"
  done
  if [[ -n "${SIM_W5_PYPTO_WORKER:-}" ]]; then
    local cc
    cc="$(detect_aarch64_linux_cc)"
    if [[ -z "$cc" ]]; then
      trace "FAIL: an AArch64 Linux compiler is required for the W5 rank library"
      return 1
    fi
    mkdir -p "$overlay_dir/opt/ub_sim"
    make -C "$ROOT_DIR/apps/llm_infer" CC="$cc" \
      MEM_SERVICE_ROOT="${MEM_SERVICE_ROOT:-$ROOT_DIR/../../mem_service}" \
      W5_RANK_LIBRARY="$overlay_dir/opt/ub_sim/libw5_pypto_rank.so" w5-pypto-rank || return 1
  fi
  cp -a "$RUN_INITRAMFS_DIR/bin/run_app" "$overlay_dir/bin/run_app"
  cp -a "$RUN_INITRAMFS_DIR/tmp/." "$overlay_dir/tmp/" 2>/dev/null || true
  if [[ -d "$RUN_INITRAMFS_DIR/opt/ub_sim/deepseek_history" ]]; then
    mkdir -p "$overlay_dir/opt/ub_sim" || return 1
    cp -a "$RUN_INITRAMFS_DIR/opt/ub_sim/deepseek_history" \
      "$overlay_dir/opt/ub_sim/" || return 1
  fi
  for token_table in qwen3_pto_token_table.bin deepseek_v4_flash_pto_token_table.bin; do
    if [[ -f "$RUN_INITRAMFS_DIR/tmp/$token_table" ]]; then
      mkdir -p "$overlay_dir/opt/ub_sim"
      cp -a "$RUN_INITRAMFS_DIR/tmp/$token_table" \
        "$overlay_dir/opt/ub_sim/$token_table" || return 1
    fi
  done
  write_w5_openEuler_systemd_unit "$overlay_dir/etc/systemd/system"
  ln -s ../linqu-w5-guest.service \
    "$overlay_dir/etc/systemd/system/multi-user.target.wants/linqu-w5-guest.service"
  trace "prepare: openEuler root overlay staged dir=$overlay_dir disk=$SIM_W5_OE_DISK_IMAGE"
  (
    cd "$RUN_INITRAMFS_DIR"
    find . -print | cpio -o -H newc --quiet | gzip -9 > "$RUN_INITRAMFS_IMAGE"
  )
}

append_run_artifact_cleanup() {
  if [[ -n "${CLEANUP_SCRIPT:-}" && -f "$CLEANUP_SCRIPT" ]]; then
    cat >> "$CLEANUP_SCRIPT" <<EOF
rm -rf '$RUN_INITRAMFS_DIR'
rm -f '$RUN_INITRAMFS_IMAGE'
EOF
  fi
}

validate_owner_observed() {
  local node_id="$1"
  local log_file="$2"
  local owner_idx="$3"
  local owner_role="$4"

  assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage db_service_cluster_observe owner=node${owner_idx} kind=prefix_group key=request/w4-${owner_role}-request-0/prefix-group/${owner_role}-group-0 group=${owner_role}-group-0 members=2 state=reloaded version=[0-9]+" "$node_id saw ${owner_role} group" || return 1
  assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage db_service_cluster_observe owner=node${owner_idx} kind=request_prefix key=request/w4-${owner_role}-request-0/prefix/${owner_role}-prefix-0 version=[0-9]+" "$node_id saw ${owner_role} prefix" || return 1
  assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage db_service_cluster_observe owner=node${owner_idx} kind=block_meta key=block/w4-${owner_role}-block-0 state=hot version=[0-9]+" "$node_id saw ${owner_role} block0" || return 1
  assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage db_service_cluster_observe owner=node${owner_idx} kind=block_meta key=block/w4-${owner_role}-block-1 state=reloaded version=[0-9]+" "$node_id saw ${owner_role} block1" || return 1
}

qwen3_engram_context_refs_configured() {
  [[ -n "$SIM_QWEN3_GUEST_ENGRAM_STATE_REF" ]]
}

qwen3_engram_context_op_enabled() {
  [[ -n "$SIM_QWEN3_GUEST_ENGRAM_CONTEXT_OP" &&
    "$SIM_QWEN3_GUEST_ENGRAM_CONTEXT_OP" != "disabled" &&
    "$SIM_QWEN3_GUEST_ENGRAM_CONTEXT_OP" != "none" ]]
}

w5_shortpath_execute_enabled() {
  case "${SIM_W5_TEST_MEMORY_SHORTPATH_EXECUTE:-0}" in
    1|true|TRUE|yes|YES)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

w5_shortpath_execution_armed() {
  if ! w5_shortpath_execute_enabled; then
    return 1
  fi
  if [[ "${SIM_W5_TEST_MEMORY_SHORTPATH_ACTION:-}" != "jump-to-terminal" ]]; then
    return 1
  fi
  if [[ -n "${SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_REF:-}" ||
        -n "${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_REF:-}" ||
        -n "${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM:-}" ||
        -n "${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH:-}" ]]; then
    return 0
  fi
  return 1
}

runtime_boundary_lookup_produces_store_after_guest() {
  case "${SIM_W5_TEST_MEMORY_RUNTIME_BOUNDARY_LOOKUP:-0}" in
    1|true|TRUE|yes|YES)
      if ! w5_shortpath_execution_armed; then
        return 0
      fi
      ;;
  esac
  return 1
}

validate_qwen3_engram_context_refs() {
  if [[ "$SIM_QWEN3_GUEST_ENGRAM" != "1" ]] || ! qwen3_engram_context_op_enabled; then
    return 0
  fi
  if [[ -n "$SIM_QWEN3_GUEST_ENGRAM_CONTEXT_TABLE_REF" ||
        -n "$SIM_QWEN3_GUEST_ENGRAM_CONTEXT_INDICES_REF" ||
        -n "$SIM_QWEN3_GUEST_ENGRAM_CONTEXT_GATE_WEIGHT_REF" ]]; then
    trace "FAIL: qwen3 engram context component refs are not a real W5 entrypoint hint=materialize Lingqu Memory Service context objects and export SIM_QWEN3_GUEST_ENGRAM_STATE_REF only"
    return 1
  fi
  if ! qwen3_engram_context_refs_configured; then
    trace "FAIL: qwen3 engram context op requires EngramStateObjectRef context_op=$SIM_QWEN3_GUEST_ENGRAM_CONTEXT_OP hint=materialize Lingqu Memory Service context objects and export SIM_QWEN3_GUEST_ENGRAM_STATE_REF"
    return 1
  fi
  return 0
}

validate_w5_engram_context_summary() {
  if ! qwen3_engram_context_refs_configured; then
    return 0
  fi
  if [[ ! -f "$RUN_SUMMARY_FILE" ]]; then
    trace "FAIL: qwen3 engram context object-ref summary missing path=$RUN_SUMMARY_FILE"
    return 1
  fi
  if ! log_matches "engram_context_summary: records=[1-9][0-9]* steps=${SIM_QWEN3_GUEST_DECODE_STEPS}/${SIM_QWEN3_GUEST_DECODE_STEPS} modes=[^ ]*object-ref" "$RUN_SUMMARY_FILE"; then
    trace "FAIL: qwen3 engram context summary missing object-ref mode path=$RUN_SUMMARY_FILE"
    return 1
  fi
  return 0
}

validate_w5_boundary_observation_summary() {
  local idle_expected
  local node_id
  local stale_summary_pattern

  if [[ -z "$SIM_UAPI_W5_PROFILE" ]]; then
    return 0
  fi
  if is_deepseek_v4_flash_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
    return 0
  fi
  if [[ "$SIM_W5_MANAGED_SERVING" == "1" ]]; then
    return 0
  fi
  if [[ ! -f "$RUN_SUMMARY_FILE" ]]; then
    trace "FAIL: W5 boundary observation summary missing path=$RUN_SUMMARY_FILE"
    return 1
  fi
  if w5_shortpath_execution_armed; then
    idle_expected=$((SIM_QWEN3_GUEST_DECODE_STEPS * (${#NODE_IDS[@]} - 1)))
    stale_summary_pattern="timing_node: node=node[BCDEFGH] steps=0/${SIM_QWEN3_GUEST_DECODE_STEPS} status=missing|handoff_node: node=node[BCDEFGH] steps=0/${SIM_QWEN3_GUEST_DECODE_STEPS} status=missing|model_range_kv_state_lazy_fallback|fallback=runtime_forward_metadata|w5_shortpath_decision:|payload_bytes=[0-9]+,[0-9]+|checksums=0x|obmm_pool: unavailable"
    if log_matches "memory_service_summary: .*qwen3_w5_memory_shortpath_commit:${SIM_QWEN3_GUEST_DECODE_STEPS}(,| )" "$RUN_SUMMARY_FILE" &&
      log_matches "memory_service_summary: .*qwen3_w5_memory_terminal_logits_selected:${SIM_QWEN3_GUEST_DECODE_STEPS}(,| )" "$RUN_SUMMARY_FILE" &&
      log_matches "memory_service_summary: .*lookup_hits=${SIM_QWEN3_GUEST_DECODE_STEPS}( |$)" "$RUN_SUMMARY_FILE" &&
      log_matches "memory_service_summary: .*actions=jump-to-terminal .*artifact_kinds=logits" "$RUN_SUMMARY_FILE" &&
      ! log_matches "memory_service_summary: .*shortpath_ids=none" "$RUN_SUMMARY_FILE" &&
      ! log_matches "memory_service_summary: .*support_ids=none" "$RUN_SUMMARY_FILE" &&
      ! log_matches "memory_service_summary: .*artifact_kinds=none" "$RUN_SUMMARY_FILE"; then
      if ! log_matches "summary: .*worker_timing_records=${SIM_QWEN3_GUEST_DECODE_STEPS} .*idle_timing_records=${idle_expected}" "$RUN_SUMMARY_FILE"; then
        trace "FAIL: W5 shortpath timing record counts are incomplete expected_active=${SIM_QWEN3_GUEST_DECODE_STEPS} expected_idle=${idle_expected} path=$RUN_SUMMARY_FILE"
        return 1
      fi
      for node_id in "${NODE_IDS[@]:1}"; do
        if ! log_matches "timing_node: node=${node_id} steps=0/${SIM_QWEN3_GUEST_DECODE_STEPS} idle_steps=${SIM_QWEN3_GUEST_DECODE_STEPS}/${SIM_QWEN3_GUEST_DECODE_STEPS} .*status=idle_no_work_item" "$RUN_SUMMARY_FILE"; then
          trace "FAIL: W5 shortpath downstream timing is not idle-only node=$node_id path=$RUN_SUMMARY_FILE"
          return 1
        fi
        if ! log_matches "handoff_node: node=${node_id} steps=0/${SIM_QWEN3_GUEST_DECODE_STEPS} idle_steps=${SIM_QWEN3_GUEST_DECODE_STEPS}/${SIM_QWEN3_GUEST_DECODE_STEPS} .*status=idle_no_work_item" "$RUN_SUMMARY_FILE"; then
          trace "FAIL: W5 shortpath downstream handoff is not idle-only node=$node_id path=$RUN_SUMMARY_FILE"
          return 1
        fi
      done
      if ! log_matches "obmm_pool: not_observed reason=no_obmm_pool_usage_records active_worker_records=${SIM_QWEN3_GUEST_DECODE_STEPS} idle_worker_records=${idle_expected}" "$RUN_SUMMARY_FILE"; then
        trace "FAIL: W5 shortpath pool usage summary is ambiguous path=$RUN_SUMMARY_FILE"
        return 1
      fi
      if ! log_matches "guest_worker_shortpath_summary: action=jump-to-terminal boundary_hits=${SIM_QWEN3_GUEST_DECODE_STEPS} terminal_selects=${SIM_QWEN3_GUEST_DECODE_STEPS} expected_hits=${SIM_QWEN3_GUEST_DECODE_STEPS} actual_range_forwards=${SIM_QWEN3_GUEST_DECODE_STEPS} actual_runtime_inputs=$((SIM_QWEN3_GUEST_DECODE_STEPS - 1)) actual_runtime_outputs=0 shortpath_no_dispatch=${idle_expected} shortpath_terminal_commits=${idle_expected} shortpath_publish_hidden_zero=${SIM_QWEN3_GUEST_DECODE_STEPS} full_pipeline_range_forwards=$((SIM_QWEN3_GUEST_DECODE_STEPS * ${#NODE_IDS[@]})) full_pipeline_runtime_inputs=$((SIM_QWEN3_GUEST_DECODE_STEPS * ${#NODE_IDS[@]} - 1)) full_pipeline_runtime_outputs=$((SIM_QWEN3_GUEST_DECODE_STEPS * ${#NODE_IDS[@]}))" "$RUN_SUMMARY_FILE"; then
        trace "FAIL: W5 shortpath worker summary does not prove reduced range pipeline path=$RUN_SUMMARY_FILE"
        return 1
      fi
      if log_matches "$stale_summary_pattern" "$RUN_SUMMARY_FILE"; then
        trace "FAIL: W5 shortpath summary contains stale fallback/missing/ambiguous markers path=$RUN_SUMMARY_FILE"
        return 1
      fi
      return 0
    fi
    trace "FAIL: W5 shortpath execution summary incomplete or unauditable expected_steps=$SIM_QWEN3_GUEST_DECODE_STEPS path=$RUN_SUMMARY_FILE"
    return 1
  fi
  if ! log_matches "memory_boundary_observation_summary: records=[1-9][0-9]* steps=${SIM_QWEN3_GUEST_DECODE_STEPS}/${SIM_QWEN3_GUEST_DECODE_STEPS} .*source=w5_guest_range_exit hidden_backend=obmm_shmem" "$RUN_SUMMARY_FILE"; then
    trace "FAIL: W5 boundary observation summary incomplete path=$RUN_SUMMARY_FILE"
    return 1
  fi
  if ! log_matches "memory_boundary_observation: phase=range_exit observation_id=boundary-observation/${RUN_ID_BASE}/step[0-9]+/node[1-7] .*backing=obmm_shmem metadata=lingqu_object_service .*status=ok" "$RUN_SUMMARY_FILE"; then
    trace "FAIL: W5 boundary observation ids missing guest run id run_id=$RUN_ID_BASE path=$RUN_SUMMARY_FILE"
    return 1
  fi
  return 0
}

file_size_bytes() {
  local path="$1"
  local -A file_stat

  zmodload zsh/stat
  zstat -H file_stat +size -- "$path"
  printf '%s\n' "$file_stat[size]"
}

validate_w5_artifact_file_size() {
  local path="$1"
  local label="$2"
  local max_bytes="$3"
  local required="${4:-1}"
  local bytes

  if [[ -z "$path" ]]; then
    return 0
  fi
  if [[ ! -f "$path" ]]; then
    if [[ "$required" != "1" ]]; then
      trace "W5 artifact size skipped label=$label reason=not_materialized_yet path=$path"
      return 0
    fi
    trace "FAIL: W5 artifact size check missing label=$label path=$path"
    return 1
  fi
  bytes="$(file_size_bytes "$path")"
  if (( bytes > max_bytes )); then
    trace "FAIL: W5 artifact size too large label=$label bytes=$bytes max_bytes=$max_bytes path=$path"
    return 1
  fi
  trace "W5 artifact size ok label=$label bytes=$bytes max_bytes=$max_bytes path=$path"
  return 0
}

compute_w5_object_store_bin_max_bytes() {
  local base_bytes="${1:-268435456}"
  local steps="${SIM_QWEN3_GUEST_DECODE_STEPS:-0}"
  local per_step_bytes=$((24 * 1024 * 1024))
  local step_budget

  if ! [[ "$steps" == <-> ]]; then
    steps=0
  fi
  step_budget=$((steps * per_step_bytes))
  if (( step_budget > base_bytes )); then
    printf '%s\n' "$step_budget"
    return 0
  fi
  printf '%s\n' "$base_bytes"
}

validate_w5_artifact_sizes() {
  local object_json="${SIM_W5_MEMORY_OBJECT_STORE:-}"
  local object_bin=""
  local memory_json="${SIM_W5_MEMORY_STORE:-}"
  local memory_bin=""
  local registry_dir="${SIM_W5_MEMORY_REGISTRY_DIR:-${SIM_UAPI_QWEN3_OBJECT_REGISTRY_DIR:-}}"
  local shortpath_stream="${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH:-}"
  local shortpath_kv_stream="${SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH:-}"
  local prefix_cache_kv_stream="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH:-}"
  local max_memory_json="${SIM_W5_TEST_MAX_MEMORY_STORE_JSON_BYTES:-16777216}"
  local max_object_json="${SIM_W5_TEST_MAX_OBJECT_STORE_JSON_BYTES:-8388608}"
  local max_object_bin="${SIM_W5_TEST_MAX_OBJECT_STORE_BIN_BYTES:-268435456}"
  local max_shortpath_stream="${SIM_W5_TEST_MAX_SHORTPATH_STREAM_BYTES:-1048576}"
  local max_shortpath_kv_stream="${SIM_W5_TEST_MAX_SHORTPATH_KV_STREAM_BYTES:-1048576}"
  local max_prefix_cache_kv_stream="${SIM_W5_TEST_MAX_PREFIX_CACHE_KV_STREAM_BYTES:-1048576}"
  local store_required=1
  local shortpath_required=0
  local prefix_cache_required=0

  max_object_bin="$(compute_w5_object_store_bin_max_bytes "$max_object_bin")"

  if runtime_boundary_lookup_produces_store_after_guest; then
    store_required=0
  fi
  if [[ -z "$SIM_UAPI_W5_PROFILE" ]]; then
    return 0
  fi
  if is_deepseek_v4_flash_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
    validate_w5_artifact_file_size \
      "${SIM_W5_FLASH_WEIGHT_CATALOG:-}" \
      "flash_weight_catalog" \
      67108864 \
      1 || return 1
    return 0
  fi
  if [[ "$SIM_W5_MANAGED_SERVING" == "1" ]]; then
    return 0
  fi
  if [[ -n "${SIM_QWEN3_GUEST_ENGRAM_STATE_REF:-}" ]]; then
    shortpath_required=0
  fi
  if [[ "$SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT" == *.json && ( -z "$object_json" || ! -f "$object_json" ) ]]; then
    object_json="$SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT"
  fi
  if [[ -n "$object_json" ]]; then
    if [[ "$object_json" == *.json ]]; then
      object_bin="${object_json%.json}.bin"
    else
      object_bin="${object_json}.bin"
    fi
  fi
  if [[ -n "$memory_json" ]]; then
    if [[ "$memory_json" == *.json ]]; then
      memory_bin="${memory_json%.json}.bin"
    else
      memory_bin="${memory_json}.bin"
    fi
  fi
  if [[ -n "$registry_dir" && ( -z "$shortpath_stream" || "$shortpath_stream" == /tmp/* || ! -f "$shortpath_stream" ) ]]; then
    shortpath_stream="$registry_dir/w5_memory_shortpath_stream.txt"
  fi
  if [[ -n "$registry_dir" && ( -z "$shortpath_kv_stream" || "$shortpath_kv_stream" == /tmp/* || ! -f "$shortpath_kv_stream" ) ]]; then
    shortpath_kv_stream="$registry_dir/w5_memory_shortpath_kv_stream.txt"
  fi
  if [[ -n "$registry_dir" && ( -z "$prefix_cache_kv_stream" || "$prefix_cache_kv_stream" == /tmp/* || ! -f "$prefix_cache_kv_stream" ) ]]; then
    prefix_cache_kv_stream="$registry_dir/w5_memory_prefix_cache_kv_stream.txt"
  fi
  if [[ -z "${SIM_QWEN3_GUEST_ENGRAM_STATE_REF:-}" && ( -n "${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH:-}" || -n "${SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH:-}" ) ]]; then
    shortpath_required="$store_required"
  fi
  if [[ -n "${SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH:-}" ]]; then
    prefix_cache_required="$store_required"
  fi

  validate_w5_artifact_file_size "$memory_json" "memory_store_json" "$max_memory_json" "$store_required" || return 1
  validate_w5_artifact_file_size "$memory_bin" "memory_store_bin" "$max_object_bin" "0" || return 1
  validate_w5_artifact_file_size "$object_json" "object_store_json" "$max_object_json" "$store_required" || return 1
  validate_w5_artifact_file_size "$object_bin" "object_store_bin" "$max_object_bin" "$store_required" || return 1
  validate_w5_artifact_file_size "$shortpath_stream" "shortpath_stream" "$max_shortpath_stream" "$shortpath_required" || return 1
  validate_w5_artifact_file_size "$shortpath_kv_stream" "shortpath_kv_stream" "$max_shortpath_kv_stream" "$shortpath_required" || return 1
  validate_w5_artifact_file_size "$prefix_cache_kv_stream" "prefix_cache_kv_stream" "$max_prefix_cache_kv_stream" "$prefix_cache_required" || return 1
  return 0
}

emit_w5_inference_run_report() {
  local line
  local -a report_flags=()
  local report_parser="$SCRIPT_DIR/w5_inference_run_report.py"
  if [[ "$SIM_UAPI_W5_PROFILE" == qwen3_8_27b_pypto ]]; then
    [[ -s "$RUN_DIR/qwen38-pp8-evidence.json" ]] || return 1
    trace "report: $RUN_DIR/qwen38-pp8-evidence.json"
    return 0
  fi

  if [[ -z "$SIM_UAPI_W5_PROFILE" ]]; then
    return 0
  fi
  if [[ ! -x "$report_parser" ]]; then
    trace "FAIL: W5 inference run report parser missing path=$report_parser"
    return 1
  fi
  if [[ ! -f "$RUN_SUMMARY_FILE" ]]; then
    trace "FAIL: W5 inference run report summary missing path=$RUN_SUMMARY_FILE"
    return 1
  fi
  case "${SIM_W5_TEST_REQUIRE_PREFIX_CACHE}" in
    1|true|TRUE|yes|YES)
      report_flags+=(--require-prefix-cache)
      ;;
  esac
  if ! python3 "$report_parser" "${report_flags[@]}" "$RUN_SUMMARY_FILE" | while IFS= read -r line; do
    trace "$line"
  done; then
    trace "FAIL: W5 inference run report validation failed path=$RUN_SUMMARY_FILE"
    return 1
  fi
  return 0
}

run_w5_artifact_size_validation_cli() {
  if (( $# != 0 )); then
    echo "--validate-w5-artifact-sizes-only does not accept positional arguments" >&2
    return 2
  fi

  mkdir -p "${TRACE_FILE:h}"
  : > "$TRACE_FILE"
  validate_w5_artifact_sizes
}

validate_node_log() {
  local node_id="$1"
  local log_file="$2"
  local qemu_log="$RUN_DIR/${node_id}_qemu.log"
  local expected_dispatch_word="0x41a0000041a00000"
  local engram_candidates_owner_node="$SIM_W5_CLUSTER_NODE_COUNT"
  local terminal_publish_node="$SIM_W5_CLUSTER_NODE_COUNT"
  local idx owner_role
  local remote_idx pto_tiles pto_dispatches pto_loads pto_formula_pattern

  if [[ "$SIM_UAPI_W4_CHIPBACKEND_PROFILE" == "host_matmul" ]]; then
    expected_dispatch_word="0x3f8000003f800000"
  elif is_qwen3_dense_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
    expected_dispatch_word="0x[0-9a-f]+"
  elif is_deepseek_v4_flash_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
    expected_dispatch_word="0x0000000000000000"
  fi
  idx="$(node_index "$node_id")"
  remote_idx=$((idx % SIM_W5_CLUSTER_NODE_COUNT + 1))

  if [[ "$SIM_W5_MANAGED_SERVING" == "1" ]]; then
    local expected_managed_steps="${SIM_W5_SERVING_DECODE_STEPS_TOTAL:-$SIM_QWEN3_GUEST_DECODE_STEPS}"
    if [[ "$SIM_W5_UFLOW_POLICY" == 1 ]]; then
      assert_log_count "$log_file" "^UFLOW_ADMISSION control=mem_service providers=$SIM_W5_CLUSTER_NODE_COUNT epoch=[1-9][0-9]* base=$SIM_W5_MANAGED_PROVIDER_INCARNATION_BASE queries=1" 1 "$node_id policy admission" || return 1
    fi

    assert_log_has "$log_file" "\\[w4guest8:initramfs\\] managed_service ready node=$((idx - 1)) .*allocation_policy=node-partitioned-kernel-probed" "$node_id managed service readiness" || return 1
    if [[ "$SIM_UAPI_W5_PROFILE" == qwen3_8_27b_pypto ]]; then
      local reads='[1-9][0-9]*' step
      (( idx == 1 )) && reads=0
      assert_log_has "$log_file" "stage qwen38_pp8_open node=$idx layers=\\[$((8*(idx-1))),$((8*idx))\\) nodes=8 control=mem_service data=obmm status=ok" "$node_id stage mapping" || return 1
      for ((step=0; step<expected_managed_steps; step++)); do
        assert_log_count "$log_file" "stage qwen38_pp8_published node=$idx step=$step layers=\\[$((8*(idx-1))),$((8*idx))\\) hidden_bytes=[1-9][0-9]* tload_reads=$reads tload_bytes=$reads terminal=$((idx==8)) .*status=ok" 1 "$node_id step $step" || return 1
      done
      assert_log_count "$log_file" "stage w5_managed_request_cleanup node=$idx steps=$expected_managed_steps allocations=$((8*expected_managed_steps)) .*live_objects=0 backing_bytes=0 address_bytes=0 export_mappings=0 import_mappings=0 live_refs=0 in_flight=0 quarantined_objects=0 quarantined_bytes=0 status=ok" 1 "$node_id cleanup" || return 1
      return 0
    fi
    if [[ "$SIM_W5_MODEL_IO" == "direct" ]]; then
      local direct_callable=3
      local direct_dispatch_path="mem_service_managed_callable3_direct"
      if is_deepseek_v4_flash_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
        direct_callable=5
        direct_dispatch_path="mem_service_managed_callable5_direct"
      fi
      assert_log_has "$log_file" "\\[w4_guest\\] stage w5_managed_serving_runtime_open .*callable=${direct_callable} control=mem_service data=obmm model_io_mode=direct model_tensor_address_space=UB_GM pto_instruction_io=1 status=ok" "$node_id direct managed runtime" || return 1
      assert_log_count "$log_file" "\\[w4_guest\\] stage w5_managed_model_range_complete node=${idx} .*callable=${direct_callable} model_io=direct .*status=ok" "$expected_managed_steps" "$node_id direct managed model ranges" || return 1
      assert_log_count "$log_file" "model-direct: .*callable=${direct_callable} tensors=6 model_tensor_address_space=UB_GM pto_instruction_io=1 shared_payload_staging_bytes=0 completion_status=1" "$expected_managed_steps" "$node_id direct tensor provenance" || return 1
      assert_log_count "$log_file" "\\[w4_guest\\] assessment managed_model_complete=true legacy_range_publish=not_run service_probe=not_run dispatch_path=${direct_dispatch_path}" "$expected_managed_steps" "$node_id direct managed completion gate" || return 1
      if (( direct_callable == 5 )); then
        assert_log_count "$qemu_log" "deepseek-v4-flash-pto-range: .*shared_payload_staging_bytes=0 status=pass" "$expected_managed_steps" "$node_id direct DeepSeek PTO range completions" || return 1
      else
        assert_log_count "$qemu_log" "QWEN3_PTO_OPERATOR_COUNTS .*kernel_complete=1" "$expected_managed_steps" "$node_id direct Qwen PTO range completions" || return 1
        if [[ -n "${SIM_QWEN3_PTO_KV_WORKSPACE:-}" ]]; then
          assert_log_count "$qemu_log" "QWEN3_PTO_OPERATOR_COUNTS .*kernel_complete=1 kv_workspace=${SIM_QWEN3_PTO_KV_WORKSPACE}$" "$expected_managed_steps" "$node_id Qwen KV workspace" || return 1
        fi
        if [[ -n "${SIM_QWEN3_PTO_HIDDEN_INPUT:-}" ]]; then
          local hidden_input="$SIM_QWEN3_PTO_HIDDEN_INPUT" hidden_copy_bytes='0'
          if (( idx == 1 )); then
            hidden_input='token_ids'
          elif [[ "$hidden_input" == copy ]]; then
            hidden_copy_bytes='[1-9][0-9]*'
          fi
          assert_log_count "$qemu_log" "QWEN3_PTO_OPERATOR_COUNTS .*hidden_input=${hidden_input} hidden_copy_bytes=${hidden_copy_bytes} hidden_copy_ns=[0-9]+ kernel_complete=1" "$expected_managed_steps" "$node_id Qwen hidden input" || return 1
        fi
      fi
      assert_log_has "$qemu_log" "QEMU_UB_GM_LOAD request=" "$node_id direct PTO TLOAD" || return 1
      assert_log_has "$qemu_log" "QEMU_UB_GM_STORE request=" "$node_id direct PTO TSTORE" || return 1
      assert_log_absent "$qemu_log" "managed-model-provider: .*completion=success" "$node_id callable-4 provider exclusion" || return 1
    elif [[ -n "${SIM_W5_PYPTO_WORKER:-}" ]]; then
      assert_log_has "$log_file" "^\\[w5_rank\\] start pid=[1-9][0-9]* role=${node_id}" "$node_id PyPTO rank entry" || return 1
      assert_log_has "$log_file" "stage w5_managed_serving_runtime_open .*callable=0 control=mem_service data=obmm model_io_mode=pypto .*status=ok" "$node_id PyPTO runtime" || return 1
      assert_log_count "$log_file" "stage w5_managed_model_range_complete node=${idx} .*callable=0 model_io=pypto .*status=ok" "$expected_managed_steps" "$node_id PyPTO model ranges" || return 1
      assert_log_count "$log_file" "assessment managed_model_complete=true legacy_range_publish=not_run service_probe=not_run dispatch_path=mem_service_managed_pypto" "$expected_managed_steps" "$node_id PyPTO completion gate" || return 1
      assert_log_absent "$qemu_log" "managed-model-provider: .*completion=success" "$node_id callable-4 provider exclusion" || return 1
    else
      assert_log_has "$log_file" "\\[w4_guest\\] stage w5_managed_serving_runtime_open .*callable=4 control=mem_service data=obmm model_io_mode=bulk_provider_callbacks model_tensor_address_space=HOST pto_instruction_io=0 status=ok" "$node_id managed runtime" || return 1
      assert_log_count "$log_file" "\\[w4_guest\\] stage w5_managed_model_range_complete node=${idx} .*callable=4 model_io=bulk .*status=ok" "$expected_managed_steps" "$node_id managed model ranges" || return 1
      assert_log_count "$log_file" "\\[w4_guest\\] assessment managed_model_complete=true legacy_range_publish=not_run service_probe=not_run dispatch_path=mem_service_managed_callable4" "$expected_managed_steps" "$node_id managed completion gate" || return 1
      assert_log_count "$qemu_log" "managed-model-provider: .*completion=success" "$expected_managed_steps" "$node_id callable-4 provider completions" || return 1
    fi
    assert_log_count "$log_file" "\\[w4_guest\\] stage w5_managed_request_cleanup node=${idx} steps=${expected_managed_steps} allocations=$((SIM_W5_CLUSTER_NODE_COUNT * expected_managed_steps)) .*live_objects=0 backing_bytes=0 address_bytes=0 export_mappings=0 import_mappings=0 live_refs=0 in_flight=0 quarantined_objects=0 quarantined_bytes=0 status=ok" 1 "$node_id managed request cleanup" || return 1
    if (( idx == SIM_W5_CLUSTER_NODE_COUNT )); then
      assert_log_count "$log_file" "\\[w4_guest\\] stage w5_managed_model_range_complete node=${idx} .*terminal=1 status=ok" "$expected_managed_steps" "$node_id managed terminal ranges" || return 1
      if [[ "$SIM_W5_MODEL_IO" == "direct" ]]; then
        local direct_logits_source="managed_callable3_logits"
        if is_deepseek_v4_flash_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
          direct_logits_source="managed_callable5_logits"
          assert_log_count "$log_file" "\\[w4_guest\\] stage deepseek_v4_flash_stream_token node=${idx} .*source=managed_callable5_logits .*status=ok" "$expected_managed_steps" "$node_id direct DeepSeek stream" || return 1
        fi
        assert_log_count "$log_file" "\\[w4_guest\\] stage model_terminal_token_result_publish local=node${idx} target=node1 .*source=${direct_logits_source} .*model_io=direct status=ok notification=reference_committed publisher=terminal_node" "$expected_managed_steps" "$node_id direct terminal token references" || return 1
      elif is_deepseek_v4_flash_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
        assert_log_count "$log_file" "\\[w4_guest\\] stage deepseek_v4_flash_stream_token node=${idx} .*source=managed_callable4_logits .*status=ok" "$expected_managed_steps" "$node_id managed DeepSeek stream" || return 1
      fi
    else
      assert_log_count "$log_file" "\\[w4_guest\\] stage w5_managed_model_range_complete node=${idx} .*terminal=0 status=ok" "$expected_managed_steps" "$node_id managed nonterminal ranges" || return 1
    fi
    assert_log_absent "$log_file" "stage db_cluster_mode=resource_backed_uapi|stage model_range_forward_runtime_output_publish|backing=ub_ssd_gsva" "$node_id legacy managed data path" || return 1
    assert_log_count "$log_file" "\\[w4_guest\\] pass" "$expected_managed_steps" "$node_id managed passes" || return 1
    assert_log_absent "$log_file" "\\[w4_guest\\] fail|\\[w4guest8:initramfs\\] FAIL:" "$node_id managed failures" || return 1
    return 0
  fi

  if [[ "$SIM_W5_QWEN3_PTO" == "1" ]]; then
    assert_log_count "$log_file" "stage w5_qwen3_pto_range_complete node=${idx} .*callable=3 numerical_backend=simpler_pto .*status=ok" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id complete PTO model ranges" || return 1
    assert_log_count "$log_file" "assessment model_pto_complete=true service_probe=not_run" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id PTO completion gate" || return 1
    assert_log_count "$log_file" "stage w5_pto_ub_gm_hidden_publish node=${idx} .*publish_mode=in_place .*source=simpler_pto_ub_gm .*status=ok" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id PTO hidden publication" || return 1
    assert_log_absent "$log_file" "stage uapi_model_range_runtime_forward" "$node_id reference model execution" || return 1
    assert_log_absent "$log_file" "\\[w4_guest\\] fail" "$node_id model PTO failure" || return 1
    if (( idx == SIM_W5_CLUSTER_NODE_COUNT )); then
      assert_log_count "$log_file" "stage model_terminal_token_result_publish .*publisher=terminal_node" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id terminal token publication" || return 1
    fi
    assert_log_has "$log_file" "\\[w4_guest\\] pass" "$node_id pass" || return 1
    return 0
  fi

  if [[ "$SIM_W5_PTO_UB_GM_PROBE" == "1" ]]; then
    if [[ "$SIM_W5_PTO_UB_GM_PROGRAM" == "pipeline_double" ]]; then
      pto_formula_pattern='2\*x'
    else
      pto_formula_pattern='\(2\*x\+1\)\*\(2\*x\+2\)'
    fi
    pto_tiles=1
    if [[ "$SIM_W5_PTO_UB_GM_PUBLISH_OUTPUT" == "1" ]]; then
      pto_tiles=$((SIM_QWEN3_DENSE_HIDDEN_RANGE_BYTES / SIM_W5_PTO_UB_GM_ACCESS_BYTES))
    fi
    pto_dispatches=$((pto_tiles * SIM_QWEN3_GUEST_DECODE_STEPS))
    pto_loads=$((2 * pto_dispatches))
    assert_log_has "$log_file" "\\[w4_guest\\] stage w5_pto_ub_gm_probe_config fingerprint=0x[0-9a-f]+ requester_cna=0x[0-9a-f]+ timeout_ms=[1-9][0-9]* publish_output=${SIM_W5_PTO_UB_GM_PUBLISH_OUTPUT} program=${SIM_W5_PTO_UB_GM_PROGRAM} source=lingqu_memory_service target=simpler_pto address_space=UB_GM status=ok" "$node_id W5 PTO UB_GM probe config" || return 1
    if (( idx == 1 )); then
      assert_log_count "$log_file" "\\[w4_guest\\] stage w5_pto_ub_gm_probe_skip node=1 step=[0-9]+ reason=no_upstream_hidden status=skipped" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id W5 PTO UB_GM source-node skip per step" || return 1
      if [[ "$SIM_W5_PTO_UB_GM_PUBLISH_OUTPUT" == "1" ]]; then
        assert_log_count "$log_file" "\\[w4_guest\\] stage w5_pto_ub_gm_hidden_publish node=1 step=[0-9]+ .*publish_mode=copy backing=obmm_shmem source=base_range_output target=lingqu_memory_service status=ok" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id W5 source hidden publish per step" || return 1
      fi
      assert_log_absent "$qemu_log" "QEMU_UB_GM_(LOAD|STORE) request=" "$node_id W5 PTO source data callback" || return 1
    else
      assert_log_count "$log_file" "\\[w4_guest\\] stage w5_pto_ub_gm_probe_submit node=${idx} step=[0-9]+ tile=[0-9]+ .*source=lingqu_memory_service target=simpler_pto address_space=UB_GM guest_inline_payload=0 status=ready" "$pto_dispatches" "$node_id W5 PTO UB_GM submit count" || return 1
      assert_log_count "$log_file" "\\[w4_guest\\] stage w5_pto_ub_gm_probe_semantic node=${idx} step=[0-9]+ tile=[0-9]+ .*elements=1024 formula=${pto_formula_pattern} input_checksum=0x[0-9a-f]+ output_checksum=0x[0-9a-f]+ status=ok" "$pto_dispatches" "$node_id W5 PTO UB_GM semantic count" || return 1
      assert_log_count "$log_file" "\\[w4_guest\\] stage w5_pto_ub_gm_probe_complete node=${idx} step=[0-9]+ tile=[0-9]+ .*source=simpler_pto target=lingqu_memory_service_local_buffer tload=direct tstore=direct guest_inline_payload=0 status=ok" "$pto_dispatches" "$node_id W5 PTO UB_GM completion count" || return 1
      assert_log_count "$qemu_log" "QEMU_UB_GM_LOAD request=.*length=${SIM_W5_PTO_UB_GM_ACCESS_BYTES}([[:space:]]|$)" "$pto_loads" "$node_id W5 PTO UB_GM TLOAD count" || return 1
      assert_log_count "$qemu_log" "QEMU_UB_GM_STORE request=.*length=${SIM_W5_PTO_UB_GM_ACCESS_BYTES}([[:space:]]|$)" "$pto_dispatches" "$node_id W5 PTO UB_GM TSTORE count" || return 1
      assert_log_count "$qemu_log" "QEMU_UB_GM_UNBIND .*bindings=3 load_bytes=$((2 * SIM_W5_PTO_UB_GM_ACCESS_BYTES)) store_bytes=${SIM_W5_PTO_UB_GM_ACCESS_BYTES} fences=1 segment_payload_staging_bytes=0" "$pto_dispatches" "$node_id W5 PTO UB_GM zero-staging completion count" || return 1
      assert_log_absent "$qemu_log" "QEMU_UB_GM_(LOAD|STORE) denied|QEMU_UB_GM_DISPATCH_REJECT" "$node_id W5 PTO UB_GM denied access" || return 1
      if [[ "$SIM_W5_PTO_UB_GM_PUBLISH_OUTPUT" == "1" ]]; then
        assert_log_count "$log_file" "\\[w4_guest\\] stage w5_pto_ub_gm_hidden_transform_start node=${idx} step=[0-9]+ bytes=${SIM_QWEN3_DENSE_HIDDEN_RANGE_BYTES} tile_bytes=${SIM_W5_PTO_UB_GM_ACCESS_BYTES} tiles=${pto_tiles} .*status=ready" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id W5 PTO hidden transform start per step" || return 1
        assert_log_count "$log_file" "\\[w4_guest\\] stage w5_pto_ub_gm_hidden_transform_complete node=${idx} step=[0-9]+ bytes=${SIM_QWEN3_DENSE_HIDDEN_RANGE_BYTES} tile_bytes=${SIM_W5_PTO_UB_GM_ACCESS_BYTES} tiles=${pto_tiles} .*status=ok" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id W5 PTO hidden transform completion per step" || return 1
        assert_log_count "$log_file" "\\[w4_guest\\] stage w5_pto_ub_gm_hidden_publish node=${idx} step=[0-9]+ bytes=${SIM_QWEN3_DENSE_HIDDEN_RANGE_BYTES} .*tiles=${pto_tiles} publish_mode=in_place backing=obmm_shmem source=simpler_pto_ub_gm target=lingqu_memory_service status=ok" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id W5 PTO in-place hidden publish per step" || return 1
      fi
    fi
  fi

  if [[ -n "$SIM_UAPI_W5_PROFILE" ]] && w5_shortpath_execution_armed; then
    if (( idx > 1 )); then
      assert_log_count "$log_file" "\\[w4_guest\\] stage model_decode_round_scheduler_no_dispatch .*reason=terminal_token_committed.*work_item=none.*status=no_dispatch" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id W5 shortpath scheduler no-dispatch per step" || return 1
      assert_log_count "$log_file" "\\[(w4_guest|mem_service)\\] stage model_decode_round_terminal_committed .*target=decode_round_scheduler.*status=committed" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id W5 shortpath terminal commit observed per step" || return 1
      assert_log_count "$log_file" "\\[w4_guest\\] stage model_decode_round_idle_timing .*terminal_observed=1.*status=idle" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id W5 shortpath idle timing per step" || return 1
      assert_log_absent "$log_file" "\\[(w4_guest|mem_service)\\] stage model_range_forward_runtime_output_publish local=node${idx} " "$node_id W5 shortpath downstream runtime output publish" || return 1
      assert_log_absent "$log_file" "\\[w4_guest\\] stage model_worker_handoff_timing local=${node_id} " "$node_id W5 shortpath downstream handoff timing" || return 1
      assert_log_absent "$log_file" "\\[w4_guest\\] stage uapi_model_range_runtime_forward node=$((idx - 1)) " "$node_id W5 shortpath downstream range forward" || return 1
      assert_log_has "$log_file" "\\[w4_guest\\] pass" "$node_id pass" || return 1
      assert_log_absent "$log_file" "\\[w4_guest\\] fail" "$node_id fail" || return 1
      return 0
    fi
    assert_log_count "$log_file" "\\[w4_guest\\] stage qwen3_w5_memory_shortpath_commit .*publish_hidden=0.*status=ok" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id W5 shortpath boundary commit per step" || return 1
    assert_log_count "$log_file" "\\[w4_guest\\] stage qwen3_w5_memory_terminal_logits_selected .*status=ok" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id W5 shortpath terminal logits selected per step" || return 1
    assert_log_count "$log_file" "\\[(w4_guest|mem_service)\\] stage model_terminal_token_result_publish .*publisher=shortpath_boundary" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id W5 shortpath terminal token publish per step" || return 1
    assert_log_absent "$log_file" "\\[(w4_guest|mem_service)\\] stage model_range_forward_runtime_output_publish local=node${idx} " "$node_id W5 shortpath boundary runtime output publish" || return 1
    assert_log_has "$log_file" "\\[w4_guest\\] pass" "$node_id pass" || return 1
    assert_log_absent "$log_file" "\\[w4_guest\\] fail" "$node_id fail" || return 1
    return 0
  fi

  if [[ -n "$SIM_UAPI_W5_PROFILE" ]] &&
    log_matches "\\[w4_guest\\] stage model_decode_round_scheduler_no_dispatch .* work_item=none .* status=no_dispatch" "$log_file"; then
    assert_log_has "$log_file" "\\[w4_guest\\] pass" "$node_id pass" || return 1
    assert_log_absent "$log_file" "\\[w4_guest\\] fail" "$node_id fail" || return 1
    return 0
  fi
  if [[ -n "$SIM_UAPI_W5_PROFILE" ]] &&
    log_matches "\\[w4_guest\\] stage qwen3_w5_memory_shortpath_commit .* publish_hidden=0 status=ok" "$log_file"; then
    assert_log_has "$log_file" "\\[w4_guest\\] pass" "$node_id pass" || return 1
    assert_log_absent "$log_file" "\\[w4_guest\\] fail" "$node_id fail" || return 1
    return 0
  fi

  assert_log_has "$log_file" "\\[w4_guest\\] stage obmm_kvcache_path=ready" "$node_id obmm kvcache backing" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] stage db_cluster_mode=resource_backed_uapi" "$node_id db cluster resource-backed mode" || return 1
  if is_model_range_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage obmm_cluster_runtime_bootstrap local=node${idx} nodes=$SIM_W5_CLUSTER_NODE_COUNT backing=obmm_pool metadata=lingqu_object_service queue=obmm_spsc status=ok" "$node_id explicit obmm cluster runtime bootstrap" || return 1
  fi
  if [[ "$SIM_W4_RESOURCE_ASSERTIONS" == "1" ]]; then
    assert_log_has "$log_file" "\\[w4_guest\\] stage db_service_cluster=resource_backed_assertions_(ok|skipped) nodes=8 .*" "$node_id resource-backed db cluster assertions" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage obmm_service_v0_publish kind=weight_tile key=weights/qwen3[-.0-9a-z]*/node${idx}/tile0 owner=node${idx} .* backing=obmm_pool metadata=db status=ok" "$node_id obmm weight publish" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage obmm_service_v0_publish kind=kvcache_block key=kvcache/w4/node${idx}/block0 owner=node${idx} .* backing=obmm_pool metadata=db status=ok" "$node_id obmm kvcache publish" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage obmm_service_v0_publish kind=hidden_range_input key=hidden/qwen3[-.0-9a-z]*/node${idx}/range-input owner=node${idx} .* backing=obmm_pool metadata=db status=ok" "$node_id obmm hidden range input publish" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage obmm_service_v0_publish kind=hidden_range_output key=hidden/qwen3[-.0-9a-z]*/node${idx}/range-output owner=node${idx} .* backing=obmm_pool metadata=db status=ok" "$node_id obmm hidden range output publish" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage qwen3_range_forward_placement local=node${idx} key=placement/qwen3[-.0-9a-z]*/layer-range/node${idx} .* next=node${remote_idx} .* source=db_metadata strategy=balanced_layers status=ok" "$node_id qwen3 range forward placement" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage qwen3_range_forward_contract local=node${idx} .* pipeline_nodes=$SIM_W5_CLUSTER_NODE_COUNT total_layers=[1-9][0-9]* .* balanced=true .*placement_source=db_metadata .*backing=obmm_pool metadata=db status=ok" "$node_id qwen3 range forward contract" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage obmm_service_v0_object_desc_put local=node${idx} objects=4 queue=obmm_spsc .* status=ok" "$node_id obmm object descriptor put" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage obmm_service_v0_object_desc_get remote=node${remote_idx} reader=node${idx} objects=4 queue=obmm_spsc .* status=ok" "$node_id obmm object descriptor get" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage obmm_service_v0_resolve kind=weight_tile key=weights/qwen3[-.0-9a-z]*/node${remote_idx}/tile0 owner=node${remote_idx} reader=node${idx} .* backing=obmm_pool metadata=db status=ok" "$node_id obmm remote weight resolve" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage obmm_service_v0_resolve kind=kvcache_block key=kvcache/w4/node${remote_idx}/block0 owner=node${remote_idx} reader=node${idx} .* backing=obmm_pool metadata=db status=ok" "$node_id obmm remote kvcache resolve" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage obmm_service_v0_resolve kind=hidden_range_input key=hidden/qwen3[-.0-9a-z]*/node${remote_idx}/range-input owner=node${remote_idx} reader=node${idx} .* backing=obmm_pool metadata=db status=ok" "$node_id obmm remote hidden range input resolve" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage obmm_service_v0_resolve kind=hidden_range_output key=hidden/qwen3[-.0-9a-z]*/node${remote_idx}/range-output owner=node${remote_idx} reader=node${idx} .* backing=obmm_pool metadata=db status=ok" "$node_id obmm remote hidden range output resolve" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage qwen3_range_forward_handoff local=node${idx} next=node${remote_idx} .* placement_source=db_metadata backing=obmm_pool metadata=db queue=obmm_spsc status=ok" "$node_id qwen3 range forward handoff" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage qwen3_range_forward_summary local=node${idx} nodes=8 layers=[1-9][0-9]* .* hidden_bytes=[1-9][0-9]* objects=2 .* balanced=true placement_source=db_metadata backing=obmm_pool metadata=db status=ok" "$node_id qwen3 range forward summary" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage obmm_service_v0=payload_backing_resolved local=node${idx} remote=node${remote_idx} objects=4 bytes=8192 hidden_bytes=[1-9][0-9]* boundary_offsets=0,248,256,4088,4096 backing=obmm_pool metadata=db status=ok" "$node_id obmm payload backing resolved" || return 1
  fi
  assert_log_has "$log_file" "\\[w4_guest\\] step=open_resource ok path=" "$node_id uapi resource opened" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] step=map_endpoint ok" "$node_id uapi endpoint mapped" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] step=map_queues ok" "$node_id uapi queues mapped" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] step=queue_phys ok" "$node_id uapi queue phys" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] step=read_default_segment ok segment=[0-9]+" "$node_id uapi default segment" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_kvcache_payload_seeded segment=[0-9]+ bytes=8192 checksum=0x[0-9a-f]+" "$node_id uapi kvcache payload seeded" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_kvcache_payload_boundaries segment=[0-9]+ offsets=0,248,256,4088,4096,4104 status=ok" "$node_id uapi kvcache payload boundaries" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_kvcache_shmem_descriptor segment=[0-9]+ bytes=128 puts=1 gets=1 role=hot_shared" "$node_id uapi kvcache shmem descriptor" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_kvcache_shmem_descriptor segment=[0-9]+ bytes=8192 puts=1 gets=1 role=legacy_kvcache_payload" "$node_id uapi kvcache boundary shmem descriptor" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_kvcache_db_descriptor key=block/w4-${node_id}-block-0 bytes=[1-9][0-9]*" "$node_id uapi kvcache db descriptor" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_kvcache_db_descriptor key=block/w4-${node_id}-block-1 bytes=[1-9][0-9]* role=aux_block" "$node_id uapi kvcache aux db descriptor" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_kvcache_block_descriptor block=w4-${node_id}-block-0 segment=[0-9]+ writes=1 reads=1" "$node_id uapi kvcache block descriptor" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_kvcache_block_descriptor block=w4-${node_id}-block-1 segment=[0-9]+ writes=1 reads=1 role=aux_block_boundary" "$node_id uapi kvcache aux block descriptor" || return 1
  if is_model_range_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
    assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_model_range_dispatch_descriptor node=$((idx - 1)) layers=\\[[0-9]+,[0-9]+\\) count=[0-9]+ next=$((remote_idx - 1)) segment=[0-9]+ task_id=31 object_ref_table_offset=0x[0-9a-f]+ object_ref_count=[0-9]+ source=db_metadata status=ok" "$node_id model range dispatch descriptor" || return 1
  else
    assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_chipbackend_dispatch_descriptor block=w4-${node_id}-block-0 segment=[0-9]+ task_id=31" "$node_id uapi chipbackend descriptor" || return 1
  fi
  assert_log_has "$log_file" "\\[w4_guest\\] step=doorbell ok slots=15" "$node_id uapi doorbell" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] step=wait_completions ok cq_tail=15" "$node_id uapi completions" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] step=decode_completions ok" "$node_id decode completions" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_kvcache_payload_dispatch_result segment=[0-9]+ word0=${expected_dispatch_word}" "$node_id dispatch payload result" || return 1
  if is_qwen3_dense_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
    assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_model_range_compute_contract node=$((idx - 1)) layers=\\[[0-9]+,[0-9]+\\) count=[0-9]+ next=$((remote_idx - 1)) pipeline_nodes=$SIM_W5_CLUSTER_NODE_COUNT total_layers=[1-9][0-9]* hidden_bytes=[1-9][0-9]* source=(dispatch_task|runtime_forward) output=(completion|metadata) status=ok" "$node_id model range compute contract" || return 1
    assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_model_range_runtime_forward node=$((idx - 1)) layers=\\[[0-9]+,[0-9]+\\) count=[0-9]+ next=$((remote_idx - 1)) pipeline_nodes=$SIM_W5_CLUSTER_NODE_COUNT total_layers=[1-9][0-9]* hidden_bytes=[1-9][0-9]* input_checksum=0x[0-9a-f]+ output_checksum=0x[0-9a-f]+ range_checksum=0x[0-9a-f]+ real_layers=[0-9]+ payload_offset=0x[0-9a-f]+ payload_bytes=[1-9][0-9]* kv_payload_offset=0x[0-9a-f]+ kv_payload_bytes=[1-9][0-9]* kv_payload_checksum=0x[0-9a-f]+ source=runtime_forward output=metadata status=ok" "$node_id qwen3 range runtime forward" || return 1
    if (( idx > 1 )); then
      assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage model_range_forward_runtime_input_loaded node=${idx} layers=\\[[0-9]+,[0-9]+\\) input_offset=0x[0-9a-f]+ input_checksum=0x[0-9a-f]+ bytes=[1-9][0-9]* source=obmm_object_view target=uapi_object_ref materialize=none status=ok inline_payload=0" "$node_id model runtime range input loaded" || return 1
    fi
    if [[ "$SIM_QWEN3_GUEST_ENGRAM" == "1" ]] && qwen3_engram_context_refs_configured; then
      assert_log_has "$log_file" "\\[w4_guest\\] stage qwen3_engram_state_object_ref local=${node_id} node=${idx} state_ref_chars=[1-9][0-9]* manifest_bytes=[1-9][0-9]* registry_dir=.* source=env_contract target=engram_state_manifest status=ok" "$node_id qwen3 engram state ref configured" || return 1
      assert_log_has "$log_file" "\\[w4_guest\\] stage qwen3_engram_context_object_refs_loaded node=${idx} step=[0-9]+ refs=1 state_bytes=[1-9][0-9]* state_checksum=0x[0-9a-f]+ source=engram_state_ref target=uapi_object_ref status=ok" "$node_id qwen3 engram state ref loaded" || return 1
    fi
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage model_range_forward_runtime_output_publish local=node${idx} step=[0-9]+ key_hash=0x[0-9a-f]+ version=[0-9]+ layers=\\[[0-9]+,[0-9]+\\) count=[0-9]+ output_checksum=0x[0-9a-f]+ bytes=[1-9][0-9]* payload_mode=(copy|in_place) producer_publish_ms=[0-9]+ producer_publish_mono_ms=[0-9]+ producer_clock_offset_ms=[0-9]+ epoch=[0-9]+ seq=[0-9]+ backing=obmm_shmem metadata=lingqu_object_service queue=obmm_spsc status=ok" "$node_id model runtime range output publish" || return 1
    assert_log_has "$log_file" "\\[w4_guest\\] stage model_worker_handoff_timing local=${node_id} step=[0-9]+ node=${idx} .* producer_to_input_found_mono_ms=-?[0-9]+ .* input_found_to_handoff_ms=[0-9]+ .* status=ok" "$node_id model worker handoff timing" || return 1
    if [[ "$SIM_QWEN3_GUEST_ENGRAM" == "1" ]]; then
      assert_log_has "$log_file" "\\[w4_guest\\] stage qwen3_engram_timing local=${node_id} step=[0-9]+ node=${idx} owner=node${SIM_QWEN3_GUEST_ENGRAM_OWNER_NODE} candidate_publish_ms=[0-9]+ candidate_wait_ms=[0-9]+ policy_select_ms=[0-9]+ decision_publish_ms=[0-9]+ selected_wait_ms=[0-9]+ selected_writeback_ms=[0-9]+ history_state_wait_ms=[0-9]+ qwen3_range_publish_ms=[0-9]+ qwen3_range_input_wait_ms=[0-9]+ status=ok" "$node_id qwen3 engram timing" || return 1
    fi
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage model_range_kv_state_publish local=node${idx} step=[0-9]+ key=kvcache/qwen3[-.0-9a-z]*(/scope/[0-9a-f]{16})?/node${idx}/layers-[0-9]+-[0-9]+/decode-step[0-9]+ key_hash=0x[0-9a-f]+ version=[0-9]+ layers=\\[[0-9]+,[0-9]+\\) count=[0-9]+ kv_bytes=[1-9][0-9]* kv_checksum=0x[0-9a-f]+ offset=0x[0-9a-f]+ slot_bytes=[1-9][0-9]* block_bytes=[1-9][0-9]* blocks=[1-9][0-9]* reserved_bytes=[1-9][0-9]*( payload_mode=(copy|in_place) publication_copy_bytes=[0-9]+)? producer_publish_ms=[0-9]+ epoch=[0-9]+ seq=[0-9]+ backing=obmm_shmem metadata=lingqu_object_service status=ok" "$node_id model range kv state publish" || return 1
    if (( SIM_QWEN3_GUEST_DECODE_STEPS > 1 )); then
      if ! log_matches "\\[w4_guest\\] stage qwen3_w5_memory_prefix_cache_kv_loaded node=${idx} step=[1-9][0-9]* previous_step=[0-9]+ .* status=ok" "$log_file"; then
        assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage model_range_kv_state_resolve local=node${idx} kv_step=[0-9]+ key=kvcache/qwen3[-.0-9a-z]*(/scope/[0-9a-f]{16})?/node${idx}/layers-[0-9]+-[0-9]+/decode-step[0-9]+ key_hash=0x[0-9a-f]+ version=[0-9]+ layers=\\[[0-9]+,[0-9]+\\) count=[0-9]+ kv_bytes=[1-9][0-9]* kv_checksum=0x[0-9a-f]+ offset=0x[0-9a-f]+ validation=object_ref_metadata source=obmm_object_view backing=(obmm_shmem|ub_ssd_gsva) metadata=lingqu_object_service target=(mapped_view|local_backend_read_buffer) status=ok" "$node_id model range kv state resolve" || return 1
      fi
      if [[ "$SIM_QWEN3_GUEST_ENGRAM" == "1" ]]; then
        if (( idx == SIM_QWEN3_GUEST_ENGRAM_OWNER_NODE )); then
          assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage qwen3_engram_history_wait step=[0-9]+ object_key=qwen3/session/[^/]+/tokens/history owner=node${SIM_QWEN3_GUEST_ENGRAM_OWNER_NODE} version=[0-9]+ history_tokens=[1-9][0-9]* bytes=[1-9][0-9]* checksum=0x[0-9a-f]+ source=obmm_object_service status=ok" "$node_id qwen3 engram history wait" || return 1
          assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage qwen3_engram_state_wait step=[0-9]+ object_key=qwen3/session/[^/]+/step/[0-9]+/engram/state owner=node${SIM_QWEN3_GUEST_ENGRAM_OWNER_NODE} version=1 history_tokens=[1-9][0-9]* selected_token=[0-9]+ history_checksum=0x[0-9a-f]+ blocked=[0-9]+ fallback=[0-9]+ raw_token=[0-9]+ runner_up=[0-9]+ top_score_milli=-?[0-9]+ runner_up_score_milli=-?[0-9]+ history_window=[0-9]+ logits_checksum=0x[0-9a-f]+ text_checksum=0x[0-9a-f]+ bytes=128 checksum=0x[0-9a-f]+ source=obmm_object_service status=ok" "$node_id qwen3 engram state wait" || return 1
          assert_log_has "$log_file" "\\[w4_guest\\] stage qwen3_decode_round_engram_state_resolved step=[1-9][0-9]* previous_step=[0-9]+ selected_token=[0-9]+ history_tokens=[1-9][0-9]* history_checksum=0x[0-9a-f]+ state_checksum=0x[0-9a-f]+ target=next_round_input status=ok" "$node_id qwen3 engram state resolved" || return 1
          assert_log_has "$log_file" "\\[w4_guest\\] stage qwen3_prompt_tokens_from_history tokens=[1-9][0-9]* source=engram_history_object target=uapi_segment status=ok" "$node_id qwen3 prompt tokens from history" || return 1
        else
          assert_log_has "$log_file" "\\[w4_guest\\] stage qwen3_decode_round_engram_state_skip step=[1-9][0-9]* local=${node_id} reason=range_worker_stateless status=ok" "$node_id qwen3 engram state skip" || return 1
          if (( idx == 1 )); then
            assert_log_has "$log_file" "\\[w4_guest\\] stage qwen3_prompt_tokens_extended base_tokens=[1-9][0-9]* append_tokens=1 tokens=[1-9][0-9]* source=runtime_token_input target=uapi_segment status=ok" "$node_id qwen3 runtime token input prompt extension" || return 1
          fi
        fi
      fi
    fi
    if [[ "$SIM_QWEN3_GUEST_ENGRAM" == "1" ]] && (( idx == SIM_QWEN3_GUEST_ENGRAM_OWNER_NODE )); then
      assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage qwen3_engram_candidates_wait step=[0-9]+ object_key=qwen3/session/[^/]+/step/[0-9]+/candidates/topk owner=node${engram_candidates_owner_node} version=1 candidate_count=[1-9][0-9]* bytes=256 checksum=0x[0-9a-f]+ source=obmm_object_service status=ok" "$node_id qwen3 engram candidates wait" || return 1
      assert_log_has "$log_file" "\\[w4_guest\\] stage qwen3_engram_token_select local=node${SIM_QWEN3_GUEST_ENGRAM_OWNER_NODE} step=[0-9]+ history_tokens=[1-9][0-9]* raw_token=[0-9]+ runner_up=[0-9]+ selected_token=[0-9]+ candidate_count=[1-9][0-9]* candidate2=[0-9]+ candidate3=[0-9]+ blocked=[0-9]+ fallback=[0-9]+ top_score_milli=-?[0-9]+ runner_up_score_milli=-?[0-9]+ no_repeat_ngram_size=[0-9]+ repetition_penalty_milli=[0-9]+ history_window=[0-9]+ candidate_checksum=0x[0-9a-f]+ source=guest_policy status=ok" "$node_id qwen3 engram token select" || return 1
      assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage qwen3_engram_decision_publish local=node${SIM_QWEN3_GUEST_ENGRAM_OWNER_NODE} step=[0-9]+ objects=3 history_tokens=[1-9][0-9]* selected_token=[0-9]+ raw_token=[0-9]+ runner_up=[0-9]+ fallback=[0-9]+ blocked=[0-9]+ top_score_milli=-?[0-9]+ runner_up_score_milli=-?[0-9]+ history_window=[0-9]+ history_key=qwen3/session/[^/]+/tokens/history history_version=[0-9]+ selected_key=qwen3/session/[^/]+/step/[0-9]+/tokens/selected state_key=qwen3/session/[^/]+/step/[0-9]+/engram/state history_checksum=0x[0-9a-f]+ selected_checksum=0x[0-9a-f]+ state_checksum=0x[0-9a-f]+ logits_checksum=0x[0-9a-f]+ text_checksum=0x[0-9a-f]+ epoch=[0-9]+ seq=[0-9]+ backing=obmm_pool metadata=db queue=obmm_spsc status=ok" "$node_id qwen3 engram decision publish" || return 1
    fi
    if (( idx == terminal_publish_node )); then
      if [[ "$SIM_QWEN3_GUEST_ENGRAM" == "1" ]]; then
        assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage qwen3_engram_candidates_publish local=node${engram_candidates_owner_node} step=[0-9]+ candidate_count=[1-9][0-9]* candidates_key=qwen3/session/[^/]+/step/[0-9]+/candidates/topk candidates_version=1 candidates_checksum=0x[0-9a-f]+ epoch=[0-9]+ seq=[0-9]+ backing=obmm_pool metadata=db queue=obmm_spsc status=ok" "$node_id qwen3 engram candidates publish" || return 1
        assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage qwen3_engram_selected_token_wait step=[0-9]+ object_key=qwen3/session/[^/]+/step/[0-9]+/tokens/selected owner=node${SIM_QWEN3_GUEST_ENGRAM_OWNER_NODE} version=1 bytes=64 token=[0-9]+ checksum=0x[0-9a-f]+ source=obmm_object_service status=ok" "$node_id qwen3 engram selected token wait" || return 1
        assert_log_has "$log_file" "\\[w4_guest\\] stage qwen3_engram_selected_writeback local=node8 step=[0-9]+ selected_token=[0-9]+ source=engram_selected_object target=terminal_token_result status=ok" "$node_id qwen3 engram selected writeback" || return 1
      fi
      assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage model_terminal_token_result_publish local=node${engram_candidates_owner_node} target=node[0-9]+ step=[0-9]+ token=[0-9]+ runner_up=[0-9]+ margin_milli=[0-9]+ logits_checksum=0x[0-9a-f]+ text_checksum=0x[0-9a-f]+ piece_word0=0x[0-9a-f]+ piece_word1=0x[0-9a-f]+ object_key=tokens/qwen3[-.0-9a-z]*(/scope/[0-9a-f]{16})?/decode-step[0-9]+ record_locator=[0-9]+ offset=0x[0-9a-f]+ bytes=64 checksum=0x[0-9a-f]+ reference_slot=[0-9]+ reference_offset=0x[0-9a-f]+ reference_copies=2 epoch=[0-9]+ seq=[0-9]+ backing=obmm_pool metadata=db queue=(obmm_spsc|local_pending) status=ok notification=(delivered|backpressured) publisher=terminal_node broadcast_targets=1" "$node_id qwen3 terminal token result publish" || return 1
    fi
    assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_model_range_forward_only object=range_hidden publish=0 resolve_remote=0 compute=0 storage=obmm_object metadata=db status=ok" "$node_id qwen3 range-only flow" || return 1
    if (( idx == SIM_W5_CLUSTER_NODE_COUNT )); then
      assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_model_logits_sampling_table entries=[12] entry_words=(20|45) table_bytes=(160|360|720) vocab=[1-9][0-9]* sampled_distinct=[12] logits_checksum_nonzero=[12] text_checksum_nonzero=[12] real_logits=[01] status=ok" "$node_id qwen3 logits sampling table" || return 1
      assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_model_token_text_table entries=[12] entry_words=8 table_bytes=(64|128) total_bytes=[1-9][0-9]* piece_bytes=9 policy_kind=2 policy_hash=0x[0-9a-f]+ packed_matches=[12] checksum_matches=[12] boundary_first=1 boundary_last=1 status=ok" "$node_id model token text table" || return 1
    else
      assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_model_logits_sampling_table node=$((idx - 1)) layers=\\[[0-9]+,[0-9]+\\) terminal_owner=0 status=skipped" "$node_id qwen3 logits sampling table skipped" || return 1
      assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_model_token_text_table node=$((idx - 1)) layers=\\[[0-9]+,[0-9]+\\) terminal_owner=0 status=skipped" "$node_id model token text table skipped" || return 1
    fi
  elif is_deepseek_v4_flash_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
    local expected_kv_restores=$((SIM_QWEN3_GUEST_DECODE_STEPS - 1))

    assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_model_range_compute_contract node=$((idx - 1)) layers=\\[[0-9]+,[0-9]+\\) count=[0-9]+ next=$((remote_idx - 1)) pipeline_nodes=$SIM_W5_CLUSTER_NODE_COUNT total_layers=43 hidden_bytes=[1-9][0-9]* source=dispatch_task output=completion status=ok" "$node_id DeepSeek range compute contract" || return 1
    assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_model_range_runtime_forward node=$((idx - 1)) layers=\\[[0-9]+,[0-9]+\\) count=[0-9]+ next=$((remote_idx - 1)) pipeline_nodes=$SIM_W5_CLUSTER_NODE_COUNT total_layers=43 hidden_bytes=[1-9][0-9]* input_checksum=0x[0-9a-f]+ output_checksum=0x[0-9a-f]+ range_checksum=0x[0-9a-f]+ real_layers=[1-9][0-9]* .*kv_payload_bytes=[1-9][0-9]* kv_payload_checksum=0x[0-9a-f]+ source=runtime_forward output=metadata status=ok" "$node_id DeepSeek range runtime forward" || return 1
    assert_log_count "$log_file" "\\[w4_guest\\] stage uapi_model_range_runtime_forward node=$((idx - 1)) .*status=ok" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id DeepSeek range forward per step" || return 1
    if (( idx > 1 )); then
      assert_log_has "$log_file" "\\[w4_guest\\] stage deepseek_v4_flash_runtime_input_loaded node=${idx} step=[0-9]+ layers=\\[[0-9]+,[0-9]+\\) producer=node$((idx - 1)) kind=[1-9][0-9]* bytes=[1-9][0-9]* checksum=0x[0-9a-f]+ source=mem_service target=uapi_object_ref transport=gsva materialize=uapi_segment status=ok" "$node_id DeepSeek GSVA runtime input" || return 1
    fi
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage model_range_forward_runtime_output_publish local=node${idx} step=[0-9]+ .*layers=\\[[0-9]+,[0-9]+\\) .*status=ok" "$node_id DeepSeek runtime output publish" || return 1
    assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage model_range_kv_state_publish local=node${idx} step=[0-9]+ key=kvcache/deepseek-v4-flash(/scope/[0-9a-f]{16})?/node${idx}/layers-[0-9]+-[0-9]+/decode-step[0-9]+ .*status=ok" "$node_id DeepSeek KV publish" || return 1
    assert_log_count "$log_file" "\\[(w4_guest|mem_service)\\] stage model_range_kv_state_publish local=node${idx} .*status=ok" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id DeepSeek KV publish per step" || return 1
    assert_log_count "$log_file" "\\[w4_guest\\] stage deepseek_v4_flash_layer_kv_restored node=${idx} step=[1-9][0-9]* previous_step=[0-9]+ layers=\\[[0-9]+,[0-9]+\\) kv_bytes=[1-9][0-9]* kv_checksum=0x[0-9a-f]+ source=mem_service target=uapi_object_ref materialize=object_ref status=ok" "$expected_kv_restores" "$node_id DeepSeek KV restore per decode continuation" || return 1
    if [[ "$SIM_UAPI_W4_CHIPBACKEND_PROFILE" == "deepseek-v4-flash-simpler" ||
          "$SIM_UAPI_W4_CHIPBACKEND_PROFILE" == "deepseek_v4_flash_simpler" ||
          "$SIM_UAPI_W4_CHIPBACKEND_PROFILE" == "deepseek-v4-flash-official" ||
          "$SIM_UAPI_W4_CHIPBACKEND_PROFILE" == "deepseek_v4_flash_official" ]]; then
      assert_log_count "$qemu_log" "deepseek-v4-flash-real-range-runtime: engine=simpler node=$((idx - 1)) nodes=$SIM_W5_CLUSTER_NODE_COUNT layers=\\[[0-9]+,[0-9]+\\) terminal_owner=[01] step=[0-9]+ history_tokens=[1-9][0-9]* executed_tokens=[1-9][0-9]* position=[0-9]+ hidden_bytes=[1-9][0-9]* kv_bytes=[1-9][0-9]* routed_layers=[1-9][0-9]* routed_expert_bytes=[1-9][0-9]* route_checksum=0x[0-9a-f]*[1-9a-f][0-9a-f]* .*status=ok" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id DeepSeek real GGUF MoE execution per step" || return 1
    fi
    if (( idx == terminal_publish_node )); then
      assert_log_has "$log_file" "\\[(w4_guest|mem_service)\\] stage model_terminal_token_result_publish local=node${idx} target=node1 step=0 token=[0-9]+ runner_up=[0-9]+ .*object_key=tokens/deepseek-v4-flash(/scope/[0-9a-f]{16})?/decode-step0 .*status=ok notification=(delivered|backpressured) publisher=terminal_node" "$node_id DeepSeek terminal token object" || return 1
      assert_log_has "$log_file" "\\[w4_guest\\] stage deepseek_v4_flash_first_token node=${idx} step=0 token=[0-9]+ runner_up=[0-9]+ logits_checksum=0x[0-9a-f]+ source=terminal_logits target=stream_output status=ok" "$node_id DeepSeek first token" || return 1
      assert_log_count "$log_file" "\\[w4_guest\\] stage deepseek_v4_flash_stream_token node=${idx} step=[0-9]+ .*status=ok" "$SIM_QWEN3_GUEST_DECODE_STEPS" "$node_id DeepSeek streamed token per step" || return 1
      assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_model_logits_sampling_table entries=1 .*status=ok" "$node_id DeepSeek logits sampling table" || return 1
    else
      assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_model_logits_sampling_table node=$((idx - 1)) layers=\\[[0-9]+,[0-9]+\\) terminal_owner=0 status=skipped" "$node_id DeepSeek logits sampling skipped" || return 1
    fi
  fi
  assert_log_has "$log_file" "\\[w4_guest\\] completion_sources chipbackend=[1-9][0-9]* shmem=[2-9][0-9]* dfs=[2-9][0-9]* db=[2-9][0-9]* block=[2-9][0-9]* guest_uapi=[0-9]+" "$node_id completion source coverage" || return 1
  if is_model_range_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
    assert_log_has "$log_file" "\\[w4_guest\\] completion_status success=[1-9][0-9]* retryable=[0-9]+ fatal=0" "$node_id completion status" || return 1
  else
    assert_log_has "$log_file" "\\[w4_guest\\] completion_status success=15 retryable=0 fatal=0" "$node_id completion status" || return 1
  fi
  assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_kvcache_shmem_completion segment=[0-9]+ bytes=128 puts=1 gets=1 source=shmem_service role=hot_shared" "$node_id uapi kvcache shmem completion" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_kvcache_shmem_completion segment=[0-9]+ bytes=8192 puts=1 gets=1 source=shmem_service role=legacy_kvcache_payload" "$node_id uapi kvcache boundary shmem completion" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_kvcache_block_completion block=w4-${node_id}-block-0 writes=1 reads=1 source=block_service" "$node_id uapi kvcache block completion" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_kvcache_block_completion block=w4-${node_id}-block-1 writes=1 reads=1 source=block_service role=aux_block_boundary" "$node_id uapi kvcache aux block completion" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_kvcache_db_completion key=block/w4-${node_id}-block-0 bytes=[1-9][0-9]* puts=1 gets=1 source=db_service" "$node_id uapi kvcache db completion" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] stage uapi_kvcache_db_completion key=block/w4-${node_id}-block-1 bytes=[1-9][0-9]* puts=1 gets=1 source=db_service role=aux_block" "$node_id uapi kvcache aux db completion" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] assessment service_coverage=5/5 dispatch_path=ubc_entity_chipbackend kvcache_shmem_segment=[0-9]+ kvcache_block=w4-${node_id}-block-0 kvcache_db_key=block/w4-${node_id}-block-0 kvcache_db_bytes=[1-9][0-9]* complete=true" "$node_id service coverage" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] dispatch path=ubc_entity_chipbackend" "$node_id chipbackend dispatch marker" || return 1
  assert_log_absent "$log_file" "observer_metadata_only" "$node_id no observer-only path" || return 1
  assert_log_has "$log_file" "\\[w4_guest\\] pass" "$node_id pass" || return 1
  assert_log_absent "$log_file" "\\[w4_guest\\] fail" "$node_id fail" || return 1
  return 0
}

validate_serving_request_node_log() {
  local node_id="$1"
  local log_file="$2"
  local expected_requests="${SIM_W5_SERVING_REQUEST_COUNT:-0}"
  local expected_passes="${SIM_W5_SERVING_DECODE_STEPS_TOTAL:-$SIM_QWEN3_GUEST_DECODE_STEPS}"

  if [[ "$SIM_W5_SERVING_INGRESS" == "nodeA" && "$node_id" != "nodeA" ]]; then
    assert_log_count "$log_file" "\\[w4guest8:initramfs\\] serving_entry worker_received .* role=${node_id} " "$expected_requests" "$node_id W5 serving worker requests" || return 1
  else
    assert_log_count "$log_file" "\\[w4guest8:initramfs\\] serving_entry request_start .* role=${node_id} " "$expected_requests" "$node_id W5 serving request starts" || return 1
    if [[ "$SIM_W5_SERVING_QUEUE" != "1" ]]; then
      assert_log_has "$log_file" "\\[w4guest8:initramfs\\] serving_entry completed requests=${expected_requests} role=${node_id}" "$node_id W5 serving entry completion" || return 1
    fi
  fi
  assert_log_count "$log_file" "\\[w4guest8:initramfs\\] serving_entry request_done .* role=${node_id}" "$expected_requests" "$node_id W5 serving request completions" || return 1
  if [[ "$SIM_W5_MANAGED_SERVING" == "1" ]]; then
    validate_node_log "$node_id" "$log_file" || return 1
    return 0
  fi
  assert_log_count "$log_file" "\\[w4_guest\\] pass" "$expected_passes" "$node_id W5 serving decode passes" || return 1
  if (( expected_requests > 1 )); then
    assert_log_has "$log_file" "\\[ub_obmm_pool\\] import_pa_bias=[1-9][0-9]*MB bytes=0x[0-9a-f]+" "$node_id W5 serving second-request import PA bias" || return 1
  fi
  assert_log_absent "$log_file" "\\[w4_guest\\] fail|\\[w4guest8:initramfs\\] FAIL:|\\[ub_obmm_pool\\] import failed|ret=-EEXIST|File exists" "$node_id W5 serving failures absent" || return 1
  return 0
}

run_w4_app() {
  local decode_step="$1"
  local node_id guest_log rc expected_passes
  typeset -A START_LINES

  expected_passes="${SIM_W5_SERVING_DECODE_STEPS_TOTAL:-$SIM_QWEN3_GUEST_DECODE_STEPS}"

  for node_id in "${NODE_IDS[@]}"; do
    guest_log="$RUN_DIR/${node_id}_guest.log"
    START_LINES[$node_id]=0
    trace "wait w4 guest step=$decode_step on $node_id log=$guest_log"
  done

  rc=0
  wait_for_all_logs_pass_or_fail_since "^\\[w4_guest\\] pass" "$FATAL_GUEST_PATTERN" \
    "$((APP_WAIT_SECS * expected_passes))" \
    "$expected_passes" || rc=$?
  if [[ "$rc" != "0" ]]; then
    trace "FAIL: w4 guest did not pass on all nodes rc=$rc"
    return 1
  fi

  for node_id in "${NODE_IDS[@]}"; do
    guest_log="$RUN_DIR/${node_id}_guest.log"
    if [[ -n "$SIM_W5_SERVING_REQUESTS_FILE" ]]; then
      validate_serving_request_node_log "$node_id" "$guest_log" || return 1
    else
      validate_node_log "$node_id" "$guest_log" || return 1
    fi
  done
  assert_no_fatal_runtime_logs || return 1
  return 0
}

emit_w4_run_summary() {
  local summary_tmp="$RUN_SUMMARY_FILE.tmp"
  local line
  local summary_parser="$SCRIPT_DIR/w4_guest_run_summary.py"
  local expected_steps="${SIM_W5_SERVING_DECODE_STEPS_TOTAL:-$SIM_QWEN3_GUEST_DECODE_STEPS}"
  if [[ "$SIM_UAPI_W5_PROFILE" == qwen3_8_27b_pypto ]]; then
    local -a reference=()
    [[ -z "${SIM_QWEN38_EXPECTED_TOKENS:-}" ]] || reference=(--expected-tokens "$SIM_QWEN38_EXPECTED_TOKENS")
    python3 "$SCRIPT_DIR/prepare_qwen38_pp8.py" verify --run-dir "$RUN_DIR" --steps "$expected_steps" \
      --hidden-input "${SIM_QWEN38_HIDDEN_INPUT:-direct}" --require-serving-rank \
      --report "$RUN_DIR/qwen38-pp8-evidence.json" "${reference[@]}" > "$summary_tmp" || return 1
    mv "$summary_tmp" "$RUN_SUMMARY_FILE"
    while IFS= read -r line; do trace "$line"; done < "$RUN_SUMMARY_FILE"
    return 0
  fi

  if [[ -n "$SIM_UAPI_W5_PROFILE" && -f "$SCRIPT_DIR/w5_inference_cluster_summary.py" ]]; then
    summary_parser="$SCRIPT_DIR/w5_inference_cluster_summary.py"
  fi

  if ! command -v python3 >/dev/null 2>&1; then
    trace "summary: unavailable reason=python3_not_found"
    return 1
  fi

  if ! python3 "$summary_parser" \
    "$RUN_DIR" "$expected_steps" "${NODE_IDS[@]}" > "$summary_tmp"; then
    rm -f "$summary_tmp"
    trace "summary: unavailable reason=summary_parser_failed"
    return 1
  fi

  mv "$summary_tmp" "$RUN_SUMMARY_FILE"
  while IFS= read -r line; do
    trace "$line"
  done < "$RUN_SUMMARY_FILE"
  trace "summary_file: $RUN_SUMMARY_FILE"
  return 0
}

prepare_environment() {
  local guest_log node_id control_log env_file launch_rc

  rm -rf "$RUN_DIR" "$RUN_SUMMARY_FILE"
  mkdir -p "$RUN_DIR" "$OUT_DIR"
  : > "$TRACE_FILE"
  env_file="$OUT_DIR/headless_eight_node_env.${RUN_ID_BASE}.sh"
  RUN_ENV_FILE="$env_file"
  control_log="$RUN_DIR/control.log"
  validate_qwen3_weights_path || return 1
  qwen3_dense_apply_config_env
  validate_qwen3_runtime_object_view_source || return 1
  validate_w5_profile_runtime || return 1
  validate_w5_pto_ub_gm_probe || return 1
  validate_w5_managed_serving || return 1
  resolve_w5_serving_requests_config || return 1
  validate_qwen3_engram_context_refs || return 1
  if is_model_range_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
    if [[ -z "$SIM_QWEN3_DECODE_ROUND_BARRIER_TIMEOUT_MS" ]]; then
      SIM_QWEN3_DECODE_ROUND_BARRIER_TIMEOUT_MS="$((APP_WAIT_SECS * 1000))"
    fi
    if [[ -z "$SIM_QWEN3_RUNTIME_RANGE_WAIT_MS" ]]; then
      SIM_QWEN3_RUNTIME_RANGE_WAIT_MS="$((APP_WAIT_SECS * ${SIM_W5_SERVING_DECODE_STEPS_TOTAL:-$SIM_QWEN3_GUEST_DECODE_STEPS} * 1000))"
    fi
    trace "prepare: model range decode round barrier timeout ms=$SIM_QWEN3_DECODE_ROUND_BARRIER_TIMEOUT_MS"
    trace "prepare: model range runtime wait timeout ms=$SIM_QWEN3_RUNTIME_RANGE_WAIT_MS"
  fi
  if is_qwen3_dense_profile "$SIM_UAPI_W4_CHIPBACKEND_PROFILE"; then
    trace "prepare: qwen3 dense profile=$SIM_UAPI_W4_CHIPBACKEND_PROFILE model_id=${SIM_QWEN3_DENSE_MODEL_ID:-} model_key=${SIM_QWEN3_DENSE_MODEL_KEY:-} layers=${SIM_QWEN3_DENSE_NUM_HIDDEN_LAYERS:-} hidden_range_bytes=${SIM_QWEN3_DENSE_HIDDEN_RANGE_BYTES:-} decode_hidden_bytes=${SIM_QWEN3_DENSE_DECODE_HIDDEN_BYTES:-} tp_nodes=${SIM_QWEN3_DENSE_TP_NODES:-} node_count=$SIM_W5_CLUSTER_NODE_COUNT"
    trace "prepare: qwen3 decode round barrier timeout ms=$SIM_QWEN3_DECODE_ROUND_BARRIER_TIMEOUT_MS"
    trace "prepare: model runtime range wait timeout ms=$SIM_QWEN3_RUNTIME_RANGE_WAIT_MS"
  fi
  if [[ "$SIM_W5_GUEST_ENGINE" == "openEuler" ]]; then
    if ! build_w4_openEuler_initramfs; then
      trace "FAIL: per-run openEuler initramfs build failed image=$RUN_INITRAMFS_IMAGE"
      return 1
    fi
  else
    if [[ -n "${SIM_W5_PYPTO_WORKER:-}" ]]; then
      trace "FAIL: the PyPTO W5 rank requires an openEuler guest"
      return 1
    fi
    if ! build_w4_initramfs; then
      trace "FAIL: per-run initramfs build failed image=$RUN_INITRAMFS_IMAGE"
      return 1
    fi
  fi
  if [[ ! -s "$RUN_INITRAMFS_IMAGE" ]]; then
    trace "FAIL: per-run initramfs output missing image=$RUN_INITRAMFS_IMAGE"
    return 1
  fi
  trace "prepare: guest engine=$SIM_W5_GUEST_ENGINE"
  if [[ "${SIM_W5_GUEST_BACKEND:-busybox}" == "openeuler" ]]; then
    trace "prepare: SIM_W5_GUEST_BACKEND=openeuler; verifying openEuler rootfs artifacts"
    local oe_guest_dir="${SIM_W5_OPENEULER_GUEST_DIR:-$OUT_DIR/openeuler_guest}"
    local oe_rootfs="${SIM_W5_OPENEULER_ROOTFS:-$oe_guest_dir/rootfs.qcow2}"
    if [[ ! -f "$oe_rootfs" ]]; then
      trace "FAIL: openEuler rootfs missing at $oe_rootfs"
      trace "  (run: ./guest-linux/aarch64/scripts/build_openeuler_guest.sh --rootfs-source docker)"
      return 1
    fi
    trace "prepare: openEuler rootfs ok path=$oe_rootfs ($(du -h "$oe_rootfs" | cut -f1))"
    # Write per-run env.sh to the 9p mount source so run_app_wrapper sources
    # it inside the guest. This mirrors what write_w4_initramfs_runner does
    # for the busybox path, but as a sourced file rather than inlined exports.
    local oe_env_dir="${SIM_W5_OPENEULER_ENV_DIR:-$oe_guest_dir/env}"
    mkdir -p "$oe_env_dir"
    write_w4_openeuler_env "$oe_env_dir/env.sh"
    trace "prepare: openEuler per-run env written path=$oe_env_dir/env.sh"
  fi
  trace "prepare: launch headless env run_id=$RUN_ID_BASE"
  set +e
  ENV_FILE="$env_file" RUN_ID="$RUN_ID_BASE" APPEND_EXTRA="$APPEND_BASE" QEMU_MEM="$QEMU_MEM" UB_SIM_PORT_NUM="$PORT_NUM" \
    UB_SIM_EXPERIMENTAL_FEATURES="$UB_SIM_EXPERIMENTAL_FEATURES" \
    SIM_W5_GUEST_ENGINE="$SIM_W5_GUEST_ENGINE" SIM_W5_OE_DISK_IMAGE="${SIM_W5_OE_DISK_IMAGE:-}" \
    INITRAMFS_IMAGE="$RUN_INITRAMFS_IMAGE" RDINIT="/bin/run_app" \
    SIM_W5_GUEST_BACKEND="${SIM_W5_GUEST_BACKEND:-busybox}" \
    SIM_W5_OPENEULER_GUEST_DIR="${SIM_W5_OPENEULER_GUEST_DIR:-}" \
    SIM_W5_OPENEULER_ROOTFS="${SIM_W5_OPENEULER_ROOTFS:-}" \
    SIM_W5_OPENEULER_ENV_DIR="${SIM_W5_OPENEULER_ENV_DIR:-}" \
    SIM_W5_OPENEULER_TOOLS_DIR="${SIM_W5_OPENEULER_TOOLS_DIR:-}" \
    SIM_W5_OPENEULER_MODULES_DIR="${SIM_W5_OPENEULER_MODULES_DIR:-}" \
    SIM_W5_OPENEULER_OVERLAY_DIR="${SIM_W5_OPENEULER_OVERLAY_DIR:-}" \
    SIM_W5_OPENEULER_INITRAMFS="${SIM_W5_OPENEULER_INITRAMFS:-}" \
    UB_FM_SHARED_DIR="$UB_FM_SHARED_DIR" \
    SIMPLER_HOST_VECTOR_MANIFEST="$SIMPLER_HOST_VECTOR_MANIFEST" \
    SIMPLER_HOST_MATMUL_MANIFEST="$SIMPLER_HOST_MATMUL_MANIFEST" \
    SIMPLER_HOST_ENGRAM_CONTEXT_MANIFEST="$SIMPLER_HOST_ENGRAM_CONTEXT_MANIFEST" \
    SIMPLER_QWEN3_PTO_RANGE_MANIFEST="$SIMPLER_QWEN3_PTO_RANGE_MANIFEST" \
    SIMPLER_DEEPSEEK_V4_FLASH_PTO_RANGE_MANIFEST="$SIMPLER_DEEPSEEK_V4_FLASH_PTO_RANGE_MANIFEST" \
    SIM_UAPI_W5_PROFILE="$SIM_UAPI_W5_PROFILE" \
    SIM_UAPI_W4_CHIPBACKEND_PROFILE="$SIM_UAPI_W4_CHIPBACKEND_PROFILE" \
    SIM_LINGQU_SHMEM_PTO_ENABLE="$SIM_LINGQU_SHMEM_PTO_ENABLE" \
    SIM_LINGQU_SHMEM_PTO_CNA_BASE="$SIM_LINGQU_SHMEM_PTO_CNA_BASE" \
    SIM_W5_RUN_ID="$RUN_ID_BASE" \
    SIM_W5_PTO_UB_GM_PROGRAM="$SIM_W5_PTO_UB_GM_PROGRAM" \
    SIM_QWEN3_DENSE_MODEL_ID="${SIM_QWEN3_DENSE_MODEL_ID:-}" \
    SIM_QWEN3_DENSE_MODEL_KEY="${SIM_QWEN3_DENSE_MODEL_KEY:-}" \
    SIM_QWEN3_DENSE_WEIGHTS_PATH="${SIM_QWEN3_DENSE_WEIGHTS_PATH:-}" \
    SIM_QWEN3_DENSE_VOCAB_SIZE="${SIM_QWEN3_DENSE_VOCAB_SIZE:-}" \
    SIM_QWEN3_DENSE_HIDDEN_SIZE="${SIM_QWEN3_DENSE_HIDDEN_SIZE:-}" \
    SIM_QWEN3_DENSE_INTERMEDIATE_SIZE="${SIM_QWEN3_DENSE_INTERMEDIATE_SIZE:-}" \
    SIM_QWEN3_DENSE_NUM_HIDDEN_LAYERS="${SIM_QWEN3_DENSE_NUM_HIDDEN_LAYERS:-}" \
    SIM_QWEN3_DENSE_NUM_ATTENTION_HEADS="${SIM_QWEN3_DENSE_NUM_ATTENTION_HEADS:-}" \
    SIM_QWEN3_DENSE_NUM_KEY_VALUE_HEADS="${SIM_QWEN3_DENSE_NUM_KEY_VALUE_HEADS:-}" \
    SIM_QWEN3_DENSE_HEAD_DIM="${SIM_QWEN3_DENSE_HEAD_DIM:-}" \
    SIM_QWEN3_DENSE_PREFILL_TOKENS="${SIM_QWEN3_DENSE_PREFILL_TOKENS:-}" \
    SIM_QWEN3_DENSE_DECODE_TOKENS="${SIM_QWEN3_DENSE_DECODE_TOKENS:-}" \
    SIM_QWEN3_DENSE_TP_NODES="${SIM_QWEN3_DENSE_TP_NODES:-}" \
    SIM_QWEN3_DENSE_HIDDEN_RANGE_BYTES="${SIM_QWEN3_DENSE_HIDDEN_RANGE_BYTES:-}" \
    SIM_QWEN3_DENSE_DECODE_HIDDEN_BYTES="${SIM_QWEN3_DENSE_DECODE_HIDDEN_BYTES:-}" \
    SIM_QWEN3_DENSE_KV_STATE_BYTES="${SIM_QWEN3_DENSE_KV_STATE_BYTES:-}" \
    SIM_QWEN3_DENSE_WEIGHTS_PATH="${SIM_QWEN3_DENSE_WEIGHTS_PATH:-}" \
    SIM_QWEN3_SAMPLER_TOP_K="$SIM_QWEN3_SAMPLER_TOP_K" \
    SIM_QWEN3_SAMPLER_TOP_P_MILLI="$SIM_QWEN3_SAMPLER_TOP_P_MILLI" \
    SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI="$SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI" \
    SIM_QWEN3_SAMPLER_SEED="$SIM_QWEN3_SAMPLER_SEED" \
    SIM_QWEN3_DECODE_ROUND_BARRIER_TIMEOUT_MS="$SIM_QWEN3_DECODE_ROUND_BARRIER_TIMEOUT_MS" \
    SIM_QWEN3_RUNTIME_RANGE_WAIT_MS="$SIM_QWEN3_RUNTIME_RANGE_WAIT_MS" \
    SIM_QWEN3_GUEST_ENGRAM_MODE="$SIM_QWEN3_GUEST_ENGRAM_MODE" \
    SIM_QWEN3_GUEST_ENGRAM_CONTEXT_OP="$SIM_QWEN3_GUEST_ENGRAM_CONTEXT_OP" \
    SIM_QWEN3_GUEST_ENGRAM_CONTEXT_CHUNK_ELEMS="$SIM_QWEN3_GUEST_ENGRAM_CONTEXT_CHUNK_ELEMS" \
    SIM_QWEN3_GUEST_ENGRAM_STATE_REF="$SIM_QWEN3_GUEST_ENGRAM_STATE_REF" \
    SIM_QWEN3_GUEST_ENGRAM_ROW_PREFETCH_REF="$SIM_QWEN3_GUEST_ENGRAM_ROW_PREFETCH_REF" \
    SIM_UAPI_QWEN3_OBJECT_REGISTRY_DIR="$SIM_UAPI_QWEN3_OBJECT_REGISTRY_DIR" \
    SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT="$SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT" \
    SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT_GUEST="$SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT_GUEST" \
    SIM_W5_FLASH_WEIGHT_CATALOG="$SIM_W5_FLASH_WEIGHT_CATALOG" \
    SIM_W5_FLASH_WEIGHT_CATALOG_GUEST="$SIM_W5_FLASH_WEIGHT_CATALOG_GUEST" \
    SIM_W5_MEMORY_SERVICE="$SIM_W5_MEMORY_SERVICE" \
    SIM_W5_SERVING_REQUEST_ID="$SIM_W5_SERVING_REQUEST_ID" \
    SIM_W5_SERVING_REQUESTS_FILE="$SIM_W5_SERVING_REQUESTS_FILE" \
    SIM_W5_SERVING_REQUESTS_FILE_GUEST="$SIM_W5_SERVING_REQUESTS_FILE_GUEST" \
    SIM_W5_SERVING_REQUEST_COUNT="$SIM_W5_SERVING_REQUEST_COUNT" \
    SIM_W5_SERVING_DECODE_STEPS_TOTAL="$SIM_W5_SERVING_DECODE_STEPS_TOTAL" \
    SIM_W5_SERVING_QUEUE="$SIM_W5_SERVING_QUEUE" \
    SIM_W5_SERVING_INGRESS="$SIM_W5_SERVING_INGRESS" \
    SIM_W5_TEST_MEMORY_DECISION_STORE="$SIM_W5_TEST_MEMORY_DECISION_STORE" \
    SIM_W5_TEST_MEMORY_SHORTPATH_LOOKUP_MODE="$SIM_W5_TEST_MEMORY_SHORTPATH_LOOKUP_MODE" \
    SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND="$SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND" \
    SIM_W5_TEST_MEMORY_SHORTPATH_DECISION_ID="$SIM_W5_TEST_MEMORY_SHORTPATH_DECISION_ID" \
    SIM_W5_TEST_MEMORY_SHORTPATH_SUPPORT_ID="$SIM_W5_TEST_MEMORY_SHORTPATH_SUPPORT_ID" \
    SIM_W5_TEST_MEMORY_SHORTPATH_ACTION="$SIM_W5_TEST_MEMORY_SHORTPATH_ACTION" \
    SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_ID="$SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_ID" \
    SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_START="$SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_START" \
    SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_END="$SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_END" \
    SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_KIND="$SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_KIND" \
    SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_CHECKSUM="$SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_CHECKSUM" \
    SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_REF="$SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_REF" \
    SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_REF="$SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_REF" \
    SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_COUNT="$SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_COUNT" \
    SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_START="$SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_START" \
    SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_END="$SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_END" \
    SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_POSITION="$SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_POSITION" \
    SIM_W5_TEST_MEMORY_SHORTPATH_PROOF_CHECKSUM="$SIM_W5_TEST_MEMORY_SHORTPATH_PROOF_CHECKSUM" \
    SIM_W5_TEST_MEMORY_SHORTPATH_EXECUTE="$SIM_W5_TEST_MEMORY_SHORTPATH_EXECUTE" \
	    SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT="$SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT" \
	    SIM_W5_TEST_MEMORY_SHORTPATH_STREAM="$SIM_W5_TEST_MEMORY_SHORTPATH_STREAM" \
	    SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH="$SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH_GUEST" \
	    SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT="$SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT" \
	    SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH="$SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH_GUEST" \
	    SIM_W5_TEST_MEMORY_PREFETCH_PLAN_ID="$SIM_W5_TEST_MEMORY_PREFETCH_PLAN_ID" \
    SIM_W5_TEST_MEMORY_PREFETCH_SCOPE="$SIM_W5_TEST_MEMORY_PREFETCH_SCOPE" \
    SIM_W5_TEST_MEMORY_PREFETCH_TARGET_STEP_INDEX="$SIM_W5_TEST_MEMORY_PREFETCH_TARGET_STEP_INDEX" \
    SIM_W5_TEST_MEMORY_PREFETCH_CHECKSUM="$SIM_W5_TEST_MEMORY_PREFETCH_CHECKSUM" \
    SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_IDS="$SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_IDS" \
    SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_CHECKSUMS="$SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_CHECKSUMS" \
    SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_REFS="$SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_REFS" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_REUSE_PLAN_ID="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_REUSE_PLAN_ID" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_ACTION="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_ACTION" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_ID="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_ID" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_CHECKSUM="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_CHECKSUM" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_REF="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_REF" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_PROOF_CHECKSUM="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_PROOF_CHECKSUM" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_MATCHED_TOKENS="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_MATCHED_TOKENS" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_REPLAY_SUFFIX_TOKENS="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_REPLAY_SUFFIX_TOKENS" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH="$SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH_GUEST" \
    SIM_W5_TEST_MEMORY_GSVA_KV="$SIM_W5_TEST_MEMORY_GSVA_KV" \
    SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH="$SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH" \
    SIM_ENGRAM_SIMT_ARTIFACT_DIR="${SIM_ENGRAM_SIMT_ARTIFACT_DIR:-}" \
    SIM_ENGRAM_SIMT_SELECTED_SYMBOL="${SIM_ENGRAM_SIMT_SELECTED_SYMBOL:-}" \
    SIM_ENGRAM_SIMT_SELECTED_CASE="${SIM_ENGRAM_SIMT_SELECTED_CASE:-}" \
    SIM_ENGRAM_SIMT_BINARY_PATH="${SIM_ENGRAM_SIMT_BINARY_PATH:-}" \
    SIM_ENGRAM_SIMT_KERNEL_LIBRARY_PATH="${SIM_ENGRAM_SIMT_KERNEL_LIBRARY_PATH:-}" \
    "$SCRIPT_DIR/launch_ub_eight_node_headless.sh" >/dev/null
  launch_rc=$?
  set -e
  if (( launch_rc != 0 )); then
    trace "FAIL: headless launch/preflight failed rc=$launch_rc"
    if [[ -f "$control_log" ]]; then
      trace "headless control log tail follows path=$control_log"
      tail -n 80 "$control_log" | sed 's/^/[w4guest8] control: /' | tee -a "$TRACE_FILE" >&2
    fi
    return 1
  fi
  if [[ ! -f "$env_file" ]]; then
    trace "FAIL: headless env file was not created path=$env_file"
    if [[ -f "$control_log" ]]; then
      trace "headless control log tail follows path=$control_log"
      tail -n 80 "$control_log" | sed 's/^/[w4guest8] control: /' | tee -a "$TRACE_FILE" >&2
    fi
    return 1
  fi
  source "$env_file"
  append_run_artifact_cleanup
  trace_run_artifact_paths

  for node_id in "${NODE_IDS[@]}"; do
    guest_log="$RUN_DIR/${node_id}_guest.log"
    if [[ "$SIM_W5_SERVING_QUEUE" == "1" ]]; then
      trace "wait W5 serving entry ready: $node_id"
      local serving_ready_mode="serial-line"
      if [[ "$SIM_W5_SERVING_INGRESS" == "nodeA" && "$node_id" != "nodeA" ]]; then
        serving_ready_mode="nodeA-worker"
      fi
      if ! wait_for_log_pattern "$guest_log" "\\[w4guest8:initramfs\\] serving_entry ready mode=$serving_ready_mode role=$node_id entry=nodeA" "$BOOT_WAIT_SECS"; then
        trace "FAIL: W5 serving entry ready timeout for $node_id"
        return 1
      fi
      continue
    fi
    trace "wait initramfs runner gate: $node_id"
    if ! wait_for_log_pattern "$guest_log" "\\[w4guest8:(initramfs|openeuler)\\] start step=0 $node_id" "$BOOT_WAIT_SECS"; then
      trace "FAIL: initramfs runner gate timeout for $node_id"
      return 1
    fi
  done
  if [[ "$SIM_W5_SERVING_QUEUE" == "1" ]]; then
    trace "W5 serving entry ready for all $SIM_W5_CLUSTER_NODE_COUNT nodes env_file=$env_file"
  else
    trace "initramfs runner gate ok for all $SIM_W5_CLUSTER_NODE_COUNT nodes"
  fi
  return 0
}

main() {
  local exit_code=1
  local step

  if [[ "${1:-}" == "--validate-w5-artifact-sizes-only" ]]; then
    shift
    run_w5_artifact_size_validation_cli "$@"
    exit "$?"
  fi

  if ! prepare_environment; then
    [[ -n "${CLEANUP_SCRIPT:-}" ]] && cleanup_headless_env "$CLEANUP_SCRIPT"
    exit 1
  fi

  if [[ "$SIM_W5_SERVING_QUEUE" == "1" ]]; then
    trace "PASS: W5 serving queue ready env_file=$RUN_ENV_FILE"
    if [[ -n "$SIM_W5_SERVING_SUBMIT_REQUESTS_FILE" ]]; then
      trace "submit W5 serving requests file=$SIM_W5_SERVING_SUBMIT_REQUESTS_FILE env_file=$RUN_ENV_FILE"
      if [[ -z "$SIM_W5_SERVING_REQUEST_COUNT" ]]; then
        SIM_W5_SERVING_REQUEST_COUNT="$("$SCRIPT_DIR/w5_serving_entry.py" --requests "$SIM_W5_SERVING_SUBMIT_REQUESTS_FILE" --print-request-count)"
      fi
      if [[ -z "$SIM_W5_SERVING_DECODE_STEPS_TOTAL" ]]; then
        SIM_W5_SERVING_DECODE_STEPS_TOTAL="$("$SCRIPT_DIR/w5_serving_entry.py" --requests "$SIM_W5_SERVING_SUBMIT_REQUESTS_FILE" --print-total-decode-steps)"
      fi
      local submit_args=(
        --env-file "$RUN_ENV_FILE"
        --requests "$SIM_W5_SERVING_SUBMIT_REQUESTS_FILE"
        --wait-done
        --wait-timeout "$SIM_W5_SERVING_SUBMIT_WAIT_SECS"
      )
      if [[ "$SIM_W5_SERVING_INGRESS" == "nodeA" ]]; then
        submit_args+=(--fanout nodeA --wait-targets cluster)
      fi
      if ! "$SCRIPT_DIR/run_w5_serving_submit.sh" \
          "${submit_args[@]}"; then
        trace "FAIL: W5 serving submit failed file=$SIM_W5_SERVING_SUBMIT_REQUESTS_FILE"
        [[ -n "${CLEANUP_SCRIPT:-}" ]] && cleanup_headless_env "$CLEANUP_SCRIPT"
        exit 1
      fi
      for node_id in "${NODE_IDS[@]}"; do
        if ! validate_serving_request_node_log "$node_id" "$RUN_DIR/${node_id}_guest.log"; then
          trace "FAIL: W5 serving request validation failed node=$node_id file=$SIM_W5_SERVING_SUBMIT_REQUESTS_FILE"
          [[ -n "${CLEANUP_SCRIPT:-}" ]] && cleanup_headless_env "$CLEANUP_SCRIPT"
          exit 1
        fi
      done
      trace "PASS: W5 serving requests completed file=$SIM_W5_SERVING_SUBMIT_REQUESTS_FILE"
      [[ -n "${CLEANUP_SCRIPT:-}" ]] && cleanup_headless_env "$CLEANUP_SCRIPT"
      echo "W5 serving requests completed"
      echo "$RUN_ENV_FILE"
      exit 0
    fi
    echo "W5 serving queue ready"
    echo "$RUN_ENV_FILE"
    exit 0
  fi

  if ! run_w4_app 0; then
    if [[ -n "$SIM_UAPI_W5_PROFILE" ]]; then
      trace "FAIL: W5 inference cluster validation failed nodes=$SIM_W5_CLUSTER_NODE_COUNT profile=$SIM_UAPI_W5_PROFILE"
    else
      trace "FAIL: W4 guest resource-backed uapi/chipbackend service coverage validation failed nodes=$SIM_W5_CLUSTER_NODE_COUNT"
    fi
    [[ -n "${CLEANUP_SCRIPT:-}" ]] && cleanup_headless_env "$CLEANUP_SCRIPT"
    exit 1
  fi

  if true; then
    exit_code=0
    emit_w4_run_summary || true
    if ! validate_w5_engram_context_summary; then
      [[ -n "${CLEANUP_SCRIPT:-}" ]] && cleanup_headless_env "$CLEANUP_SCRIPT"
      exit 1
    fi
    if ! validate_w5_boundary_observation_summary; then
      [[ -n "${CLEANUP_SCRIPT:-}" ]] && cleanup_headless_env "$CLEANUP_SCRIPT"
      exit 1
    fi
    if ! validate_w5_artifact_sizes; then
      [[ -n "${CLEANUP_SCRIPT:-}" ]] && cleanup_headless_env "$CLEANUP_SCRIPT"
      exit 1
    fi
    if ! emit_w5_inference_run_report; then
      [[ -n "${CLEANUP_SCRIPT:-}" ]] && cleanup_headless_env "$CLEANUP_SCRIPT"
      exit 1
    fi
    if [[ -n "$SIM_UAPI_W5_PROFILE" ]]; then
      trace "PASS: W5 inference cluster nodes=$SIM_W5_CLUSTER_NODE_COUNT profile=$SIM_UAPI_W5_PROFILE"
      echo "$SIM_W5_CLUSTER_NODE_COUNT-node W5 inference cluster validation passed"
    else
      trace "PASS: W4 guest resource-backed uapi/chipbackend service coverage validated nodes=$SIM_W5_CLUSTER_NODE_COUNT"
      echo "$SIM_W5_CLUSTER_NODE_COUNT-node W4 guest validation passed"
    fi
  fi

  [[ -n "${CLEANUP_SCRIPT:-}" ]] && cleanup_headless_env "$CLEANUP_SCRIPT"
  exit "$exit_code"
}

main "$@"
