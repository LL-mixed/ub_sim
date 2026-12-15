"""Independent matrix verifier checks. No simulator is started."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
try:
    import validate_uflow_matrix as matrix
finally:
    sys.path.pop(0)


class MatrixTest(unittest.TestCase):
    def test_require_route_cleanup_on_both_owners(self):
        fixture = ("GSVA_MAP: map_id=1 segment_id=0x5 home_va=0x100 size=0x200000 epoch=1\n"
                   "GSVA_MAP: map_id=2 segment_id=0x6 home_va=0x200 size=0x200000 epoch=1\n"
                   "GSVA_UNMAP: map_id=1 segment_id=0x5 home_va=0x100 epoch=1 tombstone=yes\n"
                   "GSVA_COH: home retire route finalized segment_id=0x5 map_id=0x1\n"
                   "GSVA_UNMAP: map_id=2 segment_id=0x6 home_va=0x200 epoch=1 tombstone=no")
        self.assertEqual(matrix.routes(fixture)[0], (5, 256, 1))
        for bad in (fixture.rsplit("\n", 1)[0], fixture.replace("finalized", "pending"),
                    fixture.replace("segment_id=0x5 map_id=0x1", "segment_id=0x6 map_id=0x1")):
            with self.assertRaises(ValueError):
                matrix.routes(bad)

    def fixture(self):
        logs = [[], []]
        qemu = []
        for slot, seed in enumerate((17, 89)):
            logs[1].append(f"UFLOW_OWNER step=0 node=1 slot={slot} bytes=65536 guard=128 hash={matrix.expected(seed)}")
        for i, (name, src, dst, slot, before, version, seed) in enumerate(matrix.OPS, 1):
            h = matrix.expected(seed)
            logs[dst].append(f"UFLOW_OWNER step={i} node={dst} slot={slot} bytes=65536 guard=128 hash={h}")
            if i > 2:
                logs[0].append(f"UFLOW_DEVICE step={i} req={0x9000+i} status=0 read=65536 written=65536")
                qemu.append(f"UB_NPU_CPL: req_id={0x9000+i:#x} status=0 opcode=MEMCOPY "
                            "bytes_read=0x10000 bytes_written=0x10000 token_denied=0")
            logs[0].append(f"UFLOW_STEP step={i} path={name} src={src} dst={dst} source_version={before} "
                           f"version={version} bytes=65536 extra_guest_bytes=0 device_scratch={65536 if i>2 else 0} "
                           f"elapsed_ns=123 hash={h}")
        for n in range(2):
            logs[n].extend([f"UFLOW_DRAIN node={n} imports=0 exports=0 reserved=0", "verdict=PASS"])
        return ["\n".join(part) for part in (*logs, qemu)]

    def test_require_complete_owner_and_device_evidence(self):
        a, b, q = self.fixture()
        self.assertEqual(len(matrix.validate(a, b, q)["steps"]), 7)
        for missing in range(1, 8):
            with self.assertRaises(ValueError):
                matrix.validate(a.replace(f"UFLOW_STEP step={missing} ", ""), b, q)
        for x, y, z in [(a, b, ""), (a, b, q + "\n" + q), (a, b.replace("guard=128", "guard=0"), q),
                        (a.replace("version=3", "version=4"), b, q),
                        (a, b.replace("reserved=0", "reserved=1"), q),
                        (a.replace("written=65536", "written=65535"), b, q)]:
            with self.assertRaises(ValueError):
                matrix.validate(x, y, z)
