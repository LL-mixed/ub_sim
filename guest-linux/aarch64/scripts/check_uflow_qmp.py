#!/usr/bin/env python3
"""Verify the opt-in UFlow QOM controls on a paused QEMU without Guest code."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

import uflow_managed_cache_codec_v2 as cache
import uflow_managed_write_codec_v1 as write


ROOT = Path(__file__).resolve().parents[3]
DEFAULT_QEMU = ROOT / "vendor/qemu_8.2.0_ub/build/qemu-system-aarch64"
FEATURES = {"cache": cache, "write": write}


def example(codec, op):
    """Unbound metadata only. No route or backing exists on this machine."""
    row = dict(version=1, operation=op, control_generation=1,
               authority_sha256="1" * 64, correlation_sha256="2" * 64,
               descriptor_sha256="3" * 64)
    row.update(zip(codec.FIELDS64, (23, 1, 2, 0x700000000000, 65536, 891, 1, 0, 4096)))
    row.update(zip(codec.FIELDS32, (67, 50370, 45, 1, 17, 3, 0, 2, 7)))
    return codec.encode(row)


def run_case(qemu, enabled):
    args = [str(qemu), "-S", "-qmp", "stdio", "-M",
            "virt,gic-version=3,its=on,ummu=on,ub-cluster-mode=on",
            "-cpu", "cortex-a57", "-m", "1024M", "-nodefaults", "-nographic"]
    requests = []

    def request(command, **params):
        requests.append(dict(execute=command, arguments=params, id=len(requests)))
        return len(requests) - 1

    request("qmp_capabilities")
    props = request("qom-list", path="/machine")
    errors = set()
    reads = []
    for name in enabled:
        args.extend(["-global", f"ubc.uflow-managed-{name}-v1=on"])
        codec = FEATURES[name]
        fields = dict(path=codec.OBJECT_PATH, property=codec.PROPERTY)
        other = write if codec is cache else cache
        errors.add(request("qom-set", **fields, value="bad"))
        errors.add(request("qom-set", **fields, value=example(other, "begin")))
        for op in codec.OPS:
            wire = example(codec, op)
            request("qom-set", **fields, value=wire)
            reads.append((request("qom-get", **fields), codec, wire))
    request("quit")
    payload = "".join(json.dumps(req) + "\n" for req in requests)
    with tempfile.TemporaryDirectory() as shared:
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("UB_FM_", "UB_SIM_", "GSVA_"))}
        env["UB_FM_SHARED_DIR"] = shared
        with subprocess.Popen(args, text=True, stdin=subprocess.PIPE, env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                stdout, stderr = proc.communicate(payload, timeout=30)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.communicate()
                raise
    if proc.returncode:
        raise RuntimeError(f"QEMU exited with {proc.returncode}\n{stderr[-1500:]}")
    replies = {}
    for line in stdout.splitlines():
        message = json.loads(line)
        if "id" not in message:
            continue
        index = message["id"]
        if index in replies or ("error" in message) != (index in errors):
            raise RuntimeError(f"unexpected QMP reply {message}")
        replies[index] = message
    if set(replies) != set(range(len(requests))):
        raise RuntimeError("incomplete QMP command sequence")
    names = {prop["name"] for prop in replies[props]["return"]}
    for name, codec in FEATURES.items():
        if (codec.PROPERTY in names) != (name in enabled):
            raise RuntimeError(f"unexpected property visibility for {name}")
    for index, codec, wire in reads:
        result = codec.validate_reply(wire, replies[index]["return"], proc.pid)
        if result["code"] != "denied" or result["active"] or result["native_alias"]:
            raise RuntimeError("a request without a backing did not fail closed")
    print(f"PASS features={','.join(enabled) or 'off'} "
          f"malformed_or_wrong_domain={len(errors)} unbound_denied={len(reads)}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--qemu", type=Path, default=DEFAULT_QEMU)
    options = parser.parse_args()
    if not os.access(options.qemu, os.X_OK) or not options.qemu.is_file():
        parser.error("build QEMU with scripts/build_qemu_binary.sh or pass --qemu PATH")
    for features in ((), ("cache",), ("write",), ("cache", "write")):
        run_case(options.qemu.resolve(), features)
