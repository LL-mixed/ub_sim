"""Verify guest builds and topology staging without booting a guest."""

import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


GUEST = Path(__file__).resolve().parents[1]
REPO = GUEST.parents[1]
GUEST_MAKE_DIR = GUEST / "apps/ub_smi"
TOPOLOGY = REPO / "vendor/ub_topology_four_node_full_mesh.ini"
COMMON = GUEST / "scripts/qemu_ub_common.sh"


@unittest.skipUnless(shutil.which("zsh"), "zsh is required for guest packaging")
class UbSmiGuestTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        build = tempfile.TemporaryDirectory(prefix="ub-smi-guest-build-")
        cls.addClassCleanup(build.cleanup)
        cls.binary = Path(build.name) / "ub-smi"
        subprocess.run([
            "make", "-C", str(GUEST_MAKE_DIR), "CC=cc",
            "CFLAGS=-O2 -Wall -Wextra -Werror -std=c11", f"OUTPUT={cls.binary}",
        ], check=True)

    def setUp(self):
        capture = tempfile.TemporaryDirectory(prefix="ub-smi-guest-capture-")
        self.addCleanup(capture.cleanup)
        self.root = Path(capture.name)

    def stage(self, topology, node_id=""):
        return subprocess.run([
            "zsh", "-c", 'source "$1"; ub_guest_stage_smi "$2" "$3" "$4"',
            "ub-smi-stage", str(COMMON), str(self.root), str(topology), node_id,
        ], capture_output=True, text=True, timeout=10)

    def test_deployed_run_metadata_is_consumable_without_user_flags(self):
        staged = self.stage(TOPOLOGY, "nodeD")
        self.assertEqual(staged.returncode, 0, staged.stderr)
        result = subprocess.run([
            str(self.binary), "--root", str(self.root), "--json",
        ], capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        document = json.loads(result.stdout)
        self.assertEqual(document["local_node"]["id"], "nodeD")
        self.assertEqual(len(document["fabric"]["links"]), 6)

    def test_missing_deployment_topology_fails_before_guest_boot(self):
        result = self.stage(self.root / "absent")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("cannot read topology", result.stderr)

    def test_new_run_does_not_inherit_an_old_topology_or_identity(self):
        staged = self.stage(TOPOLOGY, "nodeB")
        self.assertEqual(staged.returncode, 0, staged.stderr)
        legacy = self.root / "etc/ub-inspect"
        legacy.mkdir(parents=True)
        (legacy / "topology.ini").write_text("obsolete topology")
        (legacy / "node-id").write_text("obsolete-node\n")
        result = self.stage("")
        self.assertEqual(result.returncode, 0, result.stderr)
        for directory in (self.root / "etc/ub-smi", legacy):
            self.assertFalse((directory / "topology.ini").exists())
            self.assertFalse((directory / "node-id").exists())


class UbSmiBuildTest(unittest.TestCase):
    def test_missing_submodule_prints_initialization_command(self):
        with tempfile.TemporaryDirectory(prefix="ub-smi-missing-") as temp:
            result = subprocess.run([
                "make", "-C", str(GUEST_MAKE_DIR), f"UB_MISC_DIR={temp}",
            ], capture_output=True, text=True, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("git submodule update --init -- ub_misc", result.stderr)
