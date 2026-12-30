"""Optional, explicit half-duplex experiments on an already running device."""

import argparse
import math
import struct

from client import session


def tone():
    # Nominal 16 kHz source. The hardware clock is approximate.
    return b"".join(
        struct.pack(
            "<h",
            round(
                800 * math.sin(2 * math.pi * 400 * i / 16000) * math.sin(math.pi * i / 8000) ** 2
            ),
        )
        for i in range(8000)
    )


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", required=True, help="path of Linux timebox executable")
    ap.add_argument("experiment", choices=["play-tone", "measure-mic"])
    args = ap.parse_args()
    with session(args.host) as call:
        snap, _ = call("ctrl")
        if snap["mode"] != 0:
            raise SystemExit("Return to clock mode first")
        if args.experiment == "play-tone":
            call("ctrl", subop=7, arg=1)
            print(call("play", tone())[0])
        else:
            # One bounded sample, no audio written to disk.
            metrics, samples = call("capture", max_packets=175, vad=False)
            print(metrics)
