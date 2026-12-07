#!/usr/bin/env python3
"""Build Qwen3.8-27B PP8 PyPTO graphs and check their native BF16 input kernel."""

import argparse
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack


ROOT = Path(__file__).resolve().parents[3]
GRAPH_DIR = ROOT / "guest-linux/aarch64/w5-pp8-sources"
KERNEL_ENTRY = "qwen38_pp8.py"
ENTRIES = ("pp_embedding", "pp_stage", "pp_logits")
KERNEL_REVISION = "1d454a1b8f7af18c9b176d8aeaa60dc565a6a9e9"
MODEL_REVISION = "1d4bf0f2ff6012fd82039f2fa52739d0dd7c60c0"
SOURCE_FILES = ("attention_state", "decode_fwd", "decode_layer", "delta_state",
                "full_network_core", "full_network_runner", "ops", "prefill_fwd", "prefill_layer")
SOURCE_DIGEST = "70377df60ca85d4c6cf154d0ef26c873bf2226c250202b384b54ac4ed3bff72c"


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(4 << 20), b""):
            value.update(block)
    return value.hexdigest()


def stage_layout(config):
    text = config["text_config"]
    expected = ["linear_attention"] * 3 + ["full_attention"]
    if (text["num_hidden_layers"], text["hidden_size"], text["layer_types"]) != (64, 5120, expected * 16):
        raise ValueError("checkpoint does not match the BF16 Qwen3.8-27B layer schedule")
    return [{"rank": rank, "first": rank * 8, "end": (rank + 1) * 8,
             "delta_layers": 6, "attention_layers": 2,
             "embedding": rank == 0, "lm_head": rank == 7} for rank in range(8)]


def model_sources(args):
    sources = {f"{name}.py": digest(args.kernels / f"{name}.py") for name in SOURCE_FILES}
    if hashlib.sha256(json.dumps(sources, sort_keys=True).encode()).hexdigest() != SOURCE_DIGEST:
        raise ValueError(f"model kernel sources differ from pypto-lib {KERNEL_REVISION}")
    sys.path[:0] = [str(args.kernels.resolve()), str(GRAPH_DIR)]
    import full_network_runner as model

    for filename, expected in (("config.json", model.CONFIG_SHA256),
                               ("model.safetensors.index.json", model.INDEX_SHA256),
                               ("tokenizer.json", model.TOKENIZER_SHA256)):
        if digest(args.model / filename) != expected:
            raise ValueError(f"checkpoint metadata mismatch: {filename}")
    layout = stage_layout(json.loads((args.model / "config.json").read_text()))
    return model, layout


def compile_graphs(args):
    _, layout = model_sources(args)
    import qwen38_pp8
    from pypto.runtime import RunConfig
    report = {"checkpoint_revision": MODEL_REVISION, "kernel_reference_revision": KERNEL_REVISION,
              "rank_layout": layout, "graph_sha256": digest(GRAPH_DIR / KERNEL_ENTRY),
              "model_source_sha256": {p.name: digest(p) for p in sorted(args.kernels.glob("*.py"))},
              "platform": "a2a3sim", "entries": {}}
    for name in ENTRIES:
        target = args.output / name
        getattr(qwen38_pp8, name).compile(config=RunConfig(platform="a2a3sim", save_kernels_dir=str(target)))
        kernels = sorted(target.glob("kernels/*/*.cpp"))
        orch = target / "orchestration" / f"{name}.cpp"
        if not kernels or not orch.is_file():
            raise ValueError(f"incomplete code generation for {name}")
        config = runpy.run_path(str(target / "kernel_config.py"))
        report["entries"][name] = {"orchestration_sha256": digest(orch),
                                   "signature": [arg.name.lower() for arg in config["ORCHESTRATION"]["signature"]],
                                   "children": [{"id": k["func_id"], "core": k["core_type"],
                                                 "source": str(Path(k["source"]).relative_to(target))}
                                                for k in config["KERNELS"]],
                                   "kernels": {str(p.relative_to(target)): digest(p) for p in kernels}}
    if not re.search(r"\.add_input\(ext_incoming\);",
                     (args.output / "pp_stage/orchestration/pp_stage.cpp").read_text()):
        raise ValueError("first stage task did not bind the incoming hidden tensor")
    publish(args.output / "graphs.json", report)
    print("compiled pp_embedding, pp_stage, pp_logits for eight 8-layer ranks")


def pack_weights(args):
    model, layout = model_sources(args)
    import torch
    from safetensors import safe_open

    weight_map = json.loads((args.model / "model.safetensors.index.json").read_text())["weight_map"]
    expected = {key for key in weight_map if key.startswith(model.PREFIX) or key == "lm_head.weight"}
    consumed = set()
    final = args.output / "banks"
    filenames = sorted({weight_map[key] for key in expected})
    shard_hashes = {name: digest(args.model / name) for name in filenames}
    if (final / "manifest.json").is_file():
        existing = json.loads((final / "manifest.json").read_text())
        if existing.get("checkpoint_sha256") == shard_hashes and existing["layout"] == layout:
            tensors = existing["shared"] + [entry for rank in existing["ranks"] for entry in rank["tensors"]]
            if all((final / entry["file"]).is_file() and (final / entry["file"]).stat().st_size ==
                   2 * math.prod(entry["shape"]) for entry in tensors):
                print("reusing packed weights for matching checkpoint shard hashes")
                return
    with tempfile.TemporaryDirectory(dir=args.output, prefix="pack-") as temporary, ExitStack() as stack:
        target = Path(temporary) / "banks"
        target.mkdir()
        shards = {name: stack.enter_context(safe_open(args.model / name, framework="pt", device="cpu"))
                  for name in filenames}

        def tensor(name):
            value = shards[weight_map[name]].get_tensor(name)
            if name in consumed or value.dtype != torch.bfloat16:
                raise ValueError(f"invalid or repeated text tensor: {name}")
            consumed.add(name)
            return value

        def write_tensor(directory, entries, name, value):
            file = directory / (name + ".bin")
            value.contiguous().view(torch.uint16).numpy().tofile(file)
            entries.append({"name": name, "file": str(file.relative_to(target)),
                            "shape": list(value.shape), "dtype": "BF16"})

        rank_banks = []
        for stage in layout:
            rank = stage["rank"]
            directory = target / f"rank-{rank}"
            directory.mkdir()
            entries = []
            layers = list(range(stage["first"], stage["end"]))
            if stage["embedding"]:
                write_tensor(directory, entries, "embedding", tensor(model.PREFIX + "embed_tokens.weight"))
            for selection, specs in ((layers, model.COMMON_BANKS),
                                     ([i for i in layers if i % 4 != 3], model.DELTA_BANKS),
                                     ([i for i in layers if i % 4 == 3], model.ATTN_BANKS)):
                for bank, (suffix, shape) in specs.items():
                    shape = (len(selection), *shape)
                    file = directory / (bank + ".bin")
                    packed = torch.from_file(str(file), shared=True, size=math.prod(shape),
                                             dtype=torch.bfloat16).reshape(shape)
                    for row, layer in enumerate(selection):
                        value = model._adapt_tensor(tensor(f"{model.PREFIX}layers.{layer}.{suffix}"),
                                                    suffix, shape[1:])
                        packed[(row, *(slice(0, n) for n in value.shape))].copy_(value)
                    del packed
                    entries.append({"name": bank, "file": str(file.relative_to(target)),
                                    "shape": shape, "dtype": "BF16"})
            if stage["lm_head"]:
                write_tensor(directory, entries, "final_norm", tensor(model.PREFIX + "norm.weight").reshape(1, -1))
                write_tensor(directory, entries, "lm_head", tensor("lm_head.weight"))
            rank_banks.append({"rank": rank, "tensors": entries})
            print(f"packed rank {rank}: layers [{layers[0]}, {layers[-1] + 1})", flush=True)
        if consumed != expected:
            raise ValueError(f"unpacked checkpoint tensors: {sorted(expected - consumed)}")
        shared = []
        cos, sin = model.rope_table()
        write_tensor(target, shared, "cos_table", cos)
        write_tensor(target, shared, "sin_table", sin)
        publish(target / "manifest.json", {"model_revision": MODEL_REVISION, "checkpoint_sha256": shard_hashes, "layout": layout,
                                          "text_tensors": len(consumed), "ranks": rank_banks, "shared": shared})
        replace_directory(target, final)


def publish(path, report):
    temporary = path.with_suffix(f".{os.getpid()}.tmp")
    temporary.write_text(json.dumps(report, indent=2) + "\n")
    temporary.replace(path)


def replace_directory(staged, output):
    backup = staged.parent / "previous"
    if output.exists():
        output.rename(backup)
    try:
        staged.rename(output)
    except OSError:
        if backup.exists():
            backup.rename(output)
        raise


def build_native(args):
    """Lower generated PyPTO Tensor spelling to the UB-enabled Simpler ChipTensor ABI."""
    manifest = json.loads((args.output / "graphs.json").read_text())
    src = ROOT / "vendor/simpler/src"
    rt = src / "a2a3/runtime/tensormap_and_ringbuffer"
    includes = [rt / "runtime", rt / "orchestration", rt / "common", src, src / "common",
                src / "common/platform/include", src / "a2a3/platform/include", src / "common/task_interface",
                ROOT / "vendor/pto-isa/include"]
    flags = [args.cxx, "-std=c++23", "-O2", "-fPIC", "-shared", "-fno-gnu-unique",
             "-D__CPU_SIM", "-DPTO_CPU_SIM_ENABLE_BF16", "-DPTO_CPU_MAX_THREADS=1",
             *[f"-I{path}" for path in includes]]
    bridge = src / "common/platform/sim/aicore/pto_ub_gm_kernel_bridge.cpp"
    output = args.output / "native"
    with tempfile.TemporaryDirectory(dir=args.output, prefix="native-") as temporary:
        target = Path(temporary) / "native"
        target.mkdir()
        jobs = []
        programs = {}
        for name, spec in manifest["entries"].items():
            directory = target / name
            directory.mkdir()
            generated = args.output / name
            orch = generated / "orchestration" / f"{name}.cpp"
            if digest(orch) != spec["orchestration_sha256"]:
                raise ValueError(f"modified orchestration for {name}")
            code = orch.read_text().replace('#include "runtime.h"', '').replace(
                '#include "orchestration_api.h"', '#include "pto_orchestration_api.h"')
            code = re.sub(r"\bTensor\b", "ChipTensor", code)
            code = code.replace("OrchestrationConfig", "PTO2OrchestrationConfig").replace("SIMPLER_SCOPE", "PTO2_SCOPE")
            code = code.replace("orch_args.scalar<int64_t>(0)", "static_cast<int64_t>(orch_args.scalar(0))")
            impl = directory / "orchestration.cpp"
            impl.write_text(code)
            jobs.append([*flags, impl, rt / "orchestration/common.cpp", "-o", directory / "orchestration.so"])
            for child in spec["children"]:
                original = generated / child["source"]
                if digest(original) != spec["kernels"][child["source"]]:
                    raise ValueError(f"modified generated kernel {original}")
                impl = directory / (original.stem + ".cpp")
                impl.write_text(re.sub(r"\bTensor\b", "ChipTensor", original.read_text()))
                kind = {"aiv": "-D__DAV_VEC__", "aic": "-D__DAV_CUBE__"}[child["core"]]
                jobs.append([*flags, kind, impl, bridge, "-o", directory / f"kernel-{child['id']}.so"])
            programs[name] = {"signature": spec["signature"],
                              "kernel_ids": [child["id"] for child in spec["children"]]}
        def compile_one(command):
            output_file = Path(command[-1])
            with output_file.with_suffix(".log").open("w") as stream:
                status = subprocess.run(command, stdout=stream, stderr=subprocess.STDOUT).returncode
            if status:
                raise RuntimeError(output_file.with_suffix(".log").read_text()[-6000:])
        with ThreadPoolExecutor(max_workers=args.jobs) as executor:
            list(executor.map(compile_one, jobs))
        publish(target / "manifest.json", programs)
        replace_directory(target, output)
    print(f"built {len(jobs)} native orchestration and core binaries")


def check_tload(args):
    report = json.loads((args.output / "graphs.json").read_text())
    relative = "kernels/aiv/rmsnorm_bf16.cpp"
    kernel = args.output / "pp_stage" / relative
    if digest(kernel) != report["entries"]["pp_stage"]["kernels"][relative]:
        raise ValueError("stage kernel differs from graph manifest")
    src = ROOT / "vendor/pypto/runtime/src"
    tmr = src / "a2a3/runtime/tensormap_and_ringbuffer"
    includes = [ROOT / "vendor/pto-isa/include", tmr / "runtime", tmr / "common",
                src, src / "common", src / "common/platform/include", src / "common/task_interface"]
    test = ROOT / "guest-linux/aarch64/tests/qwen38_pp8_tload.cpp"
    binary = args.output / "qwen38_pp8_tload"
    subprocess.run([args.cxx, "-std=c++23", "-O2", "-D__CPU_SIM", "-D__DAV_VEC__",
                    "-DPTO_CPU_SIM_ENABLE_BF16", *[f"-I{p}" for p in includes],
                    test, kernel, "-o", binary], check=True)
    result = subprocess.run([binary], check=True, text=True, stdout=subprocess.PIPE)
    print(result.stdout, end="")
    publish(args.output / "tload.json", {"backend": "pto_cpu", "scope": "generated kernel with test provider",
                                        "kernel_sha256": digest(kernel), "result": result.stdout.strip()})


def build_runtime(args):
    import prepare_simpler_host_artifacts as host

    simpler = ROOT / "vendor/simpler"
    os.environ["PTO_ISA_ROOT"] = str(ROOT / "vendor/pto-isa")
    factory, _, _ = host.load_simpler_build_api(simpler)
    builder = factory(platform="a2a3sim")
    directory = args.output / "runtime"
    directory.mkdir(exist_ok=True)
    host.configure_sim_aicore_tls_adapter(builder, directory, simpler, "a2a3sim")
    bins = builder.get_binaries("tensormap_and_ringbuffer", build=True)
    rt = {"runtime_env": {}}
    for key, path in (("host_runtime_library", bins.host_path), ("aicpu_binary", bins.aicpu_path),
                      ("aicore_binary", bins.aicore_path)):
        dest = directory / path.name
        shutil.copy2(path, dest)
        rt[key] = {"source": str(dest)}
    for key, name in (("SIMPLER_LOG_LIBRARY", "libsimpler_log.so"),
                      ("SIMPLER_SIM_CONTEXT_LIBRARY", "libcpu_sim_context.so")):
        dest = directory / name
        shutil.copy2(simpler / "build/lib" / name, dest)
        rt["runtime_env"][key] = str(dest)
    publish(directory / "host.json", {"runtime_variant": "TensorMapAndRingBuffer", "simpler_runtime": rt})
    for key in ("host_runtime_library", "aicpu_binary", "aicore_binary"):
        rt[key]["source"] = "/work/runtime/" + Path(rt[key]["source"]).name
    rt["runtime_env"] = {key: "/work/runtime/" + Path(path).name for key, path in rt["runtime_env"].items()}
    publish(directory / "guest.json", {"runtime_variant": "TensorMapAndRingBuffer", "simpler_runtime": rt})


def stage_serving_rank(output):
    serving = "vendor/pypto-serving"
    checkout = (ROOT / serving).resolve()
    # The guest harness needs root, but Git reads a checkout owned by the caller.
    caller = os.environ.get("SUDO_UID")
    git = ["sudo", "-n", "-u", f"#{caller}", "--", "git"] if os.geteuid() == 0 and caller else ["git"]
    pin = subprocess.check_output(
        [*git, "-C", ROOT, "rev-parse", f"HEAD:{serving}"], text=True,
    ).strip()
    with tempfile.TemporaryDirectory(dir=output) as temporary:
        staged = Path(temporary) / "serving-rank"
        staged.mkdir()
        with subprocess.Popen(
            [*git, "-C", checkout, "archive", pin, "pypto_serving"],
            stdout=subprocess.PIPE,
        ) as package:
            subprocess.run(["tar", "-xf", "-", "-C", staged], stdin=package.stdout, check=True)
            if package.wait():
                raise ValueError(f"cannot stage PyPTO Serving at {pin}")
        subprocess.run(
            ["patch", "--batch", "--forward", "--fuzz=0", "-p1", "-i", GRAPH_DIR / "pypto-serving-w5-rank.patch"],
            cwd=staged, check=True,
        )
        shutil.copy2(GRAPH_DIR / "w5_qwen38_rank.py", staged / "pypto_serving/cli")
        cli = staged / "pypto-serving"
        cli.write_text("#!/usr/bin/python3 -B\nfrom pypto_serving.cli.w5_qwen38_rank import main\n"
                       "raise SystemExit(main())\n")
        cli.chmod(0o755)
        destination = output / staged.name
        if destination.exists():
            shutil.rmtree(destination)
        staged.rename(destination)


def run_guests(args):
    prompt = [int(token) for token in args.prompt_ids.split(",")]
    if not prompt or min(prompt) < 0 or max(prompt) >= 248320 or not 1 <= args.steps <= 129 - len(prompt):
        raise ValueError("invalid Qwen3.8 prompt or generation length")
    required = ("banks/manifest.json", "native/manifest.json", "graphs.json", "runtime/guest.json",
                *(f"{name}/compiled_meta.json" for name in ENTRIES))
    for name in required:
        if not (args.output / name).is_file():
            raise ValueError(f"missing prepared PP8 artifact {name}")
    stage_serving_rank(args.output)
    worker = args.output / "serving-rank/pypto-serving"
    jobs = args.output / "jobs"
    jobs.mkdir(exist_ok=True)
    (args.output / "lib").mkdir(exist_ok=True)
    shutil.copy2(args.stage_library, args.output / "lib/libw5_qwen38_stage.so")
    for name in ("libstdc++.so.6", "libgcc_s.so.1"):
        shutil.copy2(args.gcc_lib_dir / name, args.output / "lib" / name)
    (args.output / "runtime.env").write_text(
        'LD_LIBRARY_PATH=/work/lib\nSIMPLER_SCHEDULER_TIMEOUT_MS=900000\n'
        'SIMPLER_STREAM_SYNC_TIMEOUT_MS=950000\nSIMPLER_OP_EXECUTE_TIMEOUT_US=1000000000\n'
        'PTO_CPU_SIM_TWAIT_MAX_SPINS=0\nPTO2_RING_HEAP=536870912\n')
    for rank in range(8):
        publish(jobs / f"node{chr(65+rank)}.json", {"bundle": "/work", "runtime_manifest": "/work/runtime/guest.json",
                "guest_library": "/opt/ub_sim/libw5_pypto_rank.so", "rank": rank, "token_ids": prompt,
                "decode_steps": args.steps, "hidden_input": args.hidden_input})
    env = {**os.environ, "SIM_W5_GUEST_ENGINE": "openEuler", "SIM_W5_OE_DISK_IMAGE": str(args.disk.resolve()),
           "SIM_UAPI_W5_PROFILE": "qwen3_8_27b_pypto", "SIM_UAPI_W4_CHIPBACKEND_PROFILE": "qwen38_pypto",
           "SIM_W5_MANAGED_SERVING": "1", "SIM_W5_MODEL_IO": "pypto_mapped", "SIM_LINGQU_SHMEM_PTO_ENABLE": "1",
           "SIM_W5_CLUSTER_NODE_COUNT": "8", "SIM_QWEN3_SAMPLER_TOP_K": "1", "SIM_QWEN3_GUEST_ENGRAM": "0",
           "SIM_W5_PYPTO_WORKER": str(worker), "SIM_GUEST_WORKSPACE": str(args.output),
           "SIM_QWEN38_HIDDEN_INPUT": args.hidden_input,
           "SIM_QWEN3_GUEST_DECODE_STEPS": str(args.steps), "SIM_LLM_INFER_PROMPT_TOKEN_IDS": args.prompt_ids,
           "SIM_W5_MANAGED_TIMEOUT_MS": "1200000", "SIM_W5_MANAGED_PROVIDER_LEASE_MS": "1200000",
           "APP_WAIT_SECS": "2400", "BOOT_WAIT_SECS": "600", "QEMU_MEM": args.guest_memory,
           "QEMU_SMP": str(args.guest_cpus), "QEMU_ACCEL": "kvm", "QEMU_CPU": "host,sve=off,pmu=off",
           "APPEND_EXTRA": "linqu_probe_skip=1 linqu_probe_load_helper=1 obmm.mempool_size=4G pmd_mapping=100%",
           "UB_USE_PREBUILT_QEMU": "1", "UB_SYNC_ARTIFACTS": "0",
           "QEMU_UB_SOURCE_DIR": str(args.qemu_source.resolve()),
           "QEMU_UB_BUILD_DIR": str(args.qemu_source.resolve() / "build")}
    if args.expected_tokens:
        if len(args.expected_tokens.split(",")) != args.steps:
            raise ValueError("provide one expected token per generated step")
        env["SIM_QWEN38_EXPECTED_TOKENS"] = args.expected_tokens
    subprocess.run([ROOT / "guest-linux/aarch64/scripts/run_llm_infer_eight_node_guest.sh"], env=env, check=True)


def verify_run(run_dir, steps, expected, hidden_input=None, require_serving_rank=False):
    if steps < 1:
        raise ValueError("at least one generated token is required")
    stages, boundaries, terminal = [], [], []
    upstream = {}
    for rank in range(8):
        guest = (run_dir / f"node{chr(65+rank)}_guest.log").read_text(errors="replace")
        def records(stage):
            return [dict(re.findall(r"([a-z_]+)=([^\s]+)", line)) for line in guest.splitlines()
                    if f"[w4_guest] stage {stage} " in line and "status=ok" in line]
        serving = records("qwen38_serving_rank")
        if require_serving_rank and serving != [
            {"node": str(rank + 1), "steps": str(steps), "backend": "in-process", "status": "ok"}
        ]:
            raise ValueError(f"rank {rank}: incomplete PyPTO Serving rank execution")
        outputs = records("qwen38_pp8_published")
        inputs = records("qwen38_pp8_input")
        timings = records("qwen38_input_timing")
        if timings and hidden_input is None:
            hidden_input = timings[0]["mode"]
        if hidden_input is not None and (len(timings) != steps or hidden_input not in ("direct", "copy-local")):
            raise ValueError(f"rank {rank}: missing or invalid hidden input timing")
        if len(outputs) != steps or len(inputs) != (steps if rank else 0):
            raise ValueError(f"rank {rank}: incomplete input/output coverage")
        for step, row in enumerate(outputs):
            if (int(row["node"]), int(row["step"]), row["layers"], int(row["terminal"])) != (
                    rank + 1, step, f"[{rank*8},{rank*8+8})", int(rank == 7)):
                raise ValueError(f"incorrect published range/step: {row}")
            length, reads, read_bytes = (int(row[k]) for k in ("hidden_bytes", "tload_reads", "tload_bytes"))
            if not length or length % (16 * 5120 * 2):
                raise ValueError("invalid padded BF16 hidden shape")
            timing = {}
            if timings:
                record = timings[step]
                timing = {key: int(record[key]) for key in ("copied_bytes", "copy_ns", "read_ns")}
                copied = length if rank and hidden_input == "copy-local" else 0
                if (int(record["node"]), int(record["step"]), record["mode"], timing["copied_bytes"]) != (
                    rank+1, step, hidden_input, copied
                ) or ((timing["copy_ns"] > 0) != bool(copied) or (timing["read_ns"] > 0) != bool(rank)):
                    raise ValueError(f"rank {rank}, step {step}: hidden input timing/bytes mismatch")
            if rank:
                src = inputs[step]
                if (int(src["node"]), int(src["producer"]), int(src["step"]), src["checksum"], int(src["bytes"])) != (
                        rank+1, rank, step, upstream[step]["hidden_checksum"], length
                ) or length != int(upstream[step]["hidden_bytes"]) or reads <= 0 or read_bytes < length:
                    raise ValueError(f"rank {rank}, step {step}: upstream hidden or TLOAD mismatch")
                boundaries.append({"producer_rank": rank-1, "consumer_rank": rank, "step": step,
                                   "checksum": src["checksum"], "published_bytes": length,
                                   "tload_reads": reads, "tload_bytes": read_bytes, **timing})
            elif reads or read_bytes:
                raise ValueError("embedding rank reported a remote hidden read")
            if rank == 7:
                token = int(row["token"])
                if not 0 <= token < 248320 or not int(row["logits_checksum"], 16):
                    raise ValueError("invalid terminal result")
                terminal.append(token)
            upstream[step] = row
        cleanup = records("w5_managed_request_cleanup")
        if len(cleanup) != 1 or int(cleanup[0]["steps"]) != steps or int(cleanup[0]["allocations"]) != steps*8:
            raise ValueError(f"rank {rank}: incomplete request cleanup")
        for key in ("live_objects", "backing_bytes", "address_bytes", "export_mappings", "import_mappings",
                    "live_refs", "in_flight", "quarantined_objects", "quarantined_bytes"):
            if int(cleanup[0][key]):
                raise ValueError(f"rank {rank}: nonzero cleanup field {key}")
        stages.append({"rank": rank, "outputs": outputs, "cleanup": cleanup[0], "serving": serving})
    if expected is not None and terminal != expected:
        raise ValueError(f"generated tokens {terminal} differ from reference {expected}")
    return {"status": "pass", "model": "Qwen3.8-27B", "nodes": 8, "steps": steps, "token_ids": terminal,
            "expected_token_ids": expected, "hidden_input": hidden_input or "direct",
            "input_path": ("PyPTO TLOAD from a local copy of the leased OBMM mapping" if hidden_input == "copy-local"
                           else "PyPTO TLOAD over leased OBMM mapping"),
            "boundaries": boundaries, "stages": stages}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    compiler = commands.add_parser("compile")
    pack = commands.add_parser("pack-weights")
    for sub in (compiler, pack):
        sub.add_argument("--model", type=Path, required=True)
        sub.add_argument("--kernels", type=Path, required=True, help="Upstream models/qwen3_8_27b directory")
    probe = commands.add_parser("check-tload")
    probe.add_argument("--cxx", default=os.environ.get("CXX", "g++"))
    native = commands.add_parser("build-native")
    native.add_argument("--cxx", default=os.environ.get("CXX", "g++"))
    native.add_argument("--jobs", type=int, default=4)
    runtime = commands.add_parser("build-runtime")
    guests = commands.add_parser("run-guests", help="Run eight openEuler guests with managed OBMM hidden objects")
    guests.add_argument("--stage-library", type=Path, required=True)
    guests.add_argument("--gcc-lib-dir", type=Path, required=True)
    guests.add_argument("--qemu-source", type=Path, required=True, help="Patched W5 KVM QEMU source with build/")
    guests.add_argument("--disk", type=Path, required=True)
    guests.add_argument("--guest-memory", default="24G")
    guests.add_argument("--hidden-input", choices=("direct", "copy-local"), default="direct")
    guests.add_argument("--guest-cpus", type=int, default=8)
    guests.add_argument("--steps", type=int, default=2)
    guests.add_argument("--prompt-ids", default="81378")
    guests.add_argument("--expected-tokens", help="Comma-separated reference continuation IDs")
    verify = commands.add_parser("verify")
    verify.add_argument("--run-dir", type=Path, required=True)
    verify.add_argument("--steps", type=int, required=True)
    verify.add_argument("--expected-tokens")
    verify.add_argument("--hidden-input", choices=("direct", "copy-local"))
    verify.add_argument("--require-serving-rank", action="store_true")
    verify.add_argument("--report", type=Path, required=True)
    for sub in (compiler, pack, probe, native, runtime, guests):
        sub.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.action == "verify":
        expected = [int(x) for x in args.expected_tokens.split(",")] if args.expected_tokens else None
        result = verify_run(args.run_dir, args.steps, expected, args.hidden_input, args.require_serving_rank)
        publish(args.report, result)
        print(f"decode_output: token_ids={result['token_ids']}")
        print(f"pp8_tload: verified_boundaries={len(result['boundaries'])} steps={args.steps} status=pass")
        return
    args.output = args.output.resolve()
    args.output.mkdir(parents=True, exist_ok=True)
    actions = {"compile": compile_graphs, "pack-weights": pack_weights, "check-tload": check_tload,
               "build-native": build_native, "build-runtime": build_runtime, "run-guests": run_guests}
    with (args.output / ".prepare.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        actions[args.action](args)


if __name__ == "__main__":
    main()
