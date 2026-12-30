# From a stock Mac to a tested build

## 1. Install the tools

Open Terminal and request [Apple Command Line Tools](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools). Complete the installer before continuing.

```sh
xcode-select --install
```

Install [Homebrew](https://brew.sh/) using its current installer. Follow its “Next steps” to put brew on your PATH, then open a fresh shell. Use [Homebrew LLVM](https://formulae.brew.sh/formula/llvm) for the cross-assembler, objcopy, objdump and llvm-mc. Apple's clang is used only for the native C utilities.

```sh
brew install llvm python@3.12 go libusb
git clone https://github.com/rostyslav-khomyk/divoom-timebox-sdk.git
cd divoom-timebox-sdk
umask 077
python3.12 -m venv .venv
source .venv/bin/activate
python -m pip install -r requirements.txt
export LLVM_BIN="$(brew --prefix llvm)/bin"
"$LLVM_BIN/clang" --version
"$LLVM_BIN/llvm-objcopy" --version
go version
make check
make mac
python examples/display.py
```

The first successful run prints the unit test results, then the scanner's masks from Idle to Power. The display example prints a small shaded disc. The optional observer is now at `build/observe`. No physical device has been opened. In a new shell, repeat the activation, umask and LLVM export. The Makefile can discover LLVM through brew. On another build host, set `LLVM_BIN` to an absolute directory containing all four tools. The C observer uses macOS frameworks.

Reference development versions were Apple Silicon macOS, LLVM 23.1.7, CPython 3.12, Unicorn 2.1.4 and Go 1.26.12. Go uses only the standard library. The module requires at least Go 1.22. The build targets the speaker with `arm-none-eabi -mcpu=arm926ej-s`. The [portable backup reader](backup.md#linux-backup-reader) defaults to the build host CPU and accepts BACKUP_ARCH. The application and flash utilities use a separate `GOARCH=arm GOARM=7` build. Those executables cannot run on the speaker CPU.

## 2. Choose a build depth

| Command | Additional input | Output or check |
|---|---|---|
| `make check` | None | Assemble the three modules and trampoline, test framing and emulate button scans |
| `make mac` | Apple tools | Passive USB registry observer |
| `make mock` | Kit and libusb headers | Simulated USB transfers with injected faults |
| `make replay` | Original ZIP, libusb headers and pefile | Compare the C mock with the x86 updater libraries and ARM ID routine |
| `make backup` | Kit | Reader emulator, Go tests and `build/backup-reader` |
| `make full-reader` | Kit | Optional long simulation of both orders over synthetic 8 MiB data |
| `make ram` | Kit and private stock dump | Unified emulator, Go tests and `build/timebox` |
| `make verify` | Same, with exact BOOT, table and PROG | Also tests isolated probes, partition operations, cold handoff and mappings. Builds `build/prog-tool` |
| `make export` | Two matching stock dumps, new external directory | Repeats verification and saves only the two reference PROG files locally |

### Original inputs

Download [Divoom TimeBox16M 170904.zip](../README.md#original-usb-update-kit) as an individual ZIP. If the Dropbox preview shows the contents of the Divoom TimeBox folder, download the original ZIP itself. Repacking the folder changes the digest. The verified archive is 39,198,193 bytes. Compare its SHA-256 with the [16M entry](emulation.md#optional-updater-trace-replay).

**The kit label describes the update package.** It does not identify your flash chip. Do not start BurnTool.exe or install its firmware image. The normal build extracts only `Divoom TimeBox/producer_ak10xxC_spi.bin` from the ZIP. You can also supply that extracted file directly for all builds except the optional DLL replay. The loader must be exactly 51,596 bytes with SHA-256

```text
16e8f88e37f93f3a061e6f3253e4b4ea7f7e9b57de26a93b4e9b0b9ace1afa78
```

Use absolute paths to your own files. All examples assume the repository root unless stated otherwise.

```sh
export TIMEBOX_KIT="$HOME/Downloads/Divoom TimeBox16M 170904.zip"
shasum -a 256 "$TIMEBOX_KIT"
make mock
make backup
```

The mock intentionally prints failed inquiry, short transfer and busy-device messages. Check its final PASS line. Continue with [backup](backup.md) to acquire the two required images. Set these paths to the actual timestamped directory printed by the receiver.

```sh
export TIMEBOX_DUMP="$BACKUP_DIR/TimeBox-forward.bin"
export TIMEBOX_SECOND="$BACKUP_DIR/TimeBox-reverse.bin"
python tools/inspect_dump.py "$TIMEBOX_DUMP" --hook
make ram
make verify
```

The original 3,216-byte DAC ramp comes from offset `0x43b66c` in the dump. It is checked against SHA-256 `904d93e699354b38aca448e1cf1e9ff17d649dac01aab4b256f81605a4a737fe`. Full boot verification also checks BOOT, the partition region and PROG. Stop at any mismatch. An update package, a different model or a previously modified partition can have different offsets.

## Troubleshooting

- If Python cannot import Unicorn, check `which python3` and activate the environment. Leave Python assertions enabled.
- Missing clang or llvm-objcopy usually means LLVM_BIN points at the prefix instead of its bin directory.
- Go's embed patterns need the generated inputs. Run the matching Make target before invoking Go directly.
- A different compiler can change layout. Investigate size, relocation or digest failures before using hardware. Never substitute a new digest just to pass a guard.
- Treat `build/` and all generated `.bin` files as private. Even a Go executable can contain the producer via `go:embed`. A fresh clone provides a clean source tree without deleting backups.
