"""The public test suite uses no dump, vendor files or USB device."""

import io
import struct
import sys
import tempfile
import unittest
from pathlib import Path

from backup.receive import validate
from firmware.simulate import (
    compile_ctrl_ext,
    compile_fm_ext,
    compile_stub,
    encode_aa00_ref,
)
from flash.build_perm_prog import compile_trampoline, thumb_bl
from tools.inputs import load_plan, stage
from tools.inspect_dump import partitions

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "examples"))
from audio import tone
from client import encode, read_block
from display import pattern


class TestOffline(unittest.TestCase):
    def test_build(self):
        self.assertLessEqual(len(compile_stub()), 6064)
        self.assertLessEqual(compile_ctrl_ext()[1], 6752)
        self.assertLessEqual(compile_fm_ext()[1], 3840)
        self.assertLessEqual(len(compile_trampoline()), 4032)

    def test_asset_rejection(self):
        with tempfile.TemporaryDirectory() as d:
            wrong = Path(d) / "wrong.bin"
            wrong.write_bytes(bytes(51596))
            with self.assertRaises(ValueError):
                stage(wrong)
        with self.assertRaises(ValueError):
            validate(bytes(32))
        with self.assertRaises(ValueError):
            partitions(bytes(8 << 20))

    def test_boot_plan(self):
        plan = load_plan()
        self.assertEqual(len(plan), 27 * 16)
        for i in range(13):
            for phase in (0, 13):
                address, size = struct.unpack_from("<II", plan, (i + phase) * 16 + 5)
                self.assertEqual(address, 0x800000 + 4096 * i)
                self.assertEqual(size, 2496 if i == 12 else 4096)
        self.assertEqual(thumb_bl(0x84B150, 0x84B324).hex(), "00f0e8f8")
        with self.assertRaises(ValueError):
            thumb_bl(0, 1 << 24)

    def test_pixels(self):
        rgb = bytearray(363)
        rgb[0] = 10
        rgb[-1] = 1
        packet = encode_aa00_ref(rgb)
        self.assertEqual(len(packet), 663)
        self.assertEqual(packet[:4], bytes.fromhex("aa000400"))
        self.assertEqual(packet[56:58], b"\x04\x00")
        self.assertEqual(packet[606:608], b"\x00\x01")
        self.assertEqual(packet[-1], 0xBB)

    def test_rpc(self):
        frame = pattern()
        self.assertEqual(len(frame), 512)
        self.assertEqual(len(tone()), 16000)
        data = io.BytesIO(encode("set_frame", frame))
        self.assertIn(b"set_frame", read_block(data, 1024))
        self.assertEqual(read_block(data, 512), frame)
        with self.assertRaises(EOFError):
            read_block(io.BytesIO(b"\x01\0\0\0"), 512)


if __name__ == "__main__":
    unittest.main()
