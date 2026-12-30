"""Offline-only. No USB, board access or deployable modified image output."""

import hashlib
import os
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

from unicorn import (
    UC_ARCH_ARM,
    UC_HOOK_CODE,
    UC_HOOK_MEM_READ,
    UC_HOOK_MEM_WRITE,
    UC_MEM_READ,
    UC_MODE_ARM,
    Uc,
)
from unicorn.arm_const import UC_ARM_REG_LR, UC_ARM_REG_PC, UC_ARM_REG_R0, UC_ARM_REG_R1

HERE = Path(__file__).resolve().parent
BASE = 0x800000
SIZE = 1 << 23
ID = bytes.fromhex("c8401700")
LLVM = Path(os.environ["LLVM_BIN"])


def require(test, reason):
    if not test:
        raise ValueError(reason)


def digest(b):
    return hashlib.sha256(b).hexdigest()


def model():
    data = bytearray((HERE.parent / "build/producer.bin").read_bytes())
    require(
        digest(data) == "16e8f88e37f93f3a061e6f3253e4b4ea7f7e9b57de26a93b4e9b0b9ace1afa78",
        "unexpected base",
    )
    with tempfile.TemporaryDirectory() as place:
        obj = Path(place) / "reader.o"
        raw = Path(place) / "text.bin"
        subprocess.run(
            [
                LLVM / "clang",
                "-target",
                "arm-none-eabi",
                "-mcpu=arm926ej-s",
                "-mthumb",
                "-c",
                HERE / "reader.S",
                "-o",
                obj,
            ],
            check=True,
        )
        require(
            b"R_ARM" not in subprocess.check_output([LLVM / "llvm-objdump", "-r", obj]),
            "relocations",
        )
        subprocess.run(
            [LLVM / "llvm-objcopy", "-O", "binary", "--only-section=.text", obj, raw], check=True
        )
        stub = raw.read_bytes()
    require(len(stub) <= 0x210, "table space")
    data[0x1EA:0x1EC] = b"\0\x21"  # zero legacy dispatch entries
    data[0xC650:0xC870] = bytes(0x220)
    data[0xC660 : 0xC660 + len(stub)] = stub
    targets = (BASE + 0xC661, BASE + 0xC6B1, BASE + 0xC665)
    struct.pack_into("<III", data, 0x19A8, *targets)
    return bytes(data), targets


def run(full):
    code, targets = model()
    flash = hashlib.shake_256(b"SYNTHETIC flash only, not TimeBox data").digest(SIZE)
    cpu = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    cpu.mem_map(BASE, 0x30000)
    cpu.mem_write(BASE, code + b"\xff" * 52)
    cpu.mem_map(0x400000, 0x100000)
    idle = BASE + 0x1978
    operations = []
    pending = 0
    rest = b""
    ident = ID
    selected = False

    def bus(u, kind, addr, w, v, ctx):
        nonlocal pending, rest, selected
        if addr == 0x4F6004 and kind == UC_MEM_READ:
            u.mem_write(addr, struct.pack("<I", 1 << 19))
        if (addr >> 16) not in (0x4A, 0x4E):
            return
        require(addr >> 16 == 0x4A and w == 4, ("unexpected SPI bus", hex(addr)))
        off = addr - 0x4A0000
        if kind == UC_MEM_READ:
            if off == 4:
                u.mem_write(addr, struct.pack("<I", 0x144))
            elif off == 0x1C:
                require(selected and pending and rest, "RX underrun")
                u.mem_write(addr, rest[:4].ljust(4, b"\0"))
                rest = rest[4:]
                pending = max(0, pending - 4)
            else:
                require(off == 0, "unexpected read")
        elif off == 0:
            up = bool(v & 32)
            if selected and not up:
                require(not pending and not rest, "truncated command")
            selected = up
        elif off in (0x10, 0x14):
            require(v == 0, "DMA")
        elif off == 0xC:
            require(selected and not pending and v in (1, 3, 4, 128), ("length", v, selected))
            pending = v
            if rest:
                require(len(rest) == v, "read length")
        elif off == 0x18:
            require(selected and pending in (1, 4) and not rest, "TX state")
            tx = struct.pack("<I", v)[:pending]
            if tx == b"\x9f":
                rest = ident[:3]
            elif len(tx) == 4 and tx[0] == 3:
                start = int.from_bytes(tx[1:], "big")
                require(start % 128 == 0 and start <= SIZE - 128, "address")
                rest = flash[start : start + 128]
            else:
                raise ValueError(("unexpected SPI opcode", tx))
            operations.append(tx)
            pending = 0
        else:
            raise ValueError(("SPI register", hex(addr)))

    def forbidden(*args):
        raise ValueError("legacy setup or write path")

    for off in (0x23A, 0x1552, 0x3ADC, 0x4754, 0xA4B0, 0x14EC, 0x180C, 0x1832, 0x185E, 0x1894):
        cpu.hook_add(UC_HOOK_CODE, forbidden, begin=BASE + off, end=BASE + off)
    cpu.hook_add(UC_HOOK_MEM_READ | UC_HOOK_MEM_WRITE, bus, begin=0x400000, end=0x4FFFFF)
    cpu.emu_start(BASE, idle, count=500000)
    require(cpu.reg_read(UC_ARM_REG_PC) == idle and not operations, "initialization")
    require(
        struct.unpack("<III", cpu.mem_read(0x81CA38, 12)) == (targets[2], targets[1], targets[0]),
        "registered callbacks",
    )
    cmd = BASE + 0x2A001
    out = BASE + 0x2B000

    def callback(index, ptr, length):
        cpu.reg_write(UC_ARM_REG_R0, ptr)
        cpu.reg_write(UC_ARM_REG_R1, length)
        cpu.reg_write(UC_ARM_REG_LR, idle + 1)
        cpu.emu_start(targets[index], idle, count=40000)
        require(
            cpu.reg_read(UC_ARM_REG_PC) == idle and not selected and not pending and not rest,
            "callback unfinished",
        )
        return cpu.reg_read(UC_ARM_REG_R0)

    def ask(page, opcode=0xE2, length=272):
        cpu.mem_write(cmd, struct.pack("<BBBBH10x", 241, opcode, 82, 79, page))
        return callback(2, cmd, length)

    for op in range(256):
        if op != 0xE2:
            require(not ask(0, op), "accepted legacy command")
    for p in (32768, 65535):
        require(not ask(p), "range")
    for length in (0, 8, 256, 271, 273, 0xFFFFFFFF):
        require(not ask(0, length=length), "bad length")
    require(not callback(0, out, 272) and not callback(1, out, 272), "stale read or OUT")
    require(ask(0) and not callback(1, out, 271) and not callback(1, out, 272), "one-shot")
    require(not operations, "unexpected SPI during negative cases")
    ident = b"\xc8\x40\x18\x00"
    require(ask(0) and not callback(1, out, 272) and operations == [b"\x9f"], "wrong chip accepted")
    ident = ID
    print(
        "PASS startup, callback registration, invalid subcommands, bounds, stale requests, wrong chip",
        flush=True,
    )

    def read(page):
        operations.clear()
        pos = page * 256
        cpu.mem_write(out - 4, b"X" * 280)
        require(ask(page) and callback(1, out, 272), "read callback")
        frame = bytes(cpu.mem_read(out - 4, 280))
        require(frame[:4] == frame[-4:] == b"XXXX", "buffer overrun")
        require(
            frame[4:20] == b"TBR1" + struct.pack("<I", pos) + ID + struct.pack("<I", 256), "header"
        )
        require(
            operations
            == [b"\x9f"] + [b"\x03" + (pos + delta).to_bytes(3, "big") for delta in (0, 128)],
            ("unexpected transfer", operations),
        )
        require(frame[20:276] == flash[pos : pos + 256], ("data", pos))
        return frame[20:276]

    for p in (0, 1, 255, 256, 257, 16383, 16384, 32766, 32767):
        read(p)
    print("PASS first, last and boundary pages. Model digest", digest(code), flush=True)
    if full:
        for pages in (range(32768), range(32767, -1, -1)):
            copy = bytearray(SIZE)
            for i, page in enumerate(pages):
                copy[page * 256 : page * 256 + 256] = read(page)
                if i % 8192 == 8191:
                    print("Verified", i + 1, "pages", flush=True)
            require(copy == flash, "coverage")
            print("PASS synthetic 8 MiB, order", pages.step, "SHA-256", digest(copy), flush=True)


if __name__ == "__main__":
    run("--full" in sys.argv)
