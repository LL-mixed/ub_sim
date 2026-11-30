#!/usr/bin/env python3
"""Prepare and run the W5 PyPTO Serving Qwen3-14B pipeline demo."""

import argparse
import fcntl
import hashlib
import json
import os
import platform
from pathlib import Path
import shlex
import shutil
import subprocess
import sys


SCRIPTS = Path(__file__).resolve().parent
ROOT = SCRIPTS.parents[2]
SERVING = "vendor/pypto-serving"
PYPTO = "vendor/w5-pypto"
ISA = "vendor/pto-isa"
QEMU = "vendor/qemu_8.2.0_ub"
RUNTIME_IMAGE = (
    "quay.nju.edu.cn/ascend/vllm-ascend@"
    "sha256:91a22196400440ef2654a726e1313d562bb931965351755c38f140ca21b7ee49"
)
PTOAS_WHEEL = "ptoas-0.67-cp312-cp312-manylinux_2_34_aarch64.whl"
PTOAS_URL = f"https://github.com/hw-native-sys/PTOAS/releases/download/v0.67/{PTOAS_WHEEL}"
PTOAS_SHA256 = "45ada3783000859f44a196062289fd6263cb7750a1efef701a01aaa1337b10f3"
SOURCES = ("guest-linux/kernel_ub", "mem_service", "vendor/obmm", "vendor/simpler",
           QEMU, SERVING, PYPTO, ISA)
NESTED = ("mem_service/vendor/obmm", f"{SERVING}/pypto-lib", f"{PYPTO}/runtime",
          f"{PYPTO}/3rdparty/libbacktrace", f"{PYPTO}/3rdparty/msgpack-c")
SOURCE_PATCHES = SCRIPTS.parent / "w5-pp8-sources"


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def git(repo, *args):
    return run("git", "-C", repo, *args, stdout=subprocess.PIPE, text=True).stdout.strip()


def submodule_pin(parent, path):
    return git(parent, "rev-parse", f"HEAD:{path}")


def clean(repo):
    return not git(repo, "status", "--porcelain", "--untracked-files=no", "--ignore-submodules=all")


def submodule_environment(mirror):
    env = os.environ.copy()
    if not mirror:
        return env
    count = int(env.get("GIT_CONFIG_COUNT", "0"))
    settings = [("protocol.file.allow", "always")]
    for repo in sorted(mirror.glob("*/*.git")):
        name = f"{repo.parent.name}/{repo.name}"
        key = f"url.{repo.as_uri()}.insteadOf"
        settings.extend((key, prefix + name) for prefix in (
            "https://github.com/", "git@github.com:", "ssh://git@github.com/"))
        settings.append((key, f"https://github.com/{name.removesuffix('.git')}"))
    for index, (key, value) in enumerate(settings, count):
        env[f"GIT_CONFIG_KEY_{index}"] = key
        env[f"GIT_CONFIG_VALUE_{index}"] = value
    env["GIT_CONFIG_COUNT"] = str(count + len(settings))
    return env


def source_revisions(mirror):
    env = submodule_environment(mirror)
    run("git", "submodule", "update", "--init", "--depth", "1", "--jobs", "8",
        "--", *SOURCES, cwd=ROOT, env=env)
    parents = tuple(parent for parent in SOURCES if any(path.startswith(parent + "/") for path in NESTED))
    for name in parents:
        run("git", "submodule", "update", "--init", "--depth", "1", "--recursive",
            cwd=ROOT / name, env=env)
    revisions = {}
    for name in (*SOURCES, *NESTED):
        parent = next((p for p in parents if name.startswith(p + "/")), "")
        repo = ROOT / name
        expected = submodule_pin(ROOT / parent, str(repo.relative_to(ROOT / parent)))
        actual = git(repo, "rev-parse", "HEAD")
        if actual != expected or not clean(repo):
            raise ValueError(f"{name} must be a clean checkout of {expected}")
        revisions[name] = actual
    return revisions


def archive(repo, destination):
    destination.mkdir(parents=True, exist_ok=True)
    with subprocess.Popen(("git", "-C", repo, "archive", "HEAD"), stdout=subprocess.PIPE) as source:
        run("tar", "-xf", "-", "-C", destination, stdin=source.stdout)
        if source.wait():
            raise ValueError(f"git archive failed in {repo}")


def apply_source_patch(directory, patch_file):
    run("patch", "--batch", "--forward", "--fuzz=0", "-p1",
        "-i", patch_file, cwd=directory)


def prepare_ptoas(workspace, supplied):
    wheel = supplied or workspace.parent / "downloads" / PTOAS_WHEEL
    if supplied is None and not wheel.is_file():
        wheel.parent.mkdir(parents=True, exist_ok=True)
        partial = wheel.with_suffix(".part")
        run("curl", "--fail", "--location", "--silent", "--show-error", "--retry", "3",
            "--max-time", "180", "--output", partial, PTOAS_URL)
        partial.replace(wheel)
    digest = hashlib.sha256()
    with wheel.open("rb") as data:
        for block in iter(lambda: data.read(1024 * 1024), b""):
            digest.update(block)
    if digest.hexdigest() != PTOAS_SHA256:
        if supplied is None:
            wheel.unlink()
        raise ValueError(f"PTOAS wheel checksum mismatch: {wheel}")
    return wheel


def prepare_workspace(workspace, args, revisions):
    workspace.mkdir(parents=True, exist_ok=True)
    helper = SCRIPTS / "w5_pypto_pp8_workspace.sh"
    identity = {"sources": {name: revisions[name] for name in (*SOURCES, *NESTED)},
                "image": args.runtime_image, "gcc_toolchain": str(args.gcc_toolchain), "ptoas": PTOAS_SHA256,
                "bootstrap": hashlib.sha256(helper.read_bytes()).hexdigest(),
                "patches": {p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                            for p in sorted(SOURCE_PATCHES.glob("*.patch"))}}
    stamp = workspace / ".runtime-ready.json"
    if stamp.is_file() and json.loads(stamp.read_text()) == identity:
        return
    ptoas_wheel = prepare_ptoas(workspace, args.ptoas_wheel)
    stamp.unlink(missing_ok=True)
    for name in ("serving", "pypto", "pto-isa", "qemu", "python", "gcc15", "site", "toolbin", ".wheels"):
        path = workspace / name
        if path.exists():
            shutil.rmtree(path)
    archive(ROOT / SERVING, workspace / "serving")
    archive(ROOT / SERVING / "pypto-lib", workspace / "serving/pypto-lib")
    apply_source_patch(workspace / "serving/pypto-lib",
                       workspace / "serving/scripts/w5_qwen3_14b_kernels.patch")
    archive(ROOT / PYPTO, workspace / "pypto")
    for path in ("runtime", "3rdparty/libbacktrace", "3rdparty/msgpack-c"):
        archive(ROOT / PYPTO / path, workspace / "pypto" / path)
    apply_source_patch(workspace / "pypto/runtime", SOURCE_PATCHES / "simpler-a2a3sim-tensor-wait.patch")
    run("git", "clone", "--quiet", "--no-local", "--depth", "1", ROOT / ISA, workspace / "pto-isa")
    (workspace / "pypto/runtime/pto_isa.pin").write_text(revisions[ISA] + "\n")
    run("git", "clone", "--quiet", "--no-local", "--depth", "1", ROOT / QEMU, workspace / "qemu")
    apply_source_patch(workspace / "qemu", SOURCE_PATCHES / "qemu.patch")
    shutil.copy2(helper, workspace / "pypto-worker")
    (workspace / "pypto-worker").chmod(0o755)
    sudo = [] if os.geteuid() == 0 else ["sudo", "-n"]
    run(*sudo, "docker", "run", "--rm", "--user", f"{os.getuid()}:{os.getgid()}",
        "--mount", f"type=bind,src={workspace},dst=/work",
        "--mount", f"type=bind,src={args.gcc_toolchain},dst=/gcc15,readonly",
        "--mount", f"type=bind,src={ptoas_wheel},dst=/ptoas-wheel/{PTOAS_WHEEL},readonly",
        "--entrypoint", "/bin/bash", args.runtime_image, "/work/pypto-worker", "--prepare")
    stamp.write_text(json.dumps(identity, indent=2) + "\n")


def write_config(workspace, args):
    worker = {
        "model": "/work/model", "max_seq_len": 128,
        "ring_heap": [536870912, 536870912, 536870912, 4294967296],
        "ring_task_window": 131072, "ring_dep_pool": 131072,
    }
    (workspace / "w5-worker.json").write_text(json.dumps(worker, indent=2) + "\n")
    config = {
        "SIM_W5_GUEST_ENGINE": "openEuler", "SIM_W5_OE_DISK_IMAGE": args.open_euler_image,
        "SIM_GUEST_WORKSPACE": workspace, "SIM_W5_PYPTO_WORKER": workspace / "pypto-worker",
        "SIM_UAPI_W5_PROFILE": "qwen3_14b_decode", "SIM_QWEN3_DENSE_WEIGHTS_PATH": args.model,
        "SIM_LLM_INFER_PROMPT_TOKEN_IDS": "81378,37585,374", "SIM_QWEN3_DENSE_PREFILL_TOKENS": 3,
        "SIM_W5_PYPTO_RESTART_AFTER_PREFILL": 0, "SIM_QWEN3_SAMPLER_TOP_K": 1,
        "SIM_W5_MANAGED_TPOT_TRACE": 1, "SIM_W5_MANAGED_OUTPUT_CAPACITY_BYTES": 8388608,
        "SIM_W5_MANAGED_TIMEOUT_MS": 1800000, "APP_WAIT_SECS": 3600,
        "QEMU_MEM": args.guest_memory, "QEMU_SMP": args.guest_cpus,
        "QEMU_CPU": "host,sve=off,pmu=off", "QEMU_ACCEL": "kvm",
        "QEMU_UB_SOURCE_DIR": workspace / "qemu", "QEMU_UB_BUILD_DIR": workspace / "qemu/build",
        "UB_USE_PREBUILT_QEMU": 1,
        "UB_SYNC_ARTIFACTS": 0, "MEM_SERVICE_ROOT": ROOT / "mem_service",
        "SIM_CLI_BIN": ROOT / "target/release/sim-cli",
        "AARCH64_LINUX_CC": os.environ.get("AARCH64_LINUX_CC") or shutil.which("gcc") or "gcc",
        "APPEND_EXTRA": "linqu_probe_skip=1 linqu_probe_load_helper=1 obmm.mempool_size=4G pmd_mapping=100%",
    }
    target = workspace / "w5.env"
    target.write_text("".join(f"{key}={shlex.quote(str(value))}\n" for key, value in config.items()))
    return target


def build_host_artifacts(workspace, args):
    env = os.environ.copy()
    if args.busybox:
        env["BUSYBOX"] = str(args.busybox)
    env["AARCH64_LINUX_CC"] = env.get("AARCH64_LINUX_CC") or shutil.which("gcc") or "gcc"
    env["QEMU_UB_SOURCE_DIR"] = str(workspace / "qemu")
    env["QEMU_UB_BUILD_DIR"] = str(workspace / "qemu/build")
    run(SCRIPTS / "build_guest_artifacts.sh", cwd=SCRIPTS.parent, env=env)
    run(SCRIPTS / "build_qemu_binary.sh", cwd=ROOT, env=env)
    run("cargo", "build", "--release", "-p", "sim-cli", cwd=ROOT, env=env)


def start(workspace, args, config):
    mount = workspace / "model"
    mount.mkdir(exist_ok=True)
    sudo = [] if os.geteuid() == 0 else ["sudo", "-n"]
    command = [SCRIPTS / "run_w5_cluster_config.sh", "--nodes", "8", "--steps", "2",
               "--managed-serving", "--model-io", "bulk", config]
    run(*sudo, "mount", "--bind", args.model, mount)
    try:
        run(*sudo, "mount", "-o", "remount,bind,ro", mount)
        run(*(sudo + ["--preserve-env=PATH"] if sudo else []), *command)
    finally:
        run(*sudo, "umount", mount)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", required=True, type=Path, help="Full Qwen3-14B checkpoint directory")
    parser.add_argument("--open-euler-image", required=True, type=Path, help="openEuler AArch64 qcow2 image")
    parser.add_argument("--gcc-toolchain", required=True, type=Path, help="Relocatable AArch64 GCC 15 prefix")
    parser.add_argument("--source-mirror", type=Path, help="Optional local Git mirrors at OWNER/REPO.git")
    parser.add_argument("--runtime-image", default=RUNTIME_IMAGE, help="openEuler AArch64 build image")
    parser.add_argument("--ptoas-wheel", type=Path, help="Optional local copy of the pinned official PTOAS wheel")
    parser.add_argument("--busybox", type=Path, help="Static AArch64 BusyBox for the guest build")
    parser.add_argument("--guest-memory", default="80G")
    parser.add_argument("--guest-cpus", type=int, default=8)
    parser.add_argument("--prepare-only", action="store_true", help="Prepare dependencies without starting guests")
    args = parser.parse_args()
    try:
        if platform.system() != "Linux" or platform.machine() != "aarch64":
            raise ValueError("the demo requires a Linux AArch64 host")
        for name in ("model", "open_euler_image", "gcc_toolchain", "source_mirror", "busybox", "ptoas_wheel"):
            value = getattr(args, name)
            if value is not None:
                setattr(args, name, value.resolve(strict=True))
        if not args.open_euler_image.is_file() or not (args.model / "model.safetensors.index.json").is_file():
            raise ValueError("provide an openEuler image and the full Qwen3-14B checkpoint")
        if not (args.gcc_toolchain / "bin/aarch64-conda-linux-gnu-g++").is_file():
            raise ValueError("the GCC prefix must contain bin/aarch64-conda-linux-gnu-g++")
        workspace = ROOT / "out/w5-pypto-pp8/workspace"
        workspace.parent.mkdir(parents=True, exist_ok=True)
        with (workspace.parent / "run.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            revisions = source_revisions(args.source_mirror)
            prepare_workspace(workspace, args, revisions)
            config = write_config(workspace, args)
            if not args.prepare_only:
                build_host_artifacts(workspace, args)
                start(workspace, args, config)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"W5 PyPTO PP8: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
