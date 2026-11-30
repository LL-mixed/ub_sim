#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
WORKSPACE_ROOT="$(cd "$ROOT_DIR/../.." && pwd)"
RUN_ID="${RUN_ID:-$(date +%Y-%m-%d_%H-%M-%S)_headless8_${RANDOM}}"
# Keep the shared path short for macOS UNIX sockets and unique per launch.
SOCKET_SUFFIX="${SOCKET_SUFFIX:-$$_${RANDOM}}"

KERNEL_IMAGE="${KERNEL_IMAGE:-$ROOT_DIR/out/Image}"
INITRAMFS_IMAGE="${INITRAMFS_IMAGE:-$ROOT_DIR/out/initramfs.cpio.gz}"
RDINIT="${RDINIT:-/bin/run_app}"
# SIM_W5_GUEST_BACKEND controls the userspace the QEMU guest runs.
#   busybox (default): -initrd cpio.gz with rdinit=/bin/run_app, initramfs
#                      built by build_initramfs.sh.
#   openeuler         : -drive rootfs.qcow2 (qcow2 + 9p env), rootfs built by
#                      build_openeuler_guest.sh; tools/modules baked into the
#                      image, per-run env injected via 9p (tag w5env).
# Path defaults are wired in below (after SHARED_DIR is defined).
SIM_W5_GUEST_BACKEND="${SIM_W5_GUEST_BACKEND:-busybox}"
case "$SIM_W5_GUEST_BACKEND" in
  busybox|openeuler) ;;
  *) echo "unknown SIM_W5_GUEST_BACKEND=$SIM_W5_GUEST_BACKEND (use busybox|openeuler)" >&2; exit 2 ;;
esac
SIM_W5_CLUSTER_NODE_COUNT="${SIM_W5_CLUSTER_NODE_COUNT:-8}"
case "$SIM_W5_CLUSTER_NODE_COUNT" in
  2)
    DEFAULT_TOPOLOGY_FILE="$WORKSPACE_ROOT/vendor/ub_topology_two_node_v1_extended.ini"
    DEFAULT_SCENARIO_CONFIG="$WORKSPACE_ROOT/scenarios/mvp_2host_single_domain.yaml"
    DEFAULT_PORT_NUM=2
    NODE_IDS=(nodeA nodeB)
    NODE_IPS=(10.0.0.1 10.0.0.2)
    ;;
  3)
    DEFAULT_TOPOLOGY_FILE="$WORKSPACE_ROOT/vendor/ub_topology_three_node_full_mesh.ini"
    DEFAULT_SCENARIO_CONFIG="$WORKSPACE_ROOT/scenarios/mvp_3host_single_domain.yaml"
    DEFAULT_PORT_NUM=2
    NODE_IDS=(nodeA nodeB nodeC)
    NODE_IPS=(10.0.0.1 10.0.0.2 10.0.0.3)
    ;;
  4)
    DEFAULT_TOPOLOGY_FILE="$WORKSPACE_ROOT/vendor/ub_topology_four_node_full_mesh.ini"
    DEFAULT_SCENARIO_CONFIG="$WORKSPACE_ROOT/scenarios/mvp_4host_single_domain.yaml"
    DEFAULT_PORT_NUM=3
    NODE_IDS=(nodeA nodeB nodeC nodeD)
    NODE_IPS=(10.0.0.1 10.0.0.2 10.0.0.3 10.0.0.4)
    ;;
  8)
    DEFAULT_TOPOLOGY_FILE="$WORKSPACE_ROOT/vendor/ub_topology_eight_node_full_mesh.ini"
    DEFAULT_SCENARIO_CONFIG="$WORKSPACE_ROOT/scenarios/mvp_8host_single_domain.yaml"
    DEFAULT_PORT_NUM=7
    NODE_IDS=(nodeA nodeB nodeC nodeD nodeE nodeF nodeG nodeH)
    NODE_IPS=(10.0.0.1 10.0.0.2 10.0.0.3 10.0.0.4 10.0.0.5 10.0.0.6 10.0.0.7 10.0.0.8)
    ;;
  *)
    echo "SIM_W5_CLUSTER_NODE_COUNT must be 2, 3, 4, or 8: $SIM_W5_CLUSTER_NODE_COUNT" >&2
    exit 2
    ;;
esac
TOPOLOGY_FILE="${TOPOLOGY_FILE:-$DEFAULT_TOPOLOGY_FILE}"
ENTITY_PLAN_FILE="${UB_FM_ENTITY_PLAN_FILE:-$WORKSPACE_ROOT/vendor/ub_topology_two_node_v2_entity.ini}"
ENTITY_COUNT="${UB_SIM_ENTITY_COUNT:-2}"
PORT_NUM="${UB_SIM_PORT_NUM:-$DEFAULT_PORT_NUM}"
if [[ -n "${UB_FM_SHARED_DIR:-}" ]]; then
  SHARED_DIR="$UB_FM_SHARED_DIR"
  SHARED_DIR_OWNED=0
else
  SHARED_DIR="/tmp/ub-qemu-links-eight-${SOCKET_SUFFIX}"
  SHARED_DIR_OWNED=1
fi
QMP_DIR="${SHARED_DIR}/qmp"
SERIAL_DIR="${SHARED_DIR}/serial"
MON_DIR="${SHARED_DIR}/mon"
UB_QEMU_RUNTIME_DIR="${UB_QEMU_RUNTIME_DIR:-${SHARED_DIR}/xdg_runtime}"

# When SIM_W5_GUEST_BACKEND=openeuler, point at the artifacts produced by
# build_openeuler_guest.sh. Override with env vars to use a different rootfs.
OPENEULER_GUEST_DIR="${SIM_W5_OPENEULER_GUEST_DIR:-$ROOT_DIR/out/openeuler_guest}"
OPENEULER_ROOTFS_BASE="${SIM_W5_OPENEULER_ROOTFS:-$OPENEULER_GUEST_DIR/rootfs.qcow2}"
OPENEULER_ENV_DIR="${SIM_W5_OPENEULER_ENV_DIR:-$OPENEULER_GUEST_DIR/env}"
OPENEULER_TOOLS_DIR="${SIM_W5_OPENEULER_TOOLS_DIR:-$OPENEULER_GUEST_DIR/tools}"
OPENEULER_MODULES_DIR="${SIM_W5_OPENEULER_MODULES_DIR:-$OPENEULER_GUEST_DIR/modules}"
OPENEULER_OVERLAY_DIR="${SIM_W5_OPENEULER_OVERLAY_DIR:-$SHARED_DIR/overlays}"
SIMPLER_HOST_VECTOR_MANIFEST="${SIMPLER_HOST_VECTOR_MANIFEST:-/tmp/simpler-host-vector-artifacts/host_vector_manifest.json}"
SIMPLER_HOST_MATMUL_MANIFEST="${SIMPLER_HOST_MATMUL_MANIFEST:-/tmp/simpler-host-matmul-artifacts/host_matmul_manifest.json}"
SIMPLER_HOST_ENGRAM_CONTEXT_MANIFEST="${SIMPLER_HOST_ENGRAM_CONTEXT_MANIFEST:-/tmp/simpler-host-engram-context-artifacts/host_engram_context_manifest.json}"
SIMPLER_QWEN3_PTO_RANGE_MANIFEST="${SIMPLER_QWEN3_PTO_RANGE_MANIFEST:-}"
SIMPLER_DEEPSEEK_V4_FLASH_PTO_RANGE_MANIFEST="${SIMPLER_DEEPSEEK_V4_FLASH_PTO_RANGE_MANIFEST:-}"
SIM_UAPI_W5_PROFILE="${SIM_UAPI_W5_PROFILE:-}"
SIM_UAPI_W4_CHIPBACKEND_PROFILE="${SIM_UAPI_W4_CHIPBACKEND_PROFILE:-host_vector}"
SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT_GUEST="${SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT_GUEST:-${SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT:-}}"
SIM_W5_MEMORY_SERVICE="${SIM_W5_MEMORY_SERVICE:-}"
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
SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT="${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_STREAM="${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH="${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT="${SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT:-}"
SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH="${SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH:-}"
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
SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT:-}"
SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH:-}"
SIM_W5_TEST_MEMORY_GSVA_KV="${SIM_W5_TEST_MEMORY_GSVA_KV:-}"
SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH="${SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH:-}"
SIM_W5_SERVING_QUEUE="${SIM_W5_SERVING_QUEUE:-0}"
SIM_UAPI_SCENARIO_CONFIG="${SIM_UAPI_SCENARIO_CONFIG:-$DEFAULT_SCENARIO_CONFIG}"
REMOTE_MEMORY_MODEL_MANIFEST="${REMOTE_MEMORY_MODEL_MANIFEST:-}"
ASYNC_LOAD_MODEL="${ASYNC_LOAD_MODEL:-}"
VOID_RESPONSE_POLICY="${VOID_RESPONSE_POLICY:-}"
SOURCE_VOID_RESPONSE_POLICY="${SOURCE_VOID_RESPONSE_POLICY:-}"
SIM_LINGQU_SHMEM_PTO_ENABLE="${SIM_LINGQU_SHMEM_PTO_ENABLE:-0}"
SIM_LINGQU_SHMEM_PTO_CNA_BASE="${SIM_LINGQU_SHMEM_PTO_CNA_BASE:-0xf001}"
OUT_DIR="$ROOT_DIR/out"
LOG_DIR="$ROOT_DIR/logs"
APPEND_EXTRA="${APPEND_EXTRA:-linqu_probe_skip=1 linqu_probe_load_helper=1}"
QEMU_MEM="${QEMU_MEM:-2G}"
QEMU_SMP="${QEMU_SMP:-2}"
QEMU_CPU="${QEMU_CPU:-cortex-a57}"
QEMU_ACCEL="${QEMU_ACCEL:-tcg}"
SIM_GUEST_WORKSPACE="${SIM_GUEST_WORKSPACE:-}"
if [[ -n "$SIM_GUEST_WORKSPACE" && ! -d "$SIM_GUEST_WORKSPACE" ]]; then
  echo "SIM_GUEST_WORKSPACE must name an existing directory" >&2
  exit 2
fi
CONTROL_LOG="$LOG_DIR/${RUN_ID}_headless8/control.log"
CLEANUP_SCRIPT="$OUT_DIR/headless_eight_node_cleanup.${RUN_ID}.sh"
ENV_FILE="${ENV_FILE:-$OUT_DIR/headless_eight_node_env.${RUN_ID}.sh}"

source "$SCRIPT_DIR/qemu_ub_common.sh"
APPEND_EXTRA="$(ensure_sim_kernel_append_defaults "$APPEND_EXTRA")"

need_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "missing required command: $cmd" >&2
    exit 1
  fi
}

log() {
  echo "[headless8] $*" | tee -a "$CONTROL_LOG"
}

validate_qwen3_weights_path() {
  if [[ "$SIM_UAPI_W4_CHIPBACKEND_PROFILE" != "qwen3_dense_reference" && "$SIM_UAPI_W4_CHIPBACKEND_PROFILE" != "qwen3_dense" ]]; then
    return 0
  fi
  local weights_path="${SIM_QWEN3_DENSE_WEIGHTS_PATH:-}"
  local required

  if [[ -z "$weights_path" ]]; then
    echo "[headless8] $SIM_UAPI_W4_CHIPBACKEND_PROFILE requires SIM_QWEN3_DENSE_WEIGHTS_PATH" >&2
    return 1
  fi
  if [[ ! -d "$weights_path" ]]; then
    echo "[headless8] qwen3 weights path is not a directory: $weights_path" >&2
    return 1
  fi
  for required in config.json tokenizer.json; do
    if [[ ! -f "$weights_path/$required" ]]; then
      echo "[headless8] qwen3 weights path missing $required in $weights_path" >&2
      return 1
    fi
  done
  if [[ ! -f "$weights_path/model.safetensors" && ! -f "$weights_path/model.safetensors.index.json" ]]; then
    echo "[headless8] qwen3 weights path missing model.safetensors or model.safetensors.index.json in $weights_path" >&2
    return 1
  fi
  return 0
}

wait_for_qemu_socket() {
  local node_id="$1"
  local qmp_socket="$2"
  local pid_file="$3"
  local max_wait_seconds="${4:-30}"
  local wait_interval_seconds=0.1
  local max_attempts=$(( max_wait_seconds * 10 ))
  local attempt=0
  local sleep_ms=100
  local sleep_seconds=$(awk "BEGIN { printf \"%.1f\", $sleep_ms / 1000.0 }")

  while (( attempt < max_attempts )); do
    if [[ -S "$qmp_socket" ]]; then
      return 0
    fi

    if [[ -f "$pid_file" ]]; then
      local pid
      pid="$(cat "$pid_file" 2>/dev/null || true)"
      if [[ -n "${pid:-}" ]] && ! kill -0 "$pid" 2>/dev/null; then
        log "qemu exited before QMP socket ready: node=$node_id pid=$pid qmp=$qmp_socket"
        return 1
      fi
    fi

    sleep "$sleep_seconds"
    attempt=$(( attempt + 1 ))
  done

  log "timeout waiting for QMP socket: node=$node_id qmp=$qmp_socket"
  return 1
}

cont_qemu() {
  local qmp_socket="$1"
  local attempt=0
  while (( attempt < 80 )); do
    if python3 - "$qmp_socket" <<'PY'
import socket
import sys
path = sys.argv[1]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect(path)
s.recv(4096)
s.sendall(b'{"execute":"qmp_capabilities"}\r\n')
s.recv(4096)
s.sendall(b'{"execute":"cont"}\r\n')
s.recv(4096)
s.close()
PY
    then
      return 0
    fi
    sleep 0.2
    attempt=$((attempt + 1))
  done
  return 1
}

start_node() {
  local node_id="$1"
  local local_ip="$2"
  local mon_socket="$3"
  local serial_socket="$4"
  local qemu_log="$5"
  local guest_log="$6"
  local pid_file="$7"
  local qmp_socket="$8"
  local node_index="$9"
  local node_append_extra="$APPEND_EXTRA linqu_ipourma_ipv4=$local_ip"
  local pto_ub_gm_args=()
  local qemu_pid
  local remote_model_args=()
  local async_load_args=()
  local void_response_args=()
  local oe_disk_args=()
  local append_args

  node_append_extra="$node_append_extra linqu_node_idx=$node_index"
  node_append_extra="$node_append_extra linqu_node_count=$SIM_W5_CLUSTER_NODE_COUNT"
  if [[ "$SIM_LINGQU_SHMEM_PTO_ENABLE" == "1" ]]; then
    local pto_device_cna=$((SIM_LINGQU_SHMEM_PTO_CNA_BASE + node_index))

    node_append_extra="$node_append_extra linqu_shmem_pto_direct=1"
    node_append_extra="$node_append_extra lingqu_shmem_pto_requester_cna=$pto_device_cna"
    pto_ub_gm_args=(
      -global "ubc.pto-device-cna=$pto_device_cna"
    )
  fi
  append_args="console=ttyAMA0 rdinit=${RDINIT} ${node_append_extra}"

  if [[ -n "${SIM_W5_OE_DISK_IMAGE:-}" ]]; then
    oe_disk_args=(
      -drive "file=$OE_OVERLAY_DIR/${node_id}.qcow2,format=qcow2,if=virtio"
    )
    append_args="console=ttyAMA0 root=/dev/mapper/openeuler_bogon-root rw init=/init enforcing=0 ${node_append_extra}"
  fi

  if [[ -n "$REMOTE_MEMORY_MODEL_MANIFEST" ]]; then
    remote_model_args=(
      -global "ubc.remote-memory-model-manifest=$REMOTE_MEMORY_MODEL_MANIFEST"
    )
  fi
  if [[ -n "$ASYNC_LOAD_MODEL" ]]; then
    async_load_args=(
      -global "ubc.async-load-model=$ASYNC_LOAD_MODEL"
    )
  fi
  if [[ -n "$VOID_RESPONSE_POLICY" ]]; then
    void_response_args=(
      -global "ubc.void-response-policy=$VOID_RESPONSE_POLICY"
    )
  fi
  if [[ -n "$SOURCE_VOID_RESPONSE_POLICY" ]]; then
    void_response_args+=(
      -global "ubc.source-void-response-policy=$SOURCE_VOID_RESPONSE_POLICY"
    )
  fi

  # Build the QEMU argv array. The base args are shared between busybox and
  # openeuler backends; the backend-specific args are appended at the end.
  local -a guest_qemu_args=(
    -S
    -M virt,gic-version=3,its=on,ummu=on,ub-cluster-mode=on
    -cpu "$QEMU_CPU"
    -accel "$QEMU_ACCEL"
    -smp "$QEMU_SMP"
    -m "$QEMU_MEM"
    -nodefaults
    -display none
    "${remote_model_args[@]}"
    "${async_load_args[@]}"
    "${void_response_args[@]}"
    "${pto_ub_gm_args[@]}"
    -qmp unix:"$qmp_socket",server=on,wait=off
    -chardev socket,id=mon0,path="$mon_socket",server=on,wait=off
    -mon chardev=mon0,mode=readline
    -chardev socket,id=ser0,path="$serial_socket",server=on,wait=off,logfile="$guest_log",logappend=off
    -serial chardev:ser0
  )
  if [[ -n "$SIM_GUEST_WORKSPACE" ]]; then
    guest_qemu_args+=(
      -fsdev "local,id=ubwork,path=$SIM_GUEST_WORKSPACE,security_model=none,multidevs=remap"
      -device virtio-9p-pci,fsdev=ubwork,mount_tag=ubwork
    )
  fi

  if [[ "$UB_GUEST_ENGINE" == "openEuler" ]]; then
    ub_guest_boot_args "$node_id" "console=ttyAMA0 rdinit=${RDINIT} ${node_append_extra}"
    guest_qemu_args+=(-kernel "$KERNEL_IMAGE" "${UB_GUEST_BOOT_ARGS[@]}")
  elif [[ "$SIM_W5_GUEST_BACKEND" == "openeuler" ]]; then
    # Per-node overlay qcow2 (lazy-create if missing). Uses qemu-img from the
    # same QEMU build the cluster uses; falls back to PATH lookup; if neither
    # is available, makes a per-node full copy of the base image so each QEMU
    # process still gets its own write lock.
    mkdir -p "$OPENEULER_OVERLAY_DIR"
    local overlay="$OPENEULER_OVERLAY_DIR/${node_id}.qcow2"
    if [[ ! -f "$overlay" ]]; then
      # Prefer the qemu-img built alongside QEMU; if absent, fall back to PATH.
      local qemu_img_bin="${QEMU_IMG_BIN:-}"
      if [[ -z "$qemu_img_bin" ]]; then
        local qemu_dir
        qemu_dir="$(dirname "$QEMU_BIN")"
        [[ -x "$qemu_dir/qemu-img" ]] && qemu_img_bin="$qemu_dir/qemu-img"
      fi
      [[ -z "$qemu_img_bin" ]] && qemu_img_bin="$(command -v qemu-img 2>/dev/null || true)"
      if [[ -n "$qemu_img_bin" ]]; then
        "$qemu_img_bin" create -f qcow2 -F qcow2 -b "$OPENEULER_ROOTFS_BASE" "$overlay" >/dev/null
      else
        log "warning: qemu-img not found; making per-node copy of base image"
        cp -a "$OPENEULER_ROOTFS_BASE" "$overlay"
      fi
    fi
    # initramfs loads virtio modules (modular in openeuler_defconfig) then
    # switch_roots to systemd on /dev/vda. Built by build_openeuler_guest.sh.
    local openeuler_initramfs="${SIM_W5_OPENEULER_INITRAMFS:-$OPENEULER_GUEST_DIR/initramfs.cpio.gz}"
    if [[ ! -f "$openeuler_initramfs" ]]; then
      log "warning: openeuler initramfs missing at $openeuler_initramfs (kernel may fail to mount /dev/vda)"
    fi
    guest_qemu_args+=(
      -drive "file=$overlay,format=qcow2,if=virtio"
      -virtfs "local,path=$OPENEULER_ENV_DIR,mount_tag=w5env,security_model=none,fmode=0644,dmode=0755"
      -virtfs "local,path=$OPENEULER_TOOLS_DIR,mount_tag=w5tools,security_model=none,fmode=0755,dmode=0755"
      -virtfs "local,path=$OPENEULER_MODULES_DIR,mount_tag=w5modules,security_model=none,fmode=0644,dmode=0755"
      -kernel "$KERNEL_IMAGE"
      -initrd "$openeuler_initramfs"
      -append "console=ttyAMA0 root=/dev/vda rw rootfstype=ext4 init=/init ${node_append_extra}"
    )
  else
    guest_qemu_args+=(
      -kernel "$KERNEL_IMAGE"
      -initrd "$INITRAMFS_IMAGE"
      "${oe_disk_args[@]}"
      -append "$append_args"
    )
  fi

  nohup env \
    UB_FM_NODE_ID="$node_id" \
    LINQU_UB_NODE_COUNT="$SIM_W5_CLUSTER_NODE_COUNT" \
    UB_FM_TOPOLOGY_FILE="$TOPOLOGY_FILE" \
    UB_FM_SHARED_DIR="$SHARED_DIR" \
    UB_SIM_ENTITY_COUNT="$ENTITY_COUNT" \
    UB_SIM_PORT_NUM="$PORT_NUM" \
    UB_FM_ENTITY_PLAN_FILE="$ENTITY_PLAN_FILE" \
    SIMPLER_HOST_VECTOR_MANIFEST="$SIMPLER_HOST_VECTOR_MANIFEST" \
      SIMPLER_HOST_MATMUL_MANIFEST="$SIMPLER_HOST_MATMUL_MANIFEST" \
      SIMPLER_HOST_ENGRAM_CONTEXT_MANIFEST="$SIMPLER_HOST_ENGRAM_CONTEXT_MANIFEST" \
      SIMPLER_QWEN3_PTO_RANGE_MANIFEST="$SIMPLER_QWEN3_PTO_RANGE_MANIFEST" \
      SIMPLER_DEEPSEEK_V4_FLASH_PTO_RANGE_MANIFEST="$SIMPLER_DEEPSEEK_V4_FLASH_PTO_RANGE_MANIFEST" \
      SIM_UAPI_W5_PROFILE="$SIM_UAPI_W5_PROFILE" \
      SIM_UAPI_W4_CHIPBACKEND_PROFILE="$SIM_UAPI_W4_CHIPBACKEND_PROFILE" \
    SIM_W5_FLASH_WEIGHT_CATALOG="${SIM_W5_FLASH_WEIGHT_CATALOG:-}" \
    SIM_W5_RUN_ID="${SIM_W5_RUN_ID:-$RUN_ID}" \
    SIM_W5_MEMORY_SERVICE="${SIM_W5_MEMORY_SERVICE:-}" \
    SIM_W5_MEMORY_STORE="${SIM_W5_MEMORY_STORE:-}" \
    SIM_W5_MEMORY_OBJECT_STORE="${SIM_W5_MEMORY_OBJECT_STORE:-}" \
    SIM_W5_MEMORY_ENGRAM_STATE="${SIM_W5_MEMORY_ENGRAM_STATE:-}" \
    SIM_W5_MEMORY_REGISTRY_DIR="${SIM_W5_MEMORY_REGISTRY_DIR:-}" \
    SIM_W5_TEST_MEMORY_DECISION_STORE="${SIM_W5_TEST_MEMORY_DECISION_STORE:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_LOOKUP_MODE="${SIM_W5_TEST_MEMORY_SHORTPATH_LOOKUP_MODE:-}" \
    SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND="${SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_DECISION_ID="${SIM_W5_TEST_MEMORY_SHORTPATH_DECISION_ID:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_SUPPORT_ID="${SIM_W5_TEST_MEMORY_SHORTPATH_SUPPORT_ID:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_ACTION="${SIM_W5_TEST_MEMORY_SHORTPATH_ACTION:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_ID="${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_ID:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_START="${SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_START:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_END="${SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_END:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_KIND="${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_KIND:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_CHECKSUM="${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_CHECKSUM:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_REF="${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_REF:-}" \
    SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_REF="${SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_REF:-}" \
    SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_COUNT="${SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_COUNT:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_START="${SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_START:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_END="${SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_END:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_POSITION="${SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_POSITION:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_PROOF_CHECKSUM="${SIM_W5_TEST_MEMORY_SHORTPATH_PROOF_CHECKSUM:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_EXECUTE="${SIM_W5_TEST_MEMORY_SHORTPATH_EXECUTE:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT="${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_STREAM="${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH="${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT="${SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH="${SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH:-}" \
    SIM_W5_TEST_MEMORY_PREFETCH_PLAN_ID="${SIM_W5_TEST_MEMORY_PREFETCH_PLAN_ID:-}" \
    SIM_W5_TEST_MEMORY_PREFETCH_SCOPE="${SIM_W5_TEST_MEMORY_PREFETCH_SCOPE:-}" \
    SIM_W5_TEST_MEMORY_PREFETCH_TARGET_STEP_INDEX="${SIM_W5_TEST_MEMORY_PREFETCH_TARGET_STEP_INDEX:-}" \
    SIM_W5_TEST_MEMORY_PREFETCH_CHECKSUM="${SIM_W5_TEST_MEMORY_PREFETCH_CHECKSUM:-}" \
    SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_IDS="${SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_IDS:-}" \
    SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_CHECKSUMS="${SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_CHECKSUMS:-}" \
    SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_REFS="${SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_REFS:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_REUSE_PLAN_ID="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_REUSE_PLAN_ID:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_ACTION="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ACTION:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_ID="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_ID:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_CHECKSUM="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_CHECKSUM:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_REF="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_REF:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_PROOF_CHECKSUM="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_PROOF_CHECKSUM:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_MATCHED_TOKENS="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_MATCHED_TOKENS:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_REPLAY_SUFFIX_TOKENS="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_REPLAY_SUFFIX_TOKENS:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH:-}" \
    SIM_W5_TEST_MEMORY_GSVA_KV="${SIM_W5_TEST_MEMORY_GSVA_KV:-}" \
    SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH="${SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH:-}" \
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
    SIM_QWEN3_DECODE_ROUND_BARRIER_TIMEOUT_MS="${SIM_QWEN3_DECODE_ROUND_BARRIER_TIMEOUT_MS:-}" \
    SIM_QWEN3_RUNTIME_RANGE_WAIT_MS="${SIM_QWEN3_RUNTIME_RANGE_WAIT_MS:-}" \
    SIM_QWEN3_GUEST_ENGRAM_MODE="${SIM_QWEN3_GUEST_ENGRAM_MODE:-cpu}" \
    SIM_QWEN3_GUEST_ENGRAM_CONTEXT_OP="${SIM_QWEN3_GUEST_ENGRAM_CONTEXT_OP:-disabled}" \
    SIM_QWEN3_GUEST_ENGRAM_CONTEXT_CHUNK_ELEMS="${SIM_QWEN3_GUEST_ENGRAM_CONTEXT_CHUNK_ELEMS:-}" \
    SIM_QWEN3_GUEST_ENGRAM_STATE_REF="${SIM_QWEN3_GUEST_ENGRAM_STATE_REF:-}" \
    SIM_UAPI_QWEN3_OBJECT_REGISTRY_DIR="${SIM_UAPI_QWEN3_OBJECT_REGISTRY_DIR:-}" \
    SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT="${SIM_UAPI_QWEN3_OBJECT_SERVICE_SNAPSHOT:-}" \
    SIM_W5_FLASH_WEIGHT_CATALOG="${SIM_W5_FLASH_WEIGHT_CATALOG:-}" \
    SIM_W5_RUN_ID="${SIM_W5_RUN_ID:-$RUN_ID}" \
    SIM_W5_MEMORY_SERVICE="${SIM_W5_MEMORY_SERVICE:-}" \
    SIM_W5_MEMORY_STORE="${SIM_W5_MEMORY_STORE:-}" \
    SIM_W5_MEMORY_OBJECT_STORE="${SIM_W5_MEMORY_OBJECT_STORE:-}" \
    SIM_W5_MEMORY_ENGRAM_STATE="${SIM_W5_MEMORY_ENGRAM_STATE:-}" \
    SIM_W5_MEMORY_REGISTRY_DIR="${SIM_W5_MEMORY_REGISTRY_DIR:-}" \
    SIM_W5_TEST_MEMORY_DECISION_STORE="${SIM_W5_TEST_MEMORY_DECISION_STORE:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_LOOKUP_MODE="${SIM_W5_TEST_MEMORY_SHORTPATH_LOOKUP_MODE:-}" \
    SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND="${SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_DECISION_ID="${SIM_W5_TEST_MEMORY_SHORTPATH_DECISION_ID:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_SUPPORT_ID="${SIM_W5_TEST_MEMORY_SHORTPATH_SUPPORT_ID:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_ACTION="${SIM_W5_TEST_MEMORY_SHORTPATH_ACTION:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_ID="${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_ID:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_START="${SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_START:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_END="${SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_END:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_KIND="${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_KIND:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_CHECKSUM="${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_CHECKSUM:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_REF="${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_REF:-}" \
    SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_REF="${SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_REF:-}" \
    SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_COUNT="${SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_COUNT:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_START="${SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_START:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_END="${SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_END:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_POSITION="${SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_POSITION:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_PROOF_CHECKSUM="${SIM_W5_TEST_MEMORY_SHORTPATH_PROOF_CHECKSUM:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_EXECUTE="${SIM_W5_TEST_MEMORY_SHORTPATH_EXECUTE:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT="${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_STREAM="${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH="${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT="${SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT:-}" \
    SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH="${SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH:-}" \
    SIM_W5_TEST_MEMORY_PREFETCH_PLAN_ID="${SIM_W5_TEST_MEMORY_PREFETCH_PLAN_ID:-}" \
    SIM_W5_TEST_MEMORY_PREFETCH_SCOPE="${SIM_W5_TEST_MEMORY_PREFETCH_SCOPE:-}" \
    SIM_W5_TEST_MEMORY_PREFETCH_TARGET_STEP_INDEX="${SIM_W5_TEST_MEMORY_PREFETCH_TARGET_STEP_INDEX:-}" \
    SIM_W5_TEST_MEMORY_PREFETCH_CHECKSUM="${SIM_W5_TEST_MEMORY_PREFETCH_CHECKSUM:-}" \
    SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_IDS="${SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_IDS:-}" \
    SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_CHECKSUMS="${SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_CHECKSUMS:-}" \
    SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_REFS="${SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_REFS:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_REUSE_PLAN_ID="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_REUSE_PLAN_ID:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_ACTION="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ACTION:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_ID="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_ID:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_CHECKSUM="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_CHECKSUM:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_REF="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_REF:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_PROOF_CHECKSUM="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_PROOF_CHECKSUM:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_MATCHED_TOKENS="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_MATCHED_TOKENS:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_REPLAY_SUFFIX_TOKENS="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_REPLAY_SUFFIX_TOKENS:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT:-}" \
    SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH="${SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH:-}" \
    SIM_W5_TEST_MEMORY_GSVA_KV="${SIM_W5_TEST_MEMORY_GSVA_KV:-}" \
    SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH="${SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH:-}" \
    SIM_ENGRAM_SIMT_ARTIFACT_DIR="${SIM_ENGRAM_SIMT_ARTIFACT_DIR:-}" \
    SIM_ENGRAM_SIMT_SELECTED_SYMBOL="${SIM_ENGRAM_SIMT_SELECTED_SYMBOL:-}" \
    SIM_ENGRAM_SIMT_SELECTED_CASE="${SIM_ENGRAM_SIMT_SELECTED_CASE:-}" \
    SIM_ENGRAM_SIMT_BINARY_PATH="${SIM_ENGRAM_SIMT_BINARY_PATH:-}" \
    SIM_ENGRAM_SIMT_KERNEL_LIBRARY_PATH="${SIM_ENGRAM_SIMT_KERNEL_LIBRARY_PATH:-}" \
    SIM_UAPI_SCENARIO_CONFIG="$SIM_UAPI_SCENARIO_CONFIG" \
    XDG_RUNTIME_DIR="$UB_QEMU_RUNTIME_DIR" \
    "$QEMU_BIN" \
      "${guest_qemu_args[@]}" \
      >"$qemu_log" 2>&1 &
  qemu_pid=$!
  disown "$qemu_pid" >/dev/null 2>&1 || true
  echo "$qemu_pid" > "$pid_file"
}

need_cmd python3

mkdir -p "$OUT_DIR" "$LOG_DIR/${RUN_ID}_headless8" "$QMP_DIR" "$SERIAL_DIR" "$MON_DIR"
touch "$CONTROL_LOG"
validate_qwen3_weights_path
qwen3_dense_apply_config_env
if [[ "$SIM_UAPI_W4_CHIPBACKEND_PROFILE" == "qwen3_dense_reference" || "$SIM_UAPI_W4_CHIPBACKEND_PROFILE" == "qwen3_dense" ]]; then
  log "qwen3_dense_profile=$SIM_UAPI_W4_CHIPBACKEND_PROFILE model_id=${SIM_QWEN3_DENSE_MODEL_ID:-} model_key=${SIM_QWEN3_DENSE_MODEL_KEY:-} layers=${SIM_QWEN3_DENSE_NUM_HIDDEN_LAYERS:-} hidden_range_bytes=${SIM_QWEN3_DENSE_HIDDEN_RANGE_BYTES:-} decode_hidden_bytes=${SIM_QWEN3_DENSE_DECODE_HIDDEN_BYTES:-}"
fi

if ! QEMU_BIN="$(ensure_qemu_ub_binary "$WORKSPACE_ROOT")"; then
  log "qemu preflight failed"
  exit 1
fi
ensure_ub_guest_artifacts "$ROOT_DIR" "$KERNEL_IMAGE" "$INITRAMFS_IMAGE"
trap 'rc=$?; if (( rc != 0 )); then if [[ -x "$CLEANUP_SCRIPT" ]]; then "$CLEANUP_SCRIPT" >/dev/null 2>&1 || true; fi; ub_guest_boot_cleanup; fi' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
ub_guest_boot_prepare "$ROOT_DIR" "$INITRAMFS_IMAGE" "$RUN_ID" || {
  ub_guest_boot_cleanup
  exit 1
}
if [[ "$SIM_W5_GUEST_BACKEND" == "openeuler" ]]; then
  mkdir -p "$OPENEULER_OVERLAY_DIR"
  OPENEULER_OVERLAY_DIR="$(mktemp -d "$OPENEULER_OVERLAY_DIR/${RUN_ID}.XXXXXX")"
fi

if [[ ! -f "$TOPOLOGY_FILE" ]]; then
  echo "TOPOLOGY_FILE not found: $TOPOLOGY_FILE" >&2
  exit 1
fi

cat > "$CLEANUP_SCRIPT" <<'EOC'
#!/bin/zsh
set -euo pipefail
NODE_IDS=(__NODE_IDS__)
for node_id in "${NODE_IDS[@]}"; do
  pid_file="__OUT_DIR__/ub_${node_id}.headless.__RUN_ID__.pid"
  if [[ -f "$pid_file" ]]; then
    pid="$(cat "$pid_file" 2>/dev/null || true)"
    if [[ -n "${pid:-}" ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      sleep 0.2
      kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$pid_file"
  fi
  rm -f "__QMP_DIR__/${node_id}.__SOCKET_SUFFIX__.sock"
  rm -f "__SERIAL_DIR__/${node_id}.__SOCKET_SUFFIX__.sock"
  rm -f "__MON_DIR__/${node_id}.__SOCKET_SUFFIX__.sock"
done
rm -rf "__RUNTIME_DIR__"
rm -rf "__SHARED_DIR__/oe_overlays"
rmdir "__QMP_DIR__" "__SERIAL_DIR__" "__MON_DIR__" 2>/dev/null || true
if [[ "__SHARED_DIR_OWNED__" == "1" ]]; then
  rm -rf "__SHARED_DIR__"
fi
echo "cleaned run_id=__RUN_ID__"
EOC
perl -0pi -e 's#__OUT_DIR__#'"$OUT_DIR"'#g; s#__RUN_ID__#'"$RUN_ID"'#g; s#__SOCKET_SUFFIX__#'"$SOCKET_SUFFIX"'#g; s#__QMP_DIR__#'"$QMP_DIR"'#g; s#__SERIAL_DIR__#'"$SERIAL_DIR"'#g; s#__MON_DIR__#'"$MON_DIR"'#g; s#__RUNTIME_DIR__#'"$UB_QEMU_RUNTIME_DIR"'#g; s#__SHARED_DIR_OWNED__#'"$SHARED_DIR_OWNED"'#g; s#__SHARED_DIR__#'"$SHARED_DIR"'#g; s#__NODE_IDS__#'"${(j: :)NODE_IDS}"'#g' "$CLEANUP_SCRIPT"
chmod +x "$CLEANUP_SCRIPT"
ub_guest_boot_append_cleanup "$CLEANUP_SCRIPT"
if [[ "$SIM_W5_GUEST_BACKEND" == "openeuler" ]]; then
  printf '\nrm -rf -- %q\n' "$OPENEULER_OVERLAY_DIR" >> "$CLEANUP_SCRIPT"
fi

rm -rf "$UB_QEMU_RUNTIME_DIR"
mkdir -p "$UB_QEMU_RUNTIME_DIR"
rm -f "$QMP_DIR"/*.sock(N)
rm -f "$SERIAL_DIR"/*.sock(N)
rm -f "$MON_DIR"/*.sock(N)
touch "$CONTROL_LOG"

log "run_id=$RUN_ID"
log "qemu_bin=$QEMU_BIN"
log "qemu_mem=$QEMU_MEM"
log "qemu_smp=$QEMU_SMP"
log "qemu_cpu=$QEMU_CPU"
log "qemu_accel=$QEMU_ACCEL"
log "topology=$TOPOLOGY_FILE"
log "cluster_node_count=$SIM_W5_CLUSTER_NODE_COUNT"
log "append_extra=$APPEND_EXTRA"
log "remote_memory_model_manifest=${REMOTE_MEMORY_MODEL_MANIFEST:-disabled}"
log "async_load_model=${ASYNC_LOAD_MODEL:-disabled}"
log "void_response_policy=${VOID_RESPONSE_POLICY:-disabled}"
log "source_void_response_policy=${SOURCE_VOID_RESPONSE_POLICY:-disabled}"
log "lingqu_shmem_pto_enable=$SIM_LINGQU_SHMEM_PTO_ENABLE"
log "lingqu_shmem_pto_cna_base=$SIM_LINGQU_SHMEM_PTO_CNA_BASE"
log "ub_sim_port_num=$PORT_NUM"
if [[ -n "$SIM_UAPI_W5_PROFILE" ]]; then
  log "w5_profile=$SIM_UAPI_W5_PROFILE"
fi
if [[ -n "${SIM_W5_OE_DISK_IMAGE:-}" ]]; then
  if ! command -v qemu-img >/dev/null 2>&1; then
    echo "openEuler engine requires qemu-img on PATH" >&2
    exit 1
  fi
  if [[ ! -f "$SIM_W5_OE_DISK_IMAGE" ]]; then
    echo "SIM_W5_OE_DISK_IMAGE not found: $SIM_W5_OE_DISK_IMAGE" >&2
    exit 1
  fi
  OE_OVERLAY_DIR="$SHARED_DIR/oe_overlays"
  rm -rf "$OE_OVERLAY_DIR"
  mkdir -p "$OE_OVERLAY_DIR"
  for node_id in "${NODE_IDS[@]}"; do
    qemu-img create -f qcow2 -b "$SIM_W5_OE_DISK_IMAGE" -F qcow2 \
      "$OE_OVERLAY_DIR/${node_id}.qcow2" >/dev/null
    log "openEuler overlay ${node_id}: $OE_OVERLAY_DIR/${node_id}.qcow2"
  done
fi
if [[ "$SIM_UAPI_W4_CHIPBACKEND_PROFILE" == "qwen3_dense_reference" || "$SIM_UAPI_W4_CHIPBACKEND_PROFILE" == "qwen3_dense" ]]; then
  log "qwen3_weights_path=${SIM_QWEN3_DENSE_WEIGHTS_PATH:-}"
  log "qwen3_model_id=${SIM_QWEN3_DENSE_MODEL_ID:-}"
  log "qwen3_model_key=${SIM_QWEN3_DENSE_MODEL_KEY:-}"
  log "qwen3_decode_round_barrier=${SIM_QWEN3_DECODE_ROUND_BARRIER:-0}"
  log "qwen3_decode_round_barrier_timeout_ms=${SIM_QWEN3_DECODE_ROUND_BARRIER_TIMEOUT_MS:-}"
  log "qwen3_runtime_range_wait_ms=${SIM_QWEN3_RUNTIME_RANGE_WAIT_MS:-}"
fi
log "logs_dir=$(dirname "$CONTROL_LOG")"

integer idx=0
for node_id in "${NODE_IDS[@]}"; do
  local_ip="${NODE_IPS[$((idx+1))]}"
  qemu_log="$(dirname "$CONTROL_LOG")/${node_id}_qemu.log"
  guest_log="$(dirname "$CONTROL_LOG")/${node_id}_guest.log"
  pid_file="$OUT_DIR/ub_${node_id}.headless.${RUN_ID}.pid"
  qmp_socket="$QMP_DIR/${node_id}.${SOCKET_SUFFIX}.sock"
  mon_socket="$MON_DIR/${node_id}.${SOCKET_SUFFIX}.sock"
  serial_socket="$SERIAL_DIR/${node_id}.${SOCKET_SUFFIX}.sock"

  log "starting ${node_id} local_ip=${local_ip} mon_socket=${mon_socket} serial_socket=${serial_socket}"
  start_node "$node_id" "$local_ip" "$mon_socket" "$serial_socket" "$qemu_log" "$guest_log" "$pid_file" "$qmp_socket" "$idx"
  idx=$((idx + 1))
  sleep 0.2
done

log "waiting for QMP sockets"
for node_id in "${NODE_IDS[@]}"; do
  qmp_socket="$QMP_DIR/${node_id}.${SOCKET_SUFFIX}.sock"
  pid_file="$OUT_DIR/ub_${node_id}.headless.${RUN_ID}.pid"
  if ! wait_for_qemu_socket "$node_id" "$qmp_socket" "$pid_file" 30; then
    log "failed to get QMP socket for $node_id, aborting"
    bash "$CLEANUP_SCRIPT" >/dev/null 2>&1 || true
    exit 1
  fi
  cont_qemu "$qmp_socket"
  log "resumed ${node_id}"
done

cat > "$ENV_FILE" <<EOF
export RUN_ID='$RUN_ID'
export RUN_DIR='$(dirname "$CONTROL_LOG")'
export CLEANUP_SCRIPT='$CLEANUP_SCRIPT'
export QEMU_BIN='$QEMU_BIN'
export KERNEL_IMAGE='$KERNEL_IMAGE'
export INITRAMFS_IMAGE='$INITRAMFS_IMAGE'
export SIM_UAPI_W5_PROFILE='$SIM_UAPI_W5_PROFILE'
export SIM_W5_CLUSTER_NODE_COUNT='$SIM_W5_CLUSTER_NODE_COUNT'
export SIM_W5_MEMORY_SERVICE='${SIM_W5_MEMORY_SERVICE:-}'
export SIM_W5_TEST_MEMORY_DECISION_STORE='${SIM_W5_TEST_MEMORY_DECISION_STORE:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_LOOKUP_MODE='${SIM_W5_TEST_MEMORY_SHORTPATH_LOOKUP_MODE:-}'
export SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND='${SIM_W5_TEST_MEMORY_BOUNDARY_LOOKUP_BACKEND:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_DECISION_ID='${SIM_W5_TEST_MEMORY_SHORTPATH_DECISION_ID:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_SUPPORT_ID='${SIM_W5_TEST_MEMORY_SHORTPATH_SUPPORT_ID:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_ACTION='${SIM_W5_TEST_MEMORY_SHORTPATH_ACTION:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_ID='${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_ID:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_START='${SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_START:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_END='${SIM_W5_TEST_MEMORY_SHORTPATH_TARGET_LAYER_END:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_KIND='${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_KIND:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_CHECKSUM='${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_CHECKSUM:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_REF='${SIM_W5_TEST_MEMORY_SHORTPATH_ARTIFACT_REF:-}'
export SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_REF='${SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_REF:-}'
export SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_COUNT='${SIM_W5_TEST_MEMORY_BOUNDARY_REGISTRY_COUNT:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_START='${SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_START:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_END='${SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_LAYER_END:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_POSITION='${SIM_W5_TEST_MEMORY_SHORTPATH_PRODUCER_POSITION:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_PROOF_CHECKSUM='${SIM_W5_TEST_MEMORY_SHORTPATH_PROOF_CHECKSUM:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_EXECUTE='${SIM_W5_TEST_MEMORY_SHORTPATH_EXECUTE:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT='${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_COUNT:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_STREAM='${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH='${SIM_W5_TEST_MEMORY_SHORTPATH_STREAM_PATH:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT='${SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_COUNT:-}'
export SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH='${SIM_W5_TEST_MEMORY_SHORTPATH_KV_STREAM_PATH:-}'
export SIM_W5_TEST_MEMORY_PREFETCH_PLAN_ID='${SIM_W5_TEST_MEMORY_PREFETCH_PLAN_ID:-}'
export SIM_W5_TEST_MEMORY_PREFETCH_SCOPE='${SIM_W5_TEST_MEMORY_PREFETCH_SCOPE:-}'
export SIM_W5_TEST_MEMORY_PREFETCH_TARGET_STEP_INDEX='${SIM_W5_TEST_MEMORY_PREFETCH_TARGET_STEP_INDEX:-}'
export SIM_W5_TEST_MEMORY_PREFETCH_CHECKSUM='${SIM_W5_TEST_MEMORY_PREFETCH_CHECKSUM:-}'
export SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_IDS='${SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_IDS:-}'
export SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_CHECKSUMS='${SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_CHECKSUMS:-}'
export SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_REFS='${SIM_W5_TEST_MEMORY_PREFETCH_ARTIFACT_REFS:-}'
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_REUSE_PLAN_ID='${SIM_W5_TEST_MEMORY_PREFIX_CACHE_REUSE_PLAN_ID:-}'
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_SERVICE_ADDR='${SIM_W5_TEST_MEMORY_PREFIX_CACHE_SERVICE_ADDR:-}'
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_ACTION='${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ACTION:-}'
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_ID='${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_ID:-}'
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_CHECKSUM='${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_CHECKSUM:-}'
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_REF='${SIM_W5_TEST_MEMORY_PREFIX_CACHE_ARTIFACT_REF:-}'
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_PROOF_CHECKSUM='${SIM_W5_TEST_MEMORY_PREFIX_CACHE_PROOF_CHECKSUM:-}'
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_MATCHED_TOKENS='${SIM_W5_TEST_MEMORY_PREFIX_CACHE_MATCHED_TOKENS:-}'
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_REPLAY_SUFFIX_TOKENS='${SIM_W5_TEST_MEMORY_PREFIX_CACHE_REPLAY_SUFFIX_TOKENS:-}'
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT='${SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_COUNT:-}'
export SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH='${SIM_W5_TEST_MEMORY_PREFIX_CACHE_KV_STREAM_PATH:-}'
export SIM_W5_TEST_MEMORY_GSVA_KV='${SIM_W5_TEST_MEMORY_GSVA_KV:-}'
export SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH='${SIM_W5_TEST_MEMORY_GSVA_EXPECTED_EPOCH:-}'
export SIM_W5_SERVING_QUEUE='${SIM_W5_SERVING_QUEUE:-0}'
EOF
for node_id in "${NODE_IDS[@]}"; do
  printf "export %s_SERIAL_SOCKET='%s/%s.%s.sock'\n" \
    "${node_id:u}" "$SERIAL_DIR" "$node_id" "$SOCKET_SUFFIX" >> "$ENV_FILE"
  printf "export %s_QEMU_PID_FILE='%s/ub_%s.headless.%s.pid'\n" \
    "${node_id:u}" "$OUT_DIR" "$node_id" "$RUN_ID" >> "$ENV_FILE"
done

log "env_file=$ENV_FILE"
log "cleanup=$CLEANUP_SCRIPT"
echo "$ENV_FILE"
