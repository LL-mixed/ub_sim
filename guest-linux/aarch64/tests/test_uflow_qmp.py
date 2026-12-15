"""Host-only checks of the UFlow metadata codecs. No QEMU process is started."""

import hashlib
import pathlib
import struct
import sys
import unittest


SCRIPTS = pathlib.Path(__file__).resolve().parents[1] / "scripts"
sys.path.insert(0, str(SCRIPTS))
try:
    import check_uflow_qmp as smoke
    import uflow_grant_bridge as bridge
finally:
    sys.path.pop(0)


class UFlowQmpTests(unittest.TestCase):
    def test_live_grant_metadata_only(self):
        desc = struct.pack("!4I3Q2I2Q7I", 0x4d534f42, 2, 96, 0,
                           2, 0x700000000000, 65536, 67, 50370, 891, 1,
                           7, 0, 2, 1, 17, 3, 45).hex().encode()
        line = b"BEGIN R 4 2 65536 " + desc + b" " + b"a"*64 + b" " + b"b"*64 + b"\n"
        generation, command = bridge.parse(line, "R")
        self.assertEqual((generation, command["control_generation"]), (2, 4))
        self.assertEqual(command["descriptor_sha256"], "a"*64)
        self.assertNotIn("token_value", command)
        for invalid in (line[:-1], line + line, line.replace(b" 4 ", b" 0 "),
                        line.replace(b"65536", b"65537"), line.replace(b" R ", b" W "),
                        line.replace(desc, desc + b"deadbeef")):
            with self.assertRaises(ValueError):
                bridge.parse(invalid, "R")

    def test_domain_and_request_binding(self):
        for codec, other in ((smoke.cache, smoke.write), (smoke.write, smoke.cache)):
            for operation in codec.OPS:
                with self.subTest(feature=codec.FEATURE, operation=operation):
                    wire = smoke.example(codec, operation)
                    self.assertEqual(len(wire), 445)
                    decoded = codec.decode(wire)
                    self.assertEqual(decoded["operation"], operation)
                    self.assertEqual(codec.encode(decoded), wire)
                    self.assertEqual(codec.request_sha256(wire),
                                     hashlib.sha256(bytes.fromhex(wire[5:])).hexdigest())
                    with self.assertRaises(ValueError):
                        other.decode(wire)
                    with self.assertRaises(ValueError):
                        other.decode(smoke.example(other, "begin")[:5] + wire[5:])
                    with self.assertRaises(ValueError):
                        codec.decode(wire[:15] + "01" + wire[17:])

    def test_no_authority_or_out_of_range(self):
        for codec in (smoke.cache, smoke.write):
            command = codec.decode(smoke.example(codec, "begin"))
            for bad in ({"control_generation": 0}, {"lease_epoch": 0},
                        {"authority_sha256": "0" * 64}, {"offset": 65536},
                        {"remote_uba": (1 << 64) - 1}, {"token_value": 1},
                        {"payload": "invalid"}, {"size": True}):
                with self.subTest(feature=codec.FEATURE, fields=list(bad)):
                    with self.assertRaises(ValueError):
                        codec.encode({**command, **bad})
        command = smoke.write.decode(smoke.example(smoke.write, "flush"))
        with self.assertRaises(ValueError):
            smoke.write.encode({**command, "access_flags": 1})
        with self.assertRaises(ValueError):
            smoke.cache.encode(command)


if __name__ == "__main__":
    unittest.main()
