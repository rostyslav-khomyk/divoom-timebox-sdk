"""Run stock BOOT's page selection and read callback, substituting only SPI media.
Models mapping pages, not hardware cache, exception delivery or physical eviction.
"""

import struct

from build_perm_prog import FULL_DUMP, PROG_OFF, PROG_SIZE, TRAMP_OFF
from unicorn import UC_ARCH_ARM, UC_HOOK_CODE, UC_MODE_ARM, Uc
from unicorn.arm_const import UC_ARM_REG_LR as LR
from unicorn.arm_const import UC_ARM_REG_PC as PC
from unicorn.arm_const import UC_ARM_REG_R0 as R0
from unicorn.arm_const import UC_ARM_REG_R1 as R1
from unicorn.arm_const import UC_ARM_REG_SP as SP


def load_pages(image, vas):
    with FULL_DUMP.open("rb") as f:
        boot = f.read(0x8700)
        f.seek(0x10100)
        table = f.read(4096)
    u = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    u.mem_map(0x800000, 0x200000)
    u.mem_write(0x800000, boot)
    u.reg_write(SP, 0x806FF0)
    u.mem_write(0x806334 + 24, bytes((12, 5)))
    reads = []

    def service(cpu, addr, size, _):
        if addr == 0x800A48:  # partition table scratch allocation
            cpu.reg_write(R0, 0x810000)
        elif addr == 0x800B1A:
            pass  # release scratch
        elif addr == 0x801D94:
            offset = cpu.reg_read(R0) * 256
            dest = cpu.reg_read(R1)
            if offset == 0x10100:
                data = table
            else:
                assert PROG_OFF <= offset <= PROG_OFF + PROG_SIZE - 4096
                reads.append((dest, offset))
                data = image[offset - PROG_OFF : offset - PROG_OFF + 4096]
            cpu.mem_write(dest, data)
            cpu.reg_write(R0, 1)
        cpu.reg_write(PC, cpu.reg_read(LR))

    for addr in [0x800A48, 0x800B1A, 0x801D94]:
        u.hook_add(UC_HOOK_CODE, service, begin=addr, end=addr)

    def call(addr):
        u.reg_write(LR, 0x8000FD)
        u.emu_start(addr | 1, 0x8000FC, count=20000)
        assert u.reg_read(PC) == 0x8000FC, hex(u.reg_read(PC))

    call(0x801370)
    assert struct.unpack("<HHI", u.mem_read(0x806334, 8)) == (0x3D00, 0x29, 192)
    pages = {}
    for va in vas:
        page = va & ~4095
        u.reg_write(R0, page)
        u.reg_write(R1, 4096)
        call(0x800218)
        pages[page] = bytes(u.mem_read(page, 4096))
        if page < 0x829000 + PROG_SIZE:
            assert reads[-1] == (page, PROG_OFF + page - 0x829000)
    return pages


def setup(uc, image):
    uc.mem_map(0x800000, 0x29000)
    uc.mem_map(0x9FF000, 4096)
    for page, data in load_pages(image, [0x84B14E, 0x852276, 0x829000 + TRAMP_OFF]).items():
        uc.mem_map(page, 4096)
        uc.mem_write(page, data)
    uc.mem_map(0x400000, 0x100000)
    uc.reg_write(SP, 0xA00000)
    uc.reg_write(LR, 0x8000F8)
    # Stub bodies only. Both real BL instructions must be executed in place.
    for target in [0x84B324, 0x852276]:
        uc.mem_write(target, b"\x70\x47")
    with FULL_DUMP.open("rb") as f:
        uc.mem_write(0x800000, f.read(0x6000))
    uc.emu_start(0x8000F4, 0x84B14E, count=100)
    assert uc.reg_read(PC) == 0x84B14E and uc.reg_read(SP) == 0xA00000
