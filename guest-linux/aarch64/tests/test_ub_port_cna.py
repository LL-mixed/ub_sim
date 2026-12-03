import configparser
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import unittest


ROOT = Path(__file__).resolve().parents[3]
LAUNCHER = ROOT / "guest-linux/aarch64/scripts/launch_ub_four_node_headless.sh"


class FourNodePortCnaTest(unittest.TestCase):
    def test_topology_allocates_distinct_addresses_for_every_endpoint(self):
        topology = configparser.ConfigParser()
        topology.read(ROOT / "vendor/ub_topology_four_node_full_mesh.ini")
        addresses = []
        ports_by_device = {}
        for name in ("nodeA", "nodeB", "nodeC", "nodeD"):
            node = topology[f'node "{name}"']
            ports = [int(cna, 0) for cna in node["port_cnas"].split(",")]
            self.assertEqual(len(ports), 3)
            addresses.extend([int(node["primary_cna"], 0), *ports])
            ports_by_device[node["device_id"]] = ports
        self.assertEqual(len(set(addresses)), 16)
        self.assertTrue(all(0 < cna <= 0xFFFF for cna in addresses))
        endpoints = set()
        for name in topology.sections():
            if name.startswith("link "):
                for side in ("a", "b"):
                    device = topology[name][f"{side}_device_id"]
                    port = topology[name].getint(f"{side}_port_idx")
                    endpoints.add(ports_by_device[device][port])
        self.assertEqual(len(endpoints), 12)

    @unittest.skipUnless(shutil.which("zsh"), "launcher requires zsh")
    def test_launcher_advertises_the_mode_and_rejects_invalid_values(self):
        help_result = subprocess.run([LAUNCHER, "--help"], capture_output=True, text=True)
        self.assertEqual(help_result.returncode, 0)
        self.assertIn("--port-cna-mode shared|independent", help_result.stdout)
        self.assertIn("Default: independent", help_result.stdout)
        for arguments in (["--port-cna-mode"], ["--port-cna-mode", "unknown"]):
            result = subprocess.run([LAUNCHER, *arguments], capture_output=True, text=True)
            self.assertEqual(result.returncode, 2)

    @unittest.skipUnless(shutil.which("zsh"), "launcher requires zsh")
    def test_default_requires_qemu_port_cna_support_and_shared_skips_the_check(self):
        with TemporaryDirectory() as directory:
            scripts = Path(directory) / "guest-linux/aarch64/scripts"
            scripts.mkdir(parents=True)
            launcher = shutil.copy2(LAUNCHER, scripts)
            (scripts / "qemu_ub_common.sh").write_text(
                'ensure_sim_kernel_append_defaults() { print -r -- "$1"; }\n'
                'ensure_qemu_ub_binary() { print -r -- true; }\n'
                'ensure_ub_guest_artifacts() { return 33; }\n'
            )

            result = subprocess.run([launcher], capture_output=True, text=True)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("Independent Port CNA needs a current QEMU build", result.stderr)

            result = subprocess.run(
                [launcher, "--port-cna-mode", "shared"], capture_output=True, text=True
            )
            self.assertEqual(result.returncode, 33, result.stderr)
