"""Local binary RPC client. Run on the USB host with exclusive access."""

import json
import os
import struct
import subprocess
from contextlib import contextmanager


def read_block(stream, limit):
    (length,) = struct.unpack("<I", stream.read(4))
    if length > limit:
        raise ValueError("oversized RPC reply")
    block = stream.read(length)
    if len(block) != length:
        raise EOFError("short reply")
    return block


def encode(cmd, payload=b"", **kwargs):
    header = json.dumps(dict(cmd=cmd, **kwargs)).encode()
    return struct.pack("<I", len(header)) + header + struct.pack("<I", len(payload)) + payload


@contextmanager
def session(binary, cold=False):
    mode = "--require-cold" if cold else "--attach"
    with subprocess.Popen(
        [os.path.abspath(binary), mode, "--rpc"], stdin=subprocess.PIPE, stdout=subprocess.PIPE
    ) as p:

        def call(cmd, payload=b"", **kwargs):
            p.stdin.write(encode(cmd, payload, **kwargs))
            p.stdin.flush()
            hdr = json.loads(read_block(p.stdout, 65536))
            body = read_block(p.stdout, 8 << 20)
            if not hdr.get("ok"):
                raise RuntimeError(hdr.get("err", "device error"))
            return hdr, body

        try:
            yield call
        except BaseException:
            p.stdin.close()  # EOF asks the host to relinquish USB.
            raise
        else:
            call("quit")
    if p.returncode:
        raise RuntimeError(f"host exit code {p.returncode}")
