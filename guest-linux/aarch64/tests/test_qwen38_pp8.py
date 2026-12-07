import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import sys
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/prepare_qwen38_pp8.py"
SPEC = importlib.util.spec_from_file_location("qwen38_pp8_tools", SCRIPT)
tools = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(tools)
COMPARE_SPEC = importlib.util.spec_from_file_location("compare_qwen38_pp8", SCRIPT.with_name("compare_qwen38_pp8.py"))
compare = importlib.util.module_from_spec(COMPARE_SPEC)
with patch.dict(sys.modules, {"prepare_qwen38_pp8": tools}):
    COMPARE_SPEC.loader.exec_module(compare)


class Qwen38PP8Test(unittest.TestCase):
    def test_serving_cli_runs_and_samples_in_process_and_requires_cleanup(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tools.stage_serving_rank(root)
            job = root / "nodeH.json"
            job.write_text(json.dumps({"rank": 7, "decode_steps": 2, "token_ids": [73, 74],
                                       "bundle": str(root), "runtime_manifest": str(root / "runtime.json")}))
            library = root / "fixture.so"
            source = Path(__file__).with_name("qwen38_serving_rank_fixture.c")
            subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Werror", source, "-o", library], check=True)
            cli = [sys.executable, "-B", root / "serving-rank/pypto-serving", "w5-rank",
                   "--job", job, "--library", library, "--stage-library", library]
            result = subprocess.run(cli, capture_output=True, text=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("qwen38_serving_rank node=8 steps=2 backend=in-process status=ok", result.stdout)
            self.assertEqual(result.stdout.count("[w4_guest] pass"), 2)

            result = subprocess.run(cli, capture_output=True, text=True, timeout=15,
                                    env={**os.environ, "W5_TEST_FAIL_FINISH": "1"})
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("finish request failed (7)", result.stderr)
            self.assertNotIn("qwen38_serving_rank", result.stdout)
            self.assertEqual(result.stdout.count("[w4_guest] pass"), 1)

    def test_comparison_pair_runs_each_mode_once(self):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "comparison"
            args = ["compare", "--results-dir", str(output), "--pair", "--", "--steps", "16"]
            measured = {"request_ns": 10, "evidence": {"token_ids": [11], "stages": [], "boundaries": []}}
            with patch.object(sys, "argv", args), patch.object(compare, "measure", return_value=measured) as run:
                compare.main()
            self.assertEqual([(call.args[1], call.args[2]) for call in run.call_args_list],
                             [("direct", ["--steps", "16"]), ("copy-local", ["--steps", "16"])])
            self.assertTrue((output / "comparison.json").is_file())

    def test_comparison_tails_partial_lines_and_rejects_different_outputs(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "nodeH_guest.log"
            tail = compare.LogTail(path)
            self.assertEqual(tail.lines(), [])
            path.write_bytes(b"first\r\npart")
            self.assertEqual(tail.lines(), ["first"])
            with path.open("ab") as log:
                log.write(b"ial\n")
            self.assertEqual(tail.lines(), ["partial"])
            self.assertEqual(tail.lines(), [])
        row = {"hidden_checksum": "0x1", "logits_checksum": "0x2"}
        evidence = {"token_ids": [11], "stages": [{"outputs": [row]}], "boundaries": []}
        before = compare.fingerprint(evidence)
        row["logits_checksum"] = "0x3"
        self.assertNotEqual(compare.fingerprint(evidence), before)

    def test_partition_covers_hybrid_schedule(self):
        config = {"text_config": {"num_hidden_layers": 64, "hidden_size": 5120,
                  "layer_types": (["linear_attention"] * 3 + ["full_attention"]) * 16}}
        layout = tools.stage_layout(config)
        self.assertEqual([(s["first"], s["end"]) for s in layout], [(i, i + 8) for i in range(0, 64, 8)])
        self.assertEqual(sum(s["delta_layers"] for s in layout), 48)
        self.assertEqual([s["rank"] for s in layout if s["embedding"]], [0])
        self.assertEqual([s["rank"] for s in layout if s["lm_head"]], [7])
        config["text_config"]["layer_types"][0] = "full_attention"
        with self.assertRaises(ValueError):
            tools.stage_layout(config)

    def test_requires_matching_reference_and_real_reads_on_every_boundary(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for rank in range(8):
                records = []
                for step in range(2):
                    if rank:
                        records.append(f"qwen38_pp8_input node={rank+1} producer={rank} step={step} "
                                       f"checksum=0x{rank}{step} bytes=163840")
                    records.append(f"qwen38_pp8_published node={rank+1} step={step} layers=[{rank*8},{rank*8+8}) "
                                   f"hidden_bytes=163840 tload_reads={1920 if rank else 0} "
                                   f"tload_bytes={819200 if rank else 0} terminal={int(rank == 7)} "
                                   f"token={11+step} logits_checksum=0x1234 hidden_checksum=0x{rank+1}{step}")
                records.append(f"w5_managed_request_cleanup node={rank+1} steps=2 allocations=16 live_objects=0 "
                               "backing_bytes=0 address_bytes=0 export_mappings=0 import_mappings=0 live_refs=0 "
                               "in_flight=0 quarantined_objects=0 quarantined_bytes=0")
                (root / f"node{chr(65+rank)}_guest.log").write_text(
                    "".join(f"[w4_guest] stage {r} status=ok\n" for r in records))
            report = tools.verify_run(root, 2, [11, 12])
            self.assertEqual(len(report["boundaries"]), 14)
            with self.assertRaisesRegex(ValueError, "PyPTO Serving"):
                tools.verify_run(root, 2, [11, 12], require_serving_rank=True)
            for rank in range(8):
                with (root / f"node{chr(65+rank)}_guest.log").open("a") as log:
                    log.write(f"[w4_guest] stage qwen38_serving_rank node={rank+1} steps=2 backend=in-process status=ok\n")
            report = tools.verify_run(root, 2, [11, 12], require_serving_rank=True)
            self.assertEqual(sum(len(stage["serving"]) for stage in report["stages"]), 8)
            with self.assertRaisesRegex(ValueError, "timing"):
                tools.verify_run(root, 2, [11, 12], "copy-local")
            for rank in range(8):
                file = root / f"node{chr(65+rank)}_guest.log"
                with file.open("a") as log:
                    for step in range(2):
                        log.write(f"[w4_guest] stage qwen38_input_timing node={rank+1} step={step} mode=copy-local "
                                  f"copied_bytes={163840 if rank else 0} copy_ns={900 if rank else 0} "
                                  f"read_ns={2000 if rank else 0} status=ok\n")
            copied = tools.verify_run(root, 2, [11, 12], "copy-local")
            self.assertTrue(all(b["copied_bytes"] == 163840 for b in copied["boundaries"]))
            with self.assertRaisesRegex(ValueError, "mismatch"):
                tools.verify_run(root, 2, [11, 12], "direct")
            with self.assertRaisesRegex(ValueError, "reference"):
                tools.verify_run(root, 2, [12, 11])
            file = root / "nodeD_guest.log"
            original = file.read_text()
            for old, new in (("checksum=0x30", "checksum=0x20"), ("tload_reads=1920", "tload_reads=0"),
                             ("producer=3", "producer=4"), ("quarantined_bytes=0", "quarantined_bytes=1"),
                             ("copied_bytes=163840", "copied_bytes=0")):
                file.write_text(original.replace(old, new))
                with self.subTest(old=old), self.assertRaises(ValueError):
                    tools.verify_run(root, 2, [11, 12])
