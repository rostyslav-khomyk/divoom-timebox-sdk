from make import *
from unicorn import *
from unicorn.arm_const import *
from simulate_perm_boot import _setup_spi_hook


def run(b, held=False):
    u = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    u.ctl_set_cpu_model(UC_CPU_ARM_926)
    u.mem_map(0x800000, 0x29000)
    u.mem_map(0x400000, 0x100000)
    u.mem_write(0x800000, b)
    u.mem_write(0x4000BC, struct.pack("<II", 0xFFFFFFFE if held else 0xFFFFFFFF, 0xFFFFFFFF))
    reads = _setup_spi_hook(u, candidate()[0])
    log = []
    marks = [
        0x808350,
        0x8035F6,
        0x80097E,
        0x800218,
        0x8000F4,
        0x84B14E,
        0x84B15C,
        0x8A0040,
        0x807200,
        0x825000,
        0x800000,
        0x801978,
    ]

    def trace(u, a, size, c):
        if a in marks:
            log.append(a)

    u.hook_add(UC_HOOK_BLOCK, trace)
    try:
        u.emu_start(0x800000, 0x801978, count=8000000)
    finally:
        print("trace", list(map(hex, log)))
        print(
            "pc",
            hex(u.reg_read(UC_ARM_REG_PC)),
            [hex(u.reg_read(UC_ARM_REG_R0 + i)) for i in range(8)],
        )
        print(
            "mapped",
            [
                hex(struct.unpack("<I", u.mem_read(0x807800 + i * 4, 4))[0])
                for i in (0x1FF, 0x4B, 0x52, 0xA0)
            ],
        )
    assert (
        reads
        == list(range(0x451000, 0x451000 + 51648, 64))
        + list(range(0x45E000, 0x461000, 64))
        + [0x3F2140]
        and u.reg_read(UC_ARM_REG_PC) == 0x801978
    )
    print("marker", u.mem_read(0x824D6C, 4).hex())
    assert u.mem_read(0x824D6C, 4) == struct.pack("<I", 0x220C + 256 * held)
    assert u.mem_read(0x822000, 0x2D6C) == b[0x1D000:0x1FD6C]
    assert log.count(0x800218) == 4 and 0x807200 in log and 0x825000 in log


if __name__ == "__main__":
    run(image())
    run(image(), True)
