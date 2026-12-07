import hashlib
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/run_w5_pypto_pp8.py"
SPEC = importlib.util.spec_from_file_location("run_w5_pypto_pp8", SCRIPT)
demo = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(demo)


class W5PyPtoPP8Test(unittest.TestCase):
    def test_dispatches_qwen38_mapped_pipeline_with_reference_tokens(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "full_network_core.py").touch()
            args = SimpleNamespace(qwen38_workspace=root, qwen38_kernels=root, model=root,
                                   gcc_toolchain=root, qwen38_qemu_source=root, open_euler_image=root,
                                   qwen38_compiler_image="compiler", steps=2, guest_cpus=4, busybox=None,
                                   prepare_only=False, prompt_ids="81378", expected_tokens="11,220", guest_memory=None,
                                   hidden_input="copy-local")
            with patch.object(demo.os, "geteuid", return_value=0), patch.object(demo, "run") as run:
                demo.qwen38_demo(args)
            calls = [call.args for call in run.call_args_list]
            self.assertTrue(any("pack-weights" in call for call in calls))
            self.assertTrue(any("check-tload" in call for call in calls))
            self.assertTrue(any(call[:5] == ("cargo", "build", "--release", "-p", "w5-qwen38-stage")
                                for call in calls))
            launch = calls[-1]
            self.assertIn("run-guests", launch)
            self.assertEqual(launch[launch.index("--stage-library") + 1].name, "libw5_qwen38_stage.so")
            self.assertNotIn("--sim-cli", launch)
            for flag, value in (("--guest-memory", "24G"), ("--steps", "2"), ("--guest-cpus", "4"),
                                ("--expected-tokens", "11,220"), ("--prompt-ids", "81378"),
                                ("--hidden-input", "copy-local")):
                self.assertEqual(launch[launch.index(flag) + 1], value)

    def test_uses_the_shared_pypto_submodule(self):
        pypto_url_keys = demo.git(
            demo.ROOT, "config", "--file", ".gitmodules", "--name-only", "--get-regexp",
            r"^submodule\..*\.url$", r"^https://github\.com/hw-native-sys/pypto(\.git)?$",
        )
        self.assertEqual(pypto_url_keys, "submodule.vendor/pypto.url")
        self.assertIn("vendor/pypto", demo.SOURCES)
        self.assertIn("vendor/pypto/runtime", demo.NESTED)

    def test_requires_the_pinned_ptoas_wheel_digest(self):
        with tempfile.TemporaryDirectory() as directory:
            workspace = Path(directory)
            wheel = workspace / demo.PTOAS_WHEEL
            wheel.write_bytes(b"official wheel")
            checksum = hashlib.sha256(wheel.read_bytes()).hexdigest()
            with patch.object(demo, "PTOAS_SHA256", checksum):
                self.assertEqual(demo.prepare_ptoas(workspace, wheel), wheel)
                wheel.write_bytes(b"another wheel")
                with self.assertRaisesRegex(ValueError, "checksum mismatch"):
                    demo.prepare_ptoas(workspace, wheel)
                self.assertTrue(wheel.is_file())

    def test_applies_source_patch_to_a_copy_of_the_public_pin(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            upstream, checkout = root / "upstream", root / "checkout"
            mirror = root / "mirrors"
            public = mirror / "owner" / "model.git"
            public.parent.mkdir(parents=True)

            for repo in (upstream, checkout):
                demo.run("git", "init", "--quiet", repo)
                demo.git(repo, "config", "user.name", "PP8 test")
                demo.git(repo, "config", "user.email", "pp8@example.invalid")

            source = upstream / "model.txt"
            source.write_text("public base\n")
            demo.git(upstream, "add", "model.txt")
            demo.git(upstream, "commit", "--quiet", "-m", "Public base")
            pin = demo.git(upstream, "rev-parse", "HEAD")
            demo.run("git", "clone", "--quiet", "--bare", upstream, public)

            (checkout / ".gitmodules").write_text(
                '[submodule "vendor/model"]\n\tpath = vendor/model\n'
                '\turl = https://github.com/owner/model.git\n'
            )
            demo.git(checkout, "add", ".gitmodules")
            demo.git(checkout, "update-index", "--add", "--cacheinfo", f"160000,{pin},vendor/model")
            demo.git(checkout, "commit", "--quiet", "-m", "Pin the public model")
            with patch.multiple(demo, ROOT=checkout, SOURCES=("vendor/model",), NESTED=()):
                self.assertEqual(demo.source_revisions(mirror), {"vendor/model": pin})
                module = checkout / "vendor/model"
                staged = root / "staged"
                demo.archive(module, staged)
                source_patch = root / "model.patch"
                source_patch.write_text(
                    "--- a/model.txt\n+++ b/model.txt\n@@ -1 +1 @@\n-public base\n+demo model\n"
                )
                demo.apply_source_patch(staged, source_patch)
                self.assertEqual((staged / "model.txt").read_text(), "demo model\n")
                self.assertEqual((module / "model.txt").read_text(), "public base\n")
                (module / "model.txt").write_text("local changes\n")
                with self.assertRaisesRegex(ValueError, "clean checkout"):
                    demo.source_revisions(mirror)
                self.assertEqual((module / "model.txt").read_text(), "local changes\n")

    def test_dispatches_eight_nodes_two_tokens_with_bulk_model_io(self):
        with tempfile.TemporaryDirectory() as directory:
            workspace = Path(directory)
            args = type("Arguments", (), {"model": workspace / "full Qwen3"})()
            config = workspace / "w5.env"
            calls = []
            with patch.object(demo.os, "geteuid", return_value=0), patch.object(
                demo, "run", side_effect=lambda *command: calls.append(command)
            ):
                demo.start(workspace, args, config)
            self.assertEqual(calls[0], ("mount", "--bind", args.model, workspace / "model"))
            self.assertEqual(calls[2][1:], (
                "--nodes", "8", "--steps", "2", "--managed-serving", "--model-io", "bulk", config,
            ))
            self.assertEqual(calls[3], ("umount", workspace / "model"))

            def fail_on_launch(*command):
                calls.append(command)
                if command[0] == calls[2][0]:
                    raise subprocess.CalledProcessError(2, command)

            with patch.object(demo.os, "geteuid", return_value=0), patch.object(
                demo, "run", side_effect=fail_on_launch
            ):
                with self.assertRaises(subprocess.CalledProcessError):
                    demo.start(workspace, args, config)
            self.assertEqual(calls[-1], ("umount", workspace / "model"))
