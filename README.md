# Divoom TimeBox SDK

**Run your own ARM code on the original 11×11 TimeBox.** Start by watching its button scanner execute on your laptop. With a matching speaker, you can back up the flash, load firmware over USB, draw pixels, stream PCM, read the microphone and experiment with the FM tuner.

This is an independent, reverse-engineered toolkit for one **AK10xxC-family, 8 MiB** configuration. The reference build ran from RAM and then cold-booted from flash. The original Divoom application remained accessible through a startup key combination. The Mini, Evo, other flash sizes and other board revisions are untested.

| What you want to do | Start here | What you need |
|---|---|---|
| Run actual Thumb code | [First build on macOS](docs/setup.md) | LLVM, Python and Unicorn |
| Understand the chip and board | [Architecture and memory map](docs/architecture.md) · [Peripherals](docs/peripherals.md) | A browser |
| Reproduce the experiments | [Emulator and test design](docs/emulation.md) · [Lab notes](docs/research.md) | Some tests need private inputs |
| Preserve a speaker | [USB and two-pass backup](docs/backup.md) | Original updater helper and a compatible Linux USB host |
| Build an application | [RAM workflow and examples](docs/examples.md) · [Wire protocol](docs/protocol.md) | A verified backup and the same host |
| Study the permanent installation | [Boot, installation and recovery](docs/flash.md) | Exact reference layout, two matching dumps and recovery access |

## Try it without hardware

On a Mac with Homebrew and Command Line Tools installed, run the following in a fresh checkout. [Starting with a stock Mac?](docs/setup.md)

```sh
brew install llvm python@3.12
python3.12 -m venv .venv
source .venv/bin/activate
python -m pip install -r requirements.txt
make check
```

The example assembles [the on-device controller](firmware/ctrl_ext.S), enters Thumb code at `0x0082300d` and drives three simulated switch columns. The eight expected masks include `0x008` for Volume − and `0x200` for Power. You can edit the scanner and see which checks fail. No USB access, account, cloud service or proprietary files are needed for this exercise.

## Original USB update kit

[Divoom TimeBox16M 170904.zip on Dropbox](https://www.dropbox.com/scl/fo/4rkajeqkyuq5edwbvctnz/AHMffXn8r_p28j9FkFxarPU/TimeBox/Divoom%20TimeBox16M%20170904.zip?e=8&file_subpath=%2FDivoom+TimeBox&rlkey=byvsc1fktk5lt386pquupcuv0&dl=0) · [Verify the archive and replay its USB transfers](docs/emulation.md#optional-updater-trace-replay)

Download the individual ZIP and keep it outside this repository. The 8M and 16M kits share the same USB loader. **Do not flash the 16M firmware onto an 8 MiB speaker.** The SDK reads the loader directly from the archive. Leave BurnTool.exe closed. The [Mac setup guide](docs/setup.md#original-inputs) explains which files each build needs.

## How it fits together

```mermaid
flowchart LR
    A["Python examples"] -->|framed stdin / stdout| B["Linux USB host"]
    B <-->|bulk-only USB| C["UFW1 on the TimeBox"]
    C --> D["ADC / DAC and audio FIFOs"]
    C <--> E["CT01 local controller"]
    E -->|UART1| F["11 × 11 RGB display"]
    E <-->|GPIO| G["Buttons"]
    E --> H["FM02 tuner driver"]
    H -->|I²C| I["Radio"]
```

Button scanning, debounce, screen drawing and radio controls run on the speaker. A host supplies application data, audio and clock synchronization. The original update helper supplies low-level services to the firmware. [The build](Makefile) verifies the owner's copy and combines it locally with the code in this repository.

**All Make targets are offline.** The USB host utilities are separate programs. The [Linux backup reader](docs/backup.md#linux-backup-reader) detects USB ports and disks automatically and supports native and cross-builds. Full hardware validation is ongoing. The application and flash writer still target 32-bit ARM Linux and a specific USB topology. macOS handles compilation, emulation, analysis and passive USB observation. No permanent installation is required to try the firmware.

> [!WARNING]
> Flash writes can leave the speaker unable to boot. Start with the emulator, preserve both full reads and test recovery before considering a write. Never use another speaker's dump. Do not initialize a disk offered by the operating system.

## Source guide

| Directory | Contents |
|---|---|
| [firmware](firmware/) | UFW1 transport and audio, CT01 controller, FM02 tuner, Go host and tests |
| [backup](backup/) | Read-only Thumb helper, USB transport, two-pass comparison and private receiver |
| [flash](flash/) | ARM/Thumb trampoline, partition builder, guarded writer and boot models |
| [transition](transition/) | Stock mapping experiment with RAM fixtures |
| [thermal](thermal/) · [radio](radio/) | Isolated thermistor and tuner discovery experiments |
| [mac](mac/) · [tools](tools/) | Passive observer, USB mock, input checks, partition inspection and offline export |
| [examples](examples/) · [tests](tests/) | Runnable examples and hardware-free regression tests |

## Scope and license

[Apache-2.0](LICENSE) covers original source and documentation. See [NOTICE](NOTICE). This project is independent of Divoom and Anyka. Vendor kits, firmware, private dumps and compiled programs containing third-party material are excluded. Please read [Contributing](CONTRIBUTING.md) before sharing measurements or supporting another revision.
