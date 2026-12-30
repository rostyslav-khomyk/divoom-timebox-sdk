"""Explicit offline export to a NEW directory outside the source tree."""

import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "flash"))
from build_perm_prog import FULL_DUMP, candidate, sha256

REFERENCE = "5d085c0056c3877910ef0bd9214b593d54e3c6047504281cd871a0a2fe416baf"


def main():
    os.umask(0o077)
    if len(sys.argv) != 2 or not sys.argv[1]:
        sys.exit("Set TIMEBOX_EXPORT to a new private directory")
    folder = Path(sys.argv[1]).resolve()
    if folder.is_relative_to(ROOT):
        sys.exit("Keep images outside the repository")
    other = Path(os.environ["TIMEBOX_SECOND"])
    if (
        FULL_DUMP.samefile(other)
        or other.stat().st_size != 8388608
        or FULL_DUMP.read_bytes() != other.read_bytes()
    ):
        sys.exit("Two separate matching 8 MiB backups required")
    stock, image = candidate()
    if sha256(image) != REFERENCE:
        sys.exit("Unknown build. Use RAM mode for development.")
    folder.mkdir(mode=0o700)
    for name, data in [("stock.bin", stock), ("candidate.bin", image)]:
        path = folder / name
        with path.open("xb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        if path.read_bytes() != data:
            raise OSError("readback mismatch")
        print(sha256(data), name)


if __name__ == "__main__":
    main()
