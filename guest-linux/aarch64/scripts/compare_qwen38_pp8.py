#!/usr/bin/env python3
"""Time direct and copy-local Qwen3.8 inputs on the same prepared PP8 bundle."""

import argparse
import json
import re
import subprocess
import sys
import time
from pathlib import Path

from prepare_qwen38_pp8 import publish


class LogTail:
    def __init__(self, path):
        self.path = path
        self.offset = 0

    def lines(self):
        if not self.path.exists():
            return []
        with self.path.open("rb") as stream:
            stream.seek(self.offset)
            chunk = stream.read()
        complete = chunk.rfind(b"\n") + 1
        self.offset += complete
        return chunk[:complete].decode(errors="replace").splitlines()


def measure(directory, mode, arguments):
    log = directory / "launcher.log"
    launcher = LogTail(log)
    root = None
    tails = {}
    start = None
    tokens = {}
    command = [sys.executable, Path(__file__).with_name("prepare_qwen38_pp8.py"), "run-guests",
               *arguments, "--hidden-input", mode]
    launched = time.monotonic_ns()
    with log.open("w") as stream, subprocess.Popen(command, stdout=stream, stderr=subprocess.STDOUT) as run:
        while True:
            finished = run.poll() is not None
            for line in launcher.lines():
                if line.startswith("[w4guest8] run_dir: "):
                    root = Path(line.split(": ", 1)[1])
                    tails = {node: LogTail(root / f"node{node}_guest.log") for node in ("A", "H")}
            for node, tail in tails.items():
                for line in tail.lines():
                    if node == "A" and "[w4_guest] stage qwen38_request_start status=ok" in line:
                        start = time.monotonic_ns()
                    if node == "H" and "[w4_guest] stage qwen38_pp8_published " in line and "status=ok" in line:
                        step = int(re.search(r" step=(\d+) ", line)[1])
                        tokens[step] = time.monotonic_ns()
            if finished:
                break
            time.sleep(0.02)
        if run.returncode:
            raise RuntimeError(f"guest run failed; see {log}")
    stopped = time.monotonic_ns()
    if root is None or start is None:
        raise ValueError(f"missing node A request start for {log}")
    evidence = json.loads((root / "qwen38-pp8-evidence.json").read_text())
    if (evidence["hidden_input"] != mode or evidence["status"] != "pass"
            or sorted(tokens) != list(range(evidence["steps"]))):
        raise ValueError(f"incomplete {mode} run in {root}")
    timestamps = [start] + [tokens[i] for i in range(len(tokens))]
    step_ns = [end - begin for begin, end in zip(timestamps, timestamps[1:])]
    if min(step_ns) <= 0:
        raise ValueError("invalid publication ordering")
    result = {"mode": mode, "run_dir": str(root), "launcher_ns": stopped - launched,
              "request_ns": sum(step_ns), "step_ns": step_ns, "evidence": evidence}
    publish(directory / "result.json", result)
    return result


def fingerprint(evidence):
    return (evidence["token_ids"], [(row["hidden_checksum"], row["logits_checksum"])
            for stage in evidence["stages"] for row in stage["outputs"]],
            [(b["step"], b["producer_rank"], b["consumer_rank"], b["checksum"], b["published_bytes"],
              b["tload_reads"], b["tload_bytes"]) for b in evidence["boundaries"]])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--results-dir", type=Path, required=True, help="Fresh directory for the serial runs")
    parser.add_argument("--pair", action="store_true", help="Run direct and copy-local once each")
    parser.add_argument("guest_args", nargs=argparse.REMAINDER, help="Pass run-guests options after --")
    args = parser.parse_args()
    if args.guest_args[:1] != ["--"]:
        parser.error("provide the prepared run-guests options after --")
    args.results_dir.mkdir(parents=True, exist_ok=False)
    results = []
    modes = ("direct", "copy-local") if args.pair else ("direct", "copy-local", "copy-local", "direct")
    for index, mode in enumerate(modes, 1):
        directory = args.results_dir / f"{index}-{mode}"
        directory.mkdir()
        result = measure(directory, mode, args.guest_args[1:])
        if results and fingerprint(result["evidence"]) != fingerprint(results[0]["evidence"]):
            raise ValueError(f"different model output or TLOAD pattern in {directory}")
        results.append(result)
        print(f"{index} {mode}: {result['request_ns'] / 1e9:.3f} s, tokens={result['evidence']['token_ids']}", flush=True)
    publish(args.results_dir / "comparison.json", {"clock": "host monotonic, serial log observation, 20 ms polling",
            "start": "node A before first rank input", "end": "node H token publication", "runs": results})


if __name__ == "__main__":
    main()
