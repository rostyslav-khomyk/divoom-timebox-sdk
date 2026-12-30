import hashlib
import os
import struct
import subprocess
import tempfile
from pathlib import Path

from unicorn import (
    UC_ARCH_ARM,
    UC_HOOK_CODE,
    UC_HOOK_MEM_READ,
    UC_HOOK_MEM_WRITE,
    UC_MEM_READ,
    UC_MEM_WRITE,
    UC_MODE_ARM,
    Uc,
)
from unicorn.arm_const import (
    UC_ARM_REG_LR,
    UC_ARM_REG_PC,
    UC_ARM_REG_R0,
    UC_ARM_REG_R1,
)

HERE = Path(__file__).resolve().parent
BASE = 0x800000
CODE_OFF = 0x6A00
RAMP_OFF = 0x7700
SLOT_END = 0x8460
STATE_BASE = 0x80C650
STATE_END = 0x80C730
LLVM = Path(os.environ["LLVM_BIN"])

PRODUCER_SHA = "16e8f88e37f93f3a061e6f3253e4b4ea7f7e9b57de26a93b4e9b0b9ace1afa78"
FORBIDDEN_OFFS = (0x23A, 0x1552, 0x3ADC, 0x4754, 0xA4B0, 0x14EC, 0x180C, 0x1832, 0x185E, 0x1894)


def require(cond, msg):
    if not cond:
        raise AssertionError(msg)


def digest(b):
    return hashlib.sha256(b).hexdigest()


def compile_stub():
    with tempfile.TemporaryDirectory() as place:
        obj = Path(place) / "radio.o"
        raw = Path(place) / "radio.bin"
        subprocess.run(
            [
                LLVM / "clang",
                "-target",
                "arm-none-eabi",
                "-mcpu=arm926ej-s",
                "-mthumb",
                "-c",
                HERE / "radio.S",
                "-o",
                obj,
            ],
            check=True,
        )
        relocs = subprocess.check_output([LLVM / "llvm-objdump", "-r", obj], text=True)
        require("R_ARM" not in relocs, f"Unexpected relocations:\n{relocs}")
        subprocess.run(
            [LLVM / "llvm-objcopy", "-O", "binary", "--only-section=.text", obj, raw],
            check=True,
        )
        stub = raw.read_bytes()
    require(
        len(stub) <= (RAMP_OFF - CODE_OFF), f"Stub too large: {len(stub)} > {RAMP_OFF - CODE_OFF}"
    )
    return stub


def build_image():
    original = (HERE.parent / "build/producer.bin").read_bytes()
    require(len(original) == 51596, f"Unexpected producer size: {len(original)}")
    require(digest(original) == PRODUCER_SHA, "Unexpected producer.bin SHA-256")

    stub = compile_stub()
    data = bytearray(original)
    # Disable legacy BurnTool command dispatch table
    data[0x1EA:0x1EC] = b"\x00\x21"
    # Clear old dispatch table area (used as runtime state struct 0x80c650..0x80c69f)
    data[0xC650:0xC870] = bytes(0x220)
    data[CODE_OFF : CODE_OFF + len(stub)] = stub
    targets = (BASE + CODE_OFF + 1, BASE + CODE_OFF + 5, BASE + CODE_OFF + 9)
    struct.pack_into("<III", data, 0x19A8, *targets)
    return bytes(data), targets, stub


def test(mode):
    code, targets, stub = build_image()
    u = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    u.mem_map(BASE, 0x30000)
    u.mem_write(BASE, code + b"\xff" * 52)
    u.mem_map(0x400000, 0x100000)
    u.mem_map(0x20000000, 0x30000)
    idle = BASE + 0x1978

    def read(a):
        return struct.unpack("<I", u.mem_read(a, 4))[0]

    bits = []
    edges = []

    def bus(uc, kind, addr, size, value, _):
        require(addr >> 16 not in (0x4A, 0x4E), "SPI")
        if kind == UC_MEM_READ and addr == 0x4F6004:
            uc.mem_write(addr, struct.pack("<I", 1 << 19))
        if active and kind == UC_MEM_WRITE:
            writes.add(addr)
            require(
                addr in (0x40007C, 0x400080, 0x400084, 0x400088, 0x400108, 0x400074, 0x400034),
                "unexpected register",
            )
            if addr == 0x40007C and value & 32768 and not read(addr) & 32768:
                edges.append((value >> 16) & 1)
        if active and addr == 0x4000BC and kind == UC_MEM_READ:
            v = bits.pop(0) if bits else 1
            uc.mem_write(addr, struct.pack("<I", 0 if mode == "busy" else (32768 | v << 16)))

    def check(u, addr, size, _):
        require(addr - BASE not in FORBIDDEN_OFFS, "legacy callback")
        require(active or not CODE_OFF <= addr - BASE < SLOT_END, "boot into stub")

    active = False
    writes = set()
    u.hook_add(UC_HOOK_CODE, check)
    u.hook_add(UC_HOOK_MEM_READ | UC_HOOK_MEM_WRITE, bus, begin=0x400000, end=0x4FFFFF)
    u.emu_start(BASE, idle, count=500000)
    require(u.reg_read(UC_ARM_REG_PC) == idle, "producer.bin failed to reach idle loop")

    def cb(idx, ptr, n):
        u.reg_write(UC_ARM_REG_R0, ptr)
        u.reg_write(UC_ARM_REG_R1, n)
        u.reg_write(UC_ARM_REG_LR, idle + 1)
        u.emu_start(targets[idx], idle, count=30_000_000)
        require(u.reg_read(UC_ARM_REG_PC) == idle, f"Callback {idx} did not return to idle")
        return u.reg_read(UC_ARM_REG_R0)

    active = True
    cmd, out = BASE + 0x2A001, BASE + 0x2B001
    assert not cb(0, cmd, 96) and not cb(2, cmd, 96) and not cb(1, out, 96)
    bits.extend([1, int(mode == "nack")] + [int(x) for x in f"{0x123456785802:048b}"])
    u.mem_write(cmd, b"\xf1\xf7FM" + struct.pack("<I", 1))
    assert cb(2, cmd, 96) and cb(1, out, 96)
    assert read(out + 8) == dict(ok=0, nack=2, busy=1)[mode]
    assert read(0x400080) & 64 and not read(0x400088) & 64
    if mode == "ok":
        assert u.mem_read(out + 12, 6).hex() == "123456785802"
        assert edges[-64:-56] == [0, 0, 1, 0, 0, 0, 0, 1], edges
    print(mode, "passed")


if __name__ == "__main__":
    for mode in ("ok", "nack", "busy"):
        test(mode)
