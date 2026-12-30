"""Run the real Thumb matrix scanner against three synthetic GPIO columns."""

import struct
import sys
from pathlib import Path

from unicorn import UC_ARCH_ARM, UC_HOOK_CODE, UC_MODE_ARM, Uc
from unicorn.arm_const import (
    UC_ARM_REG_LR,
    UC_ARM_REG_PC,
    UC_ARM_REG_R0,
    UC_ARM_REG_R1,
    UC_ARM_REG_SP,
    UC_CPU_ARM_926,
)

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from firmware.simulate import compile_ctrl_ext

KEYS = {
    1: "Source",
    2: "Next",
    4: "Display",
    8: "Volume -",
    16: "Previous",
    64: "Volume +",
    128: "Play",
    512: "Power",
}


def scan(image, pressed):
    cpu = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    cpu.ctl_set_cpu_model(UC_CPU_ARM_926)
    cpu.mem_map(0x800000, 0x29000)
    cpu.mem_map(0x400000, 0x1000)
    cpu.mem_write(0x823000, image)
    cpu.mem_write(0x40009C, struct.pack("<I", (pressed >> 9) << 20))
    cpu.reg_write(UC_ARM_REG_SP, 0x825FF0)
    cpu.reg_write(UC_ARM_REG_LR, 0x800101)

    # Replace only the producer's two GPIO services. Return via Thumb BX LR.
    def direction(u, address, size, data):
        pin = u.reg_read(UC_ARM_REG_R0)
        if pin in (47, 48, 49) and u.reg_read(UC_ARM_REG_R1):
            rows = 7 ^ ((pressed >> (3 * (pin - 47))) & 7)
            lo = (rows & 1) | ((rows & 2) << 1)
            u.mem_write(0x4000BC, struct.pack("<II", lo, rows & 4))

    for entry in (0x80969C, 0x809628):
        cpu.mem_write(entry, bytes.fromhex("7047"))
    cpu.hook_add(UC_HOOK_CODE, direction, begin=0x80969C, end=0x80969C)
    cpu.emu_start(0x82300D, 0x800100, count=5000)
    if cpu.reg_read(UC_ARM_REG_PC) != 0x800100:
        raise RuntimeError("scanner failed to return")
    return cpu.reg_read(UC_ARM_REG_R0)


if __name__ == "__main__":
    firmware, used = compile_ctrl_ext()
    print(f"CT01 assembled, {used} bytes before padding")
    for mask, label in {0: "Idle", **KEYS}.items():
        result = scan(firmware, mask)
        print(f"{label:10}  0x{result:03x}")
        if result != mask:
            raise SystemExit("scan mismatch")
