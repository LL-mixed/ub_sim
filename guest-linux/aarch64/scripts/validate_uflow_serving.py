#!/usr/bin/env python3
"""Compare two managed W5 runs at the same model publication boundary."""
import argparse
import json
from pathlib import Path


def require(ok, why):
    if not ok:
        raise ValueError(why)


def rows(text, prefix):
    for line in text.splitlines():
        if line.startswith(prefix + " "):
            pairs = [part.split("=", 1) for part in line[len(prefix)+1:].split() if "=" in part]
            record = dict(pairs)
            require(len(pairs) == len(record), "ambiguous log record")
            yield record


def one(text, prefix):
    found = list(rows(text, prefix))
    require(len(found) == 1, "expected exactly one " + prefix)
    return found[0]


def stage(name):
    return "[w4_guest] stage " + name


def snapshot(texts, policy):
    admissions = []
    partitions = []
    identity = None
    for i, text in enumerate(texts):
        opened = one(text, stage("w5_managed_serving_runtime_open"))
        require(opened["control"] == "mem_service" and opened["status"] == "ok" and
                int(opened["nodes"]) == len(texts) and opened["holder_node"] == f"guest-node-{i}",
                "unexpected serving authority or holder")
        sampling = one(text, stage("model_sampler_config"))
        current = [opened[k] for k in ("request", "callable", "model_io_mode")] + [
            sampling[k] for k in ("top_k", "top_p_milli", "temperature_milli", "seed")]
        require(identity is None or identity == current, "different rank configurations")
        identity = current
        if policy:
            admission = one(text, "UFLOW_ADMISSION")
            require(admission["control"] == "mem_service" and admission["queries"] == "1" and
                    int(admission["providers"]) == len(texts) and int(admission["epoch"]) > 0 and
                    int(admission["base"]) + i == int(opened["holder_incarnation"]) and
                    text.index("UFLOW_ADMISSION ") < text.index(stage("w5_managed_serving_runtime_open")),
                    "policy lookup missed admission boundary")
            admissions.append(admission)
        else:
            require("UFLOW_ADMISSION " not in text, "baseline contains policy traffic")
        release = one(text, stage("w5_managed_request_cleanup"))
        require(release["status"] == "ok" and all(int(release[k]) == 0 for k in
                ("live_objects", "backing_bytes", "address_bytes", "export_mappings",
                 "import_mappings", "live_refs", "in_flight", "quarantined_objects", "quarantined_bytes")),
                "request did not drain")
        steps = int(release["steps"])
        require(steps >= 2 and int(release["allocations"]) == steps * len(texts),
                "incomplete allocation accounting")
        ranges = list(rows(text, stage("w5_managed_model_range_complete")))
        require(len(ranges) == steps and all(int(r["step"]) == j and int(r["node"]) == i+1 and
                r["status"] == "ok" for j, r in enumerate(ranges)), "missing range completion")
        partitions.append([[r[k] for k in ("layers", "hidden_checksum", "kv_checksum")] for r in ranges])
    require(all(a == admissions[0] for a in admissions), "inconsistent directory snapshots")
    terminal = list(rows(texts[-1], stage("model_terminal_logits_observation")))
    timing = list(rows(texts[-1], stage("model_worker_handoff_timing")))
    require(len(timing) == len(terminal) == steps and all(len(p) == steps for p in partitions),
            "missing terminal observation")
    require(all(int(r["step"]) == i for series in (terminal, timing) for i, r in enumerate(series)),
            "misordered terminal steps")
    vocab = [[r[k] for k in ("token", "text_checksum", "logits_checksum",
                              "full_vocab_checked", "full_vocab_checksum")] for r in terminal]
    require(all(int(r[3]) > 0 for r in vocab), "missing full vocabulary verification")
    start = int(one(texts[0], stage("model_supernode_clock"))["bootstrap_realtime_ms"])
    times = [int(r["publish_done_supernode_ms"]) for r in timing]
    require(start < times[0] and all(x < y for x, y in zip(times, times[1:])),
            "invalid supernode timestamps")
    return dict(identity=identity, partitions=partitions, vocab=vocab, nodes=len(texts), steps=steps,
                admissions=admissions, first_publication_ms=times[0]-start,
                mean_interval_ms=(times[-1]-times[0])/(steps-1),
                tokens_per_second=1000*steps/(times[-1]-start))


def compare(baseline, candidate, extended=None):
    require(baseline["steps"] == candidate["steps"], "different request lengths")
    for run in (candidate, extended):
        if run is None:
            continue
        n = baseline["steps"]
        require(baseline["identity"] == run["identity"] and
                baseline["partitions"] == [p[:n] for p in run["partitions"]] and
                baseline["vocab"] == run["vocab"][:n], "request, layer, KV or vocabulary mismatch")


def read_run(folder, policy):
    logs = sorted(folder.glob("node?_guest.log"))
    require(len(logs) in (2, 3, 4, 8), "missing per-node guest logs")
    return snapshot([path.read_text() for path in logs], policy)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", required=True, type=Path)
    parser.add_argument("--candidate", required=True, type=Path)
    parser.add_argument("--extended", type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    try:
        base = read_run(args.baseline, False)
        test = read_run(args.candidate, True)
        extended = read_run(args.extended, True) if args.extended else None
        compare(base, test, extended)
        args.output.write_text(json.dumps(dict(baseline=base, candidate=test, extended=extended),
                                          indent=2) + "\n")
        print("uflow_serving=pass", "tokens=" + ",".join(row[0] for row in test["vocab"]))
    except (ValueError, KeyError, OSError) as exc:
        parser.exit(1, f"invalid W5 evidence: {exc}\n")
