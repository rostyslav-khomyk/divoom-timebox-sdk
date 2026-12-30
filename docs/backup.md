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

## Linux reference transport

Use a dedicated **32-bit ARMv7 Linux host**, USB host mode, `usb-storage`, SG_IO, usbfs and root privileges. The reference code deliberately requires physical port `1-1` on bus 1 and empty LUN 0 at `/dev/sda`. Disconnect other storage. Do not run these tools on a general-purpose machine with an unrelated sda disk. On the host, inspect the following before loading anything.

```sh
uname -m
cd /sys/bus/usb/devices/1-1
cat idVendor idProduct busnum devnum speed
cat /sys/block/sda/size
readlink -f /sys/block/sda/device
cat /proc/mounts
```

Look for `04d6`, `038e`, bus 1, nonzero device number, size 0 and a path containing `/1-1/1-1:1.0/` ending in `:0`. There must be no mounted sd device. The cold inquiry is `FDISK   UNIVERSAL       6168`. A different topology needs a reviewed transport port. Do not rename disks or defeat the checks. The ioctl layouts and numeric constants also depend on ABI. Changing GOARCH alone is insufficient.

### Acquire two reads

Run [setup](setup.md) through `make backup` on the Mac. Use a trusted, authenticated SSH alias with permission to access USB. The following example assumes a root shell on a dedicated host and an executable tmpfs at /run. Substitute your own SSH alias. Check the host key beforehand. Run commands from the **Mac**, without a pseudo-terminal.

```sh
umask 077
export BOX_HOST=timebox-lab
ssh -T "$BOX_HOST" 'umask 077 && mkdir /run/timebox'
scp build/backup-reader "$BOX_HOST:/run/timebox/"
shasum -a 256 build/backup-reader
ssh -T "$BOX_HOST" 'chmod 700 /run/timebox/backup-reader && sha256sum /run/timebox/backup-reader'
```

Compare the two executable hashes before starting. Keep power connected. The stream is binary. Never print it in a terminal, merge stderr into it or save it in this repository.

```sh
set -o pipefail
ssh -T "$BOX_HOST" 'ulimit -c 0; TIMEBOX_PORT=1-1 exec /run/timebox/backup-reader --pilot-then-compare' |
  python backup/receive.py "$HOME/TimeBox-Private"
```

The [receiver](../backup/receive.py) requires a private owner-only directory outside the checkout. It prints a unique subdirectory after validating the complete stream. Copy that exact path into the next command in place of the example.

```sh
export BACKUP_DIR="$HOME/TimeBox-Private/REPLACE-WITH-PRINTED-DIRECTORY"
(cd "$BACKUP_DIR" && shasum -a 256 -c SHA256SUMS && cmp TimeBox-forward.bin TimeBox-reverse.bin)
export TIMEBOX_DUMP="$BACKUP_DIR/TimeBox-forward.bin"
export TIMEBOX_SECOND="$BACKUP_DIR/TimeBox-reverse.bin"
python tools/inspect_dump.py "$TIMEBOX_DUMP" --hook
```

The reader runs a 23-page pilot twice, rejects low diversity, then reads all 32,768 pages ascending and descending. Both files are stored in normal address order. A successful stream contains two records, each a 32-byte SHA-256 followed by 8,388,608 bytes. The receiver checks the two hashes, equality, diversity, file permissions and on-disk readback. Save another private copy on independent storage. This captures the main array only. It cannot preserve mask ROM, other chips or separate security registers. Matching reads establish repeatability. They cannot rule out every systematic error.

Wait for the reader to exit before disconnecting. Remove the staged reader with `ssh "$BOX_HOST" 'rm /run/timebox/backup-reader'`. Leave the private directory for the RAM example. After a complete power cycle the temporary reader disappears. On a stock device, Power alone should start the original clock.

## What happens on the wire

[inputs.py](../tools/inputs.py) generates 27 fixed 16-byte command descriptors. The USB helper is padded with 52 bytes of FF. Twelve 4,096-byte writes and one 2,496-byte write cover 51,648 bytes at `0x800000`. The loader reads back **all** 13 blocks, including the tail. The start command follows comparison. There are no stock flash-setup commands in this plan.

| Command prefix | Fields |
|---|---|
| `f1 3f` | Load RAM. LE32 address at +5, LE32 length at +9, byte 13 = 68 hex |
| `f1 7f` | Compare RAM. Same address and length, byte 13 = 88 hex on first block, zero thereafter |
| `f1 9f` | Start. LE32 entry at +5 |

[reader.S](../backup/reader.S) replaces the command callbacks and uses SPI read ID and read data. The Linux transport uses SCSI for the cold loader, then temporarily claims the matching interface for direct bulk commands. This avoids observed CDB rewriting by an older SCSI implementation. The reader accepts `f1 e2 52 4f` with a little-endian 16-bit page index at +4. It returns 272 bytes, comprising `TBR1`, byte address, JEDEC value, length and a 256-byte page. Every reply and transport tag is checked. The Go programs attempt to restore the storage driver on exit. Never assume a stale e101 is the right helper.
