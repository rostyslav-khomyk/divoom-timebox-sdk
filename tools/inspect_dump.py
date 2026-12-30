"""Read-only partition summary and optional disassembly of the CMain call site."""

import argparse
import hashlib
import os
import struct
import subprocess
from pathlib import Path


def partitions(data):
    if len(data) != 8 << 20:
        raise ValueError("expected an 8 MiB main array")
    (count,) = struct.unpack_from("<I", data, 0x10100)
    if count != 7:
        raise ValueError("unexpected partition count")
    result = {}
    end = 0x10200
    for i, expected in enumerate(("EXPD", "VOICE", "BIOS1", "PROG", "PROG1", "LEAVE", "PROFILE")):
        size, page, raw = struct.unpack_from("<I4xI4x16s", data, 0x10104 + 32 * i)
        if raw.split(b"\0")[0] != expected.encode() or page * 256 != end or not size:
            raise ValueError(f"unrecognized layout at entry {i}")
        result[expected] = (end, end + size)
        end += size
    if end != len(data) or result["PROG"] != (0x3D0000, 0x490000):
        raise ValueError("unsupported PROG or flash size")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dump", type=Path)
    parser.add_argument("--hook", action="store_true")
    args = parser.parse_args()
    with args.dump.open("rb") as f:
        data = f.read((8 << 20) + 1)
    table = partitions(data)
    for name, (start, end) in table.items():
        print(f"{start:06x} .. {end:06x}  {name:8} {end - start:8} B")
    a, b = table["PROG"]
    print("PROG SHA-256", hashlib.sha256(data[a:b]).hexdigest())
    if args.hook:
        addr = a + 0x84B14E - 0x829000
        words = " ".join(f"0x{x:02x}" for x in data[addr : addr + 14])
        print(f"CMain at virtual 0x84b14e, flash 0x{addr:x}", flush=True)
        subprocess.run(
            [
                Path(os.environ["LLVM_BIN"]) / "llvm-mc",
                "--disassemble",
                "-triple=thumb-none-eabi",
                "-mcpu=arm926ej-s",
            ],
            input=words,
            text=True,
            check=True,
        )


if __name__ == "__main__":
    main()
