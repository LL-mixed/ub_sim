#!/usr/bin/env python3

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


class W5ClusterTopologyTest(unittest.TestCase):
    def setUp(self):
        self.repo = Path(__file__).resolve().parents[3]
        self.script_dir = self.repo / "guest-linux" / "aarch64" / "scripts"
        self.config_runner = self.script_dir / "run_w5_cluster_config.sh"
        self.guest_runner = self.script_dir / "run_llm_infer_eight_node_guest.sh"
        self.runtime_runner = self.script_dir / "run_w5_inference_cluster_runtime.sh"
        self.launcher = self.script_dir / "launch_ub_eight_node_headless.sh"
        self.initramfs_builder = self.script_dir / "build_initramfs.sh"
        self.guest_init = self.repo / "guest-linux" / "aarch64" / "init.c"
        self.infer_source = (
            self.repo / "guest-linux" / "aarch64" / "apps" / "llm_infer" / "llm_infer.c"
        )
        self.mem_service_cluster_runtime = (
            Path(os.environ.get("MEM_SERVICE_ROOT", self.repo / "mem_service"))
            / "components"
            / "mem_service"
            / "mem_service_cluster_runtime.c"
        )
        self.deepseek_config = self.repo / "w5.deepseek-v4-flash-simpler.env"
        self.deepseek_openeuler_config = (
            self.repo / "w5.deepseek-v4-flash-simpler-openeuler.env"
        )
        self.tool_dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.tool_dir.cleanup)
        self.sim_cli = Path(self.tool_dir.name) / "sim-cli"
        self.sim_cli.write_text(
            "#!/bin/sh\n"
            "case \"$1\" in\n"
            "  managed-model-provider-fingerprint) echo 424242 ;;\n"
            "  lingqu-shmem-pto-e2e)\n"
            "    echo '{\"artifact_fingerprint_hex\":\"0x4242\"}' ;;\n"
            "  *) exit 2 ;;\n"
            "esac\n",
            encoding="utf-8",
        )
        self.sim_cli.chmod(0o755)

    def managed_env(self):
        env = os.environ.copy()
        env["SIM_CLI_BIN"] = str(self.sim_cli)
        env.pop("SIM_W5_MANAGED_SERVING", None)
        return env

    def run_config(self, *args):
        return subprocess.run(
            [str(self.config_runner), *args, str(self.deepseek_config)],
            cwd=self.repo,
            check=False,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=self.managed_env(),
        )

    def test_per_run_initramfs_honors_caller_base_image(self):
        source = self.guest_runner.read_text(encoding="utf-8")
        self.assertEqual(
            source.count(
                'local base_initramfs="${INITRAMFS_IMAGE:-$OUT_DIR/initramfs.cpio.gz}"'
            ),
            2,
        )

    def test_cli_exports_portable_simpler_artifact_script_directory(self):
        result = self.run_config("--print-env")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            f"SIMPLER_HOST_ARTIFACTS_SCRIPT_DIR={self.script_dir}\n",
            result.stdout,
        )

    def test_cli_selects_supported_cluster_sizes(self):
        for node_count in (2, 3, 4, 8):
            with self.subTest(node_count=node_count):
                result = self.run_config(
                    "--print-env", "--nodes", str(node_count)
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(
                    f"SIM_W5_CLUSTER_NODE_COUNT={node_count}\n", result.stdout
                )

    def test_cli_defaults_to_managed_serving(self):
        result = self.run_config("--print-env")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("SIM_W5_MANAGED_SERVING=1\n", result.stdout)
        self.assertIn("SIM_W5_MODEL_IO=direct\n", result.stdout)
        self.assertIn("SIM_LINGQU_SHMEM_PTO_ENABLE=1\n", result.stdout)
        self.assertIn(
            "SIM_UAPI_W4_CHIPBACKEND_PROFILE=deepseek-v4-flash-simpler\n",
            result.stdout,
        )
        self.assertIn("SIM_W5_TEST_MEMORY_GSVA_KV=0\n", result.stdout)

    def test_history_fixture_rejects_other_models_and_request_modes(self):
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / "history.env"
            for extra in ("SIM_UAPI_W5_PROFILE=qwen3_0_6b_decode\n",
                          "SIM_W5_SERVING_QUEUE=1\n",
                          "SIM_W5_SERVING_REQUESTS_FILE=requests.txt\n",
                          "SIM_W5_MODEL_IO=bulk\n"):
                with self.subTest(extra=extra):
                    config.write_text(
                        "SIM_UAPI_W5_PROFILE=deepseek_v4_flash_decode\n"
                        f"SIM_W6_TEST_DEEPSEEK_HISTORY_DIR={directory}\n" + extra)
                    result = subprocess.run(
                        [str(self.config_runner), "--print-env", str(config)],
                        cwd=self.repo, env=self.managed_env(), capture_output=True, text=True)
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn("requires one DeepSeek managed-direct request", result.stderr)

    def test_history_fixture_missing_directory_rejected_before_build(self):
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / "history.env"
            config.write_text(
                "SIM_UAPI_W5_PROFILE=deepseek_v4_flash_decode\n"
                f"SIM_W6_TEST_DEEPSEEK_HISTORY_DIR={directory}/missing\n")
            result = subprocess.run(
                [str(self.config_runner), "--print-env", str(config)],
                cwd=self.repo, env=self.managed_env(), capture_output=True, text=True)
            self.assertEqual(result.returncode, 2)
            self.assertIn("history fixture directory is missing", result.stderr)

    def test_direct_artifacts_remain_immutable_across_preparations(self):
        manifests = []
        for _ in range(2):
            result = self.run_config("--print-env")
            self.assertEqual(result.returncode, 0, result.stderr)
            manifest = next(
                Path(line.split("=", 1)[1])
                for line in result.stdout.splitlines()
                if line.startswith("SIMPLER_DEEPSEEK_V4_FLASH_PTO_RANGE_MANIFEST=")
            )
            self.addCleanup(shutil.rmtree, manifest.parent, ignore_errors=True)
            self.assertEqual(
                manifest.parent.parent,
                self.repo / "guest-linux" / "aarch64" / "out",
            )
            self.assertTrue(manifest.is_file())
            manifests.append(manifest)
        self.assertNotEqual(manifests[0].parent, manifests[1].parent)
        self.assertTrue(manifests[0].is_file())

    def test_cli_model_io_defaults_only_for_validated_profiles(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            config = Path(temp_dir) / "w5.env"
            for profile, options, expected, workspace, hidden_input in (
                ("qwen3_0_6b_decode", (), "direct", "shared", "direct"),
                ("qwen3_0_6b_decode", ("--kv-workspace", "local", "--hidden-input=copy"),
                 "direct", "local", "copy"),
                ("qwen3_14b_decode", (), "bulk", None, None),
            ):
                with self.subTest(profile=profile, workspace=workspace):
                    config.write_text(
                        f"SIM_UAPI_W5_PROFILE={profile}\n"
                        f"SIM_QWEN3_DENSE_WEIGHTS_PATH={self.repo}\n",
                        encoding="utf-8",
                    )
                    result = subprocess.run(
                        [str(self.config_runner), "--print-env", *options, str(config)],
                        cwd=self.repo,
                        check=False,
                        text=True,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                        env=self.managed_env(),
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn(
                        f"SIM_W5_MODEL_IO={expected}\n", result.stdout
                    )
                    if workspace is None:
                        self.assertNotIn("SIM_QWEN3_PTO_KV_WORKSPACE=", result.stdout)
                        self.assertNotIn("SIM_QWEN3_PTO_HIDDEN_INPUT=", result.stdout)
                    else:
                        self.assertIn(f"SIM_QWEN3_PTO_KV_WORKSPACE={workspace}\n", result.stdout)
                        self.assertIn(f"SIM_QWEN3_PTO_HIDDEN_INPUT={hidden_input}\n", result.stdout)

    def test_numerical_trace_requires_single_request_direct_model(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            config = Path(temp_dir) / "w5.env"
            config.write_text(
                "SIM_UAPI_W5_PROFILE=qwen3_0_6b_decode\n"
                f"SIM_QWEN3_DENSE_WEIGHTS_PATH={self.repo}\n",
                encoding="utf-8",
            )

            def run(*options, env=None):
                return subprocess.run(
                    [str(self.config_runner), "--print-env", "--numerical-trace",
                     *options, str(config)],
                    cwd=self.repo,
                    text=True,
                    capture_output=True,
                    env=env or self.managed_env(),
                    check=False,
                )

            accepted = run()
            self.assertEqual(accepted.returncode, 0, accepted.stderr)
            self.assertIn("SIM_W5_MODEL_IO=direct\n", accepted.stdout)
            self.assertIn("SIM_W5_TEST_NUMERICAL_TRACE=1\n", accepted.stdout)

            disabled_queue_env = self.managed_env()
            disabled_queue_env["SIM_W5_SERVING_QUEUE"] = "false"
            accepted = run(env=disabled_queue_env)
            self.assertEqual(accepted.returncode, 0, accepted.stderr)

            for options in (("--model-io", "bulk"), ("--serve-queue",)):
                with self.subTest(options=options):
                    rejected = run(*options)
                    self.assertEqual(rejected.returncode, 2)
                    self.assertIn("single-request managed-direct inference", rejected.stderr)

            preset_env = self.managed_env()
            preset_env["SIM_W5_TEST_PTO_TRACE_DIR"] = temp_dir
            rejected = run(env=preset_env)
            self.assertEqual(rejected.returncode, 2)
            self.assertIn("creates its own run-scoped directory", rejected.stderr)

            config = self.deepseek_config
            accepted = run()
            self.assertEqual(accepted.returncode, 0, accepted.stderr)
            self.assertIn("SIM_W5_MODEL_IO=direct\n", accepted.stdout)
            self.assertIn("SIM_W5_TEST_NUMERICAL_TRACE=1\n", accepted.stdout)

            old_env = self.managed_env()
            old_env["SIM_QWEN3_PTO_TRACE_DIR"] = temp_dir
            rejected = run(env=old_env)
            self.assertEqual(rejected.returncode, 2)
            self.assertIn("was renamed to SIM_W5_TEST_PTO_TRACE_DIR",
                          rejected.stderr)

            old_env = self.managed_env()
            old_env["SIM_W5_TEST_QWEN3_PTO_TRACE_DIR"] = temp_dir
            rejected = run(env=old_env)
            self.assertEqual(rejected.returncode, 2)
            self.assertIn("was renamed to SIM_W5_TEST_PTO_TRACE_DIR",
                          rejected.stderr)

    def test_cli_keeps_bulk_available_for_comparison(self):
        result = self.run_config("--print-env", "--model-io", "bulk")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("SIM_W5_MODEL_IO=bulk\n", result.stdout)

        result = self.run_config("--print-env", "--legacy-serving")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("SIM_W5_MANAGED_SERVING=0\n", result.stdout)
        self.assertIn("SIM_W5_MODEL_IO=bulk\n", result.stdout)

    def test_cli_accepts_direct_model_io_for_deepseek(self):
        result = self.run_config("--print-env", "--model-io", "direct")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("SIM_W5_MODEL_IO=direct\n", result.stdout)
        self.assertIn(
            "SIMPLER_DEEPSEEK_V4_FLASH_PTO_RANGE_MANIFEST=",
            result.stdout,
        )
        self.assertIn(
            "deepseek_v4_flash_pto_range_manifest.json\n",
            result.stdout,
        )
        self.assertIn(
            "SIM_W5_PTO_UB_GM_ARTIFACT_FINGERPRINT=0x4242\n",
            result.stdout,
        )
        self.assertIn(
            "SIM_W5_MANAGED_TIMEOUT_MS=5460000\n",
            result.stdout,
        )
        self.assertIn(
            "SIM_W5_PTO_UB_GM_TIMEOUT_MS=5460000\n",
            result.stdout,
        )
        self.assertIn(
            "SIMPLER_SCHEDULER_TIMEOUT_MS=5460000\n",
            result.stdout,
        )

    def test_cli_preserves_explicit_direct_pto_timeout(self):
        env = self.managed_env()
        env["SIM_W5_PTO_UB_GM_TIMEOUT_MS"] = "7654321"
        result = subprocess.run(
            [
                str(self.config_runner),
                "--print-env",
                "--model-io",
                "direct",
                str(self.deepseek_config),
            ],
            cwd=self.repo,
            check=False,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            "SIM_W5_PTO_UB_GM_TIMEOUT_MS=7654321\n",
            result.stdout,
        )

    def test_cli_rejects_scheduler_timeout_beyond_direct_pto_deadline(self):
        env = self.managed_env()
        env["SIM_W5_PTO_UB_GM_TIMEOUT_MS"] = "1000"
        env["SIMPLER_SCHEDULER_TIMEOUT_MS"] = "1001"
        result = subprocess.run(
            [
                str(self.config_runner),
                "--print-env",
                "--model-io",
                "direct",
                str(self.deepseek_config),
            ],
            cwd=self.repo,
            check=False,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )

        self.assertEqual(result.returncode, 2)
        self.assertIn(
            "SIMPLER_SCHEDULER_TIMEOUT_MS must not exceed"
            " SIM_W5_PTO_UB_GM_TIMEOUT_MS",
            result.stderr,
        )

    def test_direct_callable_manifests_reach_qemu_processes(self):
        runner = self.guest_runner.read_text(encoding="utf-8")
        launcher = self.launcher.read_text(encoding="utf-8")

        for variable in (
            "SIMPLER_QWEN3_PTO_RANGE_MANIFEST",
            "SIMPLER_DEEPSEEK_V4_FLASH_PTO_RANGE_MANIFEST",
        ):
            self.assertIn(f'{variable}="${variable}"', runner)
            self.assertIn(f'{variable}="${{{variable}:-}}"', launcher)
            self.assertIn(f'{variable}="${variable}"', launcher)

    def test_cli_legacy_serving_requires_explicit_option(self):
        result = self.run_config("--print-env", "--legacy-serving")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("SIM_W5_MANAGED_SERVING=0\n", result.stdout)

    def test_cli_rejects_conflicting_serving_modes(self):
        result = self.run_config(
            "--print-env", "--managed-serving", "--legacy-serving"
        )

        self.assertEqual(result.returncode, 2)
        self.assertIn(
            "--managed-serving and --legacy-serving are mutually exclusive",
            result.stderr,
        )

    def test_cli_rejects_legacy_cache_switches_in_managed_mode(self):
        result = self.run_config("--print-env", "--gsva-kv")

        self.assertEqual(result.returncode, 2)
        self.assertIn(
            "managed serving cannot use legacy memory-reuse test options",
            result.stderr,
        )

    def test_cli_rejects_invalid_qwen_kv_workspace(self):
        for args, error in (
            (("--kv-workspace=",), "--kv-workspace requires shared or local"),
            (("--kv-workspace", "unknown"), "--kv-workspace requires shared or local"),
            (("--model-io", "bulk", "--kv-workspace", "local"),
             "local KV workspace requires managed Qwen direct model I/O"),
            (("--model-io", "direct", "--kv-workspace=local"),
             "local KV workspace requires managed Qwen direct model I/O"),
        ):
            with self.subTest(args=args):
                result = self.run_config("--print-env", *args)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn(error, result.stderr)

    def test_cli_rejects_invalid_qwen_hidden_input(self):
        for args, error in (
            (("--hidden-input=",), "--hidden-input requires direct or copy"),
            (("--hidden-input", "unknown"), "--hidden-input requires direct or copy"),
            (("--model-io", "bulk", "--hidden-input", "copy"),
             "copied hidden input requires managed Qwen direct model I/O"),
            (("--model-io", "direct", "--hidden-input=copy"),
             "copied hidden input requires managed Qwen direct model I/O"),
        ):
            with self.subTest(args=args):
                result = self.run_config("--print-env", *args)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn(error, result.stderr)

    def test_cli_can_find_user_cargo_for_managed_sim_cli_build(self):
        source = self.config_runner.read_text(encoding="utf-8")

        self.assertIn('cargo_bin="$(command -v cargo', source)
        self.assertIn('-x "$HOME/.cargo/bin/cargo"', source)
        self.assertIn('cargo_bin="$HOME/.cargo/bin/cargo"', source)

    def test_managed_fingerprint_rebuilds_an_existing_stale_sim_cli(self):
        source = self.config_runner.read_text(encoding="utf-8")
        start = source.index("resolve_w5_managed_fingerprint() {")
        end = source.index("\nprepare_w6_direct_artifacts() {", start)
        function = source[start:end]
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            script_root = root / "guest-linux" / "aarch64"
            script_root.mkdir(parents=True)
            target = root / "target" / "release"
            target.mkdir(parents=True)
            old_cli = target / "sim-cli"
            old_cli.write_text(
                "#!/bin/sh\necho pto_ub_gm_unsupported_callable >&2\nexit 1\n",
                encoding="utf-8",
            )
            old_cli.chmod(0o755)
            replacement = root / "new-sim-cli"
            replacement.write_text("#!/bin/sh\necho 424242\n", encoding="utf-8")
            replacement.chmod(0o755)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            cargo = bin_dir / "cargo"
            cargo.write_text(
                "#!/bin/sh\n"
                "case \"$1\" in\n"
                "  build) cp \"$NEW_SIM_CLI\" \"$CARGO_TARGET_DIR/release/sim-cli\" ;;\n"
                "  metadata) printf '{\"target_directory\":\"%s\"}\\n' \"$CARGO_TARGET_DIR\" ;;\n"
                "  *) exit 2 ;;\n"
                "esac\n",
                encoding="utf-8",
            )
            cargo.chmod(0o755)
            env = os.environ.copy()
            env.update(
                PATH=f"{bin_dir}:{env['PATH']}",
                ROOT_DIR=str(script_root),
                CARGO_TARGET_DIR=str(root / "target"),
                NEW_SIM_CLI=str(replacement),
                SIM_W5_MANAGED_SERVING="1",
                SIM_UAPI_W4_CHIPBACKEND_PROFILE="deepseek-v4-flash-simpler",
            )
            env.pop("SIM_CLI_BIN", None)
            result = subprocess.run(
                [
                    "zsh",
                    "-c",
                    "bool_enabled() { [[ \"$1\" == 1 ]]; }\n"
                    + function
                    + "\nresolve_w5_managed_fingerprint || exit $?\n"
                    + "printf '%s\\n' \"$SIM_W5_MANAGED_ARTIFACT_FINGERPRINT\"",
                ],
                cwd=root,
                check=False,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), "424242", result.stderr)
            self.assertEqual(old_cli.read_bytes(), replacement.read_bytes())

    def test_cli_managed_serving_refreshes_callable_fingerprint(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            sim_cli = Path(temp_dir) / "sim-cli"
            sim_cli.write_text(
                "#!/bin/sh\n"
                "[ \"$1\" = managed-model-provider-fingerprint ] || exit 2\n"
                "echo 424242\n",
                encoding="utf-8",
            )
            sim_cli.chmod(0o755)
            env = os.environ.copy()
            env["SIM_W5_MANAGED_ARTIFACT_FINGERPRINT"] = "111"
            env["SIM_CLI_BIN"] = str(sim_cli)
            result = subprocess.run(
                [
                    str(self.config_runner),
                    "--print-env",
                    "--managed-serving",
                    "--model-io",
                    "bulk",
                    str(self.deepseek_config),
                ],
                cwd=self.repo,
                check=False,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
            )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("SIM_W5_MANAGED_SERVING=1\n", result.stdout)
        self.assertIn(
            "SIM_W5_MANAGED_ARTIFACT_FINGERPRINT=424242\n", result.stdout
        )
        self.assertIn(
            "refreshing stale managed artifact fingerprint: 111 -> 424242",
            result.stderr,
        )
        self.assertIn("SIM_W5_MANAGED_CONNECT=tcp:10.0.0.1:9700\n", result.stdout)
        self.assertIn(
            "SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES=67108864\n",
            result.stdout,
        )
        self.assertIn(
            "SIM_W5_MANAGED_IMPORT_REGION_BYTES=268435456\n", result.stdout
        )

    def test_cli_managed_deepseek_timeout_scales_to_largest_range(self):
        expected_by_nodes = {2: 2940000, 3: 2100000, 4: 1620000, 8: 1020000}
        with tempfile.TemporaryDirectory() as temp_dir:
            sim_cli = Path(temp_dir) / "sim-cli"
            sim_cli.write_text(
                "#!/bin/sh\n"
                "[ \"$1\" = managed-model-provider-fingerprint ] || exit 2\n"
                "echo 424242\n",
                encoding="utf-8",
            )
            sim_cli.chmod(0o755)
            env = os.environ.copy()
            env["SIM_CLI_BIN"] = str(sim_cli)
            env.pop("SIM_W5_MANAGED_TIMEOUT_MS", None)
            for node_count, expected_timeout in expected_by_nodes.items():
                with self.subTest(node_count=node_count):
                    result = subprocess.run(
                        [
                            str(self.config_runner),
                            "--print-env",
                            "--managed-serving",
                            "--model-io",
                            "bulk",
                            "--nodes",
                            str(node_count),
                            str(self.deepseek_config),
                        ],
                        cwd=self.repo,
                        check=False,
                        text=True,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                        env=env,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn(
                        f"SIM_W5_MANAGED_TIMEOUT_MS={expected_timeout}\n",
                        result.stdout,
                    )
                    self.assertIn(
                        f"SIM_W5_MANAGED_PROVIDER_LEASE_MS={expected_timeout}\n",
                        result.stdout,
                    )

    def test_cli_direct_deepseek_timeout_covers_full_pipeline(self):
        expected_timeout = 5460000
        for node_count in (2, 3, 4, 8):
            with self.subTest(node_count=node_count):
                result = self.run_config(
                    "--print-env",
                    "--managed-serving",
                    "--model-io",
                    "direct",
                    "--nodes",
                    str(node_count),
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                for name in (
                    "SIM_W5_MANAGED_TIMEOUT_MS",
                    "SIM_W5_PTO_UB_GM_TIMEOUT_MS",
                    "SIMPLER_SCHEDULER_TIMEOUT_MS",
                    "SIM_W5_MANAGED_PROVIDER_LEASE_MS",
                ):
                    self.assertIn(
                        f"{name}={expected_timeout}\n",
                        result.stdout,
                    )

    def test_managed_provider_lease_defaults_and_override_are_bounded(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = Path(temp_dir)
            sim_cli = temp / "sim-cli"
            sim_cli.write_text(
                "#!/bin/sh\n"
                "[ \"$1\" = managed-model-provider-fingerprint ] || exit 2\n"
                "echo 424242\n",
                encoding="utf-8",
            )
            sim_cli.chmod(0o755)
            qwen_config = temp / "qwen.env"
            qwen_config.write_text(
                "SIM_UAPI_W5_PROFILE=qwen3_0_6b_decode\n"
                "SIM_UAPI_W4_CHIPBACKEND_PROFILE=qwen3_dense\n",
                encoding="utf-8",
            )
            base_env = os.environ.copy()
            base_env["SIM_CLI_BIN"] = str(sim_cli)
            base_env.pop("SIM_W5_MANAGED_PROVIDER_LEASE_MS", None)

            qwen = subprocess.run(
                [
                    str(self.config_runner),
                    "--print-env",
                    "--managed-serving",
                    "--model-io",
                    "bulk",
                    str(qwen_config),
                ],
                cwd=self.repo,
                check=False,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=base_env,
            )
            self.assertEqual(qwen.returncode, 0, qwen.stderr)
            self.assertIn(
                "SIM_W5_MANAGED_PROVIDER_LEASE_MS=120000\n", qwen.stdout
            )

            override_env = base_env.copy()
            override_env["SIM_W5_MANAGED_PROVIDER_LEASE_MS"] = "345678"
            override = subprocess.run(
                [
                    str(self.config_runner),
                    "--print-env",
                    "--managed-serving",
                    "--model-io",
                    "bulk",
                    str(self.deepseek_config),
                ],
                cwd=self.repo,
                check=False,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=override_env,
            )
            self.assertEqual(override.returncode, 0, override.stderr)
            self.assertIn(
                "SIM_W5_MANAGED_PROVIDER_LEASE_MS=345678\n",
                override.stdout,
            )

            for invalid_lease in ("99", "86400001"):
                with self.subTest(invalid_lease=invalid_lease):
                    invalid_env = base_env.copy()
                    invalid_env["SIM_W5_MANAGED_PROVIDER_LEASE_MS"] = invalid_lease
                    invalid = subprocess.run(
                        [
                            str(self.config_runner),
                            "--print-env",
                            "--managed-serving",
                            "--model-io",
                            "bulk",
                            str(self.deepseek_config),
                        ],
                        cwd=self.repo,
                        check=False,
                        text=True,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                        env=invalid_env,
                    )
                    self.assertEqual(invalid.returncode, 2)
                    self.assertIn(
                        "SIM_W5_MANAGED_PROVIDER_LEASE_MS must be 100..86400000",
                        invalid.stderr,
                    )

    def test_direct_pto_timeout_uses_its_distinct_runtime_setting(self):
        runner = self.guest_runner.read_text(encoding="utf-8")
        infer = self.infer_source.read_text(encoding="utf-8")

        self.assertIn(
            'SIM_W5_MANAGED_TIMEOUT_MS="${SIM_W5_MANAGED_TIMEOUT_MS:-300000}"',
            runner,
        )
        self.assertIn(
            'SIM_W5_PTO_UB_GM_TIMEOUT_MS="${SIM_W5_PTO_UB_GM_TIMEOUT_MS:-300000}"',
            runner,
        )
        self.assertIn(
            'SIMPLER_SCHEDULER_TIMEOUT_MS="${SIMPLER_SCHEDULER_TIMEOUT_MS:-$SIM_W5_PTO_UB_GM_TIMEOUT_MS}"',
            runner,
        )
        self.assertIn('"SIM_W5_MANAGED_TIMEOUT_MS", 300000ULL', infer)
        self.assertIn(".timeout_ms = w5_managed_timeout_ms", infer)
        self.assertIn(
            "w6_model_direct ? w5_pto_ub_gm_timeout_ms :",
            infer,
        )

    def test_w5_managed_logs_report_selected_model_io(self):
        runner = self.guest_runner.read_text(encoding="utf-8")
        infer = self.infer_source.read_text(encoding="utf-8")

        self.assertIn('const char *model_io = getenv("SIM_W5_MODEL_IO")', infer)
        self.assertIn('w6_model_direct ? "direct" : "bulk_provider_callbacks"', infer)
        self.assertIn('w6_model_direct ? "UB_GM" : "HOST"', infer)
        self.assertIn('w6_model_direct ? 1U : 0U', infer)
        self.assertIn("model_io_mode=bulk_provider_callbacks", runner)
        self.assertIn("model_tensor_address_space=HOST", runner)
        self.assertIn("pto_instruction_io=0", runner)
        self.assertIn("model_io_mode=direct", runner)
        self.assertIn("model_tensor_address_space=UB_GM", runner)
        self.assertIn("pto_instruction_io=1", runner)
        self.assertIn("shared_payload_staging_bytes=0", runner)
        self.assertIn("target=managed_model_provider", infer)
        self.assertIn("provider_address_space=UB_GM", infer)
        self.assertIn("w6_qwen3_managed_execute(", infer)
        self.assertIn("w6_deepseek_v4_flash_managed_execute(", infer)
        self.assertIn("deepseek_v4_flash_managed_serving_prepare(", infer)
        self.assertIn("W6_MANAGED_DIRECT_DEEPSEEK_V4_FLASH", infer)
        self.assertIn(
            "runtime_forward.payload_bytes != managed_expected_hidden_bytes",
            infer,
        )
        self.assertIn(
            "stage model_terminal_token_result_publish",
            infer,
        )
        self.assertIn(
            "notification=reference_committed",
            self.guest_runner.read_text(encoding="utf-8"),
        )

    def test_cli_rejects_unsupported_cluster_size(self):
        result = self.run_config("--print-env", "--nodes", "5")
        self.assertEqual(result.returncode, 2)
        self.assertIn("--nodes must be 2, 3, 4, or 8: 5", result.stderr)

    def test_qwen_guest_gates_pipeline_width_without_tp_equality(self):
        source = self.infer_source.read_text(encoding="utf-8")
        self.assertNotIn("w4_qwen3_tp_nodes", source)
        self.assertGreaterEqual(
            source.count("llm_infer_qwen3_range_pipeline_enabled(cluster_node_count)"),
            7,
        )

    def test_qwen_runner_defaults_tensor_shards_independently_of_pp(self):
        source = self.runtime_runner.read_text(encoding="utf-8")
        start = source.index('  if [[ "${SIM_UAPI_W5_PROFILE:-qwen3_0_6b_decode}" == qwen3_* ]]')
        end = source.index("  if (( memory_runtime_lookup ))", start)
        default_block = source[start:end]
        for pipeline_nodes in (2, 3, 8):
            with self.subTest(pipeline_nodes=pipeline_nodes):
                result = subprocess.run(
                    ["/bin/zsh", "-c",
                     "SIM_UAPI_W5_PROFILE=qwen3_0_6b_decode\n"
                     f"SIM_W5_CLUSTER_NODE_COUNT={pipeline_nodes}\n"
                     "unset SIM_QWEN3_DENSE_TP_NODES\n"
                     + default_block
                     + "print -r -- $SIM_QWEN3_DENSE_TP_NODES\n"],
                    check=False, text=True, stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, "8\n")

    def test_cli_model_overrides_deepseek_env_source(self):
        model = self.repo / "out" / "test-deepseek-v4-flash.gguf"
        try:
            model.parent.mkdir(parents=True, exist_ok=True)
            model.write_bytes(b"GGUFtest")
            result = self.run_config("--print-env", "--model", str(model))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(f"SIM_DEEPSEEK_V4_FLASH={model}\n", result.stdout)
        finally:
            model.unlink(missing_ok=True)

    def test_cli_model_overrides_qwen_env_source(self):
        with tempfile.TemporaryDirectory() as model:
            result = subprocess.run(
                [
                    str(self.config_runner),
                    "--print-env",
                    str(self.repo / "w5.macos.env"),
                    "--model",
                    model,
                ],
                cwd=self.repo,
                check=False,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=self.managed_env(),
            )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"SIM_QWEN3_DENSE_WEIGHTS_PATH={model}\n", result.stdout)
        self.assertIn("SIM_W5_MANAGED_SERVING=1\n", result.stdout)
        self.assertIn(
            "SIM_UAPI_W4_CHIPBACKEND_PROFILE=qwen3_dense\n", result.stdout
        )

    def test_cli_overrides_target_open_euler_disk_image(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            model = Path(temp_dir) / "deepseek.gguf"
            disk_image = Path(temp_dir) / "rootfs.qcow2"
            model.write_bytes(b"GGUFtest")
            disk_image.write_bytes(b"QFItest")
            result = subprocess.run(
                [
                    str(self.config_runner),
                    "--print-env",
                    "--model",
                    str(model),
                    "--open-euler-disk-image",
                    str(disk_image),
                    str(self.deepseek_openeuler_config),
                ],
                cwd=self.repo,
                check=False,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=self.managed_env(),
            )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"SIM_W5_OE_DISK_IMAGE={disk_image}\n", result.stdout)
        self.assertIn("SIM_W5_GUEST_ENGINE=openEuler\n", result.stdout)

    def test_qwen_cli_disk_image_selects_open_euler(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            model = Path(temp_dir) / "Qwen3-0.6B"
            disk_image = Path(temp_dir) / "rootfs.qcow2"
            model.mkdir()
            disk_image.write_bytes(b"QFItest")
            result = subprocess.run(
                [
                    str(self.config_runner),
                    "--print-env",
                    "--model",
                    str(model),
                    "--open-euler-disk-image",
                    str(disk_image),
                    str(self.repo / "w5.macos.env"),
                ],
                cwd=self.repo,
                check=False,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=self.managed_env(),
            )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("SIM_W5_GUEST_ENGINE=openEuler\n", result.stdout)
        self.assertIn(f"SIM_W5_OE_DISK_IMAGE={disk_image}\n", result.stdout)
        self.assertIn(f"SIM_QWEN3_DENSE_WEIGHTS_PATH={model}\n", result.stdout)

    def test_deepseek_env_uses_format_neutral_model_source(self):
        config = self.deepseek_config.read_text(encoding="utf-8")
        self.assertIn("SIM_DEEPSEEK_V4_FLASH=", config)
        self.assertNotIn("SIM_DEEPSEEK_V4_FLASH_GGUF", config)

    def test_deepseek_env_locks_plain_huawei_prompt_tokens(self):
        config = self.deepseek_config.read_text(encoding="utf-8")
        self.assertIn(
            "SIM_LLM_INFER_PROMPT_TOKEN_IDS=42,5207,24063,344",
            config,
        )
        self.assertNotIn("SIM_LLM_INFER_PROMPT=", config)
        self.assertIn('plain-text "Huawei is" acceptance prompt', config)

    def test_launcher_derives_topology_scenario_and_active_nodes(self):
        source = self.launcher.read_text(encoding="utf-8")
        self.assertIn("SIM_W5_CLUSTER_NODE_COUNT", source)
        self.assertIn("ub_topology_two_node_v1_extended.ini", source)
        self.assertIn("ub_topology_three_node_full_mesh.ini", source)
        self.assertIn("ub_topology_four_node_full_mesh.ini", source)
        self.assertIn("ub_topology_eight_node_full_mesh.ini", source)
        self.assertIn("mvp_2host_single_domain.yaml", source)
        self.assertIn("mvp_3host_single_domain.yaml", source)
        self.assertIn("mvp_4host_single_domain.yaml", source)
        self.assertIn("mvp_8host_single_domain.yaml", source)
        self.assertIn("NODE_IDS=(nodeA nodeB)", source)
        self.assertIn("NODE_IDS=(nodeA nodeB nodeC)", source)
        self.assertIn("NODE_IDS=(nodeA nodeB nodeC nodeD)", source)
        self.assertIn(
            'LINQU_UB_NODE_COUNT="$SIM_W5_CLUSTER_NODE_COUNT"', source
        )
        self.assertIn(
            "export SIM_W5_CLUSTER_NODE_COUNT=$SIM_W5_CLUSTER_NODE_COUNT",
            self.guest_runner.read_text(encoding="utf-8"),
        )
        self.assertIn('%s_QEMU_PID_FILE=', source)

    def test_guest_wait_fails_when_a_qemu_process_exits(self):
        source = self.guest_runner.read_text(encoding="utf-8")
        helpers = source.split("log_matches() {", 1)[1].split(
            "emit_w4_wait_progress() {", 1
        )[0]
        helpers = "log_matches() {" + helpers

        with tempfile.TemporaryDirectory() as temp_dir:
            run_dir = Path(temp_dir)
            pid_file = run_dir / "nodeA.pid"
            pid_file.write_text("99999999\n", encoding="utf-8")
            (run_dir / "nodeA_guest.log").write_text("booting\n", encoding="utf-8")
            (run_dir / "nodeA_qemu.log").write_text(
                "fatal host runtime exit\n", encoding="utf-8"
            )
            result = subprocess.run(
                [
                    "/bin/zsh",
                    "-c",
                    "trace() { print -r -- \"$*\" >&2; }\n"
                    + helpers
                    + "\nNODE_IDS=(nodeA)\n"
                    + "typeset -A START_LINES\n"
                    + "START_LINES[nodeA]=0\n"
                    + "RUN_DIR=$1\n"
                    + "TRACE_FILE=$1/trace.log\n"
                    + "W4_GUEST_PROGRESS_INTERVAL_SECS=0\n"
                    + "NODEA_QEMU_PID_FILE=$2\n"
                    + "wait_for_all_logs_pass_or_fail_since '^pass$' '^fail$' 2 1\n",
                    "qemu-liveness-test",
                    str(run_dir),
                    str(pid_file),
                ],
                check=False,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env={"PATH": "/usr/bin:/bin"},
            )

        self.assertEqual(result.returncode, 1)
        self.assertIn("qemu process exited while waiting", result.stderr)
        self.assertIn("fatal host runtime exit", result.stderr)

    def test_launcher_uses_an_isolated_default_shared_directory(self):
        source = self.launcher.read_text(encoding="utf-8")

        self.assertIn(
            'SHARED_DIR="/tmp/ub-qemu-links-eight-${SOCKET_SUFFIX}"',
            source,
        )
        self.assertIn('SHARED_DIR_OWNED=1', source)
        self.assertIn('SHARED_DIR_OWNED=0', source)
        self.assertIn('if [[ "__SHARED_DIR_OWNED__" == "1" ]]', source)
        self.assertIn('rm -rf "__SHARED_DIR__"', source)
        self.assertNotIn(
            'SHARED_DIR="${UB_FM_SHARED_DIR:-/tmp/ub-qemu-links-eight}"',
            source,
        )

    def test_deepseek_guest_validation_uses_active_node_count(self):
        source = self.guest_runner.read_text(encoding="utf-8")
        self.assertIn(
            "pipeline_nodes=$SIM_W5_CLUSTER_NODE_COUNT total_layers=43", source
        )
        self.assertNotIn("pipeline_nodes=8 total_layers=43", source)
        self.assertIn(
            "remote_idx=$((idx % SIM_W5_CLUSTER_NODE_COUNT + 1))", source
        )
        self.assertIn(
            "export LINQU_UB_NODE_COUNT=$SIM_W5_CLUSTER_NODE_COUNT", source
        )
        self.assertIn('SIM_MEM_SERVICE_LAZY_REMOTE_ACTIVATION:-0', source)
        self.assertNotIn('SIM_MEM_SERVICE_LAZY_REMOTE_ACTIVATION:-1', source)
        self.assertIn(
            "obmm_cluster_runtime_bootstrap local=node${idx} "
            "nodes=$SIM_W5_CLUSTER_NODE_COUNT",
            source,
        )
        infer_source = self.infer_source.read_text(encoding="utf-8")
        runtime_source = self.mem_service_cluster_runtime.read_text(encoding="utf-8")
        self.assertIn(
            "mem_service_obmm_service_v0_pipeline_start_barrier",
            infer_source,
        )
        self.assertIn("pipeline_start_barrier", runtime_source)

    def test_managed_serving_bootstraps_one_control_plane_and_all_home_workers(self):
        source = self.guest_runner.read_text(encoding="utf-8")

        self.assertIn('SIM_W5_MANAGED_SERVING="${SIM_W5_MANAGED_SERVING:-0}"', source)
        self.assertIn("start_w5_managed_service()", source)
        self.assertIn("listen=\\$SIM_W5_MANAGED_CONNECT", source)
        self.assertIn('echo "required_provider=guest-node-\\$i"', source)
        self.assertIn('/bin/linqu_gva_manager --bootstrap --node-id "\\$node"', source)
        self.assertIn(
            '--manager-region-size "\\$SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES"',
            source,
        )
        self.assertIn(
            'SIM_W5_MANAGED_BOOTSTRAP_GENERATION="${SIM_W5_MANAGED_BOOTSTRAP_GENERATION:-$SIM_W5_MANAGED_PROVIDER_INCARNATION_BASE}"',
            source,
        )
        self.assertIn(
            'SIM_W5_MANAGED_PROVIDER_LEASE_MS="${SIM_W5_MANAGED_PROVIDER_LEASE_MS:-120000}"',
            source,
        )
        self.assertIn(
            'echo "provider_lease_ms=\\$SIM_W5_MANAGED_PROVIDER_LEASE_MS"',
            source,
        )
        self.assertNotIn('echo "provider_lease_ms=120000"', source)
        self.assertIn(
            '--generation "\\$SIM_W5_MANAGED_BOOTSTRAP_GENERATION"', source
        )
        self.assertNotIn('--generation "\\$incarnation"', source)
        self.assertIn(
            "/bin/linqu_mem_service_provider_obmm serve-allocations", source
        )
        self.assertIn("allocation_policy=node-partitioned-kernel-probed", source)
        self.assertIn("SIM_W5_MANAGED_APERTURE_SIZE:-0x200000000", source)
        self.assertIn("SIM_W5_MANAGED_MAX_MAPPINGS:-8", source)
        self.assertIn("SIM_W5_MANAGED_MAX_MAPPINGS > 8", source)
        self.assertIn(
            "SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES:-67108864", source
        )
        self.assertIn(
            "obmm.mem_allocator_granu="
            "$SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES",
            source,
        )
        init_source = self.guest_init.read_text(encoding="utf-8")
        self.assertIn(
            'cmdline_get_value("obmm.mem_allocator_granu"',
            init_source,
        )
        self.assertIn('"mem_allocator_granu=%s"', init_source)
        self.assertIn("managed-model-provider-fingerprint", source)
        self.assertIn("managed-model-provider: .*completion=success", source)
        self.assertIn("w5_managed_request_cleanup", source)
        boundary_validation = source.split(
            "validate_w5_boundary_observation_summary() {", 1
        )[1].split("\nfile_size_bytes()", 1)[0]
        self.assertIn(
            'if [[ "$SIM_W5_MANAGED_SERVING" == "1" ]]; then\n    return 0',
            boundary_validation,
        )
        artifact_validation = source.split(
            "validate_w5_artifact_sizes() {", 1
        )[1].split("\nemit_w5_inference_run_report()", 1)[0]
        managed_skip = artifact_validation.index(
            'if [[ "$SIM_W5_MANAGED_SERVING" == "1" ]]'
        )
        legacy_store_check = artifact_validation.index('"memory_store_json"')
        self.assertLess(managed_skip, legacy_store_check)
        self.assertIn(
            "live_objects=0 backing_bytes=0 address_bytes=0 "
            "export_mappings=0 import_mappings=0",
            source,
        )

        rank_io = self.infer_source.parents[2] / "libs/lingqu_shmem_pto/w5_managed_rank_io.c"
        rank_io_source = rank_io.read_text(encoding="utf-8")
        self.assertIn("reference_hash = w5_managed_identity_hash(reference_key)",
                      rank_io_source)
        self.assertIn("allocation_hash = w5_managed_identity_hash(allocation_key)",
                      rank_io_source)

    def test_managed_llm_link_check_matches_production_sources(self):
        source = self.initramfs_builder.read_text(encoding="utf-8")
        start = source.index("  local llm_infer_pto_sources=(")
        end = source.index("  local common_mem_service_sources=(", start)
        link_sources = source[start:end]

        for variable in (
            "W5_MANAGED_OBJECT_GUEST_SRC",
            "W5_MANAGED_REQUEST_GUEST_SRC",
            "W5_MANAGED_RUNTIME_GUEST_SRC",
            "W5_MANAGED_SERVING_GUEST_SRC",
            "MEM_SERVICE_MAPPING_OWNER_SRC",
            "MEM_SERVICE_PROVIDER_OBMM_SRC",
        ):
            with self.subTest(variable=variable):
                self.assertIn(variable, link_sources)

    def test_guest_launcher_log_matching_does_not_require_ripgrep(self):
        source = self.guest_runner.read_text(encoding="utf-8")
        helpers = source.split("log_matches() {", 1)[1].split(
            "wait_for_log_pass_or_fail_since() {", 1
        )[0]
        helpers = "log_matches() {" + helpers

        self.assertNotRegex(source, r"(^|\s)rg(?:\s|$)")
        with tempfile.TemporaryDirectory() as temp_dir:
            log_file = Path(temp_dir) / "guest.log"
            log_file.write_bytes(
                b"booting\r\n[w4_guest] pass\r\n"
                b"[w4_guest] passobmm-worker generation=11 state=retired\r\n"
                + b"serial log padding\r\n" * 32768
            )
            result = subprocess.run(
                [
                    "/bin/zsh",
                    "-c",
                    helpers
                    + "\nlog_matches '^\\\\[w4_guest\\\\] pass' \"$1\"\n"
                    + "[[ $(log_match_count '^\\\\[w4_guest\\\\] pass' \"$1\") == 2 ]]\n"
                    + "wait_for_log_pattern \"$1\" 'pass' 1\n",
                    "log-matcher-test",
                    str(log_file),
                ],
                check=False,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env={"PATH": "/usr/bin:/bin"},
            )

        self.assertEqual(result.returncode, 0, result.stderr)

    def test_deepseek_runtime_input_uses_model_neutral_range_request(self):
        source = self.infer_source.read_text(encoding="utf-8")
        deepseek_branch = source.split(
            "if (is_deepseek_v4_flash_profile() &&", 1
        )[1].split("if (guest_decode_step > 0)", 1)[0]

        self.assertIn(
            "mem_service_range_flow_wait_runtime_input_view(\n"
            "                           &range_request,",
            deepseek_branch,
        )
        self.assertNotIn(
            "mem_service_obmm_service_v0_wait_runtime_range_input_view(",
            deepseek_branch,
        )

    def test_scheduler_enables_terminal_shortpath_from_request_policy(self):
        source = self.infer_source.read_text(encoding="utf-8")

        self.assertIn(
            "range_request.allow_terminal_shortpath =\n"
            "                qwen3_memory_decision_config.enabled &&",
            source,
        )
        self.assertIn(
            'strcmp(qwen3_memory_decision_config.shortpath_action,\n'
            '                       "jump-to-terminal") == 0;',
            source,
        )

    def test_three_node_assets_describe_one_consistent_topology(self):
        topology = (
            self.repo / "vendor" / "ub_topology_three_node_full_mesh.ini"
        ).read_text(encoding="utf-8")
        scenario = (
            self.repo / "scenarios" / "mvp_3host_single_domain.yaml"
        ).read_text(encoding="utf-8")

        self.assertEqual(topology.count('[node "'), 3)
        self.assertEqual(topology.count('[link "'), 3)
        self.assertIn("hosts: 3", scenario)
        self.assertIn("hosts: [0, 1, 2]", scenario)
        self.assertIn("pe_count: 3", scenario)

    def test_remote_obmm_activation_fails_closed_without_retry_fallback(self):
        source = self.mem_service_cluster_runtime.read_text(encoding="utf-8")
        self.assertIn("if (obmm_do_import", source)
        self.assertIn("activate_remote_failed owner=node%d", source)
        self.assertNotIn("remote_slot_import_retry", source)
        self.assertNotIn("remote_slot_activation_retry", source)
        self.assertIn("mem_service_cluster_runtime_pipeline_start_barrier", source)


if __name__ == "__main__":
    unittest.main()
