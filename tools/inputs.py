"""Generate the vendor boot commands and stage a single pinned USB helper."""

import hashlib
import struct
import sys
import zipfile
from pathlib import Path

BUILD = Path(__file__).resolve().parents[1] / "build"
PRODUCER = "16e8f88e37f93f3a061e6f3253e4b4ea7f7e9b57de26a93b4e9b0b9ace1afa78"
TRACE = "3b45c62c17de7fea34d6955fb4195090c4bd756527191099aefa56454edeec10"


def load_plan():
    data = bytearray()
    for read in (False, True):
        for offset in range(0, 51648, 4096):
            size = min(4096, 51648 - offset)
            control = (0 if offset else 0x88) if read else 0x68
            data += struct.pack(
                "<BB3xIIB2x", 0xF1, 0x7F if read else 0x3F, 0x800000 + offset, size, control
            )
    data += struct.pack("<BB3xI7x", 0xF1, 0x9F, 0x800000)
    if hashlib.sha256(data).hexdigest() != TRACE:
        raise ValueError("RAM command plan changed")
    return bytes(data)


def stage(path):
    if zipfile.is_zipfile(path):
        with zipfile.ZipFile(path) as archive:
            (item,) = (
                i
                for i in archive.infolist()
                if i.filename.split("/")[-1] == "producer_ak10xxC_spi.bin"
            )
            if item.file_size != 51596:
                raise ValueError("unexpected ZIP member size")
            helper = archive.read(item)
    else:
        with path.open("rb") as f:
            helper = f.read(51597)
    if hashlib.sha256(helper).hexdigest() != PRODUCER:
        raise ValueError("unknown USB producer, check the original TimeBox kit")
    BUILD.mkdir(mode=0o700, exist_ok=True)
    for name, blob in (("producer.bin", helper), ("load.bin", load_plan())):
        dest = BUILD / name
        if dest.exists() and not dest.is_symlink() and dest.read_bytes() == blob:
            continue
        with dest.open("xb") as out:
            dest.chmod(0o600)
            out.write(blob)


if __name__ == "__main__":
    if len(sys.argv) != 2 or not sys.argv[1]:
        sys.exit("Set TIMEBOX_KIT to an original TimeBox ZIP or the extracted producer.")
    stage(Path(sys.argv[1]))
    print("Verified producer and generated RAM load commands.")
