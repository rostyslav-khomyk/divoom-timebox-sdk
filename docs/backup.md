# USB access and preservation

## Identify the speaker before taking control

Only the original 11×11 model and a single `c8 40 17` 8 MiB chip are covered. Keep the speaker powered and use a known data cable. Close update applications and other USB clients. Do not initialize any disk.

1. With the unit off and USB connected, wait for the battery display to clear.
2. Hold **Volume −** first for one second. Add **Power** for about three seconds. Release both together.
3. The display should stay dark. Confirm USB `04d6:038e`. A blank screen alone does not identify a mode.

To observe on macOS, run `make mac` then `build/observe 60` before connecting. The observer only reads registry events. The tested Mac claimed the mass-storage interface. The open-source live path below uses Linux. If moving the cable between hosts, repeat the entry sequence. A speaker with a healthy battery may remain powered when unplugged. Always confirm the USB identity again.

| VID:PID | Observed meaning |
|---|---|
| `04d6:038e` | Cold loader. Storage class 08/06/50, three endpoints on this unit, 12 Mbit/s |
| `04d6:e101` | A RAM program or the installed custom application. Two endpoints. Verify its protocol separately |
| No matching device | Expected in normal stock operation. Also possible with a charge-only cable or failed boot |

## Linux backup reader

The reader automatically matches the USB VID/PID, storage interface, SCSI ancestry and empty LUN 0. No port variable or disk argument is needed. It follows the same physical port through the RAM handoff even if the device number and disk name change. Hubs are supported by discovery. Other mounted disks can stay connected. It refuses multiple candidate devices, mounted or nonempty target storage, partitions, holders and identity mismatches.

Use Linux with sysfs, usbfs, usb-storage, SG_IO and a working data cable. Run the reader with sufficient permissions for raw I/O and temporary driver unbinding. A container or VM with partial USB passthrough may lose the device during re-enumeration. Prefer a native Linux session.

### Build on Linux

Install Go 1.22 or newer, Make, Python 3.10+ with venv, Clang and LLVM including llvm-objcopy and llvm-objdump. Run from the checkout with the [original kit](setup.md#original-inputs) outside Git.

```sh
umask 077
python3 -m venv .venv
source .venv/bin/activate
python -m pip install -r requirements.txt
export TIMEBOX_KIT="$HOME/Downloads/Divoom TimeBox16M 170904.zip"
make backup
build/backup-reader --check
```

Set LLVM_BIN explicitly if the three LLVM programs live in a versioned directory. The default Linux target uses the build computer's CPU architecture. To cross-build from macOS or Linux, use `make backup BACKUP_ARCH=amd64` for x86-64, `BACKUP_ARCH=arm64` for AArch64 or `BACKUP_ARCH=arm GOARM=7` for ARMv7. Native builds need Unicorn for the offline tests. The resulting static executable runs without Python or LLVM on the USB host.

### Detect and read locally

Enter the cold loader as described above. Detection reads sysfs and mount information without opening any USB or disk node. Check for 04d6:038e before proceeding. An e101 result is informational only and cannot start a backup.

```sh
build/backup-reader --detect
```

Use a Bash shell. Only the reader needs elevated privileges. The receiver writes owner-only files as the current user. Keep power connected until the command finishes.

```sh
set -o pipefail
sudo ./build/backup-reader --pilot-then-compare | python backup/receive.py "$HOME/TimeBox-Private"
```

### Alternative: receive over SSH

For a separate Linux USB host use an authenticated SSH alias with USB privileges and an executable private staging directory. Verify the host key beforehand. Compare the executable hashes before starting. Never merge stderr into the binary stream.

```sh
export BOX_HOST=timebox-lab
ssh -T "$BOX_HOST" 'umask 077 && mkdir /run/timebox'
scp build/backup-reader "$BOX_HOST:/run/timebox/"
shasum -a 256 build/backup-reader
ssh -T "$BOX_HOST" 'chmod 700 /run/timebox/backup-reader && sha256sum /run/timebox/backup-reader'
ssh -T "$BOX_HOST" '/run/timebox/backup-reader --detect'
set -o pipefail
ssh -T "$BOX_HOST" 'ulimit -c 0; exec /run/timebox/backup-reader --pilot-then-compare' |
  python backup/receive.py "$HOME/TimeBox-Private"
```

### Verify either acquisition

The [receiver](../backup/receive.py) requires a private owner-only directory outside the checkout. It prints a unique subdirectory after validating the complete stream. Copy that exact path into the next command in place of the example.

```sh
export BACKUP_DIR="$HOME/TimeBox-Private/REPLACE-WITH-PRINTED-DIRECTORY"
(cd "$BACKUP_DIR" && shasum -a 256 -c SHA256SUMS && cmp TimeBox-forward.bin TimeBox-reverse.bin)
export TIMEBOX_DUMP="$BACKUP_DIR/TimeBox-forward.bin"
export TIMEBOX_SECOND="$BACKUP_DIR/TimeBox-reverse.bin"
python tools/inspect_dump.py "$TIMEBOX_DUMP" --hook
```

The reader runs a 23-page pilot twice, rejects low diversity, then reads all 32,768 pages ascending and descending. Both files are stored in normal address order. A successful stream contains two records, each a 32-byte SHA-256 followed by 8,388,608 bytes. The receiver checks the two hashes, equality, diversity, file permissions and on-disk readback. Save another private copy on independent storage. This captures the main array only. It cannot preserve mask ROM, other chips or separate security registers. Matching reads establish repeatability. They cannot rule out every systematic error.

Wait for the reader to exit before disconnecting. If using SSH, remove the staged reader with `ssh "$BOX_HOST" 'rm /run/timebox/backup-reader'`. Leave the private directory for the RAM example. After a complete power cycle the temporary reader disappears. On a stock device, Power alone should start the original clock.

### Validation and limitations

Discovery tests model a hub on bus 4, a mounted unrelated system drive, LUN renaming, device number changes, ambiguity and unsafe media. The portable reader cross-built for all 13 Linux targets in Go 1.26. On ARMv7 hardware, both USB stages and the pilot passed. A USB protocol error interrupted the first full read at page 2,420. No image was emitted. The earlier fixed-host implementation completed both passes. Full hardware validation of this portable revision remains open. On transfer errors wait for exit, check cable and power, then restart from a fresh cold loader. Never use partial output.

The separate RAM application and permanent programmer still require the [original fixed topology](examples.md#2-run-firmware-from-ram). Only backup detection is portable.

## What happens on the wire

[inputs.py](../tools/inputs.py) generates 27 fixed 16-byte command descriptors. The USB helper is padded with 52 bytes of FF. Twelve 4,096-byte writes and one 2,496-byte write cover 51,648 bytes at `0x800000`. The loader reads back **all** 13 blocks, including the tail. The start command follows comparison. There are no stock flash-setup commands in this plan.

| Command prefix | Fields |
|---|---|
| `f1 3f` | Load RAM. LE32 address at +5, LE32 length at +9, byte 13 = 68 hex |
| `f1 7f` | Compare RAM. Same address and length, byte 13 = 88 hex on first block, zero thereafter |
| `f1 9f` | Start. LE32 entry at +5 |

[reader.S](../backup/reader.S) replaces the command callbacks and uses SPI read ID and read data. The Linux transport uses SCSI for the cold loader, then temporarily claims the matching interface for direct bulk commands. This avoids observed CDB rewriting by an older SCSI implementation. The reader accepts `f1 e2 52 4f` with a little-endian 16-bit page index at +4. It returns 272 bytes, comprising `TBR1`, byte address, JEDEC value, length and a 256-byte page. Every reply and transport tag is checked. The Go programs attempt to restore the storage driver on exit. Never assume a stale e101 is the right helper.
