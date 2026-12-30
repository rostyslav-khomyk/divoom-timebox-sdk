from pathlib import Path
import tempfile, subprocess as sp, sys, struct, hashlib, os

sys.path.insert(0, "../flash")
from build_perm_prog import candidate, FULL_DUMP, LLVM, TRAMP_OFF, fnv1a_32, sha256

U = Path("../firmware")


def compile(src):
    with tempfile.TemporaryDirectory() as td:
        p = Path(td)
        (p / "s.S").write_text(src)
        sp.run(
            [
                LLVM / "clang",
                "-target",
                "arm-none-eabi",
                "-mcpu=arm926ej-s",
                "-c",
                "s.S",
                "-o",
                "s.o",
            ],
            cwd=p,
            check=True,
        )
        assert "R_ARM" not in sp.check_output(
            [LLVM / "llvm-objdump", "-r", "s.o"], cwd=p, text=True
        )
        sp.run(
            [LLVM / "llvm-objcopy", "-O", "binary", "--only-section=.text", "s.o", "s.bin"],
            cwd=p,
            check=True,
        )
        return (p / "s.bin").read_bytes()


def image():
    assert __debug__
    stock, perm = candidate()
    assert sha256(perm) == "5d085c0056c3877910ef0bd9214b593d54e3c6047504281cd871a0a2fe416baf"
    b = bytearray(0x20000)
    with FULL_DUMP.open("rb") as f:
        b[:0x8700] = f.read(0x8700)
    # BOOT BSS and page tables start clear. Standalone RAM setup in idle area.
    b[0x5AE0:0x8000] = bytes(0x2520)
    src = Path("fixture.S").read_text()
    code = compile(src.replace("ENTRY", "0"))
    assert len(code) < 0x400
    b[0x4000 : 0x4000 + len(code)] = code
    struct.pack_into("<I", b, 0, 0xEA000FFE)
    # No L2 peripheral init, flash API or logging. Remove hardware reference-bit reset.
    b[0x8296:0x829A] = bytes.fromhex("c046c046")  # keep external IRQs masked
    for off in (0x1D94, 0x1BB4, 0x528):
        b[off : off + 4] = bytes.fromhex("01207047")
    for off in (0xC, 0x10, 0x18, 0x1C):
        b[off : off + 4] = bytes.fromhex("feffffea")
    for i, off in enumerate((0x22000, 0x29000, 0x77000)):
        dest = 0x9000 + i * 4096
        b[dest : dest + 4096] = perm[off : off + 4096]
    for off, target in [(4, 0x4200), (12, 0x4208), (16, 0x4210)]:
        struct.pack_into("<I", b, off, 0xEA000000 + ((target - off - 8) // 4))

    # No stock continuation on hardware in this harness. Detect unexpected Source path.

    b[0x10000:] = perm[0x81000:0x91000]
    t = Path("../flash/trampoline.S").read_text()
    a = t.index("    // Ensure SPI0")
    z = t.index("    // Verify 32-bit")
    # Stock data readback into the exact final addresses. Check a nonzero
    # CMain block too, then replace the stock bytes from staged RAM.
    test = fnv1a_32(
        (stock[0x81000 : 0x81000 + 51648], stock[0x8E000:0x91000], stock[0x22140:0x22180])
    )
    spi = t[a:z].replace("mov     r6, #3", "mov     r6, #4")
    check = (
        t[z : t.index("    ldr     r0, expected_fnv")]
        .replace("mov     r6, #3", "mov     r6, #4")
        .replace("hash_seg", "rom_seg")
        .replace("hash_byte", "rom_byte")
    )
    t = (
        t[:a]
        + spi
        + check
        + """    ldr r0,=ROM_HASH
    cmp r0,r7
    movne r11,#11
    b ram_copy
failed:
    ldr r0,[r4]
    bic r0,r0,#0x20
    str r0,[r4]
    add r11,r10,#11
ram_copy:
    // Stage 2 already runs from physical 825000, without MMU.
    // Replace SPI reads with staged copies of the SAME three segments.
    adr r5,seg_table
    mov r6,#3
1:  ldmia r5!,{r7,r8,r9}
    sub r7,r7,#0x450000
    ldr r0,=0x80f000
    add r7,r7,r0
2:  ldr r0,[r7],#4
    str r0,[r8],#4
    subs r9,r9,#4
    bne 2b
    subs r6,r6,#1
    bne 1b
"""
        + t[z:]
    )
    t = t.replace("=ROM_HASH", "=" + hex(test)).replace(
        "    .word SEG2_SPI, SEG2_DST, SEG2_LEN",
        "    .word SEG2_SPI, SEG2_DST, SEG2_LEN\n    .word 0x3f2140,0x821000,64",
    )
    t = (
        t[: t.index("// BOOT may already")]
        + "fatal: b fatal\n"
        + t[t.index(".balign 4\nseg_table:") :]
    )
    t = t.replace("movne   r10, #4\n    bne     failed", "movne   r10, #4\n    bne     fatal")
    t = t.replace(
        "    // Invalidate I-cache before jumping",
        """    ldr r0,=0x824d6c
    ldr r1,=0x220c
    add r1,r1,r11,lsl #8
    str r1,[r0]
    // Invalidate I-cache before jumping""",
    )
    tr = compile(t)
    off = tr.index(bytes.fromhex("ff40bde8d3f021e3"))
    code = compile(src.replace("ENTRY", hex(0x80B040 + off)))
    b[0x4000 : 0x4000 + len(code)] = code
    stub = compile(
        """.syntax unified
.cpu arm926ej-s
.thumb
bx pc
nop
.arm
mov r11,#1
push {r0-r7,lr}
ldr pc,="""
        + hex(0x8A0040 + off)
        + "\n.ltorg\n"
    )
    b[0x9324 : 0x9324 + len(stub)] = stub
    h = fnv1a_32((b[0x10000 : 0x10000 + 51648], b[0x1D000:]))
    tr = tr[:-4] + struct.pack("<I", h)
    b[0xB040:0xC000] = tr.ljust(0xFC0, b"\0")
    assert len(b) == 0x20000
    return bytes(b)
