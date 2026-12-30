"""Validate a successful backup-reader output stream and save two private dumps."""

import hashlib
import os
import resource
import sys
import tempfile
from datetime import datetime
from pathlib import Path

SIZE = 1 << 23


def sha(x):
    return hashlib.sha256(x).digest()


def validate(payload):
    if len(payload) != 2 * (SIZE + 32):
        raise ValueError("unexpected byte count")
    a = payload[32 : 32 + SIZE]
    b = payload[64 + SIZE :]
    if a != b or sha(a) != payload[:32] or sha(b) != payload[32 + SIZE : 64 + SIZE]:
        raise ValueError("transport mismatch")
    if a[: SIZE // 2] == a[SIZE // 2 :] or len(set(a)) < 64:
        raise ValueError("invalid data diversity")
    if len({a[i : i + 4096] for i in range(0, SIZE, 4096)}) < 16:
        raise ValueError("insufficient distinct sectors")
    return a, b


def main():
    os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    if len(sys.argv) != 2:
        raise SystemExit("usage: receive.py PRIVATE_DIRECTORY < reader-output")
    target = Path(sys.argv[1]).resolve()
    if target.is_relative_to(Path(__file__).resolve().parents[1]):
        raise ValueError("use a directory outside this repository")
    target.mkdir(mode=0o700, exist_ok=True)
    if target.is_symlink() or target.stat().st_uid != os.getuid() or target.stat().st_mode & 0o077:
        raise ValueError("private folder required")
    a, b = validate(sys.stdin.buffer.read(2 * (SIZE + 32) + 1))
    dest = Path(tempfile.mkdtemp(prefix=datetime.now().strftime("%Y%m%d-%H%M%S-"), dir=target))
    manifest = []
    for name, v in [("TimeBox-forward.bin", a), ("TimeBox-reverse.bin", b)]:
        path = dest / name
        with path.open("xb") as f:
            f.write(v)
            f.flush()
            os.fsync(f.fileno())
        if path.read_bytes() != v or path.stat().st_mode & 0o077:
            raise ValueError("file verification")
        manifest.append(sha(v).hex() + "  " + name + "\n")
    (dest / "SHA256SUMS").write_text("".join(manifest))
    print("Verified", len(a), "bytes per file, matching SHA-256", sha(a).hex())
    print(dest)


if __name__ == "__main__":
    main()
