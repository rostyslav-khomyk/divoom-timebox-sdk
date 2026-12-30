# CPU, memory and boot architecture

## Identifying the target

The target is the **original 11×11 Divoom TimeBox**. The project uses the AK1050C designation for this Anyka AK10xxC-family design. The producer name, code behavior and successful binaries are compatibility evidence. They do not prove a specific die revision. The reference unit returned JEDEC bytes `c8 40 17` on two reads and supplied a complete 8 MiB main array. Treat that as a GD25Q64-family part. The suffix is unknown.

We use little-endian ARMv5TE-compatible code, LLVM's `arm926ej-s` target and Unicorn's ARM926 model in the transition fixture. Most callbacks use 16-bit Thumb instructions. The trampoline switches to ARM state to manipulate CP15. A Thumb **function pointer** has bit 0 set. The actual instruction address is even. For example, calling `0x0082300d` runs the stub at `0x0082300c`. Do not add a byte to a file offset.

There are three distinct address spaces below. A flash offset, a stock virtual address and a RAM address may have similar digits. Always label which one a constant represents.

## SPI NOR layout

All ranges here are half-open. The main array contains 32,768 pages of 256 bytes or 2,048 erase sectors of 4 KiB. At offset `0x10100` the reference image has a little-endian count of seven. Starting at `0x10104`, each 32-byte record stores byte length at +0, first **page** at +8 and a 16-byte name at +16. [inspect_dump.py](../tools/inspect_dump.py) validates the layout without printing profile content.

| Flash start | End | Region | Role |
|---|---|---|---|
| 000000 | 008700 | BOOT prefix studied | Startup, mapping and flash services |
| 008700 | 010200 | Reserved / metadata | Includes the table. Preserve as found |
| 010200 | 020000 | EXPD | Leave unchanged |
| 020000 | 3c0000 | VOICE | Vendor audio assets |
| 3c0000 | 3d0000 | BIOS1 | Secondary boot code |
| 3d0000 | 490000 | PROG | Active application on the reference unit |
| 490000 | 550000 | PROG1 | Another application image, no automatic fallback assumed |
| 550000 | 7f0000 | LEAVE | Erased on the observed unit |
| 7f0000 | 800000 | PROFILE | Device-specific, keep private |

### Worked address translation

The stock BOOT routines select PROG at flash page `0x3d00` and map its 192 pages of 4 KiB at virtual `0x00829000`. For this slot only,

```text
flash = 0x3d0000 + (virtual - 0x00829000)
CMain       0x0084b14e  ->  0x3f214e
first BL    0x0084b150  ->  0x3f2150
trampoline  0x008a0040  ->  0x447040
```

[boot_pages.py](../flash/boot_pages.py) executes stock Thumb selection and read routines at `0x801370` and `0x800218`. It substitutes an in-memory medium and scratch allocator and checks the requested offsets. This lets a developer test the translation instead of assuming that file and execution addresses match.

## Working RAM map

These are regions used by this build. The model's map size is **not a measurement of installed SRAM**. BOOT and the loaded producer reuse memory at different times.

| Address or range | Use |
|---|---|
| `800000` | Physical entry and producer base |
| `805600–806290` | 3,216-byte DAC anti-pop ramp in a repurposed slot |
| `806a00–8081b0` | UFW1 Thumb callbacks, 6,064-byte budget |
| `807200` | Temporary stage 1 during boot, overwritten when the helper loads |
| `8081b0–808450` | 672-byte scratch area shared by display and capture replies |
| `80c650–80c870` | Repurposed dispatch table, 544 bytes of state |
| `80d000–818000` | Accepted starting addresses for the aligned 16 KiB shared allocation, upper bound inclusive |
| `822000–823000` | FM02 code, last 256 bytes reserved for state |
| `823000–824a60` | CT01 code, fonts, presets and menus |
| `824a60–824d00` | Private display packet |
| `824d00–824e00` | Controller state |
| `824e00–824f00` | Event ring reservation, 16 records of 8 bytes used |
| `824f00–824f80` | Text buffer |
| `824f80–824fe0` | Internal tuner response |
| `825000` | Stage 2 execution address, SP initially `825ff0` |
| `825ffc`, `826ffc` | Runtime supervisor and IRQ stack tops |
| `827000 + 512 × id` | L2 peripheral buffer, IDs 0–3 checked by the audio paths |

UFW1 uses 6,056 of 6,064 bytes in the reference toolchain. **Eight bytes remain.** Move a new feature to an extension or recover space before inserting calls. FM02 uses 1,516 of 3,840 bytes and CT01 uses 6,576 of 6,752. Leave padding and state intact.

## How the firmware is built

The producer is a vendor RAM program with USB, GPIO, clocks, allocation and peripheral services. The SDK depends on its exact layout. [build_image](../firmware/simulate.py) checks its SHA-256, disables the legacy dispatch count at offset `0x1ea`, clears the former table, installs OUT, IN and command handlers at offset `0x19a8`, then redirects the idle and USB poll calls at offsets `0x1978` and `0xb1fe`. Each hook calls the displaced routine and performs local work. Using the USB poll hook lets the controller run during a host transfer.

The application has three entry tables. UFW1 starts at `806a00`, FM02 at `822000` and CT01 at `823000`. The latter exports tick, command, text and raw scan at offsets 0, 4, 8 and 12. New code must preserve the calling convention and fixed table spacing. These raw sections have no runtime linker. Every compile checks for unresolved ARM relocations.

### Producer call targets

The following names describe observed behavior. These are Thumb pointers for the pinned helper only.

| Pointer | Calling pattern |
|---|---|
| `80142f` | Allocate bytes in r0, pointer returned in r0 |
| `8095b9` / `8095e9` | Module reset / clock enable |
| `809629` / `80969d` | GPIO level / direction, pin in r0 and value in r1 |
| `809b05` / `8098a9` | Allocate L2 channel / query address, length and ID |
| `809911` / `809945` | Clear / query L2 status |
| `809f99` | Delay in milliseconds with hardware timer enabled |
| `809fd9` / `80a2e1` | UART initialization / write |
| `80b1a1` / `80b63d` | USB polling / foreground loop |

For the boot handoff, see [flash and recovery](flash.md). For individual register uses, see [peripherals](peripherals.md).
