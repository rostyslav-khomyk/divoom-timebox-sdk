"""Offline-only BurnTool transfer and TimeBox helper verification. No USB APIs."""

import hashlib
import struct
import sys
from pathlib import Path
import subprocess
import zipfile

import pefile
from unicorn import (
    Uc,
    UC_ARCH_X86,
    UC_MODE_32,
    UC_HOOK_CODE,
    UC_ARCH_ARM,
    UC_MODE_ARM,
    UC_HOOK_MEM_WRITE,
    UC_HOOK_MEM_READ,
)
from unicorn.x86_const import UC_X86_REG_EAX, UC_X86_REG_ESP, UC_X86_REG_EIP
from unicorn.arm_const import UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_LR, UC_ARM_REG_PC

BASE = 0x800000
DIGESTS = {
    "producer_ak10xxC_spi.bin": "16e8f88e37f93f3a061e6f3253e4b4ea7f7e9b57de26a93b4e9b0b9ace1afa78",
    "transc.dll": "60746a4ddcf3c7d6b88f5f52d32fc1b60109d06c02428df553dc4533ff548bb5",
    "USBTransc.dll": "1f14e8f4de20ff59262f13ccb881434cc8211aa51b2facdc38d51539d70b2dc5",
}


def check(condition, message):
    if not condition:
        raise ValueError(message)


def artifacts(path):
    with zipfile.ZipFile(path) as z:
        result = []
        for name, digest in DIGESTS.items():
            (item,) = (i for i in z.infolist() if i.filename.split("/")[-1] == name)
            check(item.file_size < 100000, name)
            binary = z.read(item)
            check(hashlib.sha256(binary).hexdigest() == digest, "Unknown artifact " + name)
            result.append(binary)
        return result


def pack(*values):
    return struct.pack("<" + "I" * len(values), *values)


def words(uc, ptr, n=1):
    return struct.unpack("<" + "I" * n, uc.mem_read(ptr, 4 * n))


def transfer(helper, lib, usb):
    """Emulate both DLLs in disjoint address ranges, stopping at Windows I/O."""
    em = Uc(UC_ARCH_X86, UC_MODE_32)
    em.mem_map(0x100000, 0x100000)
    first, second = 0x10000000, 0x20000000
    for target, blob in [(first, lib), (second, usb)]:
        pe = pefile.PE(data=blob)
        if target != first:
            pe.relocate_image(target)
        em.mem_map(target, 0x20000)
        em.mem_write(target, pe.get_memory_mapped_image())
    # No Win32 imports are resolved to real libraries. Model a single open channel.
    for slot in [
        0xA034,
        0xA038,
        0xA03C,
        0xA040,
        0xA050,
        0xA054,
        0xA058,
        0xA064,
        0xA094,
        0x16320,
        0xA044,
        0xA078,
    ]:
        em.mem_write(first + slot, pack(0x100000 + slot))
    em.mem_write(first + 0xA214, pack(second + 0x27F0))
    em.mem_write(first + 0xCF1C, pack(77))
    em.mem_write(second + 0xA1E8, pack(77))
    sp = 0x1F0000
    end = 0x101000
    em.mem_write(sp, pack(end, 0, 0x112000, BASE))
    em.reg_write(UC_X86_REG_ESP, sp)
    pos = 0
    heap = 0x120000
    ram = bytearray()
    sent, verified, started, packets = [], [], [], []

    def intercept(u, pc, size, data):
        nonlocal pos, heap
        stack = u.reg_read(UC_X86_REG_ESP)
        ret, *arg = words(u, stack, 9)
        pop, rv = 0, 1
        if pc == second + 0x16E0:
            # SCSI wrapper replaced by a bytearray. No OS passthrough.
            handle, direction, _, ptr, length, cmd = arg[:6]
            header = bytes(u.mem_read(cmd, 16))
            dest, count = struct.unpack_from("<II", header, 5)
            check(handle == 77 and header[0] == 0xF1, "unexpected request")
            packets.append(header)
            off = dest - BASE
            if header[1] == 0x3F:
                check(
                    direction == 0 and length == count and 0 < count <= 4096, "bad transfer length"
                )
                check(
                    off == len(ram) and off + count <= len(helper) + 52,
                    f"noncontiguous {dest:x} {off} {len(ram)} {count}",
                )
                block = bytes(u.mem_read(ptr, length))
                check(
                    block == helper[off : off + length].ljust(length, b"\xff"),
                    "unexpected helper data",
                )
                sent.append(length)
                ram.extend(block)
            elif header[1] == 0x7F:
                check(
                    direction == 1 and length == count and 0 <= off <= len(ram) - count,
                    "unexpected readback",
                )
                verified.append((off, count))
                u.mem_write(ptr, bytes(ram[off : off + length]))
            elif header[1] == 0x9F:
                check(dest == BASE and length == 0, "unexpected start")
                started.append(dest)
            elif header[1] == 0x83:
                check(direction == 0 and length == 0, "bad mode")
            elif header[1] == 0x84:
                check(direction == 1 and length == 8, "bad query")
                u.mem_write(ptr, pack(0x1740EF, 1))
            else:
                raise ValueError("unknown request")
        elif pc == first + 0x7B80:
            pass  # diagnostic text
        else:
            api = pc - 0x100000
            if api == 0xA034:
                check(arg[1] == 0x80000000, "expected file read")
                pop, rv = 7, 42
            elif api == 0xA038:
                pop, rv = 2, len(helper)
            elif api == 0xA03C:
                block = helper[pos : pos + arg[2]]
                u.mem_write(arg[1], block)
                u.mem_write(arg[3], pack(len(block)))
                pos += len(block)
                pop = 5
            elif api == 0xA040:
                check(arg[1:4] == [0, 0, 0], "unexpected seek")
                pos, pop, rv = 0, 4, 0
            elif api == 0xA094:
                pop, rv = 2, heap
                heap += arg[1]
            elif api == 0xA050:
                pop, rv = 1, arg[0]
            elif api in (0xA054, 0xA058, 0xA064):
                pop = 1
            elif api == 0xA044:
                pop = 3
            elif api == 0xA078:
                pop, rv = 2, 0
            elif api != 0x16320:
                raise ValueError(hex(pc))
        u.reg_write(UC_X86_REG_EAX, rv)
        u.reg_write(UC_X86_REG_ESP, stack + 4 + 4 * pop)
        u.reg_write(UC_X86_REG_EIP, ret)

    for lo, hi in [
        (0x10A000, 0x117000),
        (first + 0x7B80, first + 0x7B80),
        (second + 0x16E0, second + 0x16E0),
    ]:
        em.hook_add(UC_HOOK_CODE, intercept, begin=lo, end=hi)
    em.emu_start(first + 0x2AD0, end, count=500000)
    check(em.reg_read(UC_X86_REG_EIP) == end, "instruction budget reached")
    status = em.reg_read(UC_X86_REG_EAX)
    if status == 1:
        # After the vendor trace has ended in a simulated jump, independently
        # replay the DLL read routine for the omitted tail against the same RAM.
        # The C probe inserts this read BEFORE its simulated jump.
        for entry, args in [
            (0x67A0, (0, BASE + 49152, 0x115000, 2444, 0)),
            (0x35F0, (0, 1)),
            (0x3730, (0, 254, 254, 0x114000, 0x114004)),
        ]:
            em.mem_write(sp, pack(end, *args))
            em.reg_write(UC_X86_REG_ESP, sp)
            em.emu_start(first + entry, end, count=10000)
            check(em.reg_read(UC_X86_REG_EIP) == end and em.reg_read(UC_X86_REG_EAX) == 1, "DLL ID")
        check(bytes(em.mem_read(0x115000, 2444)) == helper[-2444:], "tail comparison")
        check(words(em, 0x114000, 2) == (0x1740EF, 1), "ID return")
    return sent, verified, started, status, packets


def identify(helper, jedec, command, get_id):
    """Run the actual ARM image using simulated registers and USB callbacks."""
    em = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    em.mem_map(BASE, 0x30000)
    em.mem_write(BASE, helper + b"\xff" * 52)
    em.mem_map(0x400000, 0x100000)
    spi = []
    trace = set()
    idle = BASE + 0x1978

    def execute(u, pc, size, data):
        check(BASE <= pc < BASE + len(helper), "outside helper")
        off = pc - BASE
        check(
            off not in (0x23A, 0x1552, 0x3ADC, 0x4754, 0xA4B0, 0x14EC),
            "unexpected flash setup or mutation path",
        )
        trace.add(off)

    def bus(u, kind, addr, width, val, data):
        from unicorn import UC_MEM_READ

        if addr == 0x4F6004 and kind == UC_MEM_READ:
            u.mem_write(addr, pack(1 << 19))  # console ready
        if addr >> 16 not in (0x4A, 0x4E):
            return
        check(addr >> 16 == 0x4A, "second SPI bus touched")
        if kind == UC_MEM_READ:
            if addr == 0x4A0004:
                u.mem_write(addr, pack(0x104))  # ready, complete
            elif addr == 0x4A001C:
                spi.append(("receive", 3))
                u.mem_write(addr, jedec + b"\0")
            else:
                check(addr == 0x4A0000, "unmodeled SPI read")
        elif addr == 0x4A000C:
            spi.append(("count", val))
        elif addr == 0x4A0018:
            spi.append(("send", val & 255))
        else:
            check(addr in (0x4A0000, 0x4A0010, 0x4A0014), "unmodeled SPI write")

    em.hook_add(UC_HOOK_CODE, execute)
    em.hook_add(UC_HOOK_MEM_READ | UC_HOOK_MEM_WRITE, bus, begin=0x400000, end=0x4FFFFF)
    em.emu_start(BASE, idle, count=500000)
    check(em.reg_read(UC_ARM_REG_PC) == idle and not spi, "startup")
    check(bytes(em.mem_read(BASE + len(helper), 52)) == bytes(52), "BSS initialization")
    ptr = BASE + 0x2A000

    def callback(index, payload, length):
        # The three registered callbacks are stored in the producer's literal pool.
        (entry,) = words(em, BASE + 0x19A8 + index * 4)
        em.mem_write(ptr, payload)
        em.reg_write(UC_ARM_REG_R0, ptr)
        em.reg_write(UC_ARM_REG_R1, length)
        em.reg_write(UC_ARM_REG_LR, idle + 1)
        em.emu_start(entry, idle, count=150000)
        check(
            em.reg_read(UC_ARM_REG_PC) == idle and em.reg_read(UC_ARM_REG_R0) == 1,
            "callback failed",
        )

    callback(2, command, 0)
    check(not spi, "unexpected SPI before ID")
    results = []
    for _ in range(2):
        callback(2, get_id, 8)
        callback(1, bytes(8), 8)
        results.append(bytes(em.mem_read(ptr, 8)))
    check(results[0] == results[1], "inconsistent ID")
    check(spi == 2 * [("count", 1), ("send", 0x9F), ("count", 3), ("receive", 3)], str(spi))
    check({0x6E4, 0x724, 0x14B4, 0xADDC, 0x2CE}.issubset(trace), "unexpected code path")
    return bytes(em.mem_read(ptr, 8))


def verify(path, commands):
    with open(path, "rb") as f:
        digest = hashlib.sha256(f.read()).hexdigest()
    check(
        digest
        in {
            "414dbf5fab092407232e50235a7e105193e83fa1d23fad2f644ea9c0817acf8a",
            "d08e5fb62e9dfad477ccb3ae22067ccb116bc074bb1b4a71d1ea4949a17b1c81",
        },
        "Expected one of the original TimeBox archives",
    )
    helper, lib, usb = artifacts(path)
    sent, reads, jumps, result, packets = transfer(helper, lib, usb)
    check(result == 1 and jumps == [BASE], "vendor simulation")
    check(sent == [4096] * 12 + [2496], "unexpected upload plan")
    check(reads == [(i * 4096, 4096) for i in range(12)] + [(49152, 2496)], "read plan")
    check(len(packets) == 29, "unexpected command count")
    # First 25 are the stock upload/readback, then stock jump. Move the
    # independently generated tail read in front of the jump and double ID.
    expected = packets[:25] + [packets[26], packets[25], packets[27], packets[28], packets[28]]
    check(commands == expected, "compiled probe differs from modeled transactions")
    print("12 x 4096 + 2496 transferred, including 52 bytes of padding.")
    print("DLL and C traces match with full tail verification and repeated ID query.")
    for code in ("ef4017", "c84017", "c22017", "ef4018", "c84018", "ffffff", "000000"):
        part = bytes.fromhex(code)
        check(
            identify(helper, part, commands[-3], commands[-2]) == part + b"\0" + pack(1),
            "unexpected ARM reply",
        )
    print("ARM startup + SPI mode + two ID queries passed for seven synthetic IDs.")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        raise SystemExit("Pass the individual original TimeBox ZIP file(s).")
    build = Path(__file__).resolve().parents[1] / "build"
    # The mock target has no USB library and is a separate binary from the utility.
    test = subprocess.run(
        [build / "mock", build / "producer.bin", "--trace"],
        check=True,
        capture_output=True,
        text=True,
    )
    commands = [
        bytes.fromhex(line.split()[1])
        for line in test.stdout.splitlines()
        if line.startswith("mock-cdb ")
    ]
    for arg in sys.argv[1:]:
        print(Path(arg).name)
        verify(arg, commands)
