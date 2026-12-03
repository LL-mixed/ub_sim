#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
ROOT_DIR="${SCRIPT_DIR:h}"
WORKSPACE_ROOT="${ROOT_DIR:h:h}"
USAGE='Usage: run_ub_dual_node_umdk.sh [--bundle DIR] [--use-prebuilt-qemu]
Run with run_ub_demo.sh --guest-engine openEuler --open-euler-disk-image DISK.
Build the default guest bundle with build_umdk_guest_bundle.sh.'

BUNDLE="$ROOT_DIR/out/umdk-guest/bundle"
while (( $# )); do
  case "$1" in
    --bundle) (( $# >= 2 )) || { print -ru2 -- "$USAGE"; exit 2; }
      BUNDLE="${2:A}"; shift 2 ;;
    --use-prebuilt-qemu) export UB_USE_PREBUILT_QEMU=1; shift ;;
    -h|--help) print -r -- "$USAGE"; exit 0 ;;
    *) print -ru2 -- "$USAGE"; exit 2 ;;
  esac
done

[[ "${SIM_GUEST_ENGINE:-}" == openEuler ]] || { print -ru2 -- "$USAGE"; exit 2; }
[[ -x "$BUNDLE/bin/urma_sample" && -f "$BUNDLE/lib64/urma/liburma-udma.so" ]] || {
  print -ru2 -- "UMDK guest bundle incomplete at $BUNDLE. Run build_umdk_guest_bundle.sh or use --bundle."
  exit 2
}

source "$SCRIPT_DIR/qemu_ub_common.sh"
KERNEL_IMAGE="${KERNEL_IMAGE:-$ROOT_DIR/out/Image}"
INITRAMFS_IMAGE="${INITRAMFS_IMAGE:-$ROOT_DIR/out/initramfs.cpio.gz}"
KERNEL_BUILD_DIR="${KERNEL_BUILD_DIR:-$ROOT_DIR/out/kernel_build}"
[[ -r "$KERNEL_IMAGE" && -r "$INITRAMFS_IMAGE" ]] || {
  print -ru2 -- 'Build the guest kernel and initramfs with build_guest_artifacts.sh.'
  exit 2
}
QEMU_BIN="$(ensure_qemu_ub_binary "$WORKSPACE_ROOT")"
TOPOLOGY_FILE="$WORKSPACE_ROOT/vendor/ub_topology_two_node_v0.ini"
mkdir -p "$ROOT_DIR/logs" "$ROOT_DIR/out"
LOG_DIR="$(mktemp -d "$ROOT_DIR/logs/umdk.XXXXXX")"
RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ub-umdk.XXXXXX")"
typeset -a pids=()

cleanup() {
  if (( ${#pids} )); then
    kill "${pids[@]}" 2>/dev/null || true
    wait "${pids[@]}" 2>/dev/null || true
  fi
  ub_guest_boot_cleanup
  rm -rf -- "$RUN_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
print -r -- "UMDK guest and QEMU logs: $LOG_DIR"

OVERLAY="$RUN_DIR/overlay"
mkdir -p "$OVERLAY/bin" "$OVERLAY/lib/modules" "$OVERLAY/opt/ub_sim" "$RUN_DIR/fm" || exit 1
install -m 755 "$ROOT_DIR/initramfs/run_umdk" "$OVERLAY/bin/run_app" || exit 1
cp -a "$BUNDLE" "$OVERLAY/opt/ub_sim/umdk" || exit 1
for module in net/core/failover drivers/net/net_failover drivers/net/virtio_net; do
  if [[ -f "$KERNEL_BUILD_DIR/$module.ko" ]]; then
    cp "$KERNEL_BUILD_DIR/$module.ko" "$OVERLAY/lib/modules/" || exit 1
  fi
done
ub_guest_boot_prepare "$ROOT_DIR" "$INITRAMFS_IMAGE" "${LOG_DIR:t}" "$OVERLAY" || exit 1

export UB_FM_TOPOLOGY_FILE="$TOPOLOGY_FILE"
export UB_FM_SHARED_DIR="$RUN_DIR/fm"
export UB_FM_ENTITY_PLAN_FILE="$WORKSPACE_ROOT/vendor/ub_topology_two_node_v2_entity.ini"
export UB_SIM_ENTITY_COUNT=2
# QEMU uses the runtime directory for its bus-instance GUID locks.
export XDG_RUNTIME_DIR="$RUN_DIR"

start_node() {
  local node="$1" mac="$2" server="$3"
  ub_guest_boot_args "$node" "console=ttyAMA0 ub_umdk_node=$node $(ensure_sim_kernel_append_defaults '')" || return 1
  UB_FM_NODE_ID="$node" "$QEMU_BIN" \
    -M virt,gic-version=3,its=on,ummu=on,ub-cluster-mode=on \
    -cpu cortex-a57 -m 8G -nodefaults -display none \
    -chardev "socket,id=console,path=$RUN_DIR/$node.sock,server=on,wait=off,logfile=$LOG_DIR/$node.guest.log" \
    -serial chardev:console \
    -netdev "stream,id=management,addr.type=unix,addr.path=$RUN_DIR/management.sock,server=$server" \
    -device "virtio-net-device,netdev=management,mac=$mac" \
    -kernel "$KERNEL_IMAGE" "${UB_GUEST_BOOT_ARGS[@]}" \
    > "$LOG_DIR/$node.qemu.log" 2>&1 &
  pids+=($!)
}

wait_for_log() {
  local file="$1" marker="$2" deadline=$((SECONDS + 120))
  while (( SECONDS < deadline )); do
    if [[ -f "$file" ]] && grep -qE "$marker" "$file"; then
      return 0
    fi
    if [[ -f "$file" ]] && grep -qF '[umdk] failed' "$file"; then
      break
    fi
    if ! kill -0 "${pids[@]}" 2>/dev/null; then
      break
    fi
    sleep 0.2
  done
  print -ru2 -- "UMDK run did not reach '$marker'. See $file and the QEMU log."
  return 1
}

send_to_console() {
  local node="$1" input="$2" fd
  zsocket "$RUN_DIR/$node.sock" || return 1
  fd=$REPLY
  print -r -- "$input" >&$fd || return 1
  # Drain the serial stream while QEMU records it to the guest log.
  cat <&$fd > /dev/null &
  exec {fd}>&-
}

zmodload zsh/net/socket || exit 1
start_node nodeA 52:54:00:55:4d:01 on || exit 1
for attempt in {1..50}; do
  [[ ! -S "$RUN_DIR/management.sock" ]] || break
  sleep 0.1
done
[[ -S "$RUN_DIR/management.sock" ]] || {
  print -ru2 -- "UMDK management socket did not start. See $LOG_DIR/nodeA.qemu.log."
  exit 1
}
start_node nodeB 52:54:00:55:4d:02 off || exit 1
server_log="$LOG_DIR/nodeA.guest.log"
client_log="$LOG_DIR/nodeB.guest.log"
wait_for_log "$server_log" '^Type to exit\.\.\.' || exit 1
wait_for_log "$client_log" '^\[umdk\] ready node=nodeB' || exit 1
send_to_console nodeB start || exit 1
wait_for_log "$client_log" '^\[umdk\] client exited successfully' || exit 1
# The pinned UMDK sample also prints its TX completion under "Msg received".
wait_for_log "$server_log" '^Response sent to client successfully|^Msg received: Send response from server [0-9]+ at offset [0-9]+' || exit 1
send_to_console nodeA '' || exit 1
wait_for_log "$server_log" '^\[umdk\] server exited successfully' || exit 1

# Check payloads after liburma has reported the corresponding completions.
awk -f "$SCRIPT_DIR/verify_umdk_sample.awk" "$server_log" "$client_log" || {
    print -ru2 -- "UMDK completion or payload verification failed. See $LOG_DIR."
    exit 1
  }
print -r -- 'UMDK PASS: device discovery, peer connection, bidirectional send, write and read-back'
