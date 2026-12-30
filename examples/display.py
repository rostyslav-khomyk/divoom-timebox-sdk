"""Preview a pattern locally, or send a frame to an attached UFW device."""

import argparse
import time
from datetime import datetime

from client import session


def pattern():
    pixels = bytearray(512)
    for y in range(11):
        for x in range(11):
            i = (11 * y + x) * 3
            if (x - 5) ** 2 + (y - 5) ** 2 <= 25:
                pixels[i : i + 3] = bytes([x, 10 - y, y])
    return bytes(pixels)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", help="explicit path of Linux timebox executable")
    ap.add_argument("--cold", action="store_true", help="load RAM firmware from 038e")
    ap.add_argument("--demo", action="store_true", help="show pattern, text, then clock")
    args = ap.parse_args()
    frame = pattern()
    if not args.host:
        if args.cold or args.demo:
            ap.error("--host required")
        for y in range(11):
            print(
                "".join(" .:-=+*#%@X"[max(frame[i : i + 3])] for i in range(y * 33, y * 33 + 33, 3))
            )
    else:
        with session(args.host, args.cold) as call:
            print(call("status")[0])
            first, _ = call("ctrl")
            time.sleep(1)
            second, _ = call("ctrl")
            print(second)
            print("Scans in one second", second["scan_count"] - first["scan_count"])
            if args.demo:
                call("set_frame", frame, bright=40)
                time.sleep(3)
                call("set_icon", name="clock")
                now = datetime.now()
                call("set_clock", hour=now.hour, minute=now.minute)
                call("scroll", text="HELLO TIMEBOX", r=1, g=8, b=6, delay_ms=70)
                time.sleep(8)
