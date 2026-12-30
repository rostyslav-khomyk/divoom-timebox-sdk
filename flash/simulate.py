"""Offline Unicorn verification for flash (strictly pinned to PROG 0x3d0000..0x48ffff)."""

import hashlib
import os
import struct
import subprocess
import tempfile
from pathlib import Path

from unicorn import (
    UC_ARCH_ARM,
    UC_HOOK_MEM_READ,
    UC_HOOK_MEM_WRITE,
    UC_MEM_READ,
    UC_MODE_ARM,
    Uc,
)
from unicorn.arm_const import UC_ARM_REG_LR, UC_ARM_REG_R0, UC_ARM_REG_R1

HERE = Path(__file__).resolve().parent
BASE = 0x800000
CODE_OFF = 0x6A00
RAMP_OFF = 0x7700
SIZE = 1 << 23
PROG_START = 0x3D0000
PROG_END = 0x490000
ID = bytes.fromhex("c8401700")
LLVM = Path(os.environ["LLVM_BIN"])
PRODUCER_SHA = "16e8f88e37f93f3a061e6f3253e4b4ea7f7e9b57de26a93b4e9b0b9ace1afa78"


def require(cond, msg):
    if not cond:
        raise AssertionError(msg)


def digest(b):
    return hashlib.sha256(b).hexdigest()


def build_image():
    data = bytearray((HERE.parent / "build/producer.bin").read_bytes())
    require(digest(data) == PRODUCER_SHA, "producer mismatch")
    with tempfile.TemporaryDirectory() as place:
        obj = Path(place) / "prog.o"
        raw = Path(place) / "prog.bin"
        subprocess.run(
            [
                LLVM / "clang",
                "-target",
                "arm-none-eabi",
                "-mcpu=arm926ej-s",
                "-mthumb",
                "-c",
                HERE / "prog.S",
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
    require(len(stub) <= (RAMP_OFF - CODE_OFF), f"Stub too large: {len(stub)}")
    data[0x1EA:0x1EC] = b"\x00\x21"
    data[0xC650:0xC870] = bytes(0x220)
    data[CODE_OFF : CODE_OFF + len(stub)] = stub
    targets = (BASE + CODE_OFF + 1, BASE + CODE_OFF + 5, BASE + CODE_OFF + 9)
    struct.pack_into("<III", data, 0x19A8, *targets)
    return bytes(data), targets, stub


def run():
    code, targets, stub = build_image()
    flash = bytearray(hashlib.shake_256(b"SYNTHETIC PROG test").digest(SIZE))
    orig_outside = bytes(flash[:PROG_START]) + bytes(flash[PROG_END:])
    cpu = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    cpu.mem_map(BASE, 0x30000)
    cpu.mem_write(BASE, code + b"\xff" * 52)
    cpu.mem_map(0x400000, 0x100000)
    idle = BASE + 0x1978

    pending = 0
    rest = b""
    selected = False
    wren = False
    pp_addr = None
    pp_buf = bytearray()
    erases = []
    writes = []

    def bus(u, kind, addr, w, v, ctx):
        nonlocal pending, rest, selected, wren, pp_addr, pp_buf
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
                u.mem_write(addr, rest[:4].ljust(4, b"\x00"))
                rest = rest[4:]
                pending = max(0, pending - 4)
        elif off == 0:
            up = bool(v & 32)
            if selected and not up:
                require(not pending and not rest, f"truncated cmd pend={pending} rest={len(rest)}")
                if pp_addr is not None:
                    require(
                        PROG_START <= pp_addr <= PROG_END - 256 and len(pp_buf) == 256,
                        f"BAD PP {hex(pp_addr)} len={len(pp_buf)}",
                    )
                    for i, b in enumerate(pp_buf):
                        flash[pp_addr + i] &= b
                    writes.append((pp_addr, len(pp_buf)))
                    pp_addr = None
                    pp_buf = bytearray()
                    wren = False
            selected = up
        elif off == 0xC:
            pending = v
        elif off == 0x18:
            tx = struct.pack("<I", v)[: min(4, pending)]
            if pp_addr is not None:
                pp_buf.extend(tx)
                pending = max(0, pending - len(tx))
                return
            if tx == b"\x9f":
                rest = ID[:3]
            elif tx == b"\x06":
                wren = True
            elif tx == b"\x05":
                rest = b"\x00"
            elif len(tx) == 4 and tx[0] == 0x03:
                start = int.from_bytes(tx[1:], "big")
                require(PROG_START <= start <= PROG_END - 128, f"FORBIDDEN READ {hex(start)}")
                rest = bytes(flash[start : start + 128])
            elif len(tx) == 4 and tx[0] == 0x20:
                start = int.from_bytes(tx[1:], "big")
                require(
                    wren and PROG_START <= start <= PROG_END - 4096 and start % 4096 == 0,
                    f"FORBIDDEN ERASE {hex(start)}",
                )
                flash[start : start + 4096] = b"\xff" * 4096
                erases.append(start)
                wren = False
            elif len(tx) == 4 and tx[0] == 0x02:
                start = int.from_bytes(tx[1:], "big")
                require(
                    wren and PROG_START <= start <= PROG_END - 256 and start % 256 == 0,
                    f"FORBIDDEN PP {hex(start)}",
                )
                pp_addr = start
                pp_buf = bytearray()
            else:
                raise ValueError(("unexpected SPI tx", tx))
            pending = max(0, pending - len(tx))

    cpu.hook_add(UC_HOOK_MEM_READ | UC_HOOK_MEM_WRITE, bus, begin=0x400000, end=0x4FFFFF)
    cpu.emu_start(BASE, idle, count=500000)

    cmd_p, out_p = BASE + 0x2A001, BASE + 0x2B000

    def send_cdb(cdb16):
        cpu.mem_write(cmd_p, cdb16)
        cpu.reg_write(UC_ARM_REG_R0, cmd_p)
        cpu.reg_write(UC_ARM_REG_R1, 320)
        cpu.reg_write(UC_ARM_REG_LR, idle + 1)
        cpu.emu_start(targets[2], idle, count=500000)
        require(cpu.reg_read(UC_ARM_REG_R0) == 1, f"req rejected {cdb16.hex()}")
        cpu.reg_write(UC_ARM_REG_R0, out_p)
        cpu.reg_write(UC_ARM_REG_R1, 320)
        cpu.reg_write(UC_ARM_REG_LR, idle + 1)
        cpu.emu_start(targets[1], idle, count=5000000)
        require(cpu.reg_read(UC_ARM_REG_R0) == 1, f"in failed {cdb16.hex()}")
        require(not selected and not pending and not rest and pp_addr is None, "SPI left active!")
        raw = bytes(cpu.mem_read(out_p, 320))
        magic, tag, st, jedec, aux, op, addr = struct.unpack_from("<4sIIIIII", raw, 0)
        require(magic == b"PRG1", f"bad magic {magic!r}")
        return st, jedec, aux, raw[0x40:0x140]

    def op_addr(op, addr, tag=1):
        cdb = struct.pack(
            "<BBBBBBBBI",
            0xF1,
            0xFA,
            0x50,
            0x47,
            op,
            (addr >> 16) & 0xFF,
            (addr >> 8) & 0xFF,
            addr & 0xFF,
            tag,
        )
        return send_cdb(cdb[:16])

    # 1. Verify hard-bounds rejection in ARM for BOOT, BIOS1, PROG1, LEAVE, and misaligned PROG
    for bad_op, bad_addr in [
        (1, 0x000000),
        (1, 0x3C0000),
        (1, 0x490000),
        (1, 0x550000),
        (1, 0x3D0100),
        (2, 0x3D0080),
        (0, 0x3CFFE0),
        (0, 0x490000),
    ]:
        st, _, _, _ = op_addr(bad_op if bad_op != 2 else 3, bad_addr, 9)
        require(
            st == 10, f"expected bounds reject (10) for op={bad_op} addr={hex(bad_addr)}, got {st}"
        )

    # 2. Verify read 256B inside PROG
    st, jedec, _, data0 = op_addr(0, 0x3D0000, 1)
    require(
        st == 0 and jedec == 0x1740C8 and data0 == bytes(flash[0x3D0000:0x3D0100]),
        "op0 read mismatch",
    )

    # 3. Verify erase 4K at 0x3D0000
    st, _, _, _ = op_addr(1, 0x3D0000, 2)
    require(st == 0 and bytes(flash[0x3D0000:0x3D1000]) == b"\xff" * 4096, "op1 erase failed")

    # 4. Verify incomplete stage rejected (status=11)
    st, _, _, _ = op_addr(3, 0x3D0000, 3)
    require(st == 11, f"expected incomplete stage err 11, got {st}")

    # 5. Stage 256B via 32 x 8B chunks and commit at 0x3D0000 + readback check
    payload = bytes((i * 37 ^ 0xA5) & 0xFF for i in range(256))
    for ch in range(32):
        cdb = (
            struct.pack("<BBBBBBH", 0xF1, 0xFA, 0x50, 0x47, 2, ch, ch + 1)
            + payload[ch * 8 : (ch + 1) * 8]
        )
        st, _, mask, _ = send_cdb(cdb)
        require(st == 0, f"stage chunk {ch} failed st={st}")
    require(mask == 0xFFFFFFFF, f"bad stage_mask {hex(mask)}")
    st, _, _, rb = op_addr(3, 0x3D0000, 4)
    require(
        st == 0 and rb == payload and bytes(flash[0x3D0000:0x3D0100]) == payload,
        "commit256 mismatch!",
    )

    # 6. Verify zero bytes outside PROG changed
    require(
        bytes(flash[:PROG_START]) + bytes(flash[PROG_END:]) == orig_outside,
        "OUTSIDE PROG CORRUPTED!",
    )
    print(
        f"PASS flash simulation! stub={len(stub)}B/{RAMP_OFF - CODE_OFF}B erases={len(erases)} writes={len(writes)}"
    )


if __name__ == "__main__":
    run()
