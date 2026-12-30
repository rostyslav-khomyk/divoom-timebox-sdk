package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestDiscovery(t *testing.T) {
	root := t.TempDir()
	// Resolve the macOS temporary directory symlink before comparing driver paths.
	root, err := filepath.EvalSymlinks(root)
	if err != nil {
		t.Fatal(err)
	}
	s := system{root + "/usb", root + "/blocks", root + "/dev", root + "/mountinfo", root + "/storage"}
	dir := func(p string) {
		t.Helper()
		if err := os.MkdirAll(p, 0700); err != nil {
			t.Fatal(err)
		}
	}
	write := func(p, v string) {
		t.Helper()
		dir(filepath.Dir(p))
		if err := os.WriteFile(p, []byte(v+"\n"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	link := func(a, b string) {
		t.Helper()
		if err := os.Symlink(a, b); err != nil {
			t.Fatal(err)
		}
	}
	route := "4-2.7"
	u := s.usb + "/" + route
	i := u + ":1.0"
	for k, v := range map[string]string{"idVendor": "04d6", "idProduct": "038e", "dev": "189:392", "busnum": "4", "devnum": "9", "bcdDevice": "0100", "bConfigurationValue": "1"} {
		write(u+"/"+k, v)
	}
	for k, v := range map[string]string{"bInterfaceClass": "08", "bInterfaceSubClass": "06", "bInterfaceProtocol": "50", "bNumEndpoints": "03"} {
		write(i+"/"+k, v)
	}
	dir(s.storage)
	link(s.storage, i+"/driver")
	lun := i + "/host9/9:0:0:0"
	write(lun+"/vendor", "FDISK")
	write(lun+"/model", "UNIVERSAL")
	write(lun+"/rev", "6168")
	disk := s.blocks + "/sdz"
	dir(disk + "/holders")
	link(lun, disk+"/device")
	write(disk+"/dev", "65:144")
	write(disk+"/size", "0")
	write(s.blocks+"/sda/size", "123456")
	write(s.mounts, "1 0 8:0 / / rw - ext4 /dev/sda rw")
	boot, err := s.probe(bootPID, "")
	if err != nil || boot.disk != s.dev+"/sdz" || boot.usbNode != s.dev+"/bus/usb/004/009" {
		t.Fatal(boot, err)
	}
	for path, value := range map[string]string{s.mounts: "2 0 65:144 / /mnt rw - ext4 /dev/sdz rw", disk + "/size": "32", lun + "/vendor": "other", i + "/bNumEndpoints": "02", u + "/dev": "189:99"} {
		saved, _ := os.ReadFile(path)
		write(path, value)
		if s.recheck(boot) == nil {
			t.Fatal("accepted", path)
		}
		write(path, string(saved))
	}
	write(u+"/idProduct", "e101")
	write(u+"/devnum", "10")
	write(u+"/dev", "189:393")
	write(i+"/bNumEndpoints", "02")
	if err := os.Rename(disk, s.blocks+"/sdb"); err != nil {
		t.Fatal(err)
	}
	write(s.blocks+"/sdb/dev", "8:16")
	h, err := s.probe(helperPID, boot.route)
	if err != nil || h.disk != s.dev+"/sdb" || h.usbNode != s.dev+"/bus/usb/004/010" {
		t.Fatal(h, err)
	}
	if _, err = s.probe(helperPID, "4-3"); err == nil {
		t.Fatal("accepted port change")
	}
	write(s.usb+"/2-3/idVendor", "04d6")
	write(s.usb+"/2-3/idProduct", "038e")
	if _, err = s.probe("", ""); err == nil {
		t.Fatal("accepted two devices")
	}
}

func TestLinuxLayout(t *testing.T) {
	if err := checkABI(); err != nil {
		t.Fatal(err)
	}
	if deviceID(0x10bd88) != "189:392" {
		t.Fatal("large minor")
	}
	for _, tc := range []struct {
		arch              string
		size, ctrl, claim uintptr
	}{
		{"arm", 16, 0xc0105500, 0x8004550f}, {"amd64", 24, 0xc0185500, 0x8004550f}, {"arm64", 24, 0xc0185500, 0x8004550f}, {"ppc64le", 24, 0xc0185500, 0x4004550f}} {
		a, b, c, d := usbRequests(tc.arch, tc.size)
		if a != tc.ctrl || b != tc.ctrl+2 || c != tc.claim || d != tc.claim+1 {
			t.Fatal(tc.arch)
		}
	}
}
