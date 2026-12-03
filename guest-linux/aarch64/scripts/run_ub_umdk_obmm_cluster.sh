#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
ROOT_DIR="${SCRIPT_DIR:h}"
WORKSPACE_ROOT="${ROOT_DIR:h:h}"
USAGE='Usage: run_ub_umdk_obmm_cluster.sh --nodes 2|4|8 [--bundle DIR]
                                  [--stress-iters N] [--use-prebuilt-qemu]
Run with run_ub_demo.sh --guest-engine openEuler --open-euler-disk-image DISK.'

NODE_COUNT=""
BUNDLE="$ROOT_DIR/out/umdk-guest/bundle"
STRESS_ITERS=500
while (( $# )); do
  case "$1" in
    --nodes|--bundle|--stress-iters)
      (( $# >= 2 )) || { print -ru2 -- "$USAGE"; exit 2; }
      case "$1" in
        --nodes) NODE_COUNT="$2" ;;
        --bundle) BUNDLE="${2:A}" ;;
        --stress-iters) STRESS_ITERS="$2" ;;
      esac
      shift 2 ;;
    --use-prebuilt-qemu) export UB_USE_PREBUILT_QEMU=1; shift ;;
    -h|--help) print -r -- "$USAGE"; exit 0 ;;
    *) print -ru2 -- "$USAGE"; exit 2 ;;
  esac
done

case "$NODE_COUNT" in
  2) topology=ub_topology_two_node_v0.ini; port_count=3 ;;
  4) topology=ub_topology_four_node_full_mesh.ini; port_count=3 ;;
  8) topology=ub_topology_eight_node_full_mesh.ini; port_count=7 ;;
  *) print -ru2 -- "$USAGE"; exit 2 ;;
esac
[[ "$STRESS_ITERS" == <1-3000> && "${SIM_GUEST_ENGINE:-}" == openEuler ]] || {
  print -ru2 -- 'Use openEuler and an OBMM stress iteration count from 1 to 3000.'
  exit 2
}
[[ -x "$BUNDLE/bin/urma_sample" && -r "$BUNDLE/lib64/urma/liburma-udma.so" ]] || {
  print -ru2 -- "UMDK guest bundle incomplete at $BUNDLE. Run build_umdk_guest_bundle.sh or use --bundle."
  exit 2
}

source "$SCRIPT_DIR/qemu_ub_common.sh"
KERNEL_IMAGE="${KERNEL_IMAGE:-$ROOT_DIR/out/Image}"
INITRAMFS_IMAGE="${INITRAMFS_IMAGE:-$ROOT_DIR/out/initramfs.cpio.gz}"
[[ -r "$KERNEL_IMAGE" && -r "$INITRAMFS_IMAGE" ]] || {
  print -ru2 -- 'Build guest artifacts with build_guest_artifacts.sh.'
  exit 2
}
QEMU_BIN="$(ensure_qemu_ub_binary "$WORKSPACE_ROOT")"
TOPOLOGY_FILE="$WORKSPACE_ROOT/vendor/$topology"

mkdir -p "$ROOT_DIR/logs" "$ROOT_DIR/out"
LOG_DIR="$(mktemp -d "$ROOT_DIR/logs/umdk-obmm-${NODE_COUNT}.XXXXXX")"
RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ub-co-run.XXXXXX")"
typeset -a pids=() readers=() nodes=(nodeA nodeB nodeC nodeD nodeE nodeF nodeG nodeH) ips=()
nodes=("${(@)nodes[1,NODE_COUNT]}")
PAIR_COUNT=$((NODE_COUNT / 2))
for ((index = 1; index <= NODE_COUNT; index++)); do
  ips+=("10.0.0.$index")
done
ALL_IPS="${(j:,:)ips}"

cleanup() {
  if (( ${#pids} )); then
    kill "${pids[@]}" 2>/dev/null || true
    wait "${pids[@]}" 2>/dev/null || true
  fi
  if (( ${#readers} )); then
    wait "${readers[@]}" 2>/dev/null || true
  fi
  ub_guest_boot_cleanup
  rm -rf -- "$RUN_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
print -r -- "Cluster logs: $LOG_DIR"
print -r -- "Nodes: $NODE_COUNT, UMDK pairs: $PAIR_COUNT, OBMM stress iterations: $STRESS_ITERS"

OVERLAY="$RUN_DIR/overlay"
mkdir -p "$OVERLAY/bin" "$OVERLAY/opt/ub_sim" "$RUN_DIR/fm" || exit 1
install -m 755 "$ROOT_DIR/initramfs/run_umdk_obmm" "$OVERLAY/bin/run_app" || exit 1
install -m 755 "$ROOT_DIR/initramfs/run_umdk" "$OVERLAY/bin/run_umdk" || exit 1
cp -a "$BUNDLE" "$OVERLAY/opt/ub_sim/umdk" || exit 1
ub_guest_boot_prepare "$ROOT_DIR" "$INITRAMFS_IMAGE" "${LOG_DIR:t}" "$OVERLAY" || exit 1

export UB_FM_TOPOLOGY_FILE="$TOPOLOGY_FILE"
export UB_FM_SHARED_DIR="$RUN_DIR/fm"
export UB_FM_ENTITY_PLAN_FILE="$WORKSPACE_ROOT/vendor/ub_topology_two_node_v2_entity.ini"
export UB_SIM_ENTITY_COUNT=2
export UB_SIM_PORT_NUM="$port_count"
export XDG_RUNTIME_DIR="$RUN_DIR"
APPEND_BASE="$(ensure_sim_kernel_append_defaults 'linqu_probe_skip=1 linqu_probe_load_helper=1 pmd_mapping=100% obmm.mempool_size=0')"

start_node() {
  local index="$1" peer node mac server socket append
  peer=$((NODE_COUNT + 1 - index))
  node="${nodes[index]}"
  mac="$(printf '52:54:00:55:4d:%02x' "$index")"
  server=on
  socket="$RUN_DIR/mgmt.$index.sock"
  if (( index > PAIR_COUNT )); then
    server=off
    socket="$RUN_DIR/mgmt.$peer.sock"
  fi
  append="console=ttyAMA0 $APPEND_BASE linqu_ipourma_ipv4=${ips[index]} linqu_node_count=$NODE_COUNT linqu_node_idx=$((index - 1))"
  append+=" ub_umdk_node=$node ub_umdk_index=$index ub_umdk_peer=$peer ub_obmm_ips=$ALL_IPS ub_obmm_stress_iters=$STRESS_ITERS"
  ub_guest_boot_args "$node" "$append" || {
    print -ru2 -- "Could not prepare the openEuler disk for $node."
    return 1
  }
  UB_FM_NODE_ID="$node" "$QEMU_BIN" \
    -M virt,gic-version=3,its=on,ummu=on,ub-cluster-mode=on \
    -cpu cortex-a57 -smp 4 -m 8G -nodefaults -display none \
    -chardev "socket,id=console,path=$RUN_DIR/$node.sock,server=on,wait=off,logfile=$LOG_DIR/$node.guest.log" \
    -serial chardev:console \
    -netdev "stream,id=management,addr.type=unix,addr.path=$socket,server=$server" \
    -device "virtio-net-device,netdev=management,mac=$mac" \
    -kernel "$KERNEL_IMAGE" "${UB_GUEST_BOOT_ARGS[@]}" \
    > "$LOG_DIR/$node.qemu.log" 2>&1 &
  pids+=($!)
}

wait_for_log() {
  local node="$1" marker="$2" deadline=$((SECONDS + 180)) file="$LOG_DIR/$1.guest.log"
  while (( SECONDS < deadline )); do
    if [[ -f "$file" ]] && grep -qE '^\[(umdk|ub_obmm_pool)\] fail' "$file"; then
      break
    fi
    if [[ -f "$file" ]] && grep -qE "$marker" "$file"; then
      return 0
    fi
    kill -0 "${pids[@]}" 2>/dev/null || break
    sleep 0.1
  done
  print -ru2 -- "$node did not reach '$marker'. Inspect $file."
  return 1
}

send_to_console() {
  local node="$1" input="$2" fd
  zsocket "$RUN_DIR/$node.sock" || return 1
  fd=$REPLY
  print -r -- "$input" >&$fd || return 1
  cat <&$fd > /dev/null &
  readers+=($!)
  exec {fd}>&-
}

zmodload zsh/net/socket || exit 1
for ((index = 1; index <= PAIR_COUNT; index++)); do
  start_node "$index" || exit 1
done
for ((index = 1; index <= PAIR_COUNT; index++)); do
  for attempt in {1..100}; do
    [[ ! -S "$RUN_DIR/mgmt.$index.sock" ]] || break
    sleep 0.1
  done
  [[ -S "$RUN_DIR/mgmt.$index.sock" ]] || { print -ru2 -- "Management socket $index did not start."; exit 1; }
done
for ((index = PAIR_COUNT + 1; index <= NODE_COUNT; index++)); do
  start_node "$index" || exit 1
done

for ((index = 1; index <= PAIR_COUNT; index++)); do
  wait_for_log "${nodes[index]}" '^Type to exit\.\.\.' || exit 1
done
for node in "${nodes[@]}"; do
  wait_for_log "$node" '^\[umdk\] ready node=' || exit 1
  wait_for_log "$node" '^\[ub_obmm_pool\] stress start ' || exit 1
done
print -r -- 'OBMM stress started on every node. Starting the UMDK clients.'

for ((index = PAIR_COUNT + 1; index <= NODE_COUNT; index++)); do
  send_to_console "${nodes[index]}" start || exit 1
done
for ((index = 1; index <= PAIR_COUNT; index++)); do
  peer=$((NODE_COUNT + 1 - index))
  server_node="${nodes[index]}"
  client_node="${nodes[peer]}"
  wait_for_log "$client_node" '^\[umdk\] client exited successfully' || exit 1
  wait_for_log "$server_node" '^Response sent to client successfully|^Msg received: Send response from server [0-9]+ at offset [0-9]+' || exit 1
  send_to_console "$server_node" '' || exit 1
  awk -f "$SCRIPT_DIR/verify_umdk_sample.awk" "$LOG_DIR/$server_node.guest.log" "$LOG_DIR/$client_node.guest.log" || exit 1
  print -r -- "UMDK PASS $client_node -> $server_node: 160-byte write/read-back and bidirectional send"
done
for node in "${nodes[@]}"; do
  wait_for_log "$node" '^\[co-run\] exit umdk=0 obmm=0' || exit 1
  awk -v node_count="$NODE_COUNT" -v stress_iters="$STRESS_ITERS" \
    -f "$SCRIPT_DIR/verify_umdk_obmm_overlap.awk" "$LOG_DIR/$node.guest.log" || {
      print -ru2 -- "OBMM or overlap evidence failed for $node. Inspect $LOG_DIR/$node.guest.log."
      exit 1
    }
  print -r -- "CO-RUN PASS $node: OBMM verified all owners and overlapped UMDK traffic"
done
print -r -- "CLUSTER PASS nodes=$NODE_COUNT umdk_pairs=$PAIR_COUNT obmm_nodes=$NODE_COUNT overlap_nodes=$NODE_COUNT"
