"""PyPTO Serving orchestration for a Qwen3.8 W5 pipeline rank."""

import ctypes as ct
import json
import math
import os
import sys
from contextlib import ExitStack

from pypto_serving.cli.w5_rank import _check


HIDDEN_BYTES = 16 * 5120 * 2
VOCAB = 248320
U64 = ct.c_uint64
PTR = ct.c_void_p
HANDLE = ct.POINTER(PTR)


class ReadMetrics(ct.Structure):
    _fields_ = [(name, U64) for name in ("reads", "read_bytes", "read_ns", "copied_bytes", "copy_ns")]

    def add(self, current):
        for name, _ in self._fields_:
            setattr(self, name, getattr(self, name) + getattr(current, name))


def load_stage(path):
    stage = ct.CDLL(str(path.resolve(strict=True)))
    stage.w5_qwen38_stage_open.argtypes = [ct.c_char_p, ct.c_char_p, ct.c_size_t, ct.c_bool, HANDLE]
    stage.w5_qwen38_stage_run.argtypes = [PTR, U64, PTR, ct.c_size_t, PTR, PTR, ct.POINTER(ReadMetrics)]
    stage.w5_qwen38_stage_close.argtypes = [HANDLE]
    return stage


def sample_greedy(logits):
    best_token, best_score = 0, -math.inf
    for token, score in enumerate(logits):
        if not math.isfinite(score):
            raise ValueError("nonfinite Qwen3.8 logits")
        if score > best_score:
            best_token, best_score = token, score
    checksum = 0xCBF29CE484222325
    for byte in memoryview(logits).cast("B"):
        checksum = ((checksum ^ byte) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return best_token, checksum


def close_handle(operation, close, handle):
    if handle:
        _check(operation, close(ct.byref(handle)))


def run(job, stage_path, rank_api):
    spec = json.loads(job.read_text())
    rank, steps, prompt = spec["rank"], spec["decode_steps"], spec["token_ids"]
    mode = spec.get("hidden_input", "direct")
    if type(rank) is not int or not 0 <= rank < 8 or type(steps) is not int or not 1 <= steps <= 128:
        raise ValueError("invalid Qwen3.8 rank or decode steps")
    if not isinstance(prompt, list) or not 1 <= len(prompt) <= 129 - steps or any(
        type(token) is not int or not 0 <= token < VOCAB for token in prompt
    ):
        raise ValueError("invalid Qwen3.8 prompt or sequence length")
    if mode not in ("direct", "copy-local"):
        raise ValueError("invalid Qwen3.8 hidden input mode")

    rank_api.w5_qwen38_begin.argtypes = [PTR, ct.c_uint32, U64, U64, HANDLE, ct.POINTER(U64)]
    rank_api.w5_qwen38_publish.argtypes = [PTR, U64, PTR, U64, U64, U64, U64, U64]
    backend = load_stage(stage_path)
    rank_handle, stage_handle = PTR(), PTR()
    logits = (ct.c_float * VOCAB)() if rank == 7 else None
    with ExitStack() as cleanup:
        cleanup.callback(close_handle, "close rank", rank_api.w5_pypto_rank_close, rank_handle)
        _check("open rank", rank_api.w5_pypto_rank_open(ct.byref(rank_handle)))
        cleanup.callback(close_handle, "close stage", backend.w5_qwen38_stage_close, stage_handle)
        _check("open stage", backend.w5_qwen38_stage_open(
            os.fsencode(spec["bundle"]), os.fsencode(spec["runtime_manifest"]), rank,
            mode == "copy-local", ct.byref(stage_handle),
        ))
        for step in range(steps):
            if rank == 0 and step == 0:
                print("[w4_guest] stage qwen38_request_start status=ok", flush=True)
            count = len(prompt) if step == 0 else 1
            byte_count = count * HIDDEN_BYTES
            input_view, previous = PTR(), U64()
            _check(f"acquire hidden step {step}", rank_api.w5_qwen38_begin(
                rank_handle, rank, step, byte_count, ct.byref(input_view), ct.byref(previous),
            ))
            if bool(input_view) != (rank != 0):
                raise RuntimeError(f"invalid Qwen3.8 input mapping for rank {rank}")
            # The rank library holds this read lease until publish or rank close.
            output = (ct.c_ubyte * byte_count)()
            metrics = ReadMetrics()
            tokens = prompt if step == 0 else [previous.value]
            for index, token in enumerate(tokens):
                offset = index * HIDDEN_BYTES
                source = input_view.value + offset if rank else None
                current = ReadMetrics()
                _check(f"execute position {index} of step {step}", backend.w5_qwen38_stage_run(
                    stage_handle, token, source, HIDDEN_BYTES if rank else 0, ct.byref(output, offset),
                    logits if index + 1 == count else None, ct.byref(current),
                ))
                metrics.add(current)
            token, checksum = sample_greedy(logits) if logits is not None else (0, 0)
            print(f"[w4_guest] stage qwen38_input_timing node={rank + 1} step={step} mode={mode} "
                  f"copied_bytes={metrics.copied_bytes} copy_ns={metrics.copy_ns} read_ns={metrics.read_ns} status=ok",
                  flush=True)
            _check(f"publish step {step}", rank_api.w5_qwen38_publish(
                rank_handle, step, output, byte_count, token, checksum, metrics.reads, metrics.read_bytes,
            ))
            if step + 1 < steps:
                print("[w4_guest] pass", flush=True)
        _check("finish request", rank_api.w5_pypto_rank_finish(rank_handle))
    print(f"[w4_guest] stage qwen38_serving_rank node={rank + 1} steps={steps} backend=in-process status=ok\n"
          "[w4_guest] pass", flush=True)


def main():
    args = sys.argv[1:]
    if args[:1] == ["w5-rank"]:
        from pypto_serving.cli.w5_rank import main as rank_main

        return rank_main(args[1:])
    from pypto_serving.cli.main import main as serving_main

    return serving_main(args)
