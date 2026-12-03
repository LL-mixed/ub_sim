import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
SERVER_LOG = (
    "[umdk] server pid=239\n"
    "Msg received: Send message from user 265 at offset 160\n"
    "Response sent to client successfully\n"
)
CLIENT_LOG = (
    "Msg write: hello,this is user 265\n"
    "Msg read: hello,this is user 265\n"
    "Msg sent: Send message from user 265\n"
    "Response received: Send response from server 239 at offset 160\n"
)


class UmdkGuestTest(unittest.TestCase):
    def test_demo_dispatches_to_umdk_cli(self):
        result = subprocess.run(
            [SCRIPTS / "run_ub_demo.sh", "--", "run_ub_dual_node_umdk.sh", "--help"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--bundle DIR", result.stdout)

    def test_demo_dispatches_to_cluster_cli(self):
        command = [SCRIPTS / "run_ub_demo.sh", "--", "run_ub_umdk_obmm_cluster.sh"]
        result = subprocess.run([*command, "--help"], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--nodes 2|4|8", result.stdout)
        result = subprocess.run([*command, "--nodes", "3"], capture_output=True, text=True)
        self.assertEqual(result.returncode, 2, result.stderr)

    def test_sample_log_verdict(self):
        cases = (
            ("matching payloads", SERVER_LOG, CLIENT_LOG, 0),
            (
                "pinned sample completion format",
                SERVER_LOG.replace(
                    "Response sent to client successfully",
                    "Msg received: Send response from server 239 at offset 160",
                ),
                CLIENT_LOG,
                0,
            ),
            ("write read-back differs", SERVER_LOG, CLIENT_LOG.replace("read: hello", "read: wrong"), 1),
            ("request payload differs", SERVER_LOG.replace("265", "264"), CLIENT_LOG, 1),
            ("response payload differs", SERVER_LOG, CLIENT_LOG.replace("239", "237"), 1),
            ("server completion missing", SERVER_LOG.split("Response sent")[0], CLIENT_LOG, 1),
            ("both logs empty", "", "", 1),
        )
        with tempfile.TemporaryDirectory() as temp_dir:
            server = Path(temp_dir) / "server.log"
            client = Path(temp_dir) / "client.log"
            for label, server_log, client_log, expected in cases:
                with self.subTest(label):
                    server.write_bytes(server_log.replace("\n", "\r\n").encode())
                    client.write_bytes(client_log.replace("\n", "\r\n").encode())
                    result = subprocess.run(
                        ["awk", "-f", SCRIPTS / "verify_umdk_sample.awk", server, client],
                        capture_output=True,
                    )
                    self.assertEqual(result.returncode, expected, result.stderr)

    def test_cluster_requires_local_dataplane_overlap_and_all_owners(self):
        imported = "[ub_obmm_pool] import_all -> ok remote_slots=1\n"
        verified = (
            "[ub_obmm_pool] round verify owner=1 -> ok slot=0\n"
            "[ub_obmm_pool] round verify owner=2 -> ok slot=1\n"
        )
        start = "[ub_obmm_pool] stress start iters=4000 remote_slots=1\n"
        end = "[ub_obmm_pool] stress done iters=4000 remote_slots=1 total_mb=100\n"
        passed = "[ub_obmm_pool] pass\n"
        cases = (
            ("client overlap", imported + verified + start + CLIENT_LOG + end + passed, 0),
            ("server overlap", imported + verified + start + SERVER_LOG + end + passed, 0),
            ("serial execution", imported + verified + start + end + passed + CLIENT_LOG, 1),
            ("late completion", imported + verified + start + CLIENT_LOG.split("Response received")[0] + end + passed, 1),
            ("owner missing", imported + verified.splitlines(keepends=True)[0] + start + SERVER_LOG + end + passed, 1),
            ("iteration count differs", imported + verified + start + CLIENT_LOG + end.replace("4000", "3000") + passed, 1),
        )
        for label, log, expected in cases:
            with self.subTest(label):
                result = subprocess.run(
                    ["awk", "-v", "node_count=2", "-v", "stress_iters=4000", "-f",
                     SCRIPTS / "verify_umdk_obmm_overlap.awk"],
                    input=log.replace("\n", "\r\n"),
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, expected, result.stderr)
