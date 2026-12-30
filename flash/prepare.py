"""Generate prog.bin and load.bin into output dir from verified producer.bin + prog.S."""

import hashlib
import sys
from pathlib import Path

import simulate

HERE = Path(__file__).resolve().parent


def main():
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else HERE
    code, _, stub = simulate.build_image()
    trace = (HERE.parent / "build/load.bin").read_bytes()
    (out / "prog.bin").write_bytes(code)
    (out / "load.bin").write_bytes(trace)
    print(f"prog {hashlib.sha256(code).hexdigest()} stub={len(stub)}B")


if __name__ == "__main__":
    main()
