#!/bin/zsh
set -euo pipefail

ROOT_DIR="${0:A:h:h}"
USAGE='Usage: build_umdk_guest_bundle.sh [OUTPUT_DIR]
Build the unmodified official UMDK sample and its libraries on AArch64 Linux.
The resulting guest bundle is in OUTPUT_DIR/bundle.'
case "${1:-}" in
  -h|--help) print -r -- "$USAGE"; exit 0 ;;
esac
if (( $# > 1 )) || [[ "${1:-}" == -* ]]; then
  print -ru2 -- "$USAGE"
  exit 2
fi
if [[ "$(uname -s)" != Linux || "$(uname -m)" != aarch64 ]]; then
  print -ru2 -- 'Build the UMDK guest bundle on an AArch64 Linux host.'
  exit 2
fi

OUT_DIR="${1:-$ROOT_DIR/out/umdk-guest}"
OUT_DIR="${OUT_DIR:A}"
JOBS="${UMDK_BUILD_JOBS:-8}"
mkdir -p "$OUT_DIR"

checkout_release() {
  local url="$1" revision="$2" destination="$3"

  if [[ ! -e "$destination" ]]; then
    git init -q "$destination" || return 1
  fi
  if [[ ! -d "$destination/.git" || -n "$(git -C "$destination" status --porcelain)" ]]; then
    print -ru2 -- "UMDK guest build requires a clean upstream checkout: $destination"
    return 1
  fi
  if ! git -C "$destination" cat-file -e "$revision^{commit}" 2>/dev/null; then
    git -C "$destination" fetch --depth 1 "$url" "$revision" || return 1
  fi
  git -C "$destination" checkout -q --detach "$revision" || return 1
}

# Match the guest kernel's UBURMA query-device and import-jetty ioctl ABI.
checkout_release https://atomgit.com/openeuler/umdk.git \
  8ea80d2c35fd9312dd81ace11e2836a2665311ff "$OUT_DIR/umdk"
checkout_release https://gitcode.com/openeuler/libummu.git \
  58408c62e710b4ecd0565da98c462bdbd697d9b4 "$OUT_DIR/libummu"

DEPS="$OUT_DIR/deps"
cmake -S "$OUT_DIR/libummu" -B "$OUT_DIR/libummu-build" \
  -DCMAKE_INSTALL_PREFIX="$DEPS" -DPROJECT_VERSION=1.0.5 -DLIB_SOVERSION=1
cmake --build "$OUT_DIR/libummu-build" --parallel "$JOBS"
cmake --install "$OUT_DIR/libummu-build"

export C_INCLUDE_PATH="$DEPS/include${C_INCLUDE_PATH:+:$C_INCLUDE_PATH}"
export LIBRARY_PATH="$DEPS/lib64${LIBRARY_PATH:+:$LIBRARY_PATH}"
BUILD_DIR="$OUT_DIR/umdk-build"
cmake -S "$OUT_DIR/umdk/src" -B "$BUILD_DIR" \
  -DBUILD_ALL=disable -DBUILD_URMA=enable -DBUILD_UDMA=enable -DBUILD_DEBUG=off
cmake --build "$BUILD_DIR" --parallel "$JOBS" --target BETA_UDMA_SO urma_sample

BUNDLE="$OUT_DIR/bundle"
mkdir -p "$BUNDLE/bin" "$BUNDLE/lib64/urma"
cp "$BUILD_DIR/urma/examples/urma_sample" "$BUNDLE/bin/"
cp -a "$BUILD_DIR/urma/lib/urma/core"/liburma.so* \
  "$BUILD_DIR/urma/common"/liburma_common.so* "$DEPS/lib64"/libummu.so* "$BUNDLE/lib64/"
cp "$BUILD_DIR/urma/hw/udma/liburma-udma.so" "$BUNDLE/lib64/urma/"
print -r -- "UMDK guest bundle: $BUNDLE"
