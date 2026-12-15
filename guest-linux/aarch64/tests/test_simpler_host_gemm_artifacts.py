import importlib.util
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[3]
PRODUCER = REPO_ROOT / "guest-linux/aarch64/scripts/prepare_simpler_host_artifacts.py"


def load_producer():
    spec = importlib.util.spec_from_file_location("prepare_simpler_host_artifacts", PRODUCER)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


class SimplerHostGemmArtifactsTest(unittest.TestCase):
    def assert_current_chip_tensor_kernel(self, kernel, tensor_names):
        self.assertIn('#include "tensor.h"', kernel)
        for name in tensor_names:
            self.assertIn(f"ChipTensor* {name}_tensor", kernel)
            self.assertIn(f"{name}_tensor->buffer.addr", kernel)
            self.assertIn(f"{name}_tensor->start_offset", kernel)

    def test_manifest_marks_current_simpler_capi_abi(self):
        producer = load_producer()
        self.assertEqual(producer.SIMPLER_CAPI_ABI_VERSION, 5)

    def test_manifest_records_host_toolchain_fingerprint(self):
        source = PRODUCER.read_text()
        self.assertIn('"host_toolchain": toolchain_fingerprint', source)

    def test_host_toolchain_change_invalidates_simpler_runtime_cache(self):
        producer = load_producer()
        with tempfile.TemporaryDirectory() as temp_dir:
            simpler_root = Path(temp_dir)
            cache = simpler_root / "build/cache"
            library = simpler_root / "build/lib"
            cache.mkdir(parents=True)
            library.mkdir(parents=True)
            (cache / "stale").write_text("old")
            (library / "stale.so").write_text("old")

            changed = producer.invalidate_stale_host_toolchain_cache(
                simpler_root,
                {"compiler": "/toolchains/gcc-15", "version": "15.3.0"},
            )

            self.assertTrue(changed)
            self.assertFalse(cache.exists())
            self.assertFalse(library.exists())
            self.assertFalse(
                producer.invalidate_stale_host_toolchain_cache(
                    simpler_root,
                    {"compiler": "/toolchains/gcc-15", "version": "15.3.0"},
                )
            )

    def test_artifact_lock_does_not_dirty_simpler_root(self):
        producer = load_producer()
        with tempfile.TemporaryDirectory() as temp_dir:
            simpler_root = Path(temp_dir)

            with producer.artifact_build_lock(simpler_root):
                lock = simpler_root / "build" / producer.HOST_ARTIFACT_LOCK
                self.assertTrue(lock.is_file())

            self.assertFalse(
                (simpler_root / producer.HOST_ARTIFACT_LOCK).exists()
            )

    def test_reuse_manifest_rejects_stale_simpler_capi_abi(self):
        producer = load_producer()
        with tempfile.TemporaryDirectory() as temp_dir:
            manifest_path = Path(temp_dir) / "manifest.json"
            manifest_path.write_text(
                '{"simpler_capi_abi_version": 2, "simpler_runtime": {}}'
            )
            with self.assertRaisesRegex(SystemExit, "stale simpler C API ABI"):
                producer.load_reuse_runtime_manifest(manifest_path)

    def test_reuse_manifest_requires_aicore_tls_policy(self):
        producer = load_producer()
        with tempfile.TemporaryDirectory() as temp_dir:
            manifest_path = Path(temp_dir) / "manifest.json"
            manifest_path.write_text(
                '{"simpler_capi_abi_version": 5, "simpler_runtime": {}}'
            )
            with self.assertRaisesRegex(SystemExit, "no AICore TLS policy"):
                producer.load_reuse_runtime_manifest(manifest_path)

    def test_aicore_tls_adapter_is_owned_by_artifact_producer(self):
        producer = load_producer()

        class RuntimeCompiler:
            def __init__(self):
                self.calls = []

            def compile(self, target, include_dirs, source_dirs, **kwargs):
                self.calls.append((target, include_dirs, source_dirs, kwargs))
                return target

        class RuntimeBuilder:
            def __init__(self, compiler):
                self._runtime_compiler = compiler

        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            kernel = root / "simpler/src/a2a3/platform/sim/aicore/kernel.cpp"
            kernel.parent.mkdir(parents=True)
            kernel.write_text("pthread_key_create(&key, nullptr);\n")
            compiler = RuntimeCompiler()
            builder = RuntimeBuilder(compiler)

            policy = producer.configure_sim_aicore_tls_adapter(
                builder, root / "build", root / "simpler", "a2a3sim"
            )
            result = builder._runtime_compiler.compile(
                "aicore",
                ["include"],
                ["source"],
                cmake_defines={"EXISTING": "value"},
            )

            self.assertEqual(policy, "ub-sim-adapter-v1")
            self.assertEqual(result, "aicore")
            target, _, sources, kwargs = compiler.calls[-1]
            self.assertEqual(target, "aicore")
            self.assertEqual(kwargs["cmake_defines"]["EXISTING"], "value")
            self.assertIn("-include", kwargs["cmake_defines"]["CMAKE_CXX_FLAGS"])
            adapter_dir = root / "build/sim_aicore_tls_adapter"
            self.assertIn(str(adapter_dir), sources)
            self.assertIn(
                "#define pthread_key_create ub_sim_pthread_key_create",
                (adapter_dir / "sim_aicore_tls_adapter.h").read_text(),
            )
            adapter_source = (
                adapter_dir / "sim_aicore_tls_adapter.cpp"
            ).read_text()
            self.assertIn("pthread_key_delete", adapter_source)
            self.assertIn("__attribute__((destructor))", adapter_source)

    def test_aicore_tls_adapter_defers_to_simpler_cleanup(self):
        producer = load_producer()

        class RuntimeBuilder:
            def __init__(self):
                self._runtime_compiler = object()

        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            kernel = root / "simpler/src/a5/platform/sim/aicore/kernel.cpp"
            kernel.parent.mkdir(parents=True)
            kernel.write_text(
                "void delete_tls_keys() { pthread_key_delete(key); }\n"
            )
            builder = RuntimeBuilder()

            policy = producer.configure_sim_aicore_tls_adapter(
                builder, root / "build", root / "simpler", "a5sim"
            )

            self.assertEqual(policy, "simpler-native")
            self.assertIs(type(builder._runtime_compiler), object)

    def test_aicore_tls_adapter_compiles_as_shared_object(self):
        producer = load_producer()
        compiler = shutil.which("c++")
        if compiler is None:
            self.skipTest("C++ compiler is unavailable")

        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source_dir, header = producer.write_sim_aicore_tls_adapter(root)
            probe = root / "probe.cpp"
            probe.write_text(
                '#include <pthread.h>\n'
                'extern "C" int create_probe_key() {\n'
                '  pthread_key_t key;\n'
                '  return pthread_key_create(&key, nullptr);\n'
                '}\n'
            )
            output = root / "probe.so"

            subprocess.run(
                [
                    compiler,
                    "-std=c++17",
                    "-shared",
                    "-fPIC",
                    "-include",
                    str(header),
                    str(source_dir / "sim_aicore_tls_adapter.cpp"),
                    str(probe),
                    "-o",
                    str(output),
                ],
                check=True,
                capture_output=True,
                text=True,
            )

            self.assertTrue(output.is_file())

    def test_reuse_manifest_does_not_rebuild_runtime_binaries(self):
        producer = load_producer()

        class RuntimeBuilder:
            def get_binaries(self, *_args, **_kwargs):
                self.fail("runtime binaries must be reused")

            def build(self, *_args, **_kwargs):
                self.fail("runtime binaries must be reused")

            def fail(self, message):
                raise AssertionError(message)

        binaries = producer.runtime_binaries_for_manifest(
            RuntimeBuilder(),
            "setup",
            "host_build_graph",
            Path("unused"),
            {"host_runtime_library": {}},
        )

        self.assertEqual(binaries, (None, None, None, None, None))

    def test_atomic_output_replaces_existing_file(self):
        producer = load_producer()
        with tempfile.TemporaryDirectory() as temp_dir:
            output = Path(temp_dir) / "runtime.bin"
            output.write_bytes(b"old")

            producer.atomic_write_bytes(output, b"new")

            self.assertEqual(output.read_bytes(), b"new")
            self.assertEqual(list(output.parent.glob(".*.tmp")), [])

    def test_producer_uses_simpler_runtime_incore_include_contract(self):
        source = PRODUCER.read_text()
        self.assertIn(
            "kernel_compiler.get_orchestration_include_dirs", source
        )
        self.assertIn("extra_include_dirs=incore_include_dirs", source)

    def test_static_libgcc_wrapper_is_owned_by_artifact_producer(self):
        producer = load_producer()

        class Toolchain:
            cxx_path = ""

        class Compiler:
            gxx15 = Toolchain()

        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            compiler_path = root / "g++-15"
            compiler_path.write_text("#!/bin/sh\nexit 0\n")
            compiler_path.chmod(0o755)
            compiler = Compiler()
            compiler.gxx15.cxx_path = str(compiler_path)

            wrapper = producer.configure_sim_kernel_libgcc(
                compiler, root / "build", "static"
            )

            self.assertIsNotNone(wrapper)
            wrapper_text = wrapper.read_text()
            self.assertIn(str(compiler_path), wrapper_text)
            self.assertIn("-static-libgcc", wrapper_text)
            self.assertIn("-static-libstdc++", wrapper_text)
            self.assertEqual(compiler.gxx15.cxx_path, str(wrapper))

    def test_deepseek_sim_kernel_arithmetic_is_profile_scoped(self):
        producer = load_producer()

        class Toolchain:
            cxx_path = "g++-15"
            is_host = True

            def get_compile_flags(self, core_type=""):
                return ["-O2", f"-D{core_type}"]

        class Compiler:
            def __init__(self):
                self.gxx15 = Toolchain()

        deepseek = Compiler()
        producer.configure_deepseek_sim_kernel_arithmetic(
            deepseek, "host_deepseek_v4_flash_range", "a5sim"
        )
        self.assertEqual(deepseek.gxx15.cxx_path, "g++-15")
        self.assertTrue(deepseek.gxx15.is_host)
        self.assertEqual(
            deepseek.gxx15.get_compile_flags(core_type="aiv"),
            ["-O2", "-Daiv", "-O3", "-ffast-math", "-fno-finite-math-only"],
        )
        for profile, platform in [
            ("host_qwen3_range", "a5sim"),
            ("host_deepseek_v4_flash_range", "a5"),
        ]:
            compiler = Compiler()
            producer.configure_deepseek_sim_kernel_arithmetic(
                compiler, profile, platform
            )
            self.assertIsInstance(compiler.gxx15, Toolchain)
            self.assertEqual(compiler.gxx15.get_compile_flags(), ["-O2", "-D"])

    def test_sim_kernel_compiler_resolves_prepared_user_toolchain(self):
        producer = load_producer()
        with tempfile.TemporaryDirectory() as temp_dir:
            home = Path(temp_dir)
            compiler = home / ".local/bin/g++-15"
            compiler.parent.mkdir(parents=True)
            compiler.write_text("#!/bin/sh\nexit 0\n")
            compiler.chmod(0o755)

            with mock.patch.object(producer.shutil, "which", return_value=None), mock.patch.object(
                producer.Path, "home", return_value=home
            ):
                resolved = producer.resolve_sim_kernel_compiler("g++-15")

            self.assertEqual(resolved, compiler)

    def test_shared_libgcc_mode_preserves_simpler_toolchain(self):
        producer = load_producer()

        class Toolchain:
            cxx_path = "g++-15"

        class Compiler:
            gxx15 = Toolchain()

        compiler = Compiler()
        wrapper = producer.configure_sim_kernel_libgcc(
            compiler, Path("unused"), "shared"
        )

        self.assertIsNone(wrapper)
        self.assertEqual(compiler.gxx15.cxx_path, "g++-15")

    def test_producer_exposes_sim_kernel_libgcc_cli(self):
        source = PRODUCER.read_text()
        self.assertIn('"--sim-kernel-libgcc"', source)
        self.assertIn('choices=("static", "shared")', source)
        self.assertIn('default="static"', source)

    def test_producer_exposes_test_only_ub_gm_access_fault_cli(self):
        source = PRODUCER.read_text()
        self.assertIn('"--ub-gm-access-fault"', source)
        self.assertIn(
            'choices=("none", "tstore-on-read", "tload-on-write")',
            source,
        )
        self.assertIn('manifest["ub_gm_access_fault"]', source)

    def test_producer_exposes_pipeline_double_vector_program(self):
        source = PRODUCER.read_text()

        self.assertIn('"--host-vector-program"', source)
        self.assertIn('choices=("quadratic", "pipeline_double")', source)
        self.assertIn('manifest["host_vector_program"]', source)

    def test_pipeline_double_orchestration_submits_one_external_add(self):
        producer = load_producer()
        with tempfile.TemporaryDirectory() as temp_dir:
            orchestration = producer.write_pipeline_double_vector_orchestration(
                Path(temp_dir)
            ).read_text()

        self.assertIn("expected_arg_count = 3", orchestration)
        self.assertIn("task_args.add_input(a);", orchestration)
        self.assertIn("task_args.add_input(b);", orchestration)
        self.assertIn("task_args.add_output(f);", orchestration)
        self.assertEqual(orchestration.count("rt_submit_aiv_task("), 1)
        self.assertIn("rt_submit_aiv_task(FUNC_ADD, task_args);", orchestration)
        self.assertNotIn("FUNC_ADD_SCALAR", orchestration)
        self.assertNotIn("FUNC_MUL", orchestration)

    def test_quadratic_orchestration_cli_uses_repository_owned_source(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            example = root / "tests/st/a2a3/host_build_graph/vector_example"
            orch = example / load_producer().PROFILE_SPECS["host_vector"].orch_source
            orch.parent.mkdir(parents=True)
            orch.write_text("// Discovery fixture only; --describe performs no build.\n")
            header = root / "include/pto/pto-inst.hpp"
            header.parent.mkdir(parents=True)
            header.write_text("// Discovery fixture only.\n")
            completed = subprocess.run(
                [sys.executable, str(PRODUCER), "--profile", "host_vector",
                 "--simpler-root", str(root), "--pto-isa-root", str(root),
                 "--output-dir", str(root / "unused-output"), "--describe"],
                capture_output=True, text=True,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            self.assertFalse((root / "unused-output").exists())
        self.assertEqual(json.loads(completed.stdout)["orchestration"],
                         "generated://host_vector_quadratic_orch.cpp")
        self.assertIn("write_quadratic_vector_orchestration(build_dir, vector_layout)",
                      PRODUCER.read_text())

    def test_quadratic_orchestration_rejects_invalid_storage_extent(self):
        producer = load_producer()
        with tempfile.TemporaryDirectory() as temp_dir:
            for logical, storage in ((0, 0), (16, 15), (1, 1 << 32), (True, 64)):
                with self.subTest(logical=logical, storage=storage):
                    with self.assertRaisesRegex(ValueError, "positive and fit u32"):
                        producer.write_quadratic_vector_orchestration(
                            Path(temp_dir), {"logical_elements": logical,
                                             "storage_elements": storage})
            self.assertEqual(list(Path(temp_dir).iterdir()), [])

    def test_quadratic_orchestration_executes_full_extent_graph_contract(self):
        compiler = shutil.which("c++")
        if compiler is None:
            self.skipTest("a native C++ compiler is required for the metadata-only fixture")
        producer = load_producer()
        fixture = Path(__file__).with_name("simpler_vector_orchestration_golden.h")
        profiles = (("cross-page", 1, 64, 1, 64), ("nd", 128, 128, 128, 128),
                    ("tail", 128, 127, 128, 128), ("nd-strided", 3, 5, 4, 8),
                    ("dn", 3, 5, 8, 8), ("nz", 16, 8, 16, 8))
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            shutil.copyfile(fixture, root / "pto_orchestration_api.h")
            for profile, rows, cols, tile_rows, tile_cols in profiles:
                with self.subTest(profile=profile):
                    layout = producer.vector_layout_contract(
                        profile, rows, cols, tile_rows, tile_cols)
                    source = producer.write_quadratic_vector_orchestration(root, layout)
                    binary = root / "quadratic-golden"
                    command = [compiler, "-std=c++20", "-Wall", "-Wextra", "-Werror",
                               str(source), "-o", str(binary)]
                    subprocess.run(command, capture_output=True, text=True, check=True)
                    run_args = [str(binary), str(rows), str(cols),
                                str(layout["storage_elements"])]
                    result = subprocess.run(run_args, capture_output=True, text=True)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn("positive=3 negative=8", result.stdout)
                    if profile == "nd":
                        source.write_text(source.read_text().replace(
                            "inter_shapes[1] = {kStorageElements}",
                            "inter_shapes[1] = {a.shapes[0]}; (void)kStorageElements"))
                        subprocess.run(command, capture_output=True, text=True, check=True)
                        old = subprocess.run(run_args, cwd=root, capture_output=True, text=True)
                        self.assertNotEqual(old.returncode, 0)
                        self.assertIn("args.output.numel()", old.stderr)

    def test_pipeline_double_program_rejects_non_vector_profile(self):
        completed = subprocess.run(
            [
                "python3",
                str(PRODUCER),
                "--profile",
                "host_gemm",
                "--host-vector-program",
                "pipeline_double",
                "--output-dir",
                "/tmp/unused-host-gemm-output",
                "--describe",
            ],
            capture_output=True,
            text=True,
        )

        self.assertEqual(completed.returncode, 1)
        self.assertIn("only supported for --profile host_vector", completed.stderr)

    def test_standard_profiles_use_exported_orchestration_entry(self):
        producer = load_producer()
        vector = producer.PROFILE_SPECS["host_vector"]
        matmul = producer.PROFILE_SPECS["host_matmul"]
        self.assertEqual(vector.orch_function, "aicpu_orchestration_entry")
        self.assertEqual(matmul.orch_function, "aicpu_orchestration_entry")
        self.assertEqual(len(vector.args_template), 3)
        self.assertEqual(len(matmul.args_template), 4)

    def test_generated_vector_kernels_use_current_chip_tensor_abi(self):
        producer = load_producer()
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            add = producer.write_vector_kernel_source(root, 0, 32, 32).read_text()
            add_scalar = producer.write_vector_kernel_source(
                root, 1, 32, 32
            ).read_text()

        self.assertIn('#include "tensor.h"', add)
        self.assertIn("ChipTensor* src0_tensor", add)
        self.assertIn("ChipTensor* src1_tensor", add)
        self.assertIn("ChipTensor* out_tensor", add)
        self.assertIn("converter.u64 = args[2]", add_scalar)
        self.assertNotIn("int size =", add)
        self.assertNotIn("int size =", add_scalar)

    def test_generated_vector_access_faults_preserve_signature_and_misuse_binding(self):
        producer = load_producer()
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            tstore = producer.write_vector_kernel_source(
                root, 0, 32, 32, "tstore-on-read"
            ).read_text()
            tload = producer.write_vector_kernel_source(
                root, 2, 32, 32, "tload-on-write"
            ).read_text()

        for source in (tstore, tload):
            self.assertIn("ChipTensor* src0_tensor", source)
            self.assertIn("ChipTensor* src1_tensor", source)
            self.assertIn("ChipTensor* out_tensor", source)
        self.assertIn("TSTORE(src0Global, dstTile);", tstore)
        self.assertNotIn("TSTORE(dstGlobal, dstTile);", tstore)
        self.assertLess(
            tload.index("TLOAD(dstTile, dstGlobal);"),
            tload.index("TLOAD(src0Tile, src0Global);"),
        )
        self.assertIn("TSTORE(dstGlobal, dstTile);", tload)

    def test_generated_vector_rejects_unknown_access_fault(self):
        producer = load_producer()
        with tempfile.TemporaryDirectory() as temp_dir:
            with self.assertRaisesRegex(ValueError, "unsupported UB_GM access fault"):
                producer.write_vector_kernel_source(
                    Path(temp_dir), 0, 32, 32, "unknown"
                )

    def test_managed_access_fault_kernels_bind_exact_requests_and_keep_normal_path(self):
        producer = load_producer()
        self.assertIsNone(producer.managed_access_fault_contract(0))
        self.assertEqual(producer.managed_access_fault_contract(277),
                         {"tstore_request": 277, "tload_request": 278})
        for invalid in (-1, (1 << 64) - 1, 1 << 64, True):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                producer.managed_access_fault_contract(invalid)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for func_id, request, fault in ((0, 277, "TSTORE(src0Global, dstTile);"),
                                            (2, 278, "TLOAD(dstTile, dstGlobal);")):
                source = producer.write_vector_kernel_source(root, func_id, 1, 64,
                    managed_fault_request_id=277).read_text()
                self.assertIn(f"access_context->request_id == {request}ULL", source)
                self.assertIn("pto::cpu::ub_gm::currentRunContext()", source)
                self.assertIn(fault, source)
                self.assertIn("TSTORE(dstGlobal, dstTile);", source)
                self.assertNotIn("static uint", source)
            normal = producer.write_vector_kernel_source(root, 0, 1, 64).read_text()
            self.assertNotIn("access_context", normal)
            with self.assertRaises(ValueError):
                producer.write_vector_kernel_source(root, 0, 1, 64, "tstore-on-read",
                                                   managed_fault_request_id=277)

    def test_managed_access_fault_cli_rejects_invalid_id_or_program_before_build(self):
        producer = load_producer()
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "must-not-build"
            command = [sys.executable, str(PRODUCER), "--profile", "host_vector",
                       "--output-dir", str(output), "--describe"]
            for args in (("--managed-access-fault-request-id", "-1"),
                         ("--managed-access-fault-request-id", str((1 << 64) - 1)),
                         ("--managed-access-fault-request-id", "277", "--host-vector-program", "pipeline_double"),
                         ("--managed-access-fault-request-id", "277", "--ub-gm-access-fault", "tstore-on-read")):
                with self.subTest(args=args):
                    result = subprocess.run(command + list(args), capture_output=True, text=True)
                    self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                    self.assertIn("managed access fault", result.stderr)
            self.assertFalse(output.exists())
            spec = producer.PROFILE_SPECS["host_vector"]
            simpler = Path(directory) / "simpler"
            source = simpler / "examples/a2a3/host_build_graph" / spec.example / spec.orch_source
            source.parent.mkdir(parents=True)
            source.write_text("// describe-only fixture\n")
            pto = Path(directory) / "pto-isa"
            header = pto / "include/pto/pto-inst.hpp"
            header.parent.mkdir(parents=True)
            header.write_text("// describe-only fixture\n")
            result = subprocess.run(command + ["--managed-access-fault-request-id", "277",
                "--simpler-root", str(simpler), "--pto-isa-root", str(pto)],
                capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(json.loads(result.stdout)["managed_access_fault"],
                             {"tstore_request": 277, "tload_request": 278})
            self.assertFalse(output.exists())

    def test_generated_vector_kernels_cover_strided_dn_and_nz_layouts(self):
        producer = load_producer()
        cases = (
            (
                "nd-strided",
                (3, 5, 4, 8),
                "Stride<24, 24, 24, 8, 1>",
                "Layout::ND",
                "BLayout::RowMajor",
                21,
                [(0, 5), (8, 5), (16, 5)],
            ),
            (
                "dn",
                (3, 5, 8, 8),
                "Stride<15, 15, 15, 1, 3>",
                "Layout::DN",
                "BLayout::RowMajor",
                15,
                [(0, 15)],
            ),
            (
                "nz",
                (16, 8, 16, 8),
                "Stride<128, 128, 128, 8, 1>",
                "Layout::NZ",
                "BLayout::RowMajor",
                128,
                [(0, 128)],
            ),
        )
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            for (
                profile,
                geometry,
                stride_text,
                global_layout,
                tile_layout,
                storage_elements,
                expected_fragments,
            ) in cases:
                global_rows, global_cols, tile_rows, tile_cols = geometry
                source = producer.write_vector_kernel_source(
                    root,
                    0,
                    tile_rows,
                    tile_cols,
                    global_rows=global_rows,
                    global_cols=global_cols,
                    layout_profile=profile,
                ).read_text()
                contract = producer.vector_layout_contract(
                    profile,
                    global_rows,
                    global_cols,
                    tile_rows,
                    tile_cols,
                )

                self.assertIn(stride_text, source)
                self.assertIn(global_layout, source)
                self.assertIn(tile_layout, source)
                self.assertEqual(contract["rank"], 5)
                self.assertEqual(contract["compute_tile_layout"], "RowMajor")
                self.assertEqual(contract["storage_elements"], storage_elements)
                self.assertEqual(
                    [
                        (item["element_offset"], item["element_count"])
                        for item in contract["fragments"]
                    ],
                    expected_fragments,
                )

    def test_generated_vector_rejects_wrong_p4i_layout_geometry(self):
        producer = load_producer()
        with tempfile.TemporaryDirectory() as temp_dir:
            with self.assertRaisesRegex(ValueError, "global 3x5 and tile 4x8"):
                producer.write_vector_kernel_source(
                    Path(temp_dir),
                    0,
                    8,
                    8,
                    global_rows=3,
                    global_cols=5,
                    layout_profile="nd-strided",
                )

    def test_artifact_generator_cli_lists_p4i_layout_profiles(self):
        result = subprocess.run(
            [sys.executable, str(PRODUCER), "--help"],
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )

        self.assertIn("nd-strided", result.stdout)
        self.assertIn("dn", result.stdout)
        self.assertIn("nz", result.stdout)

    def test_profile_is_pure_gemm_with_explicit_geometry(self):
        producer = load_producer()
        profile = producer.PROFILE_SPECS["host_gemm"]
        self.assertEqual(profile.orch_function, "build_gemm_graph")
        self.assertEqual(profile.callable_hint, "host_gemm")
        self.assertEqual([arg["name"] for arg in profile.args_template], ["a", "b", "c", "m", "k", "n"])

    def test_generated_kernel_tiles_and_accumulates_k_dimension(self):
        producer = load_producer()
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            orchestration = producer.write_host_gemm_orchestration(root, 128, 256, 384)
            kernel = producer.write_host_gemm_kernel(root, 128, 256, 384)
            orchestration_text = orchestration.read_text()
            kernel_text = kernel.read_text()

        self.assertIn("kM = 128", orchestration_text)
        self.assertIn("kK = 256", orchestration_text)
        self.assertIn("kN = 384", orchestration_text)
        self.assertIn("orch_args.tensor(0)", orchestration_text)
        self.assertNotIn("CompatChipStorageTaskArgs", orchestration_text)
        self.assertIn("aicpu_orchestration_config", orchestration_text)
        self.assertIn("rt_submit_aic_task", orchestration_text)
        self.assertNotIn("OrchestrationRuntime", orchestration_text)
        self.assertNotIn("device_malloc", orchestration_text)
        self.assertIn("for (int k0 = 0; k0 < K; k0 += TileK)", kernel_text)
        self.assertIn("TMATMUL(c_tile", kernel_text)
        self.assertIn("TMATMUL_ACC(c_tile", kernel_text)
        self.assertNotIn("TLOG", kernel_text)
        self.assertNotIn("TEXP", kernel_text)
        self.assert_current_chip_tensor_kernel(kernel_text, ("a", "b", "c"))

    def test_quantized_profile_has_distinct_callable_and_integer_types(self):
        producer = load_producer()
        profile = producer.PROFILE_SPECS["host_quantized_gemm"]
        self.assertEqual(profile.orch_function, "build_quantized_gemm_graph")
        self.assertEqual(profile.callable_hint, "host_quantized_gemm")

        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            orchestration = producer.write_host_quantized_gemm_orchestration(
                root, 128, 256, 384
            )
            kernel = producer.write_host_quantized_gemm_kernel(root, 128, 256, 384)
            orchestration_text = orchestration.read_text()
            kernel_text = kernel.read_text()

        self.assertIn("build_quantized_gemm_graph", orchestration_text)
        self.assertIn("expected_arg_count = 6", orchestration_text)
        self.assertIn("task_args.add_output(c)", orchestration_text)
        self.assertIn("rt_submit_aic_task", orchestration_text)
        self.assertNotIn("CompatChipStorageTaskArgs", orchestration_text)
        self.assertIn("TileLeft<int8_t", kernel_text)
        self.assertIn("TileRight<int8_t", kernel_text)
        self.assertIn("TileAcc<int32_t", kernel_text)
        self.assertIn("TMATMUL_ACC(c_tile", kernel_text)
        self.assert_current_chip_tensor_kernel(kernel_text, ("a", "b", "c"))

    def test_fp32_profile_uses_float_inputs_and_distinct_callable(self):
        producer = load_producer()
        profile = producer.PROFILE_SPECS["host_fp32_gemm"]
        self.assertEqual(profile.orch_function, "build_fp32_gemm_graph")
        self.assertEqual(profile.callable_hint, "host_fp32_gemm")

        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            orchestration = producer.write_host_fp32_gemm_orchestration(
                root, 128, 256, 128
            )
            kernel = producer.write_host_fp32_gemm_kernel(root, 128, 256, 128)
            orchestration_text = orchestration.read_text()
            kernel_text = kernel.read_text()

        self.assertIn("build_fp32_gemm_graph", orchestration_text)
        self.assertIn("expected_arg_count = 6", orchestration_text)
        self.assertIn("rt_submit_aic_task", orchestration_text)
        self.assertIn("TileLeft<float", kernel_text)
        self.assertIn("TileRight<float", kernel_text)
        self.assertIn("TileAcc<float", kernel_text)
        self.assertIn("TMATMUL_ACC(c_tile", kernel_text)
        self.assert_current_chip_tensor_kernel(kernel_text, ("a", "b", "c"))

    def test_fp8_profile_uses_mx_scales_and_a5_types(self):
        producer = load_producer()
        profile = producer.PROFILE_SPECS["host_fp8_gemm"]
        self.assertEqual(profile.orch_function, "build_fp8_gemm_graph")
        self.assertEqual(profile.callable_hint, "host_fp8_gemm")
        self.assertEqual(
            [arg["name"] for arg in profile.args_template[:5]],
            [
                "activation_fp8",
                "weight_fp8",
                "activation_scale_ue8m0",
                "weight_scale_ue8m0",
                "output_fp32",
            ],
        )

        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            orchestration = producer.write_host_fp8_gemm_orchestration(
                root, 128, 128, 128
            ).read_text()
            kernel = producer.write_host_fp8_gemm_kernel(
                root, 128, 128, 128
            ).read_text()

        self.assertIn("expected 5 tensor args and 3 scalar args", orchestration)
        self.assertIn("expected_arg_count = 8", orchestration)
        self.assertIn("rt_submit_aic_task", orchestration)
        self.assertIn("float8_e4m3_t", kernel)
        self.assertIn("float8_e8m0_t", kernel)
        self.assertIn("TileLeftScale<float8_e8m0_t", kernel)
        self.assertIn("TileRightScale<float8_e8m0_t", kernel)
        self.assertIn("TMATMUL_MX", kernel)
        self.assertNotIn("TMATMUL_ACC", kernel)
        self.assert_current_chip_tensor_kernel(
            kernel,
            (
                "activation",
                "weight",
                "activation_scale",
                "weight_scale",
                "output",
            ),
        )

    def test_fp4_profile_lowers_packed_e2m1_to_full_k_mx_tiles(self):
        producer = load_producer()
        profile = producer.PROFILE_SPECS["host_fp4_gemm"]
        self.assertEqual(profile.profile, "HostFp4Gemm")
        self.assertEqual(profile.orch_function, "build_fp4_gemm_graph")
        self.assertEqual(profile.callable_hint, "host_fp4_gemm")

        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            orchestration = producer.write_host_fp4_gemm_orchestration(
                root, 128, 4096, 128
            ).read_text()
            kernel = producer.write_host_fp4_gemm_kernel(
                root, 128, 4096, 128
            ).read_text()

        self.assertIn("build_fp4_gemm_graph", orchestration)
        self.assertIn("kM = 128", orchestration)
        self.assertIn("kK = 4096", orchestration)
        self.assertIn("float8_e4m3_t", kernel)
        self.assertIn("FullScaleK = K / 32", kernel)
        self.assertIn("for (int k0 = 0; k0 < K; k0 += TileK)", kernel)
        self.assertIn("TMATMUL_MX(c_tile, c_tile", kernel)
        self.assertNotIn("float4_e2m1x2_t", kernel)
        self.assert_current_chip_tensor_kernel(
            kernel,
            (
                "activation",
                "weight",
                "activation_scale",
                "weight_scale",
                "output",
            ),
        )

    def test_q8_block_dot_profile_uses_partial_shape_int8_gemv(self):
        producer = load_producer()
        profile = producer.PROFILE_SPECS["host_q8_block_dot"]
        self.assertEqual(profile.orch_function, "build_q8_block_dot_graph")
        self.assertEqual(profile.callable_hint, "host_q8_block_dot")

        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            orchestration = producer.write_host_q8_block_dot_orchestration(root, 128, 1024)
            kernel = producer.write_host_q8_block_dot_kernel(root, 1024)
            orchestration_text = orchestration.read_text()
            kernel_text = kernel.read_text()

        self.assertIn("kBlocks = 128", orchestration_text)
        self.assertIn("kK = 32", orchestration_text)
        self.assertIn("kN = 1024", orchestration_text)
        self.assertIn("orch_args.scalar(0)", orchestration_text)
        self.assertNotIn("CompatChipStorageTaskArgs", orchestration_text)
        self.assertIn("expected_arg_count = 6", orchestration_text)
        self.assertIn("rt_submit_aic_task", orchestration_text)
        self.assertIn("TileLeft<int8_t, 16, K, 1, K>", kernel_text)
        self.assertIn("TileRight<int8_t, K, TileN, K, TileN>", kernel_text)
        self.assertIn("TileAcc<int32_t, 16, TileN, 1, TileN>", kernel_text)
        self.assertIn("TGEMV(tile_c", kernel_text)
        self.assertIn("block * K * N", kernel_text)
        self.assertNotIn("TMATMUL_ACC", kernel_text)
        self.assert_current_chip_tensor_kernel(
            kernel_text, ("activation", "weight", "output")
        )

    def test_engram_orchestration_uses_current_simpler_task_args(self):
        producer = load_producer()
        self.assertEqual(
            producer.PROFILE_SPECS["host_engram_context"].args_template[4]["kind"],
            "inout",
        )
        with tempfile.TemporaryDirectory() as temp_dir:
            orchestration = producer.write_host_engram_context_orchestration(
                Path(temp_dir)
            ).read_text()

        self.assertIn("orch_args.tensor(0)", orchestration)
        self.assertIn("orch_args.scalar(0)", orchestration)
        self.assertIn("expected_arg_count = 12", orchestration)
        self.assertIn("get_tensor_data<float>", orchestration)
        self.assertIn("set_tensor_data(output", orchestration)
        self.assertIn("rt_submit_aiv_task", orchestration)
        self.assertNotIn("CompatChipStorageTaskArgs", orchestration)
        self.assertNotIn("OrchestrationRuntime", orchestration)

    def test_batched_matmul_uses_current_simpler_task_graph(self):
        producer = load_producer()
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            orchestration = producer.write_batched_matmul_orchestration(
                root, 4
            ).read_text()
            kernels = [
                producer.write_batched_matmul_kernel_source(root, func_id, 4)
                .read_text()
                for func_id in range(3)
            ]

        self.assertIn("expected_arg_count = 10", orchestration)
        self.assertIn("aicpu_orchestration_entry", orchestration)
        self.assertIn("TensorCreateInfo b_info", orchestration)
        self.assertIn("rt_submit_aiv_task", orchestration)
        self.assertIn("rt_submit_aic_task", orchestration)
        self.assertNotIn("OrchestrationRuntime", orchestration)
        self.assertNotIn("device_malloc", orchestration)
        self.assertNotIn("add_successor", orchestration)
        self.assert_current_chip_tensor_kernel(kernels[0], ("src", "out"))
        self.assert_current_chip_tensor_kernel(
            kernels[1], ("src0", "src1", "out")
        )
        self.assert_current_chip_tensor_kernel(
            kernels[2], ("src0", "src1", "out")
        )

    def test_deepseek_vector_profile_uses_a5_kernel_dispatch(self):
        producer = load_producer()
        profile = producer.PROFILE_SPECS["host_deepseek_vector"]
        self.assertEqual(profile.profile, "HostVector")
        self.assertEqual(profile.orch_function, "build_deepseek_vector_graph")
        self.assertEqual(profile.callable_hint, "host_deepseek_vector")
        self.assertEqual(len(profile.args_template), 15)

        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            orchestration = producer.write_host_deepseek_vector_orchestration(
                root
            ).read_text()
            kernel = producer.write_host_deepseek_vector_kernel(root).read_text()

        self.assertIn("expected 4 tensor args and 11 scalar args", orchestration)
        self.assertIn("expected_arg_count = 15", orchestration)
        self.assertIn("rt_submit_aiv_task", orchestration)
        self.assertIn("orch_args.tensor(3)", orchestration)
        self.assertIn("orch_args.scalar(index)", orchestration)
        self.assertNotIn("CompatChipStorageTaskArgs", orchestration)
        for operation in (
            "RMS_NORM",
            "HC_SPLIT",
            "HC_WEIGHTED_SUM",
            "HC_POST",
            "ROPE",
            "KV_FP8_ROUNDTRIP",
            "SINK_ATTENTION",
            "INDEXER_QAT",
            "SCALE",
            "SWIGLU",
            "ADD",
            "ROUTER",
            "TOP_K",
            "HC_HEAD_WEIGHTS",
            "COMPRESSOR_POOL",
        ):
            self.assertIn(operation, kernel)
        self.assertIn("round_bf16", kernel)
        self.assertIn("float scores[1024]", kernel)
        self.assertNotIn("reference", kernel.lower())
        self.assertNotIn("fallback", kernel.lower())
        self.assert_current_chip_tensor_kernel(
            kernel, ("input0", "input1", "input2", "output")
        )


if __name__ == "__main__":
    unittest.main()
