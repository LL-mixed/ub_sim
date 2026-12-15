#!/usr/bin/env python3
"""Check both owners and native completions independently of the executor."""
import argparse
from functools import lru_cache
import json
from pathlib import Path
import re

# path, source, owner, owner slot, source version, committed version, pattern
OPS = [
    ("ddr_read", 1, 0, 0, 2, 2, 17),
    ("ddr_write", 0, 1, 2, 2, 4, 17),
    ("local_import", 0, 0, 1, 2, 3, 17),
    ("hbm_pull", 1, 0, 2, 3, 4, 89),
    ("hbm_push", 0, 1, 3, 3, 5, 17),
    ("hbm_to_ddr", 0, 1, 4, 4, 6, 89),
    ("ddr_readback", 1, 0, 3, 6, 5, 89),
]


@lru_cache(maxsize=2)
def expected(seed):
    h = 14695981039346656037
    for i in range(65536):
        h = ((h ^ ((seed + i*31 + i//251) & 255)) * 1099511628211) & ((1 << 64)-1)
    return f"{h:016x}"


def check(ok, reason):
    if not ok:
        raise ValueError(reason)


def validate(a, b, qemu):
    rows = [line for line in a.splitlines() if line.startswith("UFLOW_STEP ")]
    owners = [[], [f"UFLOW_OWNER step=0 node=1 slot={slot} bytes=65536 guard=128 hash={expected(seed)}"
                   for slot, seed in enumerate((17, 89))]]
    check(len(rows) == 7 and "UFLOW_STEP " not in b, "expected seven executor steps")
    native = []
    results = []
    for i, (name, src, dst, slot, before, version, seed) in enumerate(OPS, 1):
        digest = expected(seed)
        scratch = 0 if i <= 2 else 65536
        pattern = (f"UFLOW_STEP step={i} path={name} src={src} dst={dst} source_version={before} "
                   f"version={version} bytes=65536 extra_guest_bytes=0 device_scratch={scratch} "
                   f"elapsed_ns=([1-9][0-9]*) hash={digest}")
        match = re.fullmatch(pattern, rows[i-1])
        check(match, f"invalid bounds, version, timing or payload for {name}")
        owners[dst].append(f"UFLOW_OWNER step={i} node={dst} slot={slot} bytes=65536 guard=128 hash={digest}")
        if i > 2:
            native.append(f"UFLOW_DEVICE step={i} req={0x9000+i} status=0 read=65536 written=65536")
            lines = [line for line in qemu.splitlines() if line.startswith(f"UB_NPU_CPL: req_id={0x9000+i:#x} ")]
            check(len(lines) == 1 and " status=0 opcode=MEMCOPY bytes_read=0x10000 bytes_written=0x10000 " in lines[0],
                  f"missing or incorrect native completion for {name}")
        results.append(dict(path=name, src=src, dst=dst, slot=slot, source_version=before,
                            version=version, bytes=65536, digest=digest, elapsed_ns=int(match[1]),
                            extra_guest_bytes=0, device_scratch=scratch))
    check([s for s in a.splitlines() if s.startswith("UFLOW_DEVICE ")] == native,
          "incorrect or incomplete device receipts")
    for n, text in enumerate((a, b)):
        lines = text.splitlines()
        check([s for s in lines if s.startswith("UFLOW_OWNER ")] == owners[n],
              f"missing or incorrect owner readback on node {n}")
        drain = f"UFLOW_DRAIN node={n} imports=0 exports=0 reserved=0"
        check(lines.count(drain) == 1 and lines.index(drain) > lines.index(owners[n][-1]) and
              "verdict=PASS" in text and "matrix_error" not in text and "verdict=FAIL" not in text,
              f"node {n} did not drain")
    return dict(model="GSVA-backed NPU windows", device_window_bytes=65536, steps=results)


def routes(text):
    maps = {}
    closed = set()
    home = None
    for line in text.splitlines():
        if not line.startswith(("GSVA_MAP: map_id=", "GSVA_UNMAP: map_id=")):
            continue
        fields = dict(item.split("=", 1) for item in line.split()[1:])
        mid = int(fields["map_id"], 0)
        key = tuple(int(fields[k], 0) for k in ("segment_id", "home_va", "epoch"))
        if line.startswith("GSVA_MAP:"):
            check(mid not in maps and all(key) and int(fields["size"], 0) == 2097152,
                  "invalid or repeated route")
            maps[mid] = key
        else:
            check(maps.get(mid) == key and mid not in closed, "mismatched retirement")
            closed.add(mid)
            if fields["tombstone"] == "yes":
                check(home is None and f"home retire route finalized segment_id={key[0]:#x} map_id={mid:#x}" in text,
                      "unconfirmed home retirement")
                home = key
    check(len(maps) == 2 and len(closed) == 2 and home, "route leak")
    return home, set(maps.values())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", type=Path)
    folder = parser.parse_args().logs
    try:
        evidence = validate(*[(folder / f).read_text() for f in
                              ("nodeA_guest.log", "nodeB_guest.log", "nodeA_qemu.log")])
        (a, left), (b, right) = [routes((folder / f"node{node}_qemu.log").read_text()) for node in "AB"]
        check(a != b and left == right == {a, b}, "different or duplicate owner bindings")
        evidence.update(owners=[a, b], retired_routes=4)
    except (ValueError, KeyError, OSError) as exc:
        parser.exit(1, f"invalid UFlow matrix: {exc}\n")
    (folder / "matrix.json").write_text(json.dumps(evidence, indent=2) + "\n")
    print("uflow_matrix=pass steps=7 device_completions=5")
