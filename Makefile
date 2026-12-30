# Every target is offline. No recipe opens a USB device.
SHELL := /bin/bash
PY := python3 -B
export PYTHONOPTIMIZE := 0
ifeq ($(shell uname -s),Darwin)
export LLVM_BIN ?= $(shell brew --prefix llvm)/bin
else
export LLVM_BIN ?= $(shell dirname "$$(command -v llvm-objcopy)")
endif
BACKUP_ARCH ?= $(shell go env GOHOSTARCH)
export GOPROXY := off
export CGO_ENABLED := 0
ARM := GOOS=linux GOARCH=arm GOARM=7 go build -buildvcs=false -trimpath -ldflags="-s -w"
.PHONY: check mac mock replay inputs backup ram verify export full-reader
.DEFAULT_GOAL := check

check:
	$(PY) -m unittest discover -s tests -v
	$(PY) examples/emulate.py

mac:
	mkdir -p build
	/usr/bin/clang -Wall -O2 mac/observe.c -framework IOKit -framework CoreFoundation -o build/observe

inputs:
	@umask 077; $(PY) tools/inputs.py "$$TIMEBOX_KIT"

mock: inputs
	/usr/bin/clang -std=c11 -O2 -Wall -Wextra -Werror -D_DARWIN_C_SOURCE -I"$$(brew --prefix libusb)/include/libusb-1.0" -Dusleep=mock_sleep mac/test.c mac/probe.c mac/usb.c -o build/mock
	build/mock build/producer.bin

replay: mock
	$(PY) tools/replay_kit.py "$$TIMEBOX_KIT"

backup: inputs
	$(PY) backup/simulate.py
	umask 077; $(PY) backup/prepare.py backup
	go test ./backup
	umask 077; GOOS=linux GOARCH=$(BACKUP_ARCH) go build -buildvcs=false -trimpath -ldflags="-s -w" -o build/backup-reader ./backup

full-reader: inputs
	$(PY) backup/simulate.py --full

ram: inputs
	@test -n "$$TIMEBOX_DUMP" || { echo "Set TIMEBOX_DUMP to a stock 8 MiB backup"; exit 1; }
	umask 077; $(PY) firmware/simulate.py
	umask 077; $(PY) firmware/prepare.py
	go test ./firmware
	umask 077; $(ARM) -o build/timebox ./firmware

verify: backup ram
	$(PY) thermal/simulate.py
	$(PY) radio/simulate.py
	$(PY) flash/simulate.py
	umask 077; $(PY) flash/prepare.py
	$(PY) flash/simulate_perm_boot.py
	cd transition && $(PY) check.py
	go test ./flash
	umask 077; $(ARM) -o build/prog-tool ./flash
	$(PY) flash/build_perm_prog.py

export: verify
	@$(PY) tools/export.py "$$TIMEBOX_EXPORT"
