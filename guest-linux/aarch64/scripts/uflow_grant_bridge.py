#!/usr/bin/env python3
"""Exercise two live Memory Service mappings on a trusted simulator guest.

The private channel only attests the originating QEMU process. The guest SDK
checks transaction ownership. This is not a multi-tenant authentication scheme.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import socket
import struct

import uflow_managed_cache_codec_v2 as cache
import uflow_managed_write_codec_v1 as write


def connect(path, pid):
    sock = socket.socket(socket.AF_UNIX)
    try:
        sock.settimeout(100)
        sock.connect(path)
        peer, _, _ = struct.unpack("3i", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
        cache.check(peer == pid and pid > 0, "unexpected QEMU peer")
        return sock
    except Exception:
        sock.close()
        raise


class Control:
    def __init__(self, stream, pid):
        self.stream, self.pid, self.seq = stream, pid, 0
        cache.check("QMP" in json.loads(stream.readline(65536)), "missing greeting")
        self.request("qmp_capabilities", {})

    def request(self, op, args):
        self.seq += 1
        data = {"execute": op, "arguments": args, "id": self.seq}
        self.stream.write(json.dumps(data).encode() + b"\n")
        self.stream.flush()
        for _ in range(64):
            reply = json.loads(self.stream.readline(65536))
            if "event" in reply:
                continue
            cache.check(reply.get("id") == self.seq and "return" in reply, "QMP " + op)
            return reply["return"]
        raise ValueError("no correlated response")

    def command(self, codec, cmd, op, expect="ok"):
        wire = codec.encode(dict(cmd, operation=op))
        args = {"path": codec.OBJECT_PATH, "property": codec.PROPERTY}
        self.request("qom-set", dict(args, value=wire))
        body = self.request("qom-get", args)
        reply = codec.validate_reply(wire, body, self.pid)
        cache.check(reply["code"] == expect, op + " returned " + reply["code"])
        return reply


def parse(line, mode):
    pattern = (rb"BEGIN ([RW]) ([1-9][0-9]{0,19}) ([1-9][0-9]{0,19}) 65536 "
               rb"([0-9a-f]{184}) ([0-9a-f]{64}) ([0-9a-f]{64})\n")
    match = re.fullmatch(pattern, line)
    cache.check(match and match[1].decode() == mode, "missing or out-of-order SDK grant")
    _, tx, generation, public, desc, digest = match.groups()
    codec = cache if mode == "R" else write
    meta = codec.descriptor_metadata(public.decode() + "00000000")
    # Native backing is rounded up. Only authorize the logical object.
    cache.check(meta["size"] >= 65536 and meta["owner_node"] == 0 and
                0 < int(generation) < 1 << 64, "unexpected owner, generation or bounds")
    meta["descriptor_sha256"] = desc.decode()
    cmd = dict(meta, version=1, control_generation=int(tx), authority_sha256=digest.decode(),
               correlation_sha256=hashlib.sha256(line).hexdigest(),
               offset=0, length=65536, map_id=0, lease_epoch=0)
    codec.encode(dict(cmd, operation="probe"))
    return int(generation), cmd


def exercise(stream, qmp):
    receipts = []
    for mode, codec in (("R", cache), ("W", write)):
        generation, cmd = parse(stream.readline(512), mode)
        if receipts:
            prior = receipts[0]
            cache.check(prior["generation"] == generation and
                        prior["descriptor"] == cmd["descriptor_sha256"] and
                        prior["transaction"] != cmd["control_generation"] and
                        prior["binding"] != cmd["authority_sha256"], "stale or different allocation")
        alias = qmp.command(codec, cmd, "probe")["native_alias"]
        cmd.update(map_id=int(alias["map_id"]), lease_epoch=int(alias["lease_epoch"]))
        wrong_map = 1 if cmd["map_id"] != 1 else 2
        denied = qmp.command(codec, dict(cmd, map_id=wrong_map), "begin", "denied")
        cache.check(not denied["active"], "incorrect native map granted")
        qmp.command(codec, cmd, "begin")
        tag = cmd["authority_sha256"].encode() + b"\n"
        stream.write(b"OK BEGIN " + tag)
        stream.flush()
        cache.check(stream.readline(512) == b"END " + tag, "unexpected release")
        if mode == "W":
            qmp.command(codec, cmd, "flush")
        reply = qmp.command(codec, cmd, "end")
        counters = reply["counters"]
        cache.check(not counters["saturated"] and int(counters["remote_failures"]) == 0,
                    "incomplete counters")
        if mode == "R":
            cache.check(int(counters["cache_hits"]) and int(counters["remote_fill_calls"]),
                        "no real cache traffic")
        else:
            counters = reply["write_counters"]
            cache.check(not reply["uncertain"] and int(counters["failures"]) == 0 and
                        int(counters["strict_flush_calls"]) > 0 and
                        int(counters["accepted_bytes"]) == int(counters["completed_bytes"]) == 65536,
                        "write drain incomplete")
        replay = qmp.command(codec, cmd, "begin", "replay")
        cache.check(not replay["active"], "replayed mapping still active")
        receipts.append(dict(mode=mode, generation=generation, transaction=cmd["control_generation"],
                             descriptor=cmd["descriptor_sha256"], binding=cmd["authority_sha256"],
                             counters=counters, wrong_map=denied["code"], replay=replay["code"]))
        stream.write(b"OK END " + tag)
        stream.flush()
    return receipts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--qmp", required=True)
    parser.add_argument("--pid", required=True, type=int)
    parser.add_argument("--receipt", required=True, type=Path)
    args = parser.parse_args()
    with connect(args.qmp + ".grant", args.pid) as port, connect(args.qmp, args.pid) as ctrl:
        with port.makefile("rwb") as stream, ctrl.makefile("rwb") as qmp:
            result = exercise(stream, Control(qmp, args.pid))
    args.receipt.write_text(json.dumps(result, indent=2) + "\n")
    print("UFLOW_GRANTS PASS", args.receipt)


if __name__ == "__main__":
    main()
