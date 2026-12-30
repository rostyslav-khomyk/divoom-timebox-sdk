# Permanent boot, installation and recovery

> [!CAUTION]
> A power loss or incorrect memory map can prevent normal startup. There is no atomic update or guaranteed recovery. The firmware and the original installation were tested on **one unit**. The public host tools have additional checks and were rebuilt and tested offline. They have not been independently field-tested on a second device. Use [RAM mode](examples.md) for experiments.

## How the trampoline works

The original loader handles the battery screen and Power before the application hook. The reference patch retains the CMain push at `0x84b14e` and replaces one Thumb BL at `0x84b150`. It branches to `0x8a0040` inside the unused tail of a mapped stock code page. The return pointer remains `0x84b155`.

1. The selector switches from Thumb to ARM, saves registers and CPSR, masks interrupts, tri-states the keypad columns and drives column 47 low. Either low sample of row 0 selects stock. It restores the GPIO registers. On the stock branch it restores flags and registers, then tail-calls the displaced initializer through `0x84b325`. The original second initializer remains intact.
2. The normal branch copies code to identity-mapped RAM at `0x807200`, cleans D-cache lines, drains the write buffer and invalidates the instruction cache. Only from the identity mapping does stage 1 clear the MMU, D-cache and I-cache enable bits in CP15 c1. It invalidates caches and TLB and moves stage 2 to `0x825000`, above the incoming payload. SP becomes `0x825ff0`.
3. Stage 2 reads SPI0 at controller base `0x4a0000`. It sends opcode 03 and a big-endian 24-bit address, then drains sixteen words per 64-byte read. Bounded waits check TX ready, TX end and RX data. The code releases chip select after the final word without waiting for another receive-finished edge.
4. An FNV-1a checksum across all three segments catches incomplete copies. The code invalidates I-cache and jumps to `0x800000`. On error it releases chip select and parks, with r10 holding 1, 2, 3 or 4. The display can remain dark. BOOT memory may already be overwritten, so this path cannot safely jump back to stock.

| Flash address | Destination | Bytes | Reads |
|---|---|---:|---:|
| `451000` | `800000` | 51,648 including padding | 807 |
| `45e000` | `822000` | 4,096 | 64 |
| `45f000` | `823000` | 8,192 | 128 |
| Total | | 63,936 | 999 |

The installed payload occupies 16 erase sectors. The trampoline and entry hook each change one more. See [trampoline.S](../flash/trampoline.S), [builder](../flash/build_perm_prog.py) and [mapping tests](emulation.md).

## Prerequisites

- Verify the original model and [fixed ARMv7 USB topology](examples.md#2-run-firmware-from-ram). Confirm stable power, a data cable, no other client and no mounted sd storage. Test Volume − plus Power recovery **before** installation.
- Produce two separate, matching 8 MiB reads of your own stock device. Keep copies off the USB host. A main-array backup is not an automatic recovery method.
- Check the original BOOT prefix, table region, ramp and PROG hashes through `make verify`. Run the full RAM firmware successfully and confirm that the original application returns after a power cycle.
- Confirm that the exact stock and candidate hashes below match. Different builds are intentionally unsupported. If the device loses power during a write, these hashes might both be wrong. The public tool will refuse a partial image.

| PROG state | SHA-256 of exactly 786,432 bytes |
|---|---|
| Stock | `73e066b282fdc1dec920975cb44812b472e4f0fca4f378b26579b68c22ed676a` |
| Reference | `5d085c0056c3877910ef0bd9214b593d54e3c6047504281cd871a0a2fe416baf` |

### Offline preparation on the Mac

Continue from [setup](setup.md). Set TIMEBOX_KIT, TIMEBOX_DUMP and TIMEBOX_SECOND to private inputs. TIMEBOX_EXPORT must be a **new** directory outside the repository. No Make target opens USB.

```sh
umask 077
export TIMEBOX_EXPORT="$HOME/TimeBox-Private/reference-prog"
make export
shasum -a 256 build/prog-tool "$TIMEBOX_EXPORT"/*.bin
```

The exporter checks the two files for equality and rejects a single file passed twice. It cannot determine whether two files came from genuinely independent acquisitions. Reuse the private host directory from the [backup guide](backup.md), or recreate it with owner-only permissions on tmpfs.

```sh
scp build/prog-tool "$TIMEBOX_EXPORT/stock.bin" "$TIMEBOX_EXPORT/candidate.bin" "$BOX_HOST:/run/timebox/"
ssh "$BOX_HOST" 'cd /run/timebox && chmod 700 prog-tool && sha256sum prog-tool stock.bin candidate.bin'
```

Compare all three remote hashes with the local output. Use a local shell on the Linux host or a stable session that survives a network interruption. Keep the two image files and tool available until startup is confirmed.

### Read-only verification on Linux

This step loads a **write-capable** programmer into volatile memory. In verification mode its host requests reads only. Do not leave it connected to an untrusted host. Enter a fresh `04d6:038e` session as described in [backup](backup.md).

```sh
cd /run/timebox
export TIMEBOX_PORT=1-1
STOCK=73e066b282fdc1dec920975cb44812b472e4f0fca4f378b26579b68c22ed676a
REFERENCE=5d085c0056c3877910ef0bd9214b593d54e3c6047504281cd871a0a2fe416baf
./prog-tool --verify-only
```

Wait for a complete read. For installation it must report STOCK. **Stop here if you only wanted to inspect the partition.** Once the program has exited, power-cycle the speaker to clear the helper. Every invocation requires a new cold loader session.

### Optional permanent installation

The following command **erases and programs flash**. Re-enter Volume − plus Power recovery, verify `04d6:038e` again, and keep the cable and power undisturbed. Run only the installation command in this section.

```sh
./prog-tool --write candidate.bin --sha256 "$REFERENCE" \
  --expect-current-sha256 "$STOCK" --confirm-write-prog-0x3d0000
```

The host checks the image, programmer, RAM plan, physical device, full live PROG hash and exact 18-sector difference **before** erasing. The assembly bounds address operations to `[0x3d0000,0x490000)` and checks the chip. For installation it programs the payload first in descending sector order, then `447000`, then entry sector `3f2000`. Each changed sector is reread. Wait for **PASS PROG write**, 18 sectors changed, the full REFERENCE readback and program exit. Never use elapsed time or a dark screen to decide a write is finished.

### Confirm both startup paths

On the tested unit removing USB for ten seconds removed power. With a functioning battery ensure a true shutdown. For each trial, reconnect with no keys held and wait for the battery icon to clear.

| Desired mode | Observed sequence |
|---|---|
| Custom firmware | Power alone about three seconds. Red 00:00 and a new e101 device. Use the attach example to confirm CT01 scans increase |
| Original Divoom | Press Power first and add Source (●) almost immediately. Hold both three seconds, release Power and keep Source held another five seconds |
| USB recovery | Hold Volume − one second before adding Power. Hold both three seconds and release. Confirm 038e |

The stock selector is timing-sensitive. Holding Source **first** entered recovery on the test unit. Adding Source a second after Power booted the custom clock. Only the near-simultaneous Power-first sequence demonstrated stock startup. Stock selection is a branch into the original application, not a second untouched copy of the active partition.

### Rollback after a complete installation

Rollback also **erases and programs flash**. Only use it with the verified REFERENCE already installed and your matching original stock.bin. Re-enter cold USB recovery. Recheck the Linux working directory, TIMEBOX_PORT, STOCK and REFERENCE above. Run the following separately from installation.

```sh
./prog-tool --rollback stock.bin --sha256 "$STOCK" \
  --expect-current-sha256 "$REFERENCE" --confirm-write-prog-0x3d0000
```

The selector sector is restored first, then the remaining differences in ascending order. Wait for **PASS PROG rollback**, full STOCK readback and exit. Power-cycle and use Power alone to check the stock display. After successful verification and boot remove the private staged files from the host with `rm /run/timebox/prog-tool /run/timebox/candidate.bin /run/timebox/stock.bin`.

If a write is interrupted, the current hash is unknown or recovery USB fails, **stop**. Preserve both original reads and the exact error. Do not force a hash, supply someone else's dump or repeat a blind write. A damaged partition may require a separately reviewed recovery procedure or external hardware. No full-chip erase or restore utility is supplied.

## PRG1 protocol for review

Commands use `f1 fa 50 47`, operation at +4 and a 320-byte IN reply. Address operations use BE24 at +5 and LE32 tag at +8. Op 0 reads a 256-byte page into reply offset 64. Op 1 erases one aligned sector. Op 2 stages eight bytes in the CDB, with chunk number at +5 and a 16-bit tag at +6. Op 3 commits an aligned page only after all 32 chunks are staged. The host checks wrapper and response tags, status, echoed operation, applicable address and ID. Completely erased pages are skipped. Compare [assembly](../flash/prog.S), [transport](../flash/main.go) and [preflight](../flash/guard.go) together.
