"""Behavioral CLI tests; generated captures never load models or start guests."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest


REPO = Path(__file__).resolve().parents[3]
APP = REPO / "guest-linux/aarch64/apps/ub_smi"


class UbSmiTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory(prefix="ub-smi-build-")
        cls.binary = Path(cls.build.name) / "ub-smi"
        cls.cc = shutil.which("cc")
        if not cls.cc:
            raise RuntimeError("ub-smi tests require a host C compiler")
        subprocess.run([cls.cc, "-std=c11", "-Wall", "-Wextra", "-Werror",
                        str(APP / "ub_smi.c"), "-o", str(cls.binary)], check=True)
        helper_source = Path(cls.build.name) / "fake_tool.c"
        helper_source.write_text(r'''
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <string.h>
#include <time.h>
int main(int argc, char **argv) {
    FILE *marker = fopen("called", "a");
    if (marker) { fputs(argv[0], marker); fputc('\n', marker); fclose(marker); }
    char mode[32] = "ok";
    FILE *config = fopen("mode", "r");
    if (config) { if (!fgets(mode, sizeof(mode), config)) return 1; fclose(config); }
    if (!strncmp(mode, "timeout", 7)) {
        struct timespec delay = {5, 0}; nanosleep(&delay, NULL);
    }
    if (!strncmp(mode, "flood", 5)) {
        for (int i = 0; i < 1100000; i++) putchar('x');
        return 0;
    }
    if (!strncmp(mode, "fail", 4)) { puts("permission denied"); return 1; }
    if (!strncmp(mode, "partial", 7)) {
        puts("server(2) standby eid-2 guid-2"); return 1;
    }
    if (argc == 3 && !strcmp(argv[1], "display") && !strcmp(argv[2], "node")) {
        puts("server(2) standby eid-2 guid-2"); return 0;
    }
    if (argc == 3 && !strcmp(argv[1], "display") && !strcmp(argv[2], "cluster")) {
        puts("server(1) master eid-1 guid-1\nserver(2) standby eid-2 guid-2"); return 0;
    }
    if (argc == 5 && !strcmp(argv[1], "display") && !strcmp(argv[2], "topo") &&
        !strcmp(argv[3], "-t") && !strcmp(argv[4], "cpu")) {
        puts("1/36/0-2/36/0 server(1) 36 0 UB1 server(2) 36 0 UB2"); return 0;
    }
    if (argc > 1 && !strcmp(argv[1], "show")) {
        puts("Id=ubse.service\nLoadState=loaded\nActiveState=active\nSubState=running");
        return 0;
    }
    if (argc == 2 && !strcmp(argv[1], "-t")) { puts("local topology"); return 0; }
    return 99;
}
''', encoding="utf-8")
        cls.helper = Path(cls.build.name) / "fake-tool"
        subprocess.run([cls.cc, "-std=c11", "-Wall", "-Wextra", "-Werror",
                        str(helper_source), "-o", str(cls.helper)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.build.cleanup()

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ub-smi-capture-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.write("proc/sys/kernel/hostname", "server\n")
        self.write("proc/sys/kernel/osrelease", "6.6-test\n")
        self.write("etc/os-release", 'PRETTY_NAME="openEuler test"\n')
        self.write("proc/cpuinfo", "processor: 0\nmodel name: Test CPU\nprocessor: 1\n")
        self.write("proc/meminfo", "MemTotal: 4194304 kB\nMemAvailable: 3000000 kB\n")
        self.write("sys/devices/system/node/online", "0-1\n")

    def write(self, path, text):
        path = self.root / path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return path

    def cli(self, *args, offline=True, **kwargs):
        command = [str(self.binary)]
        if offline:
            command += ["--root", str(self.root)]
        return subprocess.run(command + list(args), text=True, capture_output=True,
                              timeout=10, cwd=self.root, **kwargs)

    def report(self, *args):
        result = self.cli("--json", *args)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def topology(self):
        path = REPO / "vendor/ub_topology_four_node_full_mesh.ini"
        self.write("etc/ub-smi/topology.ini", path.read_text())
        self.write("etc/ub-smi/node-id", "nodeB\n")
        return self.root / "etc/ub-smi/topology.ini"

    def entity(self, name="abcde", index="0", state="1", port="0"):
        base = f"sys/bus/ub/devices/{name}"
        self.write(base + "/guid", "local-guid")
        self.write(base + "/entity_idx", index)
        self.write(base + "/primary_cna", "0xf002")
        self.write(base + f"/port{port}/linkup", state)
        self.write(base + f"/port{port}/neighbor", "No Neighbor")
        self.write(base + f"/port{port}/neighbor_guid", "peer-guid")
        self.write(base + f"/port{port}/neighbor_port_idx", "0")

    def native(self, local="server(2) standby eid-2 guid-2", partial=False):
        self.write("run/ub-smi/ubsectl-node.txt", local + "\n")
        peer = "-(1) - eid-1 -" if partial else "server(1) master eid-1 guid-1"
        self.write("run/ub-smi/ubsectl-cluster.txt", peer + "\nserver(2) standby eid-2 guid-2\n")
        link = "- server(2) 36 0 UB2 - - - -" if partial else (
            "1/36/0-2/36/0 server(1) 36 0 UB1 server(2) 36 0 UB2")
        self.write("run/ub-smi/ubsectl-topo.txt", "cpu topo:\n" + link + "\nTotal Links: 1\nAvailable Links: 1\n")

    def fake_tools(self, mode="ok"):
        directory = self.root / "bin"
        directory.mkdir()
        for name in ("ubsectl", "systemctl", "lsub", "urma_admin"):
            (directory / name).symlink_to(self.helper)
        self.write("mode", mode)
        env = os.environ.copy()
        env["PATH"] = str(directory)
        return env

    def test_help_and_invalid_options(self):
        help_text = self.cli("-h").stdout
        self.assertIn("Usage: ub-smi", help_text)
        self.assertIn("SuperPoD", help_text)
        for args in (("--bad",), ("extra",), ("--timeout-ms", "0"),
                     ("--timeout-ms", "30001"), ("--timeout-ms", "oops")):
            self.assertEqual(self.cli(*args).returncode, 2, args)

    def test_invalid_root(self):
        self.assertEqual(self.cli("--root", "/no/such/ub-smi-capture").returncode, 2)

    def test_non_ub_host_is_reported_without_fabric_invention(self):
        result = self.report()
        self.assertEqual(result["host"]["logical_cpus"], "2")
        self.assertEqual(result["host"]["os"], "openEuler test")
        self.assertEqual(result["fabric"]["coverage"], "local-only")
        self.assertEqual(result["fabric"]["nodes"], [])
        self.assertIsNone(result["local_node"]["id"])
        self.assertTrue(result["notes"])

    def test_four_node_position_and_configured_graph(self):
        self.topology()
        result = self.report()
        self.assertEqual(result["local_node"]["id"], "nodeB")
        self.assertEqual(len(result["fabric"]["nodes"]), 4)
        self.assertEqual(len(result["fabric"]["links"]), 6)
        self.assertEqual(result["fabric"]["coverage"], "configured-only")
        local = [n for n in result["fabric"]["nodes"] if n["local"]]
        self.assertEqual(local[0]["configuration"]["entity_count"], "2")
        self.assertIsNone(result["fabric"]["remote_health"])
        self.assertTrue(all(e["local_observed_state"] == "unknown" for e in result["fabric"]["links"]))

    def test_text_marks_current_node_and_evidence_boundary(self):
        self.topology()
        self.entity()
        self.entity(port="1", state="0")
        self.entity(port="2", state="unavailable")
        self.write("sys/class/ubcore/udma0/max_jetty", "1088")
        self.write("sys/class/ubcore/udma0/port0/state", "4")
        result = self.cli()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(result.stdout.startswith("UB-SMI "))
        self.assertRegex(result.stdout, r"nodeB\s+\|\s+LOCAL\s+\|")
        self.assertIn("configured-only", result.stdout)
        self.assertIn("Members 4  |  Configured links 6  |  Remote health unknown", result.stdout)
        self.assertIn("1 UP  |  1 DOWN  |  1 unknown", result.stdout)
        self.assertRegex(result.stdout, r"udma0\s+\|\s+port0\s+\|\s+ACTIVE")
        self.assertNotIn("peer-guid", result.stdout)
        tables = [line for line in result.stdout.splitlines() if " | " in line]
        self.assertTrue(all(len(line) <= 80 for line in tables), tables)

    def test_details_short_option_lists_full_topology(self):
        self.topology()
        self.entity(state="0")
        result = self.cli("-q")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Fabric links", result.stdout)
        self.assertIn("nodeA:0 <-> nodeB:0  declared=up  local-observed=down", result.stdout)
        self.assertIn("peer-guid", result.stdout)
        self.assertEqual(result.stdout.count(" <-> "), 6)
        self.assertIn("Fabric links", self.cli("--details").stdout)

    def test_summary_keeps_local_member_visible_on_large_fabric(self):
        ini = "".join(f'[node "node{i}"]\ndevice_id={i}\n' for i in range(15))
        self.write("etc/ub-smi/topology.ini", ini)
        self.write("etc/ub-smi/node-id", "node14\n")
        result = self.cli()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Members 15", result.stdout)
        self.assertRegex(result.stdout, r"node14\s+\|\s+LOCAL\s+\|")
        self.assertIn("+3 more (ub-smi -q)", result.stdout)

    def test_summary_escapes_control_bytes_and_fits_long_values(self):
        self.write("etc/os-release", 'PRETTY_NAME="openEuler\x1b[0m ' + "x" * 100 + '"\n')
        result = self.cli()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("\x1b", result.stdout)
        row = next(line for line in result.stdout.splitlines() if "openEuler" in line)
        self.assertIn(r"openEuler\x1b[0m ", row)
        self.assertIn("~", row)
        self.assertLessEqual(len(row), 80)

    def test_dynamic_entity_ids_and_remote_neighbor_guid(self):
        self.entity()
        result = self.report()
        self.assertEqual(result["entities"][0]["name"], "abcde")
        port = result["entities"][0]["ports"][0]["attributes"]
        self.assertEqual(port["neighbor"], "No Neighbor")
        self.assertEqual(port["neighbor_guid"], "peer-guid")

    def test_summary_reads_each_port_cna_separately_from_primary_cna(self):
        for port, cna in (("0", "0x8100"), ("1", "0x8101"), ("2", "0x8102")):
            self.entity(port=port)
            self.write(f"sys/bus/ub/devices/abcde/port{port}/cna", cna)
        overview = self.cli().stdout
        self.assertIn("Port CNA", overview)
        for port, cna in (("0", "0x8100"), ("1", "0x8101"), ("2", "0x8102")):
            self.assertRegex(overview, rf"port{port}\s+\|.*\|\s+{cna}")
        self.assertIn("Primary CNA=0xf002", self.cli("-q").stdout)

    def test_missing_port_cna_is_reported_as_unknown(self):
        self.entity()
        self.assertRegex(self.cli().stdout, r"port0\s+\|.*\|\s+unknown")

    def test_only_local_edges_receive_live_state(self):
        self.topology()
        self.entity(state="0")
        links = self.report()["fabric"]["links"]
        target = next(e for e in links if e["a"] == "nodeA" and e["b"] == "nodeB")
        self.assertEqual(target["local_observed_state"], "down")
        self.assertTrue(target["reported_available"])
        self.assertTrue(all(e["local_observed_state"] == "unknown" for e in links
                            if "nodeB" not in (e["a"], e["b"])))

    def test_secondary_entities_do_not_duplicate_controller_observation(self):
        self.topology()
        self.entity()
        self.entity(name="fffff", index="1", state="0")
        target = self.report()["fabric"]["links"][0]
        self.assertEqual(target["local_observed_state"], "up")

    def test_ambiguous_controllers_do_not_guess(self):
        self.topology()
        self.entity()
        self.entity(name="fffff", state="0")
        result = self.report()
        self.assertEqual(result["fabric"]["links"][0]["local_observed_state"], "unknown")
        self.assertTrue(any("Multiple controllers" in n for n in result["notes"]))

    def test_unknown_link_state_is_preserved(self):
        self.topology()
        self.entity(state="Virtual port don't support")
        self.assertEqual(self.report()["fabric"]["links"][0]["local_observed_state"], "unknown")

    def test_unknown_local_node_is_rejected(self):
        self.topology()
        self.assertEqual(self.cli("--node", "absent").returncode, 2)

    def test_explicit_topology_and_identity_override(self):
        path = self.topology()
        result = self.report("--topology", str(path), "--node", "nodeD")
        self.assertEqual(result["local_node"]["id"], "nodeD")
        self.assertEqual(result["local_node"]["identity_source"], "--node")

    def test_no_ip_suffix_or_hostname_guess(self):
        self.topology()
        (self.root / "etc/ub-smi/node-id").unlink()
        self.write("proc/cmdline", "linqu_ipourma_ipv4=10.0.0.2")
        self.write("proc/sys/kernel/hostname", "nodeB")
        self.assertIsNone(self.report()["local_node"]["id"])

    def test_real_hardware_slot_role_and_duplicate_hostnames(self):
        self.native()
        result = self.report()
        self.assertEqual(result["local_node"]["id"], "2")
        self.assertEqual(len(result["fabric"]["nodes"]), 2)
        local = next(n for n in result["fabric"]["nodes"] if n["local"])
        self.assertEqual(local["slot"], "2")
        self.assertEqual(local["role"], "standby")
        self.assertEqual(local["bonding_eid"], "eid-2")
        self.assertEqual(result["fabric"]["links"][0]["a_socket"], "36")
        self.assertEqual(result["fabric"]["links"][0]["a_interface"], "UB1")

    def test_partial_hardware_topology_retains_unknown_endpoint(self):
        self.native(partial=True)
        result = self.report()
        self.assertEqual(result["fabric"]["coverage"], "partial")
        self.assertIsNone(result["fabric"]["links"][0]["b"])
        self.assertFalse(result["fabric"]["links"][0]["reported_available"])

    def test_urma_advertised_capabilities_are_collected(self):
        base = "sys/class/ubcore/udma7"
        self.write(base + "/max_jetty", "4096")
        self.write(base + "/port0/state", "4")
        self.write(base + "/port0/active_speed", "12")
        self.write(base + "/eids/eid0", "0000:0000:0000:0000:0000:ffff:0a00:0002")
        result = self.report()
        self.assertEqual(result["urma"][0]["attributes"]["max_jetty"], "4096")
        self.assertEqual(result["urma"][0]["attributes"]["eids/eid0"],
                         "0000:0000:0000:0000:0000:ffff:0a00:0002")
        self.assertEqual(result["urma"][0]["ports"][0]["attributes"]["state"], "4")
        attrs = result["urma"][0]["ports"][0]["attributes"]
        self.assertEqual(attrs["state_label"], "ACTIVE")
        self.assertEqual(attrs["active_speed_label"], "400 Gb/s")

    def test_ub_memory_displays_windows_pools_and_regions_without_urma(self):
        self.write("dev/obmm", "")
        self.write("sys/bus/ub/devices/abcde/mem_windows",
                   "mar0 decode=0x1000 cc_base_mb=0x400000 cc_size_mb=0x80000 "
                   "nc_base_mb=0x400000 nc_size_mb=0x80000\n"
                   "mar1 decode=0x2000 cc_size_mb=0 nc_size_mb=0x400\n")
        for key, raw in (("total", "0x40000000"), ("used", "0x10000000"),
                         ("available_cleared", "0x20000000"), ("available_uncleared", "0x10000000"),
                         ("max_total", "0x7fffffffffffffff")):
            self.write("sys/kernel/obmm_mempool/obmm-0/" + key, raw)
        self.write("sys/kernel/obmm_mempool/obmm-3/total", "0x0")
        self.write("sys/module/obmm/parameters/mempool_size", "1G")
        for index, kind, size in ((1, "export", "0x200000"), (2, "export", "0x200000"),
                                  (3, "import", "0x800000")):
            self.write(f"sys/devices/obmm/obmm_shmdev{index}/type", kind)
            self.write(f"sys/devices/obmm/obmm_shmdev{index}/size", size)
        result = self.report()
        self.assertEqual(result["urma"], [])
        memory = result["ub_memory"]
        self.assertEqual(memory["obmm_device"], "present")
        self.assertEqual(memory["windows"], [
            {"entity": "abcde", "decoder": "mar0", "cacheable_bytes": 512 * 2**30,
             "noncacheable_bytes": 512 * 2**30},
            {"entity": "abcde", "decoder": "mar1", "cacheable_bytes": 0,
             "noncacheable_bytes": 2**30},
        ])
        self.assertEqual([pool["name"] for pool in memory["pools"]], ["obmm-0", "obmm-3"])
        self.assertEqual(memory["pools"][0]["attributes"]["available_cleared"], "0x20000000")
        self.assertEqual(memory["regions"], {"status": "observed",
                         "exported": {"count": 2, "bytes": 4 * 2**20},
                         "imported": {"count": 1, "bytes": 8 * 2**20}})
        overview = self.cli().stdout
        self.assertIn("UB Memory  |  OBMM present", overview)
        self.assertRegex(overview, r"mar0\s+\|\s+512\.00 GiB\s+\|\s+512\.00 GiB")
        self.assertRegex(overview, r"0\s+\|\s+1\.00 GiB\s+\|\s+256\.00 MiB\s+\|"
                                   r"\s+512\.00 MiB\s+\|\s+256\.00 MiB\s+\|\s+uncapped")
        self.assertRegex(overview, r"3\s+\|\s+0 B\s+\|\s+unknown")
        self.assertIn("Exported 4.00 MiB (2 regions)  |  Imported 8.00 MiB (1 regions)", overview)
        self.assertTrue(all(len(line) <= 80 for line in overview.splitlines() if " | " in line))
        details = self.cli("-q").stdout
        self.assertIn("UB Memory  |  OBMM present", details)
        self.assertRegex(details, r"mempool_size\s+1G")

    def test_ub_memory_distinguishes_unavailable_and_empty_region_listing(self):
        self.write("dev/obmm", "")
        unavailable = self.report()["ub_memory"]
        self.assertEqual(unavailable["regions"], {"status": "unavailable",
                         "exported": None, "imported": None})
        self.assertIn("OBMM pool statistics unavailable", self.cli().stdout)
        (self.root / "sys/devices/obmm").mkdir(parents=True)
        observed = self.report()["ub_memory"]
        self.assertEqual(observed["regions"], {"status": "observed",
                         "exported": {"count": 0, "bytes": 0},
                         "imported": {"count": 0, "bytes": 0}})

    def test_ub_memory_does_not_count_partial_region_totals(self):
        self.write("sys/devices/obmm/obmm_shmdev1/type", "export")
        self.write("sys/devices/obmm/obmm_shmdev1/size", "0x200000")
        self.write("sys/devices/obmm/obmm_shmdev2/type", "import")
        self.assertEqual(self.report()["ub_memory"]["regions"], {"status": "partial",
                         "exported": None, "imported": None})
        self.assertIn("Exported / imported unknown (region listing partial)", self.cli().stdout)

    def test_ub_memory_rejects_malformed_and_overflowing_window_sizes(self):
        self.write("sys/bus/ub/devices/abcde/mem_windows",
                   "mar0 cc_size_mb=-1 nc_size_mb=0\n"
                   "mar1 cc_size_mb=0xffffffffffffffff nc_size_mb=1\n")
        result = self.report()
        self.assertEqual(result["ub_memory"]["windows"], [])
        self.assertTrue(any("could not be decoded" in note for note in result["notes"]))
        self.assertIn("Address windows unknown", self.cli().stdout)

    def test_explicit_kernel_node_identity_from_launcher(self):
        self.topology()
        (self.root / "etc/ub-smi/node-id").unlink()
        self.write("proc/cmdline", "console=ttyAMA0 ub_smi_node=nodeC ub_inspect_node=nodeD")
        result = self.report()
        self.assertEqual(result["local_node"]["id"], "nodeC")
        self.assertEqual(result["local_node"]["identity_source"], "kernel-cmdline:ub_smi_node")

    def test_legacy_guest_boot_metadata_is_readable(self):
        topology = self.topology()
        self.write("etc/ub-inspect/topology.ini", topology.read_text())
        topology.unlink()
        self.write("proc/cmdline", "console=ttyAMA0 ub_inspect_node=nodeD")
        result = self.report()
        self.assertEqual(result["local_node"]["id"], "nodeD")
        self.assertEqual(result["local_node"]["identity_source"], "kernel-cmdline:ub_inspect_node")
        self.assertEqual(len(result["fabric"]["links"]), 6)

    def test_service_state_is_separate_from_fabric_health(self):
        self.write("run/ub-smi/services.txt", "Id=ubse.service\nLoadState=loaded\n"
                   "ActiveState=active\nSubState=running\n\nId=ub-w5.service\n"
                   "LoadState=not-found\nActiveState=inactive\nSubState=dead\n")
        result = self.report()
        self.assertEqual(result["services"]["ubse.service"], "loaded / active / running")
        self.assertEqual(result["services"]["ub-w5.service"], "not-found / inactive / dead")
        self.assertEqual(result["fabric"]["coverage"], "local-only")
        self.assertNotIn("ub-w5.service", self.cli().stdout)
        self.assertIn("ub-w5.service", self.cli("--details").stdout)

    def test_ubcore_control_device_is_not_counted_as_a_provider(self):
        self.write("sys/class/ubcore/ubcore/dev", "237:0")
        self.write("sys/class/ubcore/udma0/max_jetty", "1088")
        devices = self.report()["urma"]
        self.assertEqual([d["name"] for d in devices], ["udma0"])

    def test_hardware_error_rows_are_partial_even_with_member_data(self):
        self.native()
        self.write("run/ub-smi/ubsectl-cluster.txt", "ERROR: stale information\n"
                   "server(1) master eid-1 guid-1\nserver(2) standby eid-2 guid-2\n")
        self.assertEqual(self.report()["fabric"]["coverage"], "partial")

    def test_offline_mode_never_executes_host_tools(self):
        env = self.fake_tools()
        result = self.cli("--json", "--details", env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.root / "called").exists())

    def test_no_exec_never_executes_optional_tools(self):
        env = self.fake_tools()
        result = self.cli("--json", "--no-exec", offline=False, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.root / "called").exists())

    def test_live_native_commands_use_documented_read_only_arguments(self):
        env = self.fake_tools()
        result = self.cli("--json", "--details", offline=False, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        document = json.loads(result.stdout)
        self.assertEqual(document["local_node"]["id"], "2")
        self.assertTrue(all(c["status"] == "ok" for c in document["collectors"]))
        self.assertTrue(any(n["attributes"].get("address_source") == "getifaddrs"
                            for n in document["network"]))

    def test_command_failure_is_actionable(self):
        result = self.cli("--json", offline=False, env=self.fake_tools("fail"))
        self.assertEqual(result.returncode, 0, result.stderr)
        document = json.loads(result.stdout)
        self.assertTrue(any("command-error" in n for n in document["notes"]))
        self.assertEqual(document["fabric"]["coverage"], "local-only")

    def test_command_failure_preserves_recognized_partial_rows(self):
        result = self.cli("--json", offline=False, env=self.fake_tools("partial"))
        self.assertEqual(result.returncode, 0, result.stderr)
        document = json.loads(result.stdout)
        self.assertEqual(document["fabric"]["coverage"], "partial")
        self.assertEqual(document["local_node"]["id"], "2")

    def test_command_deadline(self):
        start = time.monotonic()
        result = self.cli("--json", "--timeout-ms", "40", offline=False,
                          env=self.fake_tools("timeout"))
        self.assertLess(time.monotonic() - start, 3)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(all(c["status"] == "timeout" for c in json.loads(result.stdout)["collectors"]))

    def test_command_output_limit(self):
        result = self.cli("--json", offline=False, env=self.fake_tools("flood"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(any(c["status"] == "output-limit" for c in json.loads(result.stdout)["collectors"]))

    def test_malformed_and_duplicate_port_topology_is_rejected(self):
        path = self.topology()
        original = path.read_text()
        for text in ('[node "broken"\n', original.replace("a_port_idx=1", "a_port_idx=0", 1),
                     original.replace("link_up=true", "link_up=maybe", 1),
                     original.replace("nodeD.ubcdev0", "unknown", 1),
                     original.replace("device_id=nodeB.ubcdev0", "device_id=nodeA.ubcdev0", 1)):
            path.write_text(text)
            self.assertEqual(self.cli().returncode, 2, text)

    def test_multihop_and_disconnected_members(self):
        text = ''.join(f'[node "n{i}"]\ndevice_id=d{i}\n' for i in range(4))
        for i in range(2):
            text += (f'[link "l{i}"]\na_device_id=d{i}\nb_device_id=d{i+1}\n'
                     f'a_port_idx=1\nb_port_idx=0\nlink_up=true\n')
        self.write("etc/ub-smi/topology.ini", text)
        result = self.report("--node", "n0")
        hops = {n["id"]: n["static_hops"] for n in result["fabric"]["nodes"]}
        self.assertEqual(hops, {"n0": 0, "n1": 1, "n2": 2, "n3": None})

    def test_external_offline_symlinks_are_not_followed(self):
        shutil.rmtree(self.root / "sys")
        (self.root / "sys").symlink_to("/sys")
        result = self.report()
        self.assertEqual(result["entities"], [])
        if Path("/sys").exists():
            self.assertTrue(any("external symlink" in n for n in result["notes"]))

    def test_json_escapes_control_characters(self):
        self.write("proc/sys/kernel/hostname", 'host"\\test\x1b[31m')
        result = self.report()
        self.assertEqual(result["host"]["hostname"], 'host"\\test\x1b[31m')
        self.assertNotIn("\x1b", self.cli().stdout)

    def test_json_preserves_unicode(self):
        self.write("proc/sys/kernel/hostname", "节点甲")
        self.assertEqual(self.report()["host"]["hostname"], "节点甲")

    @unittest.skipUnless(shutil.which("zsh"), "zsh is required for guest packaging")
    def test_deployed_run_metadata_is_consumable_without_user_flags(self):
        source = REPO / "vendor/ub_topology_four_node_full_mesh.ini"
        common = REPO / "guest-linux/aarch64/scripts/qemu_ub_common.sh"
        result = subprocess.run([
            "zsh", "-c", 'source "$1"; ub_guest_stage_smi "$2" "$3" "$4"',
            "ub-smi-stage", str(common), str(self.root), str(source), "nodeD",
        ], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        document = self.report()
        self.assertEqual(document["local_node"]["id"], "nodeD")
        self.assertEqual(len(document["fabric"]["links"]), 6)

    @unittest.skipUnless(shutil.which("zsh"), "zsh is required for guest packaging")
    def test_missing_deployment_topology_fails_before_guest_boot(self):
        common = REPO / "guest-linux/aarch64/scripts/qemu_ub_common.sh"
        result = subprocess.run([
            "zsh", "-c", 'source "$1"; ub_guest_stage_smi "$2" "$3"',
            "ub-smi-stage", str(common), str(self.root), str(self.root / "absent"),
        ], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("cannot read topology", result.stderr)

    @unittest.skipUnless(shutil.which("zsh"), "zsh is required for guest packaging")
    def test_new_run_does_not_inherit_an_old_topology_or_identity(self):
        self.topology()
        self.write("etc/ub-inspect/topology.ini", "obsolete topology")
        self.write("etc/ub-inspect/node-id", "obsolete-node\n")
        common = REPO / "guest-linux/aarch64/scripts/qemu_ub_common.sh"
        result = subprocess.run([
            "zsh", "-c", 'source "$1"; ub_guest_stage_smi "$2" ""',
            "ub-smi-stage", str(common), str(self.root),
        ], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.root / "etc/ub-smi/topology.ini").exists())
        self.assertFalse((self.root / "etc/ub-smi/node-id").exists())
        self.assertFalse((self.root / "etc/ub-inspect/topology.ini").exists())
        self.assertFalse((self.root / "etc/ub-inspect/node-id").exists())


if __name__ == "__main__":
    unittest.main()
