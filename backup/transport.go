// Original boot transport plus USB identity checks, narrowed to the RAM reader.
package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	_ "embed"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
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

// Linux UAPI usbdevice_fs.h uses _IOWR for transfers and _IOR for
// interface ownership. The transfer size includes a native pointer.
func usbRequests(arch string, size uintptr) (control, transfer, claim, release uintptr) {
	read := uintptr(2 << 30)
	switch arch {
	case "mips", "mipsle", "mips64", "mips64le", "ppc64", "ppc64le":
		read = 2 << 29 // 13 size bits, 3 direction bits on these ABIs
	}
	// READ|WRITE occupies the same two high bits in both layouts.
	base := uintptr(0xc0005500) | size<<16
	return base, base | 2, read | 0x4550f, read | 0x45510
}

var controlIO, bulkIO, claimIO, releaseIO = usbRequests(runtime.GOARCH, unsafe.Sizeof(ctl{}))

func checkABI() error {
	ptr := unsafe.Sizeof(uintptr(0))
	if (ptr != 4 && ptr != 8) || unsafe.Sizeof(sg{}) != 40+6*ptr ||
		unsafe.Sizeof(ctl{}) != 8+2*ptr || unsafe.Sizeof(bulk{}) != unsafe.Sizeof(ctl{}) ||
		unsafe.Offsetof(ctl{}.Data) != 8+ptr || unsafe.Offsetof(bulk{}.Data) != 8+ptr {
		return fmt.Errorf("unsupported ioctl layout on %s", runtime.GOARCH)
	}
	return nil
}

func request(f *os.File, typ uint8, l int) ([]byte, error) {
	if !((typ == 1 && l == 18) || (typ == 2 && l == 32)) {
		return nil, fmt.Errorf("unexpected request")
	}
	b := make([]byte, l)
	c := ctl{0x80, 6, uint16(typ) << 8, 0, uint16(l), 2000, unsafe.Pointer(&b[0])}
	n, _, e := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), controlIO, uintptr(unsafe.Pointer(&c)))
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
	n, _, e := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), bulkIO, uintptr(unsafe.Pointer(&p)))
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

func load(d target) error {
	disk, err := linux.openDisk(d)
	if err != nil {
		return err
	}
	defer disk.Close()
	check := make([]byte, 36)
	if err := send(disk, []byte{0x12, 0, 0, 0, 36, 0}, check, -3); err != nil {
		return fmt.Errorf("SG_IO inquiry on %s: %w", d.disk, err)
	}
	if string(check[8:]) != "FDISK   UNIVERSAL       6168" {
		return errors.New("inquiry failed")
	}
	if err := linux.recheck(d); err != nil {
		return err
	}
	ram := append(bytes.Clone(helper), bytes.Repeat([]byte{255}, 52)...)
	for i := 0; i < 26; i++ {
		cmd := trace[16*i : 16*i+16]
		off := (i % 13) * 4096
		src := ram[off:min(off+4096, len(ram))]
		if cmd[0] != 241 || int(binary.LittleEndian.Uint32(cmd[5:])) != 0x800000+off || int(binary.LittleEndian.Uint32(cmd[9:])) != len(src) {
			return errors.New("RAM geometry")
		}
		if i < 13 {
			if cmd[1] != 0x3f {
				return errors.New("not RAM load")
			}
			if e := send(disk, cmd, bytes.Clone(src), -2); e != nil {
				return e
			}
		} else {
			if cmd[1] != 0x7f {
				return errors.New("not RAM verification")
			}
			got := make([]byte, len(src))
			if e := send(disk, cmd, got, -3); e != nil {
				return e
			}
			if !bytes.Equal(got, src) {
				return errors.New("bad RAM readback")
			}
		}
	}
	fmt.Fprintln(os.Stderr, "All 13 reader RAM blocks verified.")
	cmd := trace[416:]
	if fmt.Sprintf("%x", cmd) != "f19f0000000000800000000000000000" {
		return errors.New("start mismatch")
	}
	return send(disk, cmd, nil, -1)
}
func liveDescriptor(f *os.File) error {
	d, e := request(f, 1, 18)
	if e != nil || fmt.Sprintf("%x", d) != "1201000200000040d60401e1000101020001" {
		return errors.New("expected active RAM helper")
	}
	c, e := request(f, 2, 32)
	if e != nil {
		return e
	}
	conf := fmt.Sprintf("%x", c)
	if conf != "0902200001010080c8090400000208065000070582024000000705030240000a" && conf != "0902200001010080c8090400000208065000070582020002000705030200020a" {
		return errors.New("wrong endpoints")
	}
	return nil
}

// Some older hosts cache 038e until a fresh descriptor request and a
// nonblocking open of the original empty LUN. Never send another SCSI
// command after the jump. A normal disconnect is handled by wait().
func refresh(boot target) {
	time.Sleep(2 * time.Second)
	if linux.recheck(boot) != nil {
		return
	}
	f, err := openNode(boot.usbNode, boot.usbID, syscall.S_IFCHR, os.O_RDWR)
	if err != nil {
		return
	}
	defer f.Close()
	if liveDescriptor(f) != nil {
		return
	}
	if disk, err := linux.openDisk(boot); err == nil {
		disk.Close()
	}
}

func change(d target, action string) error {
	w, err := os.OpenFile(filepath.Join(linux.storage, action), os.O_WRONLY, 0)
	if err != nil {
		return err
	}
	defer w.Close()
	_, err = w.WriteString(d.iface())
	return err
}

func restore(d target) {
	// The storage LUN disappears on unbind, so re-check USB identity only.
	path := filepath.Join(linux.usb, d.route)
	if attr(path, "idVendor") != "04d6" || attr(path, "idProduct") != helperPID || attr(path, "dev") != d.usbID {
		fmt.Fprintln(os.Stderr, "USB identity changed, skipping driver rebind")
		return
	}
	if linux.driver(d) == "" {
		if err := change(d, "bind"); err != nil {
			fmt.Fprintln(os.Stderr, "Storage rebind failed:", err)
		}
	}
	fmt.Fprintln(os.Stderr, "Driver after release:", linux.driver(d))
}

func fetch(ctx context.Context, d target) ([]byte, []byte, error) {
	disk, err := linux.openDisk(d)
	if err != nil {
		return nil, nil, err
	}
	disk.Close()
	f, err := openNode(d.usbNode, d.usbID, syscall.S_IFCHR, os.O_RDWR)
	if err != nil {
		return nil, nil, err
	}
	defer f.Close()
	if err := liveDescriptor(f); err != nil {
		return nil, nil, err
	}
	if err := linux.recheck(d); err != nil {
		return nil, nil, err
	}
	if err := change(d, "unbind"); err != nil {
		return nil, nil, err
	}
	defer restore(d)
	var i uint32
	ctl := func(op uintptr) syscall.Errno {
		_, _, e := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), op, uintptr(unsafe.Pointer(&i)))
		runtime.KeepAlive(f)
		return e
	}
	if e := ctl(claimIO); e != 0 {
		return nil, nil, e
	}
	defer func() {
		if e := ctl(releaseIO); e != 0 {
			fmt.Fprintln(os.Stderr, "Release interface:", e)
		}
	}()
	if err := liveDescriptor(f); err != nil {
		return nil, nil, err
	}
	fmt.Fprintln(os.Stderr, "Live reader USB identity verified. Starting pilot.")
	c := channel{io: func(ep int, b []byte) error { return usbBulk(f, ep, b) }}
	return collect(func(page int) ([]byte, error) {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		return c.read(page)
	})
}

func report(d target) {
	fmt.Fprintf(os.Stderr, "04d6:%s port %s, interface %s, USB %s, empty LUN 0 %s (%s)\n", d.pid, d.route, d.iface(), d.usbNode, d.disk, d.diskID)
}

func run(args []string) error {
	if !pinned() {
		return errors.New("unexpected image")
	}
	if err := checkABI(); err != nil {
		return err
	}
	if len(args) != 1 {
		return errors.New("choose --check, --detect or --pilot-then-compare")
	}
	if args[0] == "--check" {
		fmt.Fprintln(os.Stderr, "Verified fixed reader and RAM-only trace offline.")
		return nil
	}
	if runtime.GOOS != "linux" {
		return errors.New("USB access requires Linux")
	}
	switch args[0] {
	case "--detect":
		d, err := linux.probe("", "")
		if err != nil {
			return err
		}
		report(d)
		if d.pid == helperPID {
			fmt.Fprintln(os.Stderr, "Already in e101 mode. Enter fresh 04d6:038e loader mode for a backup.")
		}
		return nil
	case "--pilot-then-compare":
	default:
		return errors.New("choose --check, --detect or --pilot-then-compare")
	}
	if st, err := os.Stdout.Stat(); err != nil || st.Mode()&os.ModeCharDevice != 0 {
		return errors.New("pipe binary output to backup/receive.py")
	}
	boot, err := linux.wait(bootPID, "")
	if err != nil {
		return err
	}
	report(boot)
	if err := load(boot); err != nil {
		return err
	}
	refresh(boot)
	reader, err := linux.wait(helperPID, boot.route)
	if err != nil {
		return err
	}
	report(reader)
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	defer cancel()
	a, b, err := fetch(ctx, reader)
	if err != nil {
		return err
	}
	fmt.Fprintln(os.Stderr, "Two matching RAM copies. Sending to receiver.")
	for _, v := range [][]byte{a, b} {
		sum := sha256.Sum256(v)
		if _, err := os.Stdout.Write(sum[:]); err != nil {
			return err
		}
		if _, err := os.Stdout.Write(v); err != nil {
			return err
		}
	}
	return nil
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "backup-reader:", err)
		os.Exit(1)
	}
}
