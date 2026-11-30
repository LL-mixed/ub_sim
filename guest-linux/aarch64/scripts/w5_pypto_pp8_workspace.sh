#!/bin/bash
set -euo pipefail

if [[ ${1:-} == --prepare ]]; then
    prefix=$(python3 -c 'import sys; print(sys.prefix)')
    mkdir -p /work/toolbin /work/.wheels
    cp -a /gcc15 /work/gcc15
    for tool in gcc g++; do
        ln -s "../gcc15/bin/aarch64-conda-linux-gnu-$tool" "/work/toolbin/$tool"
        ln -s "$tool" "/work/toolbin/$tool-15"
    done
    ln -s gcc /work/toolbin/cc
    ln -s g++ /work/toolbin/c++
    export PATH="/work/toolbin:$PATH"
    export LD_LIBRARY_PATH="/work/gcc15/lib:${LD_LIBRARY_PATH:-}"
    export CMAKE_BUILD_PARALLEL_LEVEL=16 PIP_NO_CACHE_DIR=1
    python3 -m pip install --target /tmp/w5-pypto-build scikit-build-core==0.12.0 nanobind==2.10.2
    export PYTHONPATH="/tmp/w5-pypto-build${PYTHONPATH:+:$PYTHONPATH}"
    mkdir -p /work/pypto/runtime/build
    ln -s ../../../pto-isa /work/pypto/runtime/build/pto-isa
    python3 -m pip wheel --no-deps --no-build-isolation --wheel-dir /work/.wheels /work/pypto
    python3 -m pip wheel --no-deps --no-build-isolation --wheel-dir /work/.wheels \
        --config-settings=build.targets=build_package_a2a3sim /work/pypto/runtime
    python3 -m pip install --no-deps --target /work/site /work/.wheels/*.whl /ptoas-wheel/*.whl
    tar -cf /work/simpler-build.tar \
        -C /work/site/simpler_setup/_assets/build lib -C /work pto-isa
    cp -a "$prefix" /work/python
    cp -L /usr/lib64/libssl.so.3 /usr/lib64/libcrypto.so.3 /work/python/lib/
    printf '%s\n' "$prefix" > /work/python-prefix
    cat > /work/toolbin/ptoas <<'EOF'
#!/bin/bash
exec python3 -m ptoas._cli "$@"
EOF
    chmod +x /work/toolbin/ptoas
    PYTHONPATH=/work/site /work/toolbin/ptoas --version
    exit 0
fi

prefix=$(cat /work/python-prefix)
mkdir -p "$prefix" /run/w5-pypto
mountpoint -q "$prefix" || mount --bind /work/python "$prefix"
runtime_build=/work/site/simpler_setup/_assets/build
if ! mountpoint -q "$runtime_build"; then
    private_build=/run/w5-pypto/simpler-build
    mkdir -p "$private_build"
    tar -xf /work/simpler-build.tar -C "$private_build"
    mount --bind "$private_build" "$runtime_build"
fi
mount -o remount,size=120G /dev/shm
export PATH="/work/toolbin:$prefix/bin:$PATH"
export LD_LIBRARY_PATH="$prefix/lib:/work/gcc15/lib"
export PYTHONPATH=/work/serving:/work/site
export PTO_ISA_ROOT="$runtime_build/pto-isa"
export PYPTO_LIB_ROOT=/work/serving/pypto-lib
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0="$PTO_ISA_ROOT"
export TORCH_DEVICE_BACKEND_AUTOLOAD=0 PYTHONNOUSERSITE=1 PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
export OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 MKL_NUM_THREADS=1 PYPTO_BUILD_JOBS=8 PYPTO_CACHE=0
export OBMM_IMPORT_CACHE_MODE=nc PTO_CPU_SIM_TWAIT_MAX_SPINS=0
export SIMPLER_OP_EXECUTE_TIMEOUT_US=3900000000 SIMPLER_STREAM_SYNC_TIMEOUT_MS=4000000
export SIMPLER_SCHEDULER_TIMEOUT_MS=3600000 PYPTO_WORKER_INIT_TIMEOUT=14400 SERVING_WORKER_STEP_TIMEOUT=14400
cd /run/w5-pypto
if [[ ${1:-} == w5-rank ]]; then
    exec python3 -m pypto_serving.cli.main "$@"
fi
exec python3 -m pypto_serving.cli.w5_worker "$@"
