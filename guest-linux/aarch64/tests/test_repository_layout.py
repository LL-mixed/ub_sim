import configparser
from pathlib import Path
import subprocess
import unittest


ROOT = Path(__file__).resolve().parents[3]
SIBLINGS = {
    "guest-linux/kernel_ub": "kernel",
    "mem_service": "mem_service",
    "ub_misc": "ub_misc",
    "vendor/pto-isa": "pto-isa",
    "vendor/pypto-serving": "pypto-serving",
    "vendor/qemu_8.2.0_ub": "qemu",
    "vendor/simpler": "simpler",
}


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True)


class RepositoryLayoutTests(unittest.TestCase):
    def test_submodule_urls(self):
        config = configparser.ConfigParser(interpolation=None)
        config.read(ROOT / ".gitmodules")
        urls = {config[s]["path"]: config[s]["url"] for s in config.sections()}
        for path, repo in SIBLINGS.items():
            with self.subTest(path=path):
                self.assertEqual(urls.pop(path, None), f"../{repo}.git")
        for path, url in urls.items():
            with self.subTest(path=path):
                self.assertRegex(url, r"^https://[^/]+/.+")
                self.assertNotIn("/ll-mixed/", url.lower())

    def test_build_products_are_ignored(self):
        paths = [
            "build_output/Qwen3/kernel_config.py",
            "guest-linux/aarch64/libs/obmm_queue/obmm_queue_test",
            "example.o", "example.so", "example.so.1", "example.a", "example.dylib",
        ]
        ignored = git("check-ignore", "--no-index", "--", *paths).splitlines()
        self.assertCountEqual(ignored, paths)

    def test_no_tracked_build_products(self):
        tracked = git("ls-files", "--", "build_output/", "*.o", "*.so", "*.so.*",
                      "*.a", "*.dylib", "*.ko", "*.pyc").splitlines()
        self.assertFalse(tracked, f"{len(tracked)} tracked build products: {tracked[:3]}")

    def test_no_compiled_executables(self):
        # Git reports binary index content as i/-text, including extensionless binaries.
        for entry in git("ls-files", "--stage", "--eol").splitlines():
            mode, eol, path = entry.split("\t", 2)
            if mode.startswith("100755 "):
                self.assertFalse(eol.startswith("i/-text"), path)


if __name__ == "__main__":
    unittest.main()
