# Examples and RAM development

## 1. Start without a speaker

After [setup](setup.md), try three exercises from the project root.

```sh
python examples/emulate.py
python examples/display.py
python -m unittest discover -s tests -v
```

**Read a switch.** [emulate.py](../examples/emulate.py) assembles the actual CT01 module, replaces two GPIO functions with Thumb returns and changes the row registers as each column becomes active. Change one row in the model and watch the corresponding key fail. Keep the expected masks independent of the model.

**Draw a pixel.** [display.py](../examples/display.py) builds a shaded disc. Here's a smaller frame with a cyan diagonal. Save it as a new Python example next to `client.py`.

```python
from client import session
from time import sleep

frame = bytearray(512)
for x in range(11):
    offset = 3 * (11*x + x)
    frame[offset:offset+3] = bytes([0, 7, 10])

with session("./timebox") as call:
    call("set_frame", bytes(frame), bright=35)
    sleep(3)
    call("set_icon", name="clock")
```

The last four lines require an attached running device. For an entirely offline exercise, replace them with `print(frame[:33].hex())`. The first row should start with `00070a`.

**Change real firmware.** In [ctrl_ext.S](../firmware/ctrl_ext.S) find `check_pts`, the x/y pairs used for a check mark. Change a single pair within 0–10 and keep the number of bytes constant. Run `make check`, then `make ram` with your own inputs. Request `call("set_icon", name="check")` from a running session and pause briefly before closing. Revert your experimental change before trying to reproduce the pinned reference build. The permanent exporter rejects custom images.

## 2. Run firmware from RAM

Follow [backup](backup.md) first. The application and flash utilities still require 32-bit ARMv7 Linux, USB bus 1 port `1-1`, empty LUN 0 at `/dev/sda` and no mounted sd devices. Confirm `build/backup-reader --detect` shows that topology. Use a private owner-only /run/timebox directory on the host and set BOX_HOST as in the SSH backup example. Return to a **fresh** `04d6:038e` session. Do not reuse the reader or verifier session. The examples below require Python 3 on the Linux host and use only its standard library.

On the Mac, in the SDK checkout with TIMEBOX_KIT and TIMEBOX_DUMP set,

```sh
make ram
scp build/timebox examples/client.py examples/display.py examples/audio.py "$BOX_HOST:/run/timebox/"
shasum -a 256 build/timebox
ssh "$BOX_HOST" 'cd /run/timebox && chmod 700 timebox && sha256sum timebox'
```

Check the hashes match. In a shell **on the Linux host** run

```sh
cd /run/timebox
export TIMEBOX_PORT=1-1
python3 display.py --host ./timebox --cold
```

The Go executable uploads 13 helper blocks, one FM block and two CT01 blocks, verifies them before starting and waits for e101. Allow time for re-enumeration. The first call should print a status with zero last error, then a CT01 snapshot and an increasing scan count. A first-time RAM run may show a clock starting at 00:00. No flash writer is involved.

If UFW1 is already running, **omit** `--cold`. The following commands attach to the existing session. Use one process at a time.

```sh
python3 display.py --host ./timebox --demo
```

The demo sets brightness to 40 for its frame, displays the disc, sets the clock from **the Linux host's local time**, scrolls HELLO TIMEBOX and releases USB. Closing the RPC session usually returns the display to the clock. The autonomous controller keeps running. Exit RAM firmware by removing power after the host closes, then boot normally. A battery-backed device may need a full shutdown to clear RAM.

## 3. Observe local controls

Run beside client.py on the Linux host. Tap individual keys. Play can start audible FM, so use Volume − for a quiet control test.

```python
from time import sleep
from client import session

with session("./timebox") as call:
    for _ in range(50):
        state, _ = call("ctrl")
        for event in state["events"]:
            print(event)
        sleep(0.1)
    print(state["scan_count"], state["max_scan_gap_ms"], state["evt_overflow"])
```

Each snapshot consumes up to six pending events. The 100 ms delay here controls how often the example fetches events. It does not determine the physical scan rate.

## 4. Try audio deliberately

Keep the speaker away from ears. Obtain consent before using the microphone. The two commands are independent. Run each only when ready in clock mode.

```sh
python3 audio.py --host ./timebox play-tone
python3 audio.py --host ./timebox measure-mic
```

The first sets media level 1 and plays a brief synthesized test tone. The second captures 175 packets, around two seconds, and prints levels. PCM is returned to the local Python process in memory. There is no network audio client or recording file. [audio.py](../examples/audio.py) shows both operations.

## 5. Try FM

Only when ready for audible radio, use `call("ctrl", subop=1, arg=975)` inside an open session for 97.5 MHz. Pick a valid local frequency between 870 and 1080 in tenths of MHz. Use `call("ctrl", subop=2)` in a finally block to stop. Physical Power briefly pressed should return to the clock. Start with low volume. A frequency on the display is not proof of reception.

After exiting the examples, remove the staged binaries and scripts you copied into /run/timebox. Keep private backups on independent storage.
