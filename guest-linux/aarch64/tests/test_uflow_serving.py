"""Synthetic single-directory and output-parity regression cases."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
sys.path.insert(0, str(SCRIPTS))
try:
    import validate_uflow_serving as serving
finally:
    sys.path.pop(0)


class UFlowServingTests(unittest.TestCase):
    def fixture(self, policy):
        logs = []
        for i in range(2):
            lines = []
            if policy:
                lines.append("UFLOW_ADMISSION control=mem_service providers=2 epoch=2 base=10 queries=1")
            lines.extend([
                f"[w4_guest] stage w5_managed_serving_runtime_open request=q nodes=2 holder_node=guest-node-{i} "
                f"holder_incarnation={10+i} control=mem_service status=ok callable=4 model_io_mode=bulk",
                "[w4_guest] stage model_sampler_config top_k=1 top_p_milli=1000 temperature_milli=1000 seed=0",
                "[w4_guest] stage model_supernode_clock bootstrap_realtime_ms=15"])
            for step in range(2):
                lines.extend([
                    f"[w4_guest] stage w5_managed_model_range_complete node={i+1} step={step} layers={i} "
                    "hidden_checksum=6 kv_checksum=9 status=ok",
                    f"[w4_guest] stage model_terminal_logits_observation step={step} token={step+2} "
                    "text_checksum=4 logits_checksum=5 full_vocab_checked=100 full_vocab_checksum=7",
                    f"[w4_guest] stage model_worker_handoff_timing step={step} publish_done_supernode_ms={20+step*4}"])
            lines.append("[w4_guest] stage w5_managed_request_cleanup steps=2 allocations=4 status=ok "
                         "live_objects=0 backing_bytes=0 address_bytes=0 export_mappings=0 import_mappings=0 "
                         "live_refs=0 in_flight=0 quarantined_objects=0 quarantined_bytes=0")
            logs.append("\n".join(lines))
        return logs

    def test_equal_output_and_publication_clock(self):
        base = serving.snapshot(self.fixture(False), False)
        logs = self.fixture(True)
        run = serving.snapshot(logs, True)
        serving.compare(base, run)
        self.assertEqual((run["first_publication_ms"], run["mean_interval_ms"]), (5, 4))
        for key in ("kv_checksum", "hidden_checksum", "full_vocab_checksum", "token", "request"):
            with self.assertRaises(ValueError):
                serving.compare(base, serving.snapshot([s.replace(key+"=", key+"=8") for s in logs], True))

    def test_reject_stale_duplicate_or_late_admission_and_leaks(self):
        a, b = self.fixture(True)
        admission, rest = a.split("\n", 1)
        for bad in (rest, a+"\n"+admission, rest+"\n"+admission, a.replace("epoch=2", "epoch=3"),
                    a.replace("queries=1", "queries=2"), a.replace("live_refs=0", "live_refs=1"),
                    a.replace("control=mem_service", "control=other")):
            with self.assertRaises(ValueError):
                serving.snapshot([bad, b], True)

    def test_no_legacy_fallback(self):
        with tempfile.TemporaryDirectory() as root:
            config = Path(root) / "policy.env"
            config.write_text("SIM_UAPI_W5_PROFILE=qwen3_0_6b_decode\n")
            result = subprocess.run([str(SCRIPTS / "run_w5_cluster_config.sh"),
                                     "--uflow-serving", "--legacy-serving", str(config)],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 2)
            self.assertIn("requires the managed Memory Service directory", result.stderr)
