"""Offline candidate only. No output image is written."""

import hashlib
import os
import struct
import subprocess
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
UFW_LAB = HERE.parent / "firmware"
FULL_DUMP = Path(os.environ.get("TIMEBOX_DUMP", "/nonexistent/TimeBox-forward.bin"))
LLVM = Path(os.environ["LLVM_BIN"])

PROG_OFF = 0x3D0000
PROG_SIZE = 0x0C0000
STOCK_PROG_SHA = "73e066b282fdc1dec920975cb44812b472e4f0fca4f378b26579b68c22ed676a"
CMAIN_OFF = 0x02214E
EXPECTED_CMAIN = bytes.fromhex("b0b500f0e8f8012007f08ef80020")
HOOK_OFF = CMAIN_OFF + 2
# Replace only the Thumb BL to 0x84b324. Preserve original LR via tail call.
TRAMP_OFF = 0x77040  # unused tail of the final stock code page


def thumb_bl(src, dst):
    delta = dst - src - 4
    if delta & 1 or not -(1 << 22) <= delta < (1 << 22):
        raise ValueError("bad Thumb BL target")
    return struct.pack("<HH", 0xF000 | ((delta >> 12) & 2047), 0xF800 | ((delta >> 1) & 2047))


def fnv1a_32(chunks) -> int:
    h = 0x811C9DC5
    for buf in chunks:
        for b in buf:
            h = ((h ^ b) * 0x01000193) & 0xFFFFFFFF
    return h


def sha256(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def compile_trampoline() -> bytes:
    with tempfile.TemporaryDirectory() as td:
        obj = Path(td) / "trampoline.o"
        raw = Path(td) / "trampoline.bin"
        subprocess.run(
            [
                LLVM / "clang",
                "-target",
                "arm-none-eabi",
                "-mcpu=arm926ej-s",
                "-marm",
                "-c",
                HERE / "trampoline.S",
                "-o",
                obj,
            ],
            check=True,
        )
        relocs = subprocess.check_output([LLVM / "llvm-objdump", "-r", obj], text=True)
        assert "R_ARM" not in relocs, f"Unexpected relocations:\n{relocs}"
        subprocess.run(
            [LLVM / "llvm-objcopy", "-O", "binary", "--only-section=.text", obj, raw],
            check=True,
        )
        return raw.read_bytes()


def candidate():
    if not __debug__:
        raise RuntimeError("run with assertions enabled")
    assert FULL_DUMP.exists(), f"Missing private backup: {FULL_DUMP}"
    assert FULL_DUMP.stat().st_size == 1 << 23, "Expected exactly 8 MiB"
    with FULL_DUMP.open("rb") as f:
        assert (
            sha256(f.read(0x8700))
            == "cf2d7748b483a9e354ec46dabb0ab4a410e5f2b72987206938e9c5ced310a243"
        ), "BOOT mismatch"
        f.seek(0x10100)
        assert (
            sha256(f.read(4096))
            == "c8ba8e7d381beb6fa2c0379abf7b0646d979e57146a8646b4f126683e010c13e"
        ), "Partition region mismatch"
        f.seek(PROG_OFF)
        stock = f.read(PROG_SIZE)
    assert len(stock) == PROG_SIZE
    assert sha256(stock) == STOCK_PROG_SHA, f"Stock PROG SHA mismatch: {sha256(stock)}"
    assert stock[CMAIN_OFF : CMAIN_OFF + len(EXPECTED_CMAIN)] == EXPECTED_CMAIN, stock[
        CMAIN_OFF : CMAIN_OFF + len(EXPECTED_CMAIN)
    ].hex()
    assert all(b == 0 for b in stock[0x080000:]), "Expected PROG+0x080000..0x0bffff to be all zero!"

    helper = (UFW_LAB / "ufw_helper.bin").read_bytes()
    fm_ext = (UFW_LAB / "fm_ext.bin").read_bytes()
    ctrl_ext = (UFW_LAB / "ctrl_ext.bin").read_bytes()
    assert len(helper) == 51596, len(helper)
    assert len(fm_ext) == 4096, len(fm_ext)
    assert len(ctrl_ext) == 8192, len(ctrl_ext)
    seg0 = helper + (b"\xff" * 52)
    assert len(seg0) == 51648

    tramp = bytearray(compile_trampoline())
    assert len(tramp) <= 0x78000 - TRAMP_OFF, f"Trampoline exceeds 4 KiB page: {len(tramp)}"
    assert tramp[-4:] == b"\x00\x00\x00\x00", "Expected trailing expected_fnv placeholder!"
    want_fnv = fnv1a_32((seg0, fm_ext, ctrl_ext))
    struct.pack_into("<I", tramp, len(tramp) - 4, want_fnv)

    perm = bytearray(stock)
    assert stock[HOOK_OFF : HOOK_OFF + 4] == thumb_bl(0x84B150, 0x84B324)
    assert not any(stock[TRAMP_OFF:0x78000])
    perm[HOOK_OFF : HOOK_OFF + 4] = thumb_bl(0x84B150, 0x829000 + TRAMP_OFF)
    perm[TRAMP_OFF : TRAMP_OFF + len(tramp)] = tramp
    perm[0x081000 : 0x081000 + len(seg0)] = seg0
    perm[0x08E000 : 0x08E000 + len(fm_ext)] = fm_ext
    perm[0x08F000 : 0x08F000 + len(ctrl_ext)] = ctrl_ext

    return stock, bytes(perm)


if __name__ == "__main__":
    stock, image = candidate()
    print("Offline candidate SHA-256:", sha256(image))
