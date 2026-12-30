// Original boot transport plus USB identity checks, narrowed to the RAM reader.
package main

import (
	"bytes"
	"crypto/sha256"
	_ "embed"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

//go:embed reader.bin
var helper []byte

//go:embed load.bin
var trace []byte

type sg struct {
	ID, Direction                int32
	CmdLen, MaxSense             uint8
	Iovec                        uint16
	Len                          uint32
	Data, Cmd, Sense             unsafe.Pointer
	Timeout, Flags, PackID       uint32
	User                         uintptr
	Status, Masked, Msg, Written uint8
	Host, Driver                 uint16
	Resid                        int32
	Duration, Info               uint32
}

func send(f *os.File, cmd, data []byte, dir int32) error {
	var sense [64]byte
	h := sg{ID: 'S', Direction: dir, CmdLen: uint8(len(cmd)), MaxSense: 64, Len: uint32(len(data)), Timeout: 3000,
		Cmd: unsafe.Pointer(&cmd[0]), Sense: unsafe.Pointer(&sense[0])}
	if len(data) > 0 {
		h.Data = unsafe.Pointer(&data[0])
	}
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), 0x2285, uintptr(unsafe.Pointer(&h)))
	runtime.KeepAlive(data)
	runtime.KeepAlive(cmd)
	runtime.KeepAlive(sense[:])
	runtime.KeepAlive(f)
	if errno != 0 {
		return errno
	}
	if h.Status != 0 || h.Host != 0 || h.Driver != 0 || h.Resid != 0 || h.Info&1 != 0 {
		return fmt.Errorf("status=%x host=%x driver=%x resid=%d sense=%x", h.Status, h.Host, h.Driver, h.Resid, sense[:min(int(h.Written), len(sense))])
	}
	return nil
}

func attr(dir, key string) string {
	b, _ := os.ReadFile(filepath.Join(dir, key))
	return strings.TrimSpace(string(b))
}
func device(pid, route string) (*os.File, string, error) {
	deadline := time.Now().Add(22 * time.Second)
	seen := ""
	for time.Now().Before(deadline) {
		time.Sleep(200 * time.Millisecond)
		paths, _ := filepath.Glob("/sys/bus/usb/devices/*-*")
		var usb string
		for _, p := range paths {
			if strings.Contains(filepath.Base(p), ":") || attr(p, "idVendor") != "04d6" {
				continue
			}
			prod := attr(p, "idProduct")
			if route != "" && prod == "038e" && p == route {
				continue
			}
			if prod != pid || usb != "" || (route != "" && p != route) {
				return nil, "", errors.New("unexpected USB identity or path")
			}
			usb = p
		}
		if usb == "" {
			continue
		}
		if seen == "" {
			seen = usb
			fmt.Fprintln(os.Stderr, "USB", filepath.Base(usb), pid)
		}
		if seen != usb || attr(usb, "bcdDevice") != "0100" || attr(usb, "bConfigurationValue") != "1" {
			continue
		}
		intf := usb + ":1.0"
		if attr(intf, "bInterfaceClass") != "08" || attr(intf, "bInterfaceSubClass") != "06" || attr(intf, "bInterfaceProtocol") != "50" {
			continue
		}
		count := attr(intf, "bNumEndpoints")
		if (pid == "038e" && count != "03") || (pid == "e101" && count != "02") {
			continue
		}
		real, err := filepath.EvalSymlinks(intf)
		if err != nil {
			continue
		}
		blocks, _ := filepath.Glob("/sys/block/sd*")
		for _, b := range blocks {
			parent, err := filepath.EvalSymlinks(b + "/device")
			if err != nil || !strings.HasPrefix(parent, real+"/") || !strings.HasSuffix(parent, ":0") {
				continue
			}
			if pid == "038e" && (attr(parent, "vendor") != "FDISK" || attr(parent, "model") != "UNIVERSAL" || attr(parent, "rev") != "6168") {
				return nil, "", errors.New("wrong inquiry signature")
			}
			if attr(b, "size") != "0" {
				return nil, "", errors.New("unexpected disk media")
			}
			path := "/dev/" + filepath.Base(b)
			f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK|syscall.O_NOFOLLOW, 0)
			if err != nil {
				return nil, "", err
			}
			var st syscall.Stat_t
			if syscall.Fstat(int(f.Fd()), &st) != nil || st.Mode&syscall.S_IFMT != syscall.S_IFBLK || fmt.Sprintf("%d:%d", (st.Rdev>>8)&4095, st.Rdev&255) != attr(b, "dev") {
				f.Close()
				return nil, "", errors.New("device node mismatch")
			}
			fmt.Fprintln(os.Stderr, "Checked", path, pid)
			return f, usb, nil
		}
	}
	return nil, "", fmt.Errorf("no verified LUN0 for PID %s", pid)
}

func pinned() bool {
	return len(helper) == 51596 && len(trace) == 432 &&
		fmt.Sprintf("%x", sha256.Sum256(helper)) == "6a8cdbb0cdca67acbdf9c85200e72b6cf64c33b0cc666b9a3f3ccdde1abad678" &&
		fmt.Sprintf("%x", sha256.Sum256(trace)) == "3b45c62c17de7fea34d6955fb4195090c4bd756527191099aefa56454edeec10"
}

type ctl struct {
	Typ, Req          uint8
	Value, Index, Len uint16
	Timeout           uint32
	Data              unsafe.Pointer
}

func field(key string) string {
	b, e := os.ReadFile("/sys/bus/usb/devices/1-1/" + key)
	if e != nil {
		panic(e)
	}
	return strings.TrimSpace(string(b))
}
func request(f *os.File, typ uint8, l int) ([]byte, error) {
	if !((typ == 1 && l == 18) || (typ == 2 && l == 32)) {
		return nil, fmt.Errorf("unexpected request")
	}
	b := make([]byte, l)
	c := ctl{0x80, 6, uint16(typ) << 8, 0, uint16(l), 2000, unsafe.Pointer(&b[0])}
	if unsafe.Sizeof(c) != 16 {
		return nil, fmt.Errorf("unexpected ABI")
	}
	n, _, e := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), 0xc0105500, uintptr(unsafe.Pointer(&c)))
	runtime.KeepAlive(f)
	runtime.KeepAlive(b)
	if e != 0 {
		return nil, e
	}
	if n != uintptr(l) {
		return nil, fmt.Errorf("short descriptor %d", n)
	}
	return b, nil
}

type bulk struct {
	Ep, Length, Timeout uint32
	Data                unsafe.Pointer
}

func usbBulk(f *os.File, ep int, b []byte) error {
	if !((ep == 3 && len(b) == 31) || (ep == 0x82 && (len(b) == 272 || len(b) == 13))) {
		return errors.New("bad bulk size or endpoint")
	}
	p := bulk{uint32(ep), uint32(len(b)), 2500, unsafe.Pointer(&b[0])}
	if unsafe.Sizeof(p) != 16 {
		return errors.New("invalid bulk ABI")
	}
	n, _, e := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), 0xc0105502, uintptr(unsafe.Pointer(&p)))
	runtime.KeepAlive(f)
	runtime.KeepAlive(b)
	if e != 0 {
		return e
	}
	if n != uintptr(len(b)) {
		return fmt.Errorf("short transfer %d/%d", n, len(b))
	}
	return nil
}

const usb = "/sys/bus/usb/devices/1-1"
const iface = "1-1:1.0"
const storage = "/sys/bus/usb/drivers/usb-storage"

func nomount() {
	b, e := os.ReadFile("/proc/mounts")
	if e != nil || strings.Contains(string(b), "/dev/sd") {
		panic("storage in use")
	}
}
func load() {
	nomount()
	if field("idVendor") != "04d6" || field("idProduct") != "038e" || field("busnum") != "1" {
		panic("expected TimeBox boot ROM")
	}
	disk, path, e := device("038e", "")
	if e != nil {
		panic(e)
	}
	defer disk.Close()
	if path != usb || disk.Name() != "/dev/sda" {
		panic("unexpected path")
	}
	check := make([]byte, 36)
	if send(disk, []byte{0x12, 0, 0, 0, 36, 0}, check, -3) != nil || string(check[8:]) != "FDISK   UNIVERSAL       6168" {
		panic("inquiry failed")
	}
	ram := append(bytes.Clone(helper), bytes.Repeat([]byte{255}, 52)...)
	for i := 0; i < 26; i++ {
		cmd := trace[16*i : 16*i+16]
		off := (i % 13) * 4096
		src := ram[off:min(off+4096, len(ram))]
		if cmd[0] != 241 || int(binary.LittleEndian.Uint32(cmd[5:])) != 0x800000+off || int(binary.LittleEndian.Uint32(cmd[9:])) != len(src) {
			panic("RAM geometry")
		}
		if i < 13 {
			if cmd[1] != 0x3f {
				panic("not RAM load")
			}
			if e := send(disk, cmd, bytes.Clone(src), -2); e != nil {
				panic(e)
			}
		} else {
			if cmd[1] != 0x7f {
				panic("not RAM verification")
			}
			got := make([]byte, len(src))
			if e := send(disk, cmd, got, -3); e != nil {
				panic(e)
			}
			if !bytes.Equal(got, src) {
				panic("bad RAM readback")
			}
		}
	}
	fmt.Fprintln(os.Stderr, "All 13 reader RAM blocks verified.")
	cmd := trace[416:]
	if fmt.Sprintf("%x", cmd) != "f19f0000000000800000000000000000" {
		panic("start mismatch")
	}
	if e := send(disk, cmd, nil, -1); e != nil {
		panic(e)
	}
}
func openUSB(n int) *os.File {
	if n < 2 || n > 127 || field("dev") != fmt.Sprintf("189:%d", n-1) || field("idVendor") != "04d6" || field("busnum") != "1" {
		panic("unexpected bus")
	}
	f, e := os.OpenFile(fmt.Sprintf("/dev/bus/usb/001/%03d", n), os.O_RDWR|syscall.O_NOFOLLOW, 0)
	if e != nil {
		panic(e)
	}
	var s syscall.Stat_t
	if syscall.Fstat(int(f.Fd()), &s) != nil || int(s.Rdev) != 189*256+n-1 || s.Mode&syscall.S_IFMT != syscall.S_IFCHR {
		panic("bad device node")
	}
	return f
}
func liveDescriptor(f *os.File) {
	d, e := request(f, 1, 18)
	if e != nil || fmt.Sprintf("%x", d) != "1201000200000040d60401e1000101020001" {
		panic("expected active RAM helper")
	}
	c, e := request(f, 2, 32)
	if e != nil {
		panic(e)
	}
	conf := fmt.Sprintf("%x", c)
	if conf != "0902200001010080c8090400000208065000070582024000000705030240000a" && conf != "0902200001010080c8090400000208065000070582020002000705030200020a" {
		panic("wrong endpoints")
	}
}
func refresh() {
	time.Sleep(2 * time.Second)
	if attr(usb, "idProduct") == "038e" {
		n, _ := strconv.Atoi(field("devnum"))
		f := openUSB(n)
		defer f.Close()
		liveDescriptor(f)
		fmt.Fprintln(os.Stderr, "Live helper confirmed, waiting for storage re-enumeration.")
		// Opening the old zero-size removable LUN nonblocking allows Linux to
		// revalidate it. No vendor command is issued against the stale endpoint.
		if field("idProduct") == "038e" && field("devnum") == strconv.Itoa(n) && attr("/sys/block/sda", "size") == "0" {
			parent, _ := filepath.EvalSymlinks("/sys/block/sda/device")
			if strings.Contains(parent, "/1-1/1-1:1.0/") && strings.HasSuffix(parent, ":0") {
				if disk, e := os.OpenFile("/dev/sda", os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0); e == nil {
					disk.Close()
				}
			}
		}
	}
}
func driver() string {
	a, _ := filepath.EvalSymlinks("/sys/bus/usb/devices/" + iface + "/driver")
	return a
}
func change(k string) error {
	w, e := os.OpenFile(storage+"/"+k, os.O_WRONLY, 0)
	if e != nil {
		return e
	}
	defer w.Close()
	_, e = w.WriteString(iface)
	return e
}
func fetch() ([]byte, []byte, error) {
	disk, path, e := device("e101", usb)
	if e != nil {
		panic(e)
	}
	disk.Close()
	if path != usb || disk.Name() != "/dev/sda" || driver() != storage {
		panic("bad storage interface")
	}
	nomount()
	num := field("devnum")
	n, _ := strconv.Atoi(num)
	f := openUSB(n)
	defer f.Close()
	liveDescriptor(f)
	if field("idProduct") != "e101" || field("devnum") != num || attr("/sys/block/sda", "size") != "0" {
		panic("helper changed")
	}
	if e := change("unbind"); e != nil {
		panic(e)
	}
	defer func() {
		if attr(usb, "devnum") == num && attr(usb, "idProduct") == "e101" && driver() == "" {
			fmt.Fprintln(os.Stderr, "Storage rebind:", change("bind"))
		}
		fmt.Fprintln(os.Stderr, "Driver after release:", driver())
	}()
	var i uint32
	ctl := func(op uintptr) syscall.Errno {
		_, _, e := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), op, uintptr(unsafe.Pointer(&i)))
		runtime.KeepAlive(f)
		return e
	}
	if e := ctl(0x8004550f); e != 0 {
		panic(e)
	}
	defer func() { fmt.Fprintln(os.Stderr, "Release interface:", ctl(0x80045510)) }()
	liveDescriptor(f)
	fmt.Fprintln(os.Stderr, "Live reader USB identity verified. Starting pilot.")
	c := channel{io: func(ep int, b []byte) error { return usbBulk(f, ep, b) }}
	return collect(c.read)
}
func main() {
	if !pinned() {
		panic("unexpected image")
	}
	if len(os.Args) == 2 && os.Args[1] == "--check" {
		fmt.Fprintln(os.Stderr, "Verified fixed reader and RAM-only trace offline.")
		return
	}
	if len(os.Args) != 2 || os.Args[1] != "--pilot-then-compare" {
		panic("expected explicit mode")
	}
	if runtime.GOOS != "linux" || runtime.GOARCH != "arm" || os.Getenv("TIMEBOX_PORT") != "1-1" || unsafe.Sizeof(sg{}) != 64 || unsafe.Sizeof(ctl{}) != 16 {
		panic("unexpected host or ABI")
	}
	load()
	refresh()
	a, b, e := fetch()
	if e != nil {
		panic(e)
	}
	fmt.Fprintln(os.Stderr, "Two matching RAM copies. Sending to Mac.")
	for _, v := range [][]byte{a, b} {
		sum := sha256.Sum256(v)
		if _, e := os.Stdout.Write(sum[:]); e != nil {
			panic(e)
		}
		if _, e := os.Stdout.Write(v); e != nil {
			panic(e)
		}
	}
}
