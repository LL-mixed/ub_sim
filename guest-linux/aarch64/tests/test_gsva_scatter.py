"""Exercise the actual QEMU translation functions with synthetic page tables."""

import pathlib
import shutil
import subprocess
import tempfile
import unittest


HERE = pathlib.Path(__file__).resolve().parent
UB = HERE.parents[2] / "vendor/qemu_8.2.0_ub/hw/ub"


def translation_function(source_file, name):
    source = (UB / source_file).read_text()
    start = source.index(f"int {name}(")
    return source[start:source.index("\n}", start) + 2]


class GsvaScatterTests(unittest.TestCase):
    def test_scattered_home_and_legacy_window(self):
        compiler = shutil.which("cc")
        if not compiler:
            self.skipTest("requires a C compiler")

        fixture = (HERE / "gsva_scatter_harness.c").read_text()
        functions = "\n".join((
            translation_function("ub_ummu.c", "ummu_dma_s1_translate_page"),
            translation_function("ub_ubc.c", "gsva_arm_mmu_translate_full"),
        ))
        program = fixture.replace("/* INSERT_VERIFIED_PRODUCTION_FUNCTIONS */", functions)
        with tempfile.TemporaryDirectory() as directory:
            binary = str(pathlib.Path(directory) / "gsva-scatter")
            build = subprocess.run(
                [compiler, "-std=gnu11", "-Wall", "-Wextra", "-Werror",
                 "-x", "c", "-", "-o", binary],
                input=program, text=True, capture_output=True, timeout=30,
            )
            self.assertEqual(build.returncode, 0, build.stderr)
            run = subprocess.run([binary], text=True, capture_output=True, timeout=10)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertIn("HOST_SYNTHETIC_SG_ALL_PASS", run.stdout)


if __name__ == "__main__":
    unittest.main()
