"""Offline-only Unicorn multi-turn verification for UFW1 (LED2 + SP11 + MIS5 + KEY1)."""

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
RAMP_OFF = 0x5600
RAMP_SIZE = 0xC90
CODE_OFF = 0x6A00
SCRATCH_OFF = 0x81B0
SCRATCH_END = 0x8450
SLOT_END = 0x8460
STATE_BASE = 0x80C650
STATE_END = 0x80C870
LLVM = Path(os.environ["LLVM_BIN"])

PRODUCER_SHA = "16e8f88e37f93f3a061e6f3253e4b4ea7f7e9b57de26a93b4e9b0b9ace1afa78"
RAMP_SHA = "904d93e699354b38aca448e1cf1e9ff17d649dac01aab4b256f81605a4a737fe"
FORBIDDEN_OFFS = (0x23A, 0x1552, 0x3ADC, 0x4754, 0xA4B0, 0x14EC, 0x180C, 0x1832, 0x185E, 0x1894)


def require(cond, msg):
    if not cond:
        raise AssertionError(msg)


def digest(b):
    return hashlib.sha256(b).hexdigest()


def encode_aa00_ref(rgb363):
    pkt = bytearray(663)
    pkt[0], pkt[1], pkt[662] = 0xAA, 0x00, 0xBB
    for y in range(11):
        for x in range(11):
            mask = 1 << (10 - x)
            hi, lo = (mask >> 8) & 0xFF, mask & 0xFF
            idx = (y * 11 + x) * 3
            for c in range(3):
                lvl = rgb363[idx + c]
                for p in range(10):
                    if lvl > p:
                        off = 2 + y * 60 + p * 6 + c * 2
                        pkt[off] |= hi
                        pkt[off + 1] |= lo
    return bytes(pkt)


def asymmetric_pattern():
    buf = bytearray(512)

    def px(x, y, r, g, b):
        i = (y * 11 + x) * 3
        buf[i], buf[i + 1], buf[i + 2] = r, g, b

    for y in range(3):
        for x in range(3):
            px(x, y, 10, 0, 0)
    for y in range(3):
        for x in range(8, 11):
            px(x, y, 0, 10, 0)
    for y in range(8, 11):
        for x in range(3):
            px(x, y, 0, 0, 10)
    px(10, 10, 10, 10, 0)
    for d in range(3, 8):
        px(5, d, 10, 10, 10)
        px(d, 5, 10, 10, 10)
    return bytes(buf)


def compile_stub():
    with tempfile.TemporaryDirectory() as place:
        obj = Path(place) / "ufw.o"
        raw = Path(place) / "ufw.bin"
        subprocess.run(
            [
                LLVM / "clang",
                "-target",
                "arm-none-eabi",
                "-mcpu=arm926ej-s",
                "-mthumb",
                "-c",
                HERE / "ufw.S",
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
    max_len = SCRATCH_OFF - CODE_OFF
    require(len(stub) <= max_len, f"Stub too large: {len(stub)} > {max_len}")
    return stub


def compile_fm_ext():
    with tempfile.TemporaryDirectory() as place:
        obj = Path(place) / "fm_ext.o"
        raw = Path(place) / "fm_ext.bin"
        subprocess.run(
            [
                LLVM / "clang",
                "-target",
                "arm-none-eabi",
                "-mcpu=arm926ej-s",
                "-mthumb",
                "-c",
                HERE / "fm_ext.S",
                "-o",
                obj,
            ],
            check=True,
        )
        relocs = subprocess.check_output([LLVM / "llvm-objdump", "-r", obj], text=True)
        require("R_ARM" not in relocs, f"Unexpected fm_ext relocations:\n{relocs}")
        subprocess.run(
            [LLVM / "llvm-objcopy", "-O", "binary", "--only-section=.text", obj, raw],
            check=True,
        )
        fm = raw.read_bytes()
    require(len(fm) <= 0x0F00, f"fm_ext too large: {len(fm)} > 3840")
    return fm.ljust(4096, b"\x00"), len(fm)


def compile_ctrl_ext():
    with tempfile.TemporaryDirectory() as place:
        obj = Path(place) / "ctrl_ext.o"
        raw = Path(place) / "ctrl_ext.bin"
        subprocess.run(
            [
                LLVM / "clang",
                "-target",
                "arm-none-eabi",
                "-mcpu=arm926ej-s",
                "-mthumb",
                "-c",
                HERE / "ctrl_ext.S",
                "-o",
                obj,
            ],
            check=True,
        )
        relocs = subprocess.check_output([LLVM / "llvm-objdump", "-r", obj], text=True)
        require("R_ARM" not in relocs, f"Unexpected ctrl_ext relocations:\n{relocs}")
        subprocess.run(
            [LLVM / "llvm-objcopy", "-O", "binary", "--only-section=.text", obj, raw],
            check=True,
        )
        ct = raw.read_bytes()
    require(len(ct) <= 0x1A60, f"ctrl_ext too large: {len(ct)} > 6752")
    return ct.ljust(8192, b"\x00"), len(ct)


def thumb_bl(src, dst):
    delta = dst - (src + 4)
    return struct.pack("<HH", 0xF000 | ((delta >> 12) & 2047), 0xF800 | ((delta >> 1) & 2047))


def build_image():
    original = (HERE.parent / "build/producer.bin").read_bytes()
    require(len(original) == 51596, f"Unexpected producer size: {len(original)}")
    require(digest(original) == PRODUCER_SHA, "Unexpected producer.bin SHA-256")

    with Path(os.environ["TIMEBOX_DUMP"]).open("rb") as f:
        f.seek(0x43B66C)
        ramp = f.read(RAMP_SIZE)
    require(len(ramp) == RAMP_SIZE, f"Unexpected ramp size: {len(ramp)}")
    require(digest(ramp) == RAMP_SHA, "Unexpected stock_ramp.bin SHA-256")

    stub = compile_stub()
    data = bytearray(original)
    data[0x1EA:0x1EC] = b"\x00\x21"
    data[0xC650:0xC870] = bytes(0x220)
    data[RAMP_OFF : RAMP_OFF + RAMP_SIZE] = ramp
    data[CODE_OFF : CODE_OFF + len(stub)] = stub
    data[SCRATCH_OFF:SCRATCH_END] = bytes(SCRATCH_END - SCRATCH_OFF)

    targets = (BASE + CODE_OFF + 1, BASE + CODE_OFF + 5, BASE + CODE_OFF + 9)
    struct.pack_into("<III", data, 0x19A8, *targets)
    require(data[0x1978:0x197C] == thumb_bl(0x1978, 0xB63C), "unexpected idle loop")
    data[0x1978:0x197C] = thumb_bl(0x1978, CODE_OFF + 12)
    require(data[0xB1FE:0xB202] == thumb_bl(0xB1FE, 0xB1A0), "unexpected usb poll")
    data[0xB1FE:0xB202] = thumb_bl(0xB1FE, CODE_OFF + 16)
    return bytes(data), targets, stub, ramp


def make_pcm_packets(n_pkts, amp=500):
    samples = []
    for i in range(n_pkts * 256):
        # Deterministic triangle-ish waveform for interpolation verification
        v = ((i * 37) % (2 * amp + 1)) - amp
        samples.append(v)
    raw = struct.pack(f"<{len(samples)}h", *samples)
    return [raw[i * 512 : (i + 1) * 512] for i in range(n_pkts)], samples


def expected_interp(samples):
    out = []
    n = len(samples)
    for i, s0 in enumerate(samples):
        s1 = samples[i + 1] if i + 1 < n else s0
        step = (s1 - s0) * 13107
        acc = (s0 << 16) + (1 << 15)
        cnt = 3 if (i % 2 == 0) else 2
        if i % 2 == 1:
            acc += step
        step2 = step << 1
        for _ in range(cnt):
            v = acc >> 16
            if v > 1008:
                v = 1008
            elif v < -1008:
                v = -1008
            u16 = v & 0xFFFF
            out.append(u16 | (u16 << 16))
            acc += step2
    return out


def cdb(op, b5=0, seq=0, arg=0, tag=0):
    if op in (0, 2, 4, 6, 7, 8, 9, 10):
        return struct.pack("<BBBBBBHI", 0xF1, 0xFA, 0x55, 0x46, op, b5, seq, tag)
    if op == 1:
        return struct.pack("<BBBBBBHB7x", 0xF1, 0xFA, 0x55, 0x46, op, b5, seq, arg)
    if op == 3:
        return struct.pack("<BBBBBBH8x", 0xF1, 0xFA, 0x55, 0x46, op, 0, seq)
    if op == 5:
        return struct.pack("<BBBBBBHH6x", 0xF1, 0xFA, 0x55, 0x46, op, b5, seq, arg)
    if op == 11:
        r, g, b, flags = b5
        return struct.pack("<BBBBBBBBHB5x", 0xF1, 0xFA, 0x55, 0x46, op, r, g, b, seq, flags)
    raise ValueError(op)


def run():
    code, targets, stub, ramp = build_image()
    u = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    u.mem_map(BASE, 0x30000)
    u.mem_write(BASE, code + b"\xff" * 52)
    u.mem_map(0x400000, 0x100000)
    u.mem_map(0x20000000, 0x30000)

    # Seed realistic clock/PMU/GPIO state
    u.mem_write(0x400004, struct.pack("<I", 0x10000005))
    u.mem_write(0x40001C, struct.pack("<I", 1 << 26))
    # Pre-load FM02-EXT (0x822000) and CT01 (0x823000) before idle_hook ever runs!
    fm_bin_pre, fm_len = compile_fm_ext()
    ctrl_bin_pre, ctrl_len = compile_ctrl_ext()
    u.mem_write(0x822000, fm_bin_pre)
    u.mem_write(0x823000, ctrl_bin_pre)
    u.mem_write(0x400104, struct.pack("<I", 0x03197500))
    u.mem_write(0x400068, struct.pack("<I", 0x000001C0))
    u.mem_write(0x40008C, struct.pack("<I", 0x00000600))
    u.mem_write(0x40005C, struct.pack("<I", 0xC0001C19))
    u.mem_write(0x40006C, struct.pack("<I", 0x00001400))
    u.mem_write(0x400070, struct.pack("<I", 0x40000000))
    # Default GPIO inputs high (active-low matrix unpressed), Power GPIO 20 low
    u.mem_write(0x4000BC, struct.pack("<I", 0x00000005))
    u.mem_write(0x4000C0, struct.pack("<I", 0x00000004))
    u.mem_write(0x40009C, struct.pack("<I", 0x00000000))

    idle = BASE + 0x1978
    active = False
    boot_slot_hits = []
    uart1_stream = bytearray()
    gpio38_trace = []
    timer_val = 0x03197500
    manual_timer = False
    pending_clk_clear = False
    pending_sar_done = False

    # Simulated button mask (bit 0..8 = matrix col 47/48/49 x row 0/2/34, bit 9 = Power)
    sim_buttons = 0

    # Dual L2 state: id=0 ADC (0x827000), id=1 DAC (0x827200)
    l2_fill = {0: 0, 1: 0}
    l2_dac_ptr = 0
    l2_dac_block_words = []
    dac_played = []
    dac_clear_count = 0
    adc_clear_count = 0
    l2_dac_occ = set()

    def rd32(a):
        return struct.unpack("<I", u.mem_read(a, 4))[0]

    def wr32(a, v):
        u.mem_write(a, struct.pack("<I", v & 0xFFFFFFFF))

    def check_code(uc, addr, size, _):
        off = addr - BASE
        require(off not in FORBIDDEN_OFFS, f"legacy callback hit {hex(addr)}")
        if not active and (
            (RAMP_OFF <= off < RAMP_OFF + RAMP_SIZE) or (CODE_OFF <= off < SLOT_END)
        ):
            boot_slot_hits.append(("exec", hex(off)))

    def slot_guard(uc, kind, addr, size, v, _):
        off = addr - BASE
        if not active and (
            (RAMP_OFF <= off < RAMP_OFF + RAMP_SIZE) or (CODE_OFF <= off < SLOT_END)
        ):
            boot_slot_hits.append((kind, hex(off)))

    def bus(uc, kind, addr, w, v, ctx):
        nonlocal timer_val, pending_clk_clear, pending_sar_done
        nonlocal l2_dac_ptr, dac_clear_count, adc_clear_count
        require((addr >> 16) not in (0x4A, 0x4E), f"unexpected SPI access {hex(addr)}")

        if kind == UC_MEM_READ:
            if addr in (0x4F0004, 0x4F6004):
                wr32(addr, 1 << 19)
            elif addr == 0x400104:
                if not manual_timer:
                    timer_val -= 26000
                    while timer_val < 0:
                        timer_val += 0x03197500
                wr32(addr, timer_val)
            elif addr == 0x4000AC and pending_sar_done:
                wr32(addr, rd32(addr) | (1 << 26))
                pending_sar_done = False
            elif addr == 0x400010 and pending_clk_clear:
                wr32(addr, rd32(addr) & ~(1 << 8))
                pending_clk_clear = False
            elif addr == 0x4000BC:
                dir1 = rd32(0x400084)
                # Active column bit in dir1 is 0 (output) for pins 47(15),48(16),49(17)
                row_val = 0x5  # bits 0, 2 high (unpressed)
                for col_idx, pin_bit in enumerate((15, 16, 17)):
                    if (dir1 & (1 << pin_bit)) == 0:
                        if sim_buttons & (1 << (col_idx * 3 + 0)):
                            row_val &= ~0x1
                        if sim_buttons & (1 << (col_idx * 3 + 1)):
                            row_val &= ~0x4
                wr32(addr, row_val)
            elif addr == 0x4000C0:
                dir1 = rd32(0x400084)
                row_val = 0x4  # bit 2 (GPIO 34) high
                for col_idx, pin_bit in enumerate((15, 16, 17)):
                    if (dir1 & (1 << pin_bit)) == 0:
                        if sim_buttons & (1 << (col_idx * 3 + 2)):
                            row_val &= ~0x4
                wr32(addr, row_val)
            elif addr == 0x40009C:
                wr32(addr, (1 << 20) if (sim_buttons & 512) else 0)
            elif addr == 0x410010:
                # Hardware L2 status nibble: id0=ADC, id1=DAC
                if rd32(0x490000) & 1:
                    adc_st = 1
                else:
                    adc_st = l2_fill[0]
                dac_st = l2_fill[1]
                if active and dac_st > 0:
                    # Simulate DAC draining 1 block per status poll
                    blk = l2_dac_ptr
                    l2_dac_occ.discard(blk)
                    base_a = 0x827200 + blk * 64
                    for wi in range(16):
                        dac_played.append(rd32(base_a + wi * 4))
                    l2_dac_ptr = (l2_dac_ptr + 1) & 7
                    l2_fill[1] -= 1
                wr32(addr, (adc_st & 0xF) | ((dac_st & 0xF) << 4))
            return

        # UC_MEM_WRITE
        if addr == 0x4F6004 and active and (v & (1 << 16)):
            length = (v >> 4) & 0xFFF
            require(length <= 128, f"UART1 chunk too large: {length}")
            uart1_stream.extend(bytes(u.mem_read(0x827580, length)))
        elif addr == 0x4000A4 and (v & 0x08000000):
            pending_sar_done = True
        elif addr == 0x400010 and (v & 0x100):
            pending_clk_clear = True
        elif addr == 0x400088 and active:
            bit = 1 if (v & (1 << 6)) else 0
            if not gpio38_trace or gpio38_trace[-1] != bit:
                gpio38_trace.append(bit)
        elif addr == 0x410000 and (v & (1 << 11)):
            lid = (v >> 7) & 0xF
            val = (v >> 12) & 0xF
            if lid == 0:
                l2_fill[0] = val
                adc_clear_count += 1
            elif lid == 1:
                l2_fill[1] = val
                l2_dac_ptr = 0
                l2_dac_occ.clear()
                dac_clear_count += 1

    def l2_dac_write(uc, kind, addr, size, v, _):
        if not active or kind != UC_MEM_WRITE:
            return
        off = addr - 0x827200
        blk = off // 64
        word = (off % 64) // 4
        if word == 15:
            l2_dac_occ.add(blk)
            l2_fill[1] = len(l2_dac_occ)

    u.hook_add(UC_HOOK_CODE, check_code)
    u.hook_add(UC_HOOK_MEM_READ, slot_guard, begin=BASE + RAMP_OFF, end=BASE + SLOT_END - 1)
    u.hook_add(UC_HOOK_MEM_READ | UC_HOOK_MEM_WRITE, bus, begin=0x400000, end=0x4FFFFF)
    u.hook_add(UC_HOOK_MEM_WRITE, l2_dac_write, begin=0x827200, end=0x8273FF)

    # Boot producer.bin to idle loop
    u.emu_start(BASE, idle, count=500000)
    require(u.reg_read(UC_ARM_REG_PC) == idle, "producer.bin failed to reach idle loop")
    require(not boot_slot_hits, f"boot accessed replaced slot: {boot_slot_hits}")
    active = True

    # Seed ADC L2 buffer 0 (8 blocks of 64 bytes with distinct values 1..8)
    for j in range(8):
        u.mem_write(0x827000 + j * 64, bytes([j + 1]) * 64)

    cmd_ptr = BASE + 0x2A001  # intentionally unaligned
    out_ptr = BASE + 0x2B001
    in_ptr = BASE + 0x2B401

    def cb(idx, ptr, n):
        u.reg_write(UC_ARM_REG_R0, ptr)
        u.reg_write(UC_ARM_REG_R1, n)
        u.reg_write(UC_ARM_REG_LR, idle + 1)
        u.emu_start(targets[idx], idle, count=30_000_000)
        require(u.reg_read(UC_ARM_REG_PC) == idle, f"cb {idx} did not return to idle")
        return u.reg_read(UC_ARM_REG_R0)

    def op_status(tag=1):
        u.mem_write(cmd_ptr, cdb(0, tag=tag))
        require(cb(2, cmd_ptr, 96), "OP_STATUS req rejected")
        require(cb(1, in_ptr, 96), "OP_STATUS in failed")
        raw = bytes(u.mem_read(in_ptr, 96))
        magic, te, mode, btns, lf, mt, st, err, sbuf, lb = struct.unpack_from(
            "<4sIIIIIIIII", raw, 0
        )
        require(magic == b"UFW1" and te == tag, f"bad UFW1 status: {raw[:20]}")
        return dict(
            mode=mode,
            btns=btns,
            led_frames=lf,
            mic_turns=mt,
            spk_turns=st,
            err=err,
            shared_buf=sbuf,
            led_bright=lb,
        )

    def op_led(frame, bright, seq, reset_seq=0):
        u.mem_write(cmd_ptr, cdb(1, b5=bright, seq=seq, arg=reset_seq))
        u.mem_write(out_ptr, frame)
        require(cb(2, cmd_ptr, 512), "OP_LED_FRAME req rejected")
        require(cb(0, out_ptr, 512), "OP_LED_FRAME out failed")

    def run_mic_turn(n_pkts, want_bulkwait=False):
        l2_fill[0] = 1
        u.mem_write(cmd_ptr, cdb(2, tag=0x1111))
        require(cb(2, cmd_ptr, 96), "MIC_START req rejected")
        require(cb(1, in_ptr, 96), "MIC_START in failed")
        magic, te, st = struct.unpack_from("<4sII", u.mem_read(in_ptr, 12), 0)
        require(magic == b"UFW1" and te == 0x1111 and st == 0, f"MIC_START failed: {magic} {st}")
        # Confirm LED rejected during MIC
        u.mem_write(cmd_ptr, cdb(1, b5=50, seq=0, arg=1))
        require(not cb(2, cmd_ptr, 512), "LED accepted during MIC!")
        # Confirm SPK seq=0 rejected during MIC
        u.mem_write(cmd_ptr, cdb(5, b5=1, seq=0, arg=32))
        require(not cb(2, cmd_ptr, 512), "SPK accepted during MIC!")

        peak_sw_seen = 0
        for j in range(n_pkts):
            if want_bulkwait and j == 4:
                for _ in range(100):
                    u.reg_write(UC_ARM_REG_LR, idle + 1)
                    u.emu_start(BASE + 0xB1FD, idle, count=100000)
            u.mem_write(cmd_ptr, cdb(3, seq=j + 1))
            require(cb(2, cmd_ptr, 512), f"MIC_READ req {j + 1} rejected")
            require(cb(1, in_ptr, 512), f"MIC_READ in {j + 1} failed")
            pkt = bytes(u.mem_read(in_ptr, 512))
            magic, seq, st, rrd, pl2, psw, btns = struct.unpack_from("<4sIIIIII", pkt, 0)
            require(
                magic == b"UFM1" and seq == j + 1 and st == 0,
                f"MIC_READ {j + 1} bad hdr: {magic} {seq} {st}",
            )
            require(pl2 == 1, f"expected peak_l2==1 got {pl2}")
            require(btns == sim_buttons, f"MIC_READ btn mismatch {btns} vs {sim_buttons}")
            exp_pcm = b"".join(bytes([1 + (j * 7 + k) % 8]) * 64 for k in range(7))
            require(pkt[64:] == exp_pcm, f"MIC_READ {j + 1} PCM mismatch")
            peak_sw_seen = max(peak_sw_seen, psw)
        if want_bulkwait:
            require(peak_sw_seen >= 100, f"expected bulkwait peak_sw >= 100 got {peak_sw_seen}")

        u.mem_write(cmd_ptr, cdb(4, tag=0x2222))
        require(cb(2, cmd_ptr, 96), "MIC_STOP req rejected")
        require(cb(1, in_ptr, 96), "MIC_STOP in failed")
        magic, te, mode, rrd, pl2, psw, merr = struct.unpack_from(
            "<4sIIIIII", u.mem_read(in_ptr, 28), 0
        )
        require(
            magic == b"UFW1" and te == 0x2222 and mode == 0 and merr == 0,
            f"MIC_STOP bad: {magic} {mode} {merr}",
        )
        require(rd32(0x490000) == 0, "ADC still enabled after MIC_STOP")
        require(
            (rd32(0x400068) & 0x46801F00) == 0 and (rd32(0x400068) & 0x54) == 0x54,
            f"dirty 0x400068: {hex(rd32(0x400068))}",
        )
        require((rd32(0x40000C) & 0x140) == 0x140, f"clocks 6/8 not gated: {hex(rd32(0x40000C))}")
        require((rd32(0x40008C) & (1 << 29)) == 0, "AVDD LDO still on after MIC_STOP")
        return peak_sw_seen

    def run_spk_turn(n_pkts, hp_vol=1):
        dac_played.clear()
        gpio38_trace.clear()
        pkts, samples = make_pcm_packets(n_pkts)
        for i, p in enumerate(pkts):
            u.mem_write(cmd_ptr, cdb(5, b5=hp_vol, seq=i, arg=n_pkts))
            u.mem_write(out_ptr, p)
            require(cb(2, cmd_ptr, 512), f"SPK pkt {i} req rejected")
            require(cb(0, out_ptr, 512), f"SPK pkt {i} out failed")
            if i == 0:
                u.mem_write(cmd_ptr, cdb(1, b5=50, seq=0, arg=1))
                require(not cb(2, cmd_ptr, 512), "LED accepted during SPK!")
        u.mem_write(cmd_ptr, cdb(6))
        require(cb(2, cmd_ptr, 96), "SPK_STATUS req rejected")
        require(cb(1, in_ptr, 96), "SPK_STATUS in failed")
        rep = bytes(u.mem_read(in_ptr, 96))
        magic, cmdw, frames, statusw = struct.unpack_from("<4sIII", rep, 0)
        reason = (statusw >> 16) & 0xFF
        last_st = statusw & 0xFF
        require(
            magic == b"SP11" and reason == 0 and last_st == 0,
            f"SP11 fail: {magic} reason={reason} last={last_st}",
        )
        exp_frames = n_pkts * 640  # 256 * 5/2
        require(frames == exp_frames, f"SP11 frames {frames} != {exp_frames}")
        require(
            gpio38_trace[0] == 0 and gpio38_trace[1] == 1 and gpio38_trace[-1] == 0,
            f"bad gpio38 trace: {gpio38_trace}",
        )
        # Verify stock ramp words appear verbatim in DAC output
        ramp_words = list(struct.unpack(f"<{RAMP_SIZE // 4}I", ramp))
        # Stream starts with 16 words of 0x80008000, then 804 ramp words + pad to 16, then 16 zeros, then 12800 warm-up zeros
        require(dac_played[:16] == [0x80008000] * 16, "missing initial midpoint block")
        require(dac_played[16 : 16 + 804] == ramp_words, "stock ramp mismatch!")
        off_warm = 16 + ((804 + 15) // 16) * 16 + 16
        require(dac_played[off_warm : off_warm + 12800] == [0] * 12800, "warm-up silence mismatch")
        exp_audio = expected_interp(samples)
        actual_audio = dac_played[off_warm + 12800 : off_warm + 12800 + len(exp_audio)]
        require(
            actual_audio == exp_audio,
            f"interpolated audio mismatch at len {len(actual_audio)} vs {len(exp_audio)}",
        )

    # 1. Idle button poll tests (KEY1)
    for mask in (0, 128, 64, 8, 4, 512, 16, 2, 1):
        sim_buttons = mask
        st = op_status(tag=mask + 10)
        require(st["mode"] == 0 and st["btns"] == mask, f"button mismatch {mask}: {st}")
    sim_buttons = 0

    # 2. LED2 tests (init + bright change + reset_seq)
    p1 = asymmetric_pattern()
    uart1_stream.clear()
    op_led(p1, 80, 0)
    require(
        bytes(uart1_stream)
        == b"\xaa\x02\x01\xbb" + b"\xaa\x01\x50\xbb" + encode_aa00_ref(p1[:363]),
        "LED frame 1 mismatch",
    )
    p2 = bytearray(512)
    for y in range(11):
        for x in range(11):
            i = (y * 11 + x) * 3
            p2[i], p2[i + 1], p2[i + 2] = (x + 1) % 11, (y + 1) % 11, (x + y) % 11
    uart1_stream.clear()
    op_led(bytes(p2), 40, 1)
    require(
        bytes(uart1_stream) == b"\xaa\x01\x28\xbb" + encode_aa00_ref(p2[:363]),
        "LED frame 2 mismatch",
    )
    uart1_stream.clear()
    op_led(p1, 40, 0, reset_seq=1)
    require(bytes(uart1_stream) == encode_aa00_ref(p1[:363]), "LED reset_seq mismatch")

    # 3. Turn 1 MIC (with bulkwait burst + live button bit inside UFM1)
    sim_buttons = 64  # Vol+ held
    psw1 = run_mic_turn(20, want_bulkwait=True)
    st_m1 = op_status(tag=101)
    sbuf1 = st_m1["shared_buf"]
    require(0x80D000 <= sbuf1 <= 0x818000 and (sbuf1 & 3) == 0, f"bad shared_buf {hex(sbuf1)}")
    require(st_m1["mic_turns"] == 1 and st_m1["spk_turns"] == 0 and st_m1["led_frames"] == 3, st_m1)

    # 4. Turn 1 SPK (35 packets = 700 tone blocks, NOT multiple of 8!)
    run_spk_turn(35, hp_vol=1)
    st_s1 = op_status(tag=102)
    require(st_s1["mode"] == 0 and st_s1["spk_turns"] == 1 and st_s1["shared_buf"] == sbuf1, st_s1)

    # 4b. Instant on-device RAM bleep (OP_BLEEP, op=8)
    dac_played.clear()
    gpio38_trace.clear()
    u.mem_write(cmd_ptr, cdb(8, b5=3, tag=0x8888))
    require(cb(2, cmd_ptr, 96), "OP_BLEEP req rejected")
    require(cb(1, in_ptr, 96), "OP_BLEEP in failed")
    rep = bytes(u.mem_read(in_ptr, 96))
    magic, cmdw, frames, statusw = struct.unpack_from("<4sIII", rep, 0)
    reason = (statusw >> 16) & 0xFF
    last_st = statusw & 0xFF
    require(
        magic == b"SP11" and reason == 0 and last_st == 0 and frames == 10 * 640,
        f"OP_BLEEP bad: {magic} reason={reason} last={last_st} frames={frames}",
    )
    require(
        gpio38_trace[0] == 0 and gpio38_trace[1] == 1 and gpio38_trace[-1] == 0,
        f"OP_BLEEP bad gpio38: {gpio38_trace}",
    )
    # Verify full 12800-frame amp warm-up + loud (+/-1008) 2-tone triangle chirp
    ramp_len_aligned = 16 + ((804 + 15) // 16) * 16 + 16
    require(
        dac_played[ramp_len_aligned : ramp_len_aligned + 12800] == [0] * 12800,
        "OP_BLEEP warm-up mismatch",
    )
    chirp_area = dac_played[ramp_len_aligned + 12800 : ramp_len_aligned + 12800 + 6400]
    sv = [struct.unpack("<h", struct.pack("<H", w & 0xFFFF))[0] for w in chirp_area]
    require(max(sv) >= 950 and min(sv) <= -950, f"OP_BLEEP too quiet: {min(sv)}..{max(sv)}")
    st_b = op_status(tag=1025)
    require(st_b["mode"] == 0 and st_b["spk_turns"] == 2 and st_b["shared_buf"] == sbuf1, st_b)

    # 5. Turn 2 MIC (verify shared_buf reused + l2_clr_status called again)
    sim_buttons = 0
    run_mic_turn(12, want_bulkwait=False)
    st_m2 = op_status(tag=103)
    require(st_m2["mic_turns"] == 2 and st_m2["shared_buf"] == sbuf1, st_m2)

    # 6. Turn 2 SPK (33 packets, verify clean L2 reset after Turn 1 mid-ring end!)
    run_spk_turn(33, hp_vol=2)
    st_s2 = op_status(tag=104)
    require(st_s2["mode"] == 0 and st_s2["spk_turns"] == 3 and st_s2["shared_buf"] == sbuf1, st_s2)

    # 7. ABORT tests (mid-mic, pre-init spk, and mid-spk)
    l2_fill[0] = 1
    u.mem_write(cmd_ptr, cdb(2, tag=0x3333))
    require(cb(2, cmd_ptr, 96) and cb(1, in_ptr, 96), "abort mic start failed")
    u.mem_write(cmd_ptr, cdb(7, tag=0x4444))
    require(cb(2, cmd_ptr, 96) and cb(1, in_ptr, 96), "abort mic failed")
    require(op_status(105)["mode"] == 0 and rd32(0x490000) == 0, "abort mic left mode/ADC active")

    # Pre-so_init speaker abort (seq=0 only!)
    pkts, _ = make_pcm_packets(40)
    u.mem_write(cmd_ptr, cdb(5, b5=1, seq=0, arg=40))
    u.mem_write(out_ptr, pkts[0])
    require(cb(2, cmd_ptr, 512) and cb(0, out_ptr, 512), "abort spk seq=0 failed")
    u.mem_write(cmd_ptr, cdb(7, tag=0x5555))
    require(cb(2, cmd_ptr, 96) and cb(1, in_ptr, 96), "abort spk failed")
    require(op_status(106)["mode"] == 0, "abort spk left mode active")

    # Verify clean LED frame after aborts
    uart1_stream.clear()
    op_led(p1, 80, 1)
    require(
        bytes(uart1_stream) == b"\xaa\x01\x50\xbb" + encode_aa00_ref(p1[:363]),
        "LED after abort mismatch",
    )

    # 8. FM02-EXT @ 0x00822000 (PROBE, ON, TUNE, MUTE, VOL, OFF, bad freq/subop)
    fm_bin, fm_len = compile_fm_ext()
    u.mem_write(0x822000, fm_bin)
    # Minimal bit-banged I2C responder for RDA5803 (0x20 write ACK, 0x21 read -> 01 3f 00 00 58 03)
    fm_dir = [0x00018000]  # GPIO 15 & 16 high (input pull-up)
    fm_prev = [1, 1]  # prev SCL, SDA
    fm_state = {
        "active": False,
        "phase": "addr",
        "byte": 0,
        "bits": 0,
        "addr": 0,
        "rx_idx": 0,
        "writes": [],
        "cur_tx": [],
        "ack_phase": False,
        "read_bytes": bytes.fromhex("013f00005803"),
    }

    def fm_gpio_rw(uc, access, addr, size, value, _):
        if addr == 0x40007C and access == UC_MEM_WRITE:
            fm_dir[0] = value & 0xFFFFFFFF
            scl = 1 if (value & (1 << 15)) else 0
            sda = 1 if (value & (1 << 16)) else 0
            pscl, psda = fm_prev[0], fm_prev[1]
            fm_prev[0], fm_prev[1] = scl, sda
            if pscl == 1 and scl == 1 and psda == 1 and sda == 0:
                fm_state.update(
                    active=True, phase="addr", byte=0, bits=0, ack_phase=False, cur_tx=[]
                )
            elif pscl == 1 and scl == 1 and psda == 0 and sda == 1:
                if fm_state["active"] and fm_state["cur_tx"]:
                    fm_state["writes"].append(bytes(fm_state["cur_tx"]))
                fm_state["active"] = False
            elif fm_state["active"] and pscl == 0 and scl == 1:
                if fm_state["phase"] == "read":
                    if fm_state["bits"] == 8:
                        fm_state["bits"] = 0
                        fm_state["rx_idx"] += 1
                    else:
                        b = fm_state["read_bytes"][fm_state["rx_idx"] % 6]
                        bit = (b >> (7 - fm_state["bits"])) & 1
                        fm_state["bits"] += 1
                        if bit:
                            fm_dir[0] |= 1 << 16
                        else:
                            fm_dir[0] &= ~(1 << 16)
                elif fm_state["ack_phase"]:
                    fm_state["ack_phase"] = False
                    fm_dir[0] &= ~(1 << 16)  # ACK = SDA LOW
                    if fm_state["phase"] == "addr":
                        fm_state["addr"] = fm_state["byte"]
                        fm_state["phase"] = "read" if (fm_state["addr"] & 1) else "write"
                        fm_state["rx_idx"] = 0
                    fm_state["byte"] = 0
                    fm_state["bits"] = 0
                else:
                    fm_state["byte"] = (fm_state["byte"] << 1) | sda
                    fm_state["bits"] += 1
                    if fm_state["bits"] == 8:
                        if fm_state["phase"] == "write":
                            fm_state["cur_tx"].append(fm_state["byte"])
                        fm_state["ack_phase"] = True
        elif addr == 0x4000BC and access == UC_MEM_READ:
            cur_bc = rd32(addr) & ~(1 << 15 | 1 << 16)
            i2c_bits = (
                (fm_dir[0] & (1 << 15 | 1 << 16)) if fm_state["active"] else (1 << 15 | 1 << 16)
            )
            uc.mem_write(addr, struct.pack("<I", cur_bc | i2c_bits))

    u.hook_add(UC_HOOK_MEM_READ | UC_HOOK_MEM_WRITE, fm_gpio_rw, begin=0x40007C, end=0x4000BC)

    def op_fm(subop, arg=0, tag=0x9000):
        u.mem_write(cmd_ptr, cdb(9, b5=subop, seq=arg, tag=tag))
        require(cb(2, cmd_ptr, 96), f"OP_FM subop={subop} req rejected")
        require(cb(1, in_ptr, 96), f"OP_FM subop={subop} in failed")
        rep = bytes(u.mem_read(in_ptr, 96))
        magic, te, st = struct.unpack_from("<4sII", rep, 0)
        vol, muted, reg3 = struct.unpack_from("<III", rep, 20)
        require(magic == b"FM02" and te == tag, f"OP_FM bad hdr {magic!r} {te}")
        return st, rep[12:18], vol, muted, reg3

    st, raw6, vol, muted, reg3 = op_fm(0, 0, 1)
    require(
        st == 0 and raw6 == bytes.fromhex("013f00005803"),
        f"FM_PROBE failed: st={st} id={raw6.hex()}",
    )
    st, _, vol, muted, _ = op_fm(1, 0, 2)
    require(st == 0 and vol == 1 and muted == 0, f"FM_ON failed: st={st} vol={vol} muted={muted}")
    st, _, vol, muted, reg3 = op_fm(2, 1007, 3)  # Qmusic 100.7 MHz
    require(
        st == 0 and reg3 == (((1007 - 870) << 6) | 0x10),
        f"FM_TUNE failed: st={st} reg3={hex(reg3)}",
    )
    st, _, _, muted, _ = op_fm(3, 0, 4)
    require(st == 0 and muted == 1, "FM_MUTE(0) failed")
    require(bytes.fromhex("8005") in fm_state["writes"], "FM mute missing")
    st, _, _, muted, _ = op_fm(3, 1, 5)
    require(st == 0 and muted == 0, "FM_MUTE(1) failed")
    st, _, vol, _, _ = op_fm(4, 4, 6)
    require(st == 0 and vol == 4, f"FM_VOL failed: {vol}")
    for step, (gain, dac) in enumerate(zip([0] + [24] * 8, [0, 1, 1, 1, 1, 2, 3, 4, 5])):
        st, _, vol, _, _ = op_fm(4, step, 20 + step)
        reg = struct.unpack("<I", u.mem_read(0x40005C, 4))[0]
        require(st == 0 and vol == step and bool(reg & 0x4000) == bool(step), f"bad FM step {step}")
        if step:
            require(
                (struct.unpack("<I", u.mem_read(0x400068, 4))[0] >> 13) & 15 == min(step - 1, 3),
                "line gain mismatch",
            )
        if step:
            require((reg >> 20) & 31 == gain, f"bad gain {step} {reg:x}")
        require(fm_state["writes"][-1][-1] == (128 | dac), f"bad DAC {step}")
    require(op_fm(4, 9, 29)[0] == 8, "unsafe volume")
    st, _, _, _, _ = op_fm(2, 500, 7)  # out of band
    require(st == 8, f"expected bad freq 8, got {st}")
    st, _, _, _, _ = op_fm(9, 0, 8)  # bad subop
    require(st == 9, f"expected bad subop 9, got {st}")
    st, _, _, muted, _ = op_fm(5, 0, 9)
    require(st == 0 and muted == 1, "FM_OFF failed")
    fm_state["read_bytes"] = bytes.fromhex("408950015803")
    st, raw_sk, _, _, _ = op_fm(6, 1, 10)  # FM_SEEK UP
    require(st == 0, f"FM_SEEK failed: {st}")
    fm_state["read_bytes"] = bytes.fromhex("608c12005803")
    require(op_fm(6, 0, 11)[0] == 10, "failed seek accepted")
    require(all(b"\x22" not in w[:1] for w in fm_state["writes"]), "FORBIDDEN 0x22 write seen!")

    # 9. CT01 Autonomous On-Device Controller @ 0x00823000 (8 KiB, state @ 0x00824d00)
    # Drive synthetic 26 MHz down-counter (0x400104, reload 0x03197500)
    CT_ST = 0x824D00
    CT_EXT = 0x824D80

    def advance_ms(ms):
        nonlocal timer_val
        t = timer_val - ms * 26000
        while t < 0:
            t += 0x03197500
        timer_val = t
        u.mem_write(0x400104, struct.pack("<I", timer_val))

    def run_ctrl_tick():
        u.reg_write(UC_ARM_REG_LR, idle + 1)
        u.emu_start(0x823001, idle, count=30_000_000)
        require(
            u.reg_read(UC_ARM_REG_PC) == idle,
            f"ctrl_tick did not return to idle: pc={hex(u.reg_read(UC_ARM_REG_PC))}",
        )

    def op_ctrl(subop, arg=0, tag=0xC000):
        u.mem_write(cmd_ptr, cdb(10, b5=subop, seq=arg, tag=tag))
        require(cb(2, cmd_ptr, 96), f"OP_CTRL subop={subop} req rejected")
        require(cb(1, in_ptr, 96), f"OP_CTRL subop={subop} in failed")
        rep = bytes(u.mem_read(in_ptr, 96))
        magic, te, seq = struct.unpack_from("<4sII", rep, 0)
        require(magic == b"CT01" and te == tag, f"bad CT01 hdr {magic!r} {te}")
        mode, lv, muted, preset, freq10, rssi = struct.unpack_from("<BBBBHH", rep, 12)
        scans, max_gap, ovf, kact, smask, clk_hm, ecnt, ovl, jv, mlv, mcat, bi, ci, uimarq = (
            struct.unpack_from("<IIIIHHBBBBBBBB", rep, 20)
        )
        evts = [struct.unpack_from("<BBHI", rep, 48 + i * 8) for i in range(ecnt)]
        return dict(
            seq=seq,
            mode=mode,
            level=lv,
            muted=muted,
            preset=preset,
            freq10=freq10,
            rssi=rssi,
            scans=scans,
            max_gap=max_gap,
            ovf=ovf,
            kact=kact,
            smask=smask,
            clk_hm=clk_hm,
            ovl=ovl,
            jvol=jv,
            mlevel=mlv,
            mcat=mcat,
            bright_idx=bi,
            color_idx=ci,
            ui_icon=uimarq & 0x0F,
            marq=uimarq >> 4,
            evts=evts,
        )

    def op_text(text, r=0, g=10, b=6, step_ms=75, flags=0):
        payload = text.encode("utf-8").ljust(512, b"\x00")[:512]
        u.mem_write(cmd_ptr, cdb(11, b5=(r, g, b, flags), seq=step_ms))
        u.mem_write(out_ptr, payload)
        require(cb(2, cmd_ptr, 512), "OP_TEXT req rejected")
        require(cb(0, out_ptr, 512), "OP_TEXT out failed")

    def press_and_release(mask, hold_ms=20, gap_ms=20):
        nonlocal sim_buttons
        sim_buttons = mask
        advance_ms(5)
        run_ctrl_tick()
        advance_ms(hold_ms)
        run_ctrl_tick()
        sim_buttons = 0
        advance_ms(5)
        run_ctrl_tick()
        advance_ms(gap_ms)
        run_ctrl_tick()

    def drain_all_evts(tag_base=0xD000):
        all_evts = []
        snap = None
        for i in range(8):
            snap = op_ctrl(0, 0, tag_base + i)
            all_evts.extend(snap["evts"])
            if len(snap["evts"]) < 6:
                break
        return snap, all_evts

    # 9.0 Self-initializing UART1 24h Clock render (zero host OP_LED_FRAME calls!)
    wr32(CT_ST + 0x00, 0)  # reset CT01 inited to simulate cold boot
    wr32(CT_ST + 0x60, 0)
    wr32(0x80C740 + 0x10, 0)  # led_inited = 0
    wr32(0x80C740 + 0x14, 0)  # led_bright = 0
    uart1_stream.clear()
    manual_timer = False  # allow ct_delay_scan 150ms + 80ms to advance naturally
    sim_buttons = 512 | 8  # Vol- + Power held at boot
    run_ctrl_tick()
    manual_timer = True
    require(
        bytes(uart1_stream).startswith(b"\xaa\x02\x01\xbb\xaa\x01\x50\xbb\xaa\x00"),
        f"CT01 self-init clock UART mismatch: {bytes(uart1_stream)[:16].hex()}",
    )
    require(len(uart1_stream) == 4 + 4 + 663, f"CT01 self-init clock len={len(uart1_stream)}")

    # Verify boot chord suppression & cold-boot Clock default (mode=0, muted=1)
    advance_ms(20)
    run_ctrl_tick()
    s0 = op_ctrl(0, 0, 1)
    require(s0["kact"] == 0, f"boot chord NOT suppressed! {s0}")
    require(
        s0["mode"] == 0 and s0["muted"] == 1, f"cold boot must start in CLOCK with FM muted: {s0}"
    )
    sim_buttons = 0
    advance_ms(20)
    run_ctrl_tick()

    # Timer ripple-borrow upward glitch immunity test (must NOT jump ms_now by +2,000 ms!)
    ms_pre = rd32(CT_ST + 0x10)
    gap_pre = rd32(CT_ST + 0x1C)
    saved_tv = timer_val
    for delta in (128, 100000):
        timer_val = (saved_tv + delta) % 0x03197500
        u.mem_write(0x400104, struct.pack("<I", timer_val))
        run_ctrl_tick()
    timer_val = saved_tv
    u.mem_write(0x400104, struct.pack("<I", timer_val))
    ms_post = rd32(CT_ST + 0x10)
    gap_post = rd32(CT_ST + 0x1C)
    require(
        ms_post - ms_pre < 200 and gap_post - gap_pre < 200,
        f"timer ripple glitch caused jump! ms {ms_pre}->{ms_post} gap {gap_pre}->{gap_post}",
    )

    # Sync clock to 12:34
    op_ctrl(4, 12 | (34 << 8), 2)

    # 9a. Use Case 3: Media Vol (1..5) outside Menu & FM + local OP_BLEEP amplitude scaling!
    press_and_release(64)  # 3 -> 4
    press_and_release(64)  # 4 -> 5
    jv_s = op_ctrl(0, 0, 3)
    require(
        jv_s["mode"] == 0 and jv_s["jvol"] == 5 and jv_s["ovl"] == 2, f"Media Vol+ failed: {jv_s}"
    )
    for _ in range(6):
        advance_ms(1000)
        run_ctrl_tick()
    require(op_ctrl(0, 0, 4)["ovl"] == 0, "Media Vol 5s overlay did not expire")

    # Verify OP_BLEEP(cdb[5]=0) scales waveform peak with media_vol!
    def bleep_peak(jv):
        nonlocal manual_timer
        op_ctrl(7, jv, 10 + jv)
        dac_played.clear()
        u.mem_write(cmd_ptr, cdb(8, b5=0, tag=0x8800 + jv))
        manual_timer = False
        try:
            require(cb(2, cmd_ptr, 96) and cb(1, in_ptr, 96), f"OP_BLEEP(0) jv={jv} failed")
        finally:
            manual_timer = True
            wr32(CT_ST + 0x08, timer_val)
        rep = bytes(u.mem_read(in_ptr, 96))
        magic, cmdw, frames, statusw = struct.unpack_from("<4sIII", rep, 0)
        reason = (statusw >> 16) & 0xFF
        last_st = statusw & 0xFF
        require(
            magic == b"SP11" and reason == 0 and last_st == 0,
            f"OP_BLEEP bad: {magic} reason={reason} last={last_st}",
        )
        off = 16 + ((804 + 15) // 16) * 16 + 16 + 12800
        sv = [
            struct.unpack("<h", struct.pack("<H", w & 0xFFFF))[0]
            for w in dac_played[off : off + 6400]
        ]
        return cmdw & 0xFF, max(sv), min(sv)

    hp1, mx1, mn1 = bleep_peak(1)
    hp3, mx3, mn3 = bleep_peak(3)
    require(
        hp1 == 1 and hp3 == 1 and mx1 < 350 and mx3 >= 950 and mx1 < mx3 // 2,
        f"bleep scaling wrong: v1=({hp1},{mx1},{mn1}) v3=({hp3},{mx3},{mn3})",
    )
    op_ctrl(7, 3, 19)

    # 9b. Use Case 1: 2-level Settings Menu (BR, CL live preview, Snooze save, Checkmark, Source exit)
    press_and_release(1)  # Source -> enter Menu L1 (cat 0 BR)
    press_and_release(2)  # Next -> cat 1 (CL)
    press_and_release(64)  # Vol+ -> L2 draft 1 (OR)
    press_and_release(4)  # Snooze -> SAVE CL=1 (OR), Checkmark 550ms, L1!
    ms1 = op_ctrl(0, 0, 20)
    require(
        ms1["mode"] == 3 and ms1["mlevel"] == 1 and ms1["color_idx"] == 1 and ms1["ovl"] == 3,
        f"Menu CL save failed: {ms1}",
    )
    require(
        any(e[0] == 15 and e[2] == ((1 << 8) | 1) for e in ms1["evts"]),
        f"missing EVT_MENU_SAVED: {ms1['evts']}",
    )
    advance_ms(600)
    run_ctrl_tick()
    require(op_ctrl(0, 0, 21)["ovl"] == 0, "Menu Checkmark overlay did not expire")
    press_and_release(16)  # Prev -> cat 0 (BR)
    uart1_stream.clear()
    press_and_release(64)  # Vol+ -> L2 draft 4 (100% = 0x64) live preview!
    require(b"\xaa\x01\x64\xbb" in bytes(uart1_stream), "Menu BR live preview AA 01 64 BB missing")
    press_and_release(4)  # Snooze -> SAVE BR=4
    press_and_release(1)  # Source -> exit Menu -> Clock
    ms2, _ = drain_all_evts(0xD100)
    require(ms2["mode"] == 0 and ms2["bright_idx"] == 4, f"Menu exit failed: {ms2}")
    op_ctrl(8, 3 | (0 << 4), 22)  # restore BR=3 (80), CL=0 (RD)

    # 9c. Use Case 2: FM Radio autonomy during 30+ s complete HOST SILENCE!
    sfm = op_ctrl(1, 1007, 30)
    require(
        sfm["mode"] == 1 and sfm["freq10"] == 1007 and sfm["level"] == 1,
        f"CT01 FM_START failed {sfm}",
    )
    drain_all_evts(0xD200)
    k_base = op_ctrl(0, 0, 31)["kact"]

    # Bounce (<15 ms) must be rejected
    sim_buttons = 64
    advance_ms(5)
    run_ctrl_tick()
    advance_ms(8)
    run_ctrl_tick()
    sim_buttons = 0
    advance_ms(5)
    run_ctrl_tick()

    # Two rapid Vol+ taps (1 -> 2 -> 3)
    press_and_release(64)
    press_and_release(64)
    advance_ms(100)
    run_ctrl_tick()
    fm_lv = rd32(CT_ST + 0x44)
    ovl_mid = rd32(CT_ST + 0x5C)
    require(
        rd32(CT_ST + 0x40) == 1 and fm_lv == 3 and ovl_mid != 0,
        f"autonomous Vol+ failed: mode={rd32(CT_ST + 0x40)} lv={fm_lv} ovl={ovl_mid}",
    )

    # Vol- hold auto-repeat (750 ms initial + 380 ms repeat -> 3 -> 2 -> 1)
    sim_buttons = 8
    advance_ms(5)
    run_ctrl_tick()
    advance_ms(20)
    run_ctrl_tick()  # press: 3 -> 2
    advance_ms(460)
    run_ctrl_tick()  # must NOT repeat yet at 460 ms!
    require(rd32(CT_ST + 0x44) == 2, f"Vol- repeated too early at 460ms: lv={rd32(CT_ST + 0x44)}")
    advance_ms(320)
    run_ctrl_tick()  # 780 ms total -> repeat 1: 2 -> 1
    sim_buttons = 0
    advance_ms(5)
    run_ctrl_tick()
    advance_ms(20)
    run_ctrl_tick()
    require(rd32(CT_ST + 0x44) == 1, f"Vol- hold repeat failed: lv={rd32(CT_ST + 0x44)}")

    # Timer wrap across 0 -> 0x03197500 while waiting 5000 ms overlay expiry
    for _ in range(6):
        advance_ms(1000)
        run_ctrl_tick()
    require(
        rd32(CT_ST + 0x5C) == 0, f"5s FM volume overlay did not expire! ovl={rd32(CT_ST + 0x5C)}"
    )

    # Next seek fails -> preset fallback 100.7 -> 101.5 ("SKY RADIO" one-shot marquee -> SKY logo!)
    fm_state["read_bytes"] = bytes.fromhex("608c12005803")
    press_and_release(2)
    require(
        rd32(CT_ST + 0x48) == 1015 and rd32(CT_EXT + 0x30) == 1,
        f"Next preset/marquee failed: freq={rd32(CT_ST + 0x48)} marq={rd32(CT_EXT + 0x30)}",
    )
    # Step marquee to completion (9 chars -> 11 + 54 = 65 cols * 65 ms)
    for _ in range(72):
        advance_ms(70)
        run_ctrl_tick()
    require(rd32(CT_EXT + 0x30) == 0, "station marquee did not finish to static SKY logo")

    # Prev hardware seek succeeds to unknown 99.8 MHz (chan = 998 - 870 = 128 = 0x80, rssi=40 -> 0x50)
    fm_state["read_bytes"] = bytes.fromhex("408050015803")
    press_and_release(16)
    require(
        rd32(CT_ST + 0x48) == 998 and rd32(CT_EXT + 0x30) == 0,
        f"Prev seek unknown station failed: freq={rd32(CT_ST + 0x48)} marq={rd32(CT_EXT + 0x30)}",
    )

    # Power in FM exits FM IMMEDIATELY on press-down (even while still held through 1500 ms < 2000 ms!)
    sim_buttons = 512
    advance_ms(5)
    run_ctrl_tick()
    advance_ms(20)
    run_ctrl_tick()
    require(
        rd32(CT_ST + 0x40) == 0,
        f"Power press did not exit FM immediately! mode={rd32(CT_ST + 0x40)}",
    )
    advance_ms(1480)
    run_ctrl_tick()  # still held < 2000 ms -> must stay in CLOCK, NOT power off!
    require(
        rd32(CT_ST + 0x40) == 0,
        f"Power held 1500ms entered MODE_OFF too early! mode={rd32(CT_ST + 0x40)}",
    )
    sim_buttons = 0
    advance_ms(5)
    run_ctrl_tick()
    advance_ms(20)
    run_ctrl_tick()

    # Stale host FM_MUTE(1) after local exit MUST NOT revive FM!
    s_stale, ev_fm = drain_all_evts(0xD300)
    s_unmute = op_ctrl(3, 1, 99)
    require(
        s_unmute["mode"] == 0 and s_unmute["muted"] == 1, f"stale unmute revived FM! {s_unmute}"
    )
    require(
        s_stale["kact"] - k_base == 7,
        f"unexpected FM kact delta: {s_stale['kact'] - k_base} evts={ev_fm}",
    )

    # Play (128) from CLOCK autonomously starts FM Radio (EVT_FM_START = 19)!
    press_and_release(128)
    s_pl, ev_pl = drain_all_evts(0xD310)
    require(
        s_pl["mode"] == 1 and any(e[0] == 19 for e in ev_pl),
        f"Play did not start FM: {s_pl} {ev_pl}",
    )
    press_and_release(512)  # exit back to CLOCK
    drain_all_evts(0xD320)

    # Snooze (4) from CLOCK -> Media PTT (EVT_PTT=6), Vol+ adjusts Media Vol (NOT FM!), 10s auto-timeout!
    jv_before = rd32(CT_ST + 0x58)
    manual_timer = False
    try:
        press_and_release(4)
    finally:
        manual_timer = True
        wr32(CT_ST + 0x08, timer_val)
    s_ptt, ev_ptt = drain_all_evts(0xD330)
    require(
        s_ptt["mode"] == 4 and s_ptt["ui_icon"] == 1 and any(e[0] == 6 for e in ev_ptt),
        f"Snooze PTT failed: {s_ptt} {ev_ptt}",
    )
    press_and_release(64)  # Vol+ in LISTEN adjusts Media Vol, does NOT start FM!
    require(
        rd32(CT_ST + 0x40) == 4 and rd32(CT_ST + 0x58) == min(5, jv_before + 1),
        f"Vol+ during PTT corrupted mode/jvol: mode={rd32(CT_ST + 0x40)} jv={rd32(CT_ST + 0x58)}",
    )
    for _ in range(13):
        advance_ms(1000)
        run_ctrl_tick()
    require(
        rd32(CT_ST + 0x40) == 0,
        f"PTT 12s local watchdog did not revert to CLOCK! mode={rd32(CT_ST + 0x40)}",
    )
    op_ctrl(7, jv_before, 98)

    # Long Power hold (>= 2000 ms) -> MODE_OFF (6), AA 01 00 BB, ignores other keys; Power wakes (even held 2500ms)!
    uart1_stream.clear()
    sim_buttons = 512
    advance_ms(5)
    run_ctrl_tick()
    advance_ms(20)
    run_ctrl_tick()
    for _ in range(2):
        advance_ms(1000)
        run_ctrl_tick()
    advance_ms(50)
    run_ctrl_tick()
    sim_buttons = 0
    advance_ms(5)
    run_ctrl_tick()
    advance_ms(20)
    run_ctrl_tick()
    s_ph, ev_ph = drain_all_evts(0xD400)
    require(
        s_ph["mode"] == 6 and any(e[0] == 5 for e in ev_ph),
        f"long Power hold failed: {s_ph} {ev_ph}",
    )
    require(b"\xaa\x01\x00\xbb" in bytes(uart1_stream), "MODE_OFF did not send AA 01 00 BB")
    # Ignore Play, Snooze, Vol+ while OFF
    press_and_release(128)
    press_and_release(4)
    press_and_release(64)
    require(rd32(CT_ST + 0x40) == 6, f"Non-Power key woke TimeBox! mode={rd32(CT_ST + 0x40)}")
    # Press Power and hold 2500ms -> wakes immediately to CLOCK (EVT_POWER_ON=20) & stays ON!
    uart1_stream.clear()
    sim_buttons = 512
    advance_ms(5)
    run_ctrl_tick()
    advance_ms(20)
    run_ctrl_tick()
    require(rd32(CT_ST + 0x40) == 0, f"Power wake failed! mode={rd32(CT_ST + 0x40)}")
    for _ in range(2):
        advance_ms(1000)
        run_ctrl_tick()
    advance_ms(500)
    run_ctrl_tick()
    sim_buttons = 0
    advance_ms(5)
    run_ctrl_tick()
    advance_ms(20)
    run_ctrl_tick()
    s_wk, ev_wk = drain_all_evts(0xD410)
    require(
        s_wk["mode"] == 0 and any(e[0] == 20 for e in ev_wk),
        f"Power wake hold turned back off! {s_wk} {ev_wk}",
    )
    require(
        b"\xaa\x01\x50\xbb" in bytes(uart1_stream),
        "Power wake did not restore AA 01 50 BB brightness",
    )

    # 9d. OP_TEXT (op=11) + concurrent MIC turn + Play (128) mid-MIC defers FM_ON until MIC_STOP!
    op_text("20.5°C", r=0, g=10, b=6, step_ms=50, flags=0)
    s_tx = op_ctrl(0, 0, 101)
    require(s_tx["marq"] == 1, f"OP_TEXT did not activate marquee: {s_tx}")
    l2_fill[0] = 1
    u.mem_write(cmd_ptr, cdb(2, tag=0x5511))
    manual_timer = False
    try:
        require(
            cb(2, cmd_ptr, 96) and cb(1, in_ptr, 96), "MIC_START for OP_TEXT concurrency failed"
        )
    finally:
        manual_timer = True
        wr32(CT_ST + 0x08, timer_val)
    advance_ms(60)
    run_ctrl_tick()
    press_and_release(128)  # Play mid-MIC sets mode=1 + fm_pending_hw_on=1!
    require(
        rd32(CT_ST + 0x40) == 1 and rd32(CT_EXT + 0x50) == 1, "Play mid-MIC did not defer FM hw on"
    )
    u.mem_write(cmd_ptr, cdb(3, seq=1))
    require(cb(2, cmd_ptr, 512) and cb(1, in_ptr, 512), "MIC_READ mid-OP_TEXT failed")
    pkt_c = bytes(u.mem_read(in_ptr, 512))
    m_c, seq_c, st_c, _, pl2_c, _, btn_c, ep_c = struct.unpack_from("<4sIIIIIII", pkt_c, 0)
    require(
        m_c == b"UFM1" and st_c == 0 and pl2_c < 8 and (ep_c & 1) == 1,
        f"MIC+OP_TEXT bad: st={st_c} pl2={pl2_c} ep={hex(ep_c)}",
    )
    u.mem_write(cmd_ptr, cdb(4, tag=0x5512))
    require(cb(2, cmd_ptr, 96) and cb(1, in_ptr, 96), "MIC_STOP mid-OP_TEXT failed")
    fm_writes_before = len(fm_state["writes"])
    advance_ms(10)
    run_ctrl_tick()
    require(
        rd32(CT_EXT + 0x50) == 0 and len(fm_state["writes"]) > fm_writes_before,
        "Deferred FM hw on did not execute after MIC_STOP!",
    )
    press_and_release(512)  # exit FM back to CLOCK
    drain_all_evts(0xD500)

    # 9e. Event ring overflow (> 15 undrained events increments evt_overflow)
    for i in range(18):
        press_and_release(
            8 if (i % 2 == 0) else 64
        )  # alternate Vol- / Vol+ so every press emits an event
    s_ovf, _ = drain_all_evts(0xD600)
    require(s_ovf["ovf"] >= 3, f"expected evt_overflow >= 3 got {s_ovf}")

    print(
        f"PASS UFW1+FM02+CT01 simulation! stub={len(stub)}B/{SCRATCH_OFF - CODE_OFF}B "
        f"fm_ext={fm_len}B/3840B ctrl_ext={ctrl_len}B/6752B shared_buf={hex(sbuf1)} "
        f"peak_sw_burst={psw1} adc_clr={adc_clear_count} dac_clr={dac_clear_count} ovf={s_ovf['ovf']}"
    )


if __name__ == "__main__":
    run()
