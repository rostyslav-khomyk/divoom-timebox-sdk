# Emulating the TimeBox

There are several models rather than one virtual appliance. Each runs assembled ARM or Thumb instructions in [Unicorn](https://www.unicorn-engine.org/docs/tutorial.html) and replaces selected external inputs. Choose the smallest model that can falsify your change.

| Question | Entry point | What is real | What is simulated |
|---|---|---|---|
| Did I break a switch? | [examples/emulate.py](../examples/emulate.py) | CT01 Thumb routine | GPIO helpers and active-low inputs |
| Does USB loading fail closed? | [mac/test.c](../mac/test.c) | C command builder, bulk validation | libusb responses and 13 injected failures |
| Can the reader cover both ends? | [backup/simulate.py](../backup/simulate.py) | Producer plus reader and dispatch | Deterministic 8 MiB data, serial bus and chip ID |
| Do local controls survive transfers? | [firmware/simulate.py](../firmware/simulate.py) | UFW1, CT01, FM02 and helper | Peripheral state, time, GPIO, buffers and serial sinks |
| Can the sensor or tuner hang? | [thermal](../thermal/simulate.py) · [radio](../radio/simulate.py) | Probe routines | SAR readiness, bus ACK, NACK and busy states |
| Does the programming protocol respect bounds? | [flash/simulate.py](../flash/simulate.py) | PRG1 helper and callbacks | Synthetic erase, write and readback |
| Is the boot switch valid? | [flash/simulate_perm_boot.py](../flash/simulate_perm_boot.py) | Selected stock pages, real trampoline, real payload | SPI contents, peripheral services and injected faults |
| Do the mappings survive relocation? | [transition/check.py](../transition/check.py) | ARM926 model, stock page code, two stages | Selected page slots, hardware tracking and I/O |

## Build cycle

Use `make check` after each edit. It assembles the three modules and trampoline, checks space, tests the USB load plan, packet orientation and example code, then calls the scanner on all eight switches. It has no vendor dependency. To inspect one object independently,

```sh
mkdir -p build
"$LLVM_BIN/clang" -target arm-none-eabi -mcpu=arm926ej-s -mthumb -c firmware/ctrl_ext.S -o build/ctrl.o
"$LLVM_BIN/llvm-objdump" -r build/ctrl.o
"$LLVM_BIN/llvm-objdump" -d --triple=thumb-none-eabi build/ctrl.o | head -40
```

Check for unresolved `R_ARM` relocations. The program runs raw text sections at fixed addresses. There is no dynamic loader. Use PC-relative branches inside a section and explicit checked addresses between modules. An `.org` slot is an ABI promise to callers.

With [private inputs](setup.md), `make ram` also boots the helper, exercises repeated audio turns, compares display bytes against a separately implemented encoder, stresses event delivery and checks invalid requests. The simulation includes deliberate overflow tests. Its peak counters describe a synthetic workload. For the entire suite use `make verify`. The two-direction reader sweep is deliberately separate as `make full-reader`.

## Optional updater trace replay

Use the [original vendor ZIP](../README.md#original-usb-update-kit) without unpacking it. This cross-check needs both Windows libraries. A standalone producer suffices for all other builds. [replay_kit.py](../tools/replay_kit.py) accepts just these two archived package digests.

| Kit label | SHA-256 |
|---|---|
| 8M | `414dbf5fab092407232e50235a7e105193e83fa1d23fad2f644ea9c0817acf8a` |
| 16M | `d08e5fb62e9dfad477ccb3ae22067ccb116bc074bb1b4a71d1ea4949a17b1c81` |

```sh
export TIMEBOX_KIT="$HOME/Downloads/Divoom TimeBox16M 170904.zip"
python -m pip install pefile==2024.8.26
make replay
```

The verified 16M archive produced these final lines after the C mock passed 13 injected failure cases.

```text
12 x 4096 + 2496 transferred, including 52 bytes of padding.
DLL and C traces match with full tail verification and repeated ID query.
ARM startup + SPI mode + two ID queries passed for seven synthetic IDs.
```

The x86 model maps transc.dll and USBTransc.dll at separate addresses. It intercepts file access, channel state and SCSI transfers in memory. It never invokes a Windows executable or a live USB interface. The vendor transfer compared only the first twelve full blocks. The model separately requests the final 2,496 bytes. The SDK's C mock requires that tail comparison before the jump, then checks the ID twice. A second Unicorn instance executes producer code on ARM against seven synthetic IDs. The sizes and command ordering should match after accounting for the extra comparison and ID query. This test is deliberately outside the default suite.

## Reading startup traces

1. [boot_pages.py](../flash/boot_pages.py) derives a page map by executing the stock routines against a substitute flash medium. [simulate_perm_boot.py](../flash/simulate_perm_boot.py) starts at CMain, compares the held-key branch with stock and checks all three payload segments at their actual destinations. The default branch must reach the helper idle loop at `0x801978` after 999 serial reads.
2. Corrupting a byte should produce fault 4. Withholding TX ready, TX end or RX ready should produce 1, 2 or 3. Check that chip select is released and the PC is parked inside stage 2. Once BOOT is overwritten, jumping back to its old address is unsafe.
3. [transition/make.py](../transition/make.py) constructs a temporary fixture using the owner's BOOT prefix. It pins physical slots, masks selected hardware side effects and redirects the original branch into a marker. Its fourth read region adds one nonzero control block to the 999 payload reads. That is why this test expects **1,000**. It then copies staged payload bytes from RAM. It never writes an installable image.
4. The trace should include `0x80097e`, `0x800218`, `0x84b14e`, `0x8a0040`, `0x807200` and `0x825000`. The little-endian clock bytes `0c 22` mean 12:34 for the normal fixture and `0c 23` mean 12:35 for the intercepted stock branch. These markers are absent from production firmware.

The transition fixture is pinned to one reference build and reads labeled fragments of the trampoline source. Changing labels or even those boundary comments can require updating the fixture. The combined tests do not model reset circuitry, actual cache latency, complete asynchronous page faults, RF reception, battery state or acoustic quality. A marker proves the branch was reached. It does not prove that the original application completed boot.

## Debugging sequence

A failed transfer needs a transport trace. A correct transfer followed by silence needs an analog test. A branch that succeeds in emulation and fails on cold power deserves its own small RAM experiment. Preserve the last known working checksums, change one variable at a time and record both physical behavior and the simulated result. See the [experiment history](research.md).
