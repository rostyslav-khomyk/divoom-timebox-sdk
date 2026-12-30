package main

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

const stockHash = "73e066b282fdc1dec920975cb44812b472e4f0fca4f378b26579b68c22ed676a"
const referenceHash = "5d085c0056c3877910ef0bd9214b593d54e3c6047504281cd871a0a2fe416baf"

func checkDisk() {
	mounts, err := os.ReadFile("/proc/mounts")
	if err != nil || bytes.Contains(mounts, []byte("/dev/sd")) {
		panic("cannot rule out mounted SCSI storage")
	}
	node, err := filepath.EvalSymlinks("/sys/block/sda/device")
	target, e := filepath.EvalSymlinks(usb)
	if err != nil || e != nil || !strings.HasPrefix(node, target+"/"+iface+"/") ||
		!strings.HasSuffix(node, ":0") || attr("/sys/block/sda", "size") != "0" ||
		attr(usb, "busnum") != "1" || attr(usb, "idVendor") != "04d6" || attr(usb, "idProduct") != "038e" {
		panic("expected empty boot LUN 0 on port 1-1")
	}
}

func knownPair(mode, current, next string) bool {
	return (mode == "write" && current == stockHash && next == referenceHash) ||
		(mode == "rollback" && current == referenceHash && next == stockHash)
}

// Complete the plan before allowing even one erase. Addresses are PROG-relative.
func validateDiff(from, to []byte) error {
	if len(from) != progSize || len(to) != progSize {
		return errors.New("wrong partition length")
	}
	for i := 0; i < progSize; i += 4096 {
		expected := i == 0x22000 || i == 0x77000 || (i >= 0x81000 && i <= 0x90000)
		if expected == bytes.Equal(from[i:i+4096], to[i:i+4096]) {
			return fmt.Errorf("unexpected sector plan at %#x", i)
		}
	}
	return nil
}
