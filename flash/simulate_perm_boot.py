"""Partial boot model. Hardware timing and USB are unverified."""

import struct
from pathlib import Path

from boot_pages import setup
from build_perm_prog import candidate
from unicorn import (
    UC_ARCH_ARM,
    UC_HOOK_CODE,
    UC_HOOK_MEM_READ,
    UC_HOOK_MEM_WRITE,
    UC_MEM_READ,
    UC_MODE_ARM,
    Uc,
)
from unicorn.arm_const import (
    UC_ARM_REG_CPSR,
    UC_ARM_REG_LR,
    UC_ARM_REG_PC,
    UC_ARM_REG_R0,
    UC_ARM_REG_R1,
    UC_ARM_REG_R4,
    UC_ARM_REG_R5,
    UC_ARM_REG_R7,
    UC_ARM_REG_R10,
    UC_ARM_REG_SP,
)

HERE = Path(__file__).resolve().parent
UFW_LAB = HERE.parent / "firmware"
PROG_SPI_BASE = 0x3D0000
PROG_VA_BASE = 0x00829000
PROG_SIZE = 0x0C0000


def require(cond, msg):
    if not cond:
        raise AssertionError(msg)


def _setup_spi_hook(uc: Uc, spi_prog: bytes, stall=0):
    pending = 0
    rest = b""
    selected = False
    tx_mode = False
    reads = []
    fake_timer = [0x03197500]

    def spi_bus(u, kind, addr, sz, val, ctx):
        nonlocal pending, rest, selected, tx_mode
        if addr == 0x400104 and kind == UC_MEM_READ:
            fake_timer[0] = (fake_timer[0] - 26000) & 0x03FFFFFF
            if fake_timer[0] > 0x03197500:
                fake_timer[0] = 0x03197500
            u.mem_write(addr, struct.pack("<I", fake_timer[0]))
            return
        if addr in (0x4F6004, 0x4F7004) and kind == UC_MEM_READ:
            u.mem_write(addr, struct.pack("<I", 1 << 19))
            return
        if (addr >> 16) != 0x4A:
            return
        off = addr - 0x4A0000
        if kind == UC_MEM_READ:
            if off == 0x04:
                flags = 0x104 if tx_mode else 0x40
                flags &= ~(0, 4, 0x100, 0x40)[stall]
                u.mem_write(addr, struct.pack("<I", flags))
            elif off == 0x1C:
                require(
                    selected and pending and rest,
                    f"SPI RX underrun sel={selected} pend={pending} rest={len(rest)}",
                )
                u.mem_write(addr, rest[:4].ljust(4, b"\x00"))
                rest = rest[4:]
                pending = max(0, pending - 4)
        elif off == 0x00:
            up = bool(val & 0x20)
            if selected and not up:
                require(
                    stall or (pending == 0 and not rest),
                    f"truncated SPI cmd pend={pending} rest={len(rest)}",
                )
            selected = up
            tx_mode = bool(val & 0x02)
        elif off == 0x0C:
            pending = val
        elif off == 0x18:
            require(
                selected and tx_mode and pending == 4,
                f"unexpected TX ctrl sel={selected} tx={tx_mode} pend={pending}",
            )
            tx = struct.pack("<I", val)
            require(tx[0] == 0x03, f"unexpected SPI opcode {tx.hex()}")
            saddr = (tx[1] << 16) | (tx[2] << 8) | tx[3]
            poff = saddr - PROG_SPI_BASE
            require(0 <= poff <= PROG_SIZE - 64, f"SPI read out of PROG: {hex(saddr)}")
            rest = bytes(spi_prog[poff : poff + 64])
            reads.append(saddr)
            pending = 0

    uc.hook_add(UC_HOOK_MEM_READ | UC_HOOK_MEM_WRITE, spi_bus, begin=0x400000, end=0x4FFFFF)
    return reads


def _parse_uart1_packets(stream: bytearray) -> list[bytes]:
    pkts = []
    i = 0
    while i < len(stream):
        if stream[i] != 0xAA:
            i += 1
            continue
        if i + 2 > len(stream):
            break
        cmd = stream[i + 1]
        if cmd == 0x00:
            if i + 663 <= len(stream) and stream[i + 662] == 0xBB:
                pkts.append(bytes(stream[i : i + 663]))
                i += 663
                continue
        elif cmd == 0x01:
            if i + 4 <= len(stream) and stream[i + 3] == 0xBB:
                pkts.append(bytes(stream[i : i + 4]))
                i += 4
                continue
        elif cmd == 0x02:
            if i + 4 <= len(stream) and stream[i + 3] == 0xBB:
                pkts.append(bytes(stream[i : i + 4]))
                i += 4
                continue
        elif cmd == 0x05:
            if i + 6 <= len(stream) and stream[i + 5] == 0xBB:
                pkts.append(bytes(stream[i : i + 6]))
                i += 6
                continue
        i += 1
    return pkts


def test_a_default_cold_boot(media_prog: bytes):
    helper = (UFW_LAB / "ufw_helper.bin").read_bytes()
    fm_ext = (UFW_LAB / "fm_ext.bin").read_bytes()
    ctrl_ext = (UFW_LAB / "ctrl_ext.bin").read_bytes()

    uc = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    setup(uc, media_prog)
    # GPIO bank 1 IN: row 0 = HIGH (Source NOT pressed)
    uc.mem_write(0x4000BC, struct.pack("<I", 0xFFFFFFFF))
    uc.mem_write(0x4000C0, struct.pack("<I", 0xFFFFFFFF))

    reads = _setup_spi_hook(uc, media_prog)
    uart1 = bytearray()

    # Verify all 3 SRAM segments match byte-for-byte right as Stage 2 jumps to 0x00800000,
    # then continue in the same clean run to ufw_helper.bin's idle loop @ 0x00801978.
    from unicorn import UC_HOOK_CODE

    entry_checked = []

    def check_entry(u, addr, sz, ctx):
        if addr == 0x00800000 and not entry_checked:
            entry_checked.append(True)
            require(
                bytes(u.mem_read(0x800000, len(helper))) == helper,
                "SRAM ufw_helper.bin mismatch @ 0x800000!",
            )
            require(
                bytes(u.mem_read(0x822000, len(fm_ext))) == fm_ext,
                "SRAM fm_ext.bin mismatch @ 0x800000!",
            )
            require(
                bytes(u.mem_read(0x823000, len(ctrl_ext))) == ctrl_ext,
                "SRAM ctrl_ext.bin mismatch @ 0x800000!",
            )

    h_entry = uc.hook_add(UC_HOOK_CODE, check_entry, begin=0x00800000, end=0x00800004)
    uc.emu_start(0x0084B14F, 0x00801978, count=15_000_000)
    uc.hook_del(h_entry)
    require(bool(entry_checked), "never entered 0x00800000!")
    require(
        uc.reg_read(UC_ARM_REG_PC) == 0x00801978,
        f"did not reach ufw idle loop: PC={hex(uc.reg_read(UC_ARM_REG_PC))}",
    )
    require(len(reads) == (51648 + 4096 + 8192) // 64, f"unexpected SPI read count: {len(reads)}")
    require(
        bytes(uc.mem_read(0x822000, len(fm_ext))) == fm_ext,
        "SRAM fm_ext.bin clobbered during startup!",
    )
    require(
        bytes(uc.mem_read(0x823000, len(ctrl_ext))) == ctrl_ext,
        "SRAM ctrl_ext.bin clobbered during startup!",
    )

    # Run idle_hook (CT01 ctrl_init + autonomous 24h Clock draw) with ZERO host USB commands!
    uc.reg_write(UC_ARM_REG_LR, 0x00801979)
    # Call ctrl_tick() directly via entry_idle hook at 0x00806a0d (which calls b63d then ct01 ctrl_tick)
    # First simulate timer tick advancing 5 ms so scan runs
    uc.mem_write(0x400104, struct.pack("<I", 0x03197500 - 26000 * 5))
    uart1.clear()
    # UART1 uses 0x4f6000 / 0x4f7000; capture TX bytes via producer's uart_write(port=1, buf, len)
    # so we inspect exact bytes regardless of hardware L2/UART FIFO staging.
    from unicorn import UC_HOOK_CODE as _UC_CODE

    def _cap_uart_write(u, addr, sz, ctx):
        port = u.reg_read(UC_ARM_REG_R0)
        buf = u.reg_read(UC_ARM_REG_R1)
        length = u.reg_read(UC_ARM_REG_R0 + 2)
        if port == 1 and 0 < length <= 256:
            uart1.extend(bytes(u.mem_read(buf, length)))

    h_uw = uc.hook_add(_UC_CODE, _cap_uart_write, begin=0x0080A2E0, end=0x0080A2E0)
    uc.reg_write(UC_ARM_REG_LR, 0x00801979)
    uc.emu_start(0x00823001, 0x00801978, count=5_000_000)
    uc.hook_del(h_uw)
    pkts = _parse_uart1_packets(uart1)
    require(
        b"\xaa\x02\x01\xbb" in pkts,
        f"missing AA 02 01 BB enable! got {[p[:4].hex() for p in pkts]}",
    )
    require(
        any(p[:2] == b"\xaa\x01" and p[-1] == 0xBB for p in pkts), "missing AA 01 bright packet!"
    )
    require(
        any(len(p) == 663 and p[:2] == b"\xaa\x00" and p[-1] == 0xBB for p in pkts),
        "missing 663B AA 00 24h Clock frame!",
    )

    # Verify OP_STATUS (UFW1) & OP_CTRL(0, 0) (CT01 mode=0) via registered dispatch table
    req_fn, in_fn = (
        struct.unpack_from("<II", helper, 0x19A8 + 8),
        struct.unpack_from("<I", helper, 0x19A8 + 4)[0],
    )
    req_entry = struct.unpack_from("<I", helper, 0x19A8 + 8)[0]
    cmd_p, out_p = 0x810000, 0x810100
    for op, b5, tag, want_magic in [(0, 0, 1, b"UFW1"), (10, 0, 2, b"CT01")]:
        cdb = struct.pack("<BBBBBBHI", 0xF1, 0xFA, 0x55, 0x46, op, b5, 0, tag)
        uc.mem_write(cmd_p, cdb)
        uc.reg_write(UC_ARM_REG_R0, cmd_p)
        uc.reg_write(UC_ARM_REG_R1, 96)
        uc.reg_write(UC_ARM_REG_LR, 0x00801979)
        uc.emu_start(req_entry, 0x00801978, count=500_000)
        require(uc.reg_read(UC_ARM_REG_R0) == 1, f"op={op} req rejected")
        uc.reg_write(UC_ARM_REG_R0, out_p)
        uc.reg_write(UC_ARM_REG_R1, 96)
        uc.reg_write(UC_ARM_REG_LR, 0x00801979)
        uc.emu_start(in_fn, 0x00801978, count=500_000)
        require(uc.reg_read(UC_ARM_REG_R0) == 1, f"op={op} in failed")
        rep = bytes(uc.mem_read(out_p, 96))
        require(rep[:4] == want_magic, f"op={op} bad magic {rep[:4]!r}")
        if op == 10:
            require(rep[8] == 0, f"CT01 expected mode=0 (Clock), got {rep[8]}")

    print(
        f"PASS Test A (Default cold boot -> Media 24h Clock + UFW1 + CT01): spi_reads={len(reads)} uart_pkts={len(pkts)}"
    )


def test_b_source_dual_boot(stock_prog: bytes, media_prog: bytes):
    def run_once(prog: bytes, press_source: bool):
        uc = Uc(UC_ARCH_ARM, UC_MODE_ARM)
        setup(uc, prog)
        before = (0x12345678, 0x98ABCDEF, 0x78040023, 0x0001D00D)
        uc.mem_write(0x40007C, struct.pack("<4I", *before))

        def matrix(u, kind, addr, size, val, _):
            d1, _, d2, out = struct.unpack("<4I", u.mem_read(0x40007C, 16))
            require(d1 & 1 and (d2 & 0x38000) == 0x30000 and not out & 0x8000, "bad Source scan")
            u.mem_write(addr, struct.pack("<I", 0 if press_source else 1))

        uc.hook_add(UC_HOOK_MEM_READ, matrix, begin=0x4000BC, end=0x4000BC)
        calls = []

        def trace_calls(u, addr, sz, ctx):
            if addr in (0x0084B324, 0x00852276):
                calls.append((hex(addr), u.reg_read(UC_ARM_REG_R0)))

        uc.hook_add(UC_HOOK_CODE, trace_calls, begin=0x0084B324, end=0x00852278)
        uc.reg_write(UC_ARM_REG_R4, 0x11111111)
        uc.reg_write(UC_ARM_REG_R5, 0x22222222)
        uc.reg_write(UC_ARM_REG_R7, 0x33333333)
        uc.emu_start(0x0084B14F, 0x00801C4C, count=5_000_000)
        sp = uc.reg_read(UC_ARM_REG_SP)
        saved = list(struct.unpack("<4I", uc.mem_read(sp, 16)))
        gpio = struct.unpack("<4I", uc.mem_read(0x40007C, 16))
        require(gpio == before, "GPIO registers changed at stock handoff")
        require(
            uc.reg_read(UC_ARM_REG_PC) == 0x801C4C and sp == 0x9FFFF0, "stock continuation failed"
        )
        return (
            calls,
            saved,
            uc.reg_read(UC_ARM_REG_LR),
            uc.reg_read(UC_ARM_REG_R0),
            uc.reg_read(UC_ARM_REG_CPSR),
        )

    expected = run_once(stock_prog, True)
    result = run_once(media_prog, True)
    require(expected == result, (expected, result))
    c_media, s_media = result[:2]
    print(
        f"PASS Test B (Source held -> matching stock handoff): calls={c_media} saved={[hex(x) for x in s_media]}"
    )


def test_c_corrupt_spi_guard(media_prog: bytes, stall=0):
    corrupt = bytearray(media_prog)
    if not stall:
        corrupt[0x081100] ^= 0x01  # flip 1 bit inside ufw_helper.bin in SPI
    uc = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    setup(uc, bytes(corrupt))
    uc.mem_write(0x4000BC, struct.pack("<I", 0xFFFFFFFF))
    uc.mem_write(0x4000C0, struct.pack("<I", 0xFFFFFFFF))
    _setup_spi_hook(uc, bytes(corrupt), stall)
    uc.emu_start(0x0084B14F, 0x00800000, count=2_000_000)
    pc = uc.reg_read(UC_ARM_REG_PC)
    require(
        pc != 0x00800000 and 0x00825000 <= pc < 0x00825200,
        f"expected safe Stage 2 halt, got PC={hex(pc)}",
    )
    require(uc.reg_read(UC_ARM_REG_R10) == (stall or 4), "incorrect fault code")
    require(bytes(uc.mem_read(pc, 4)) == bytes.fromhex("feffffea"), "did not park")
    require(not uc.mem_read(0x4A0000, 1)[0] & 0x20, "CS still asserted")
    print(f"PASS fault {stall or 4}, CS released and partial image blocked")


def main():
    stock, media = candidate()
    test_a_default_cold_boot(media)
    test_b_source_dual_boot(stock, media)
    for stall in range(4):
        test_c_corrupt_spi_guard(media, stall)
    print("Offline checks passed. Hardware boot remains unverified.")


if __name__ == "__main__":
    main()
