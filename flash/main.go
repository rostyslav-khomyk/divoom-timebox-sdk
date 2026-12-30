// flash: Read-only-by-default PROG (0x3d0000..0x48ffff) verifier, writer & rollback tool.
// Never touches BOOT, EXPD, VOICE, BIOS1, PROG1, LEAVE, or PROFILE.
// Requires --confirm-write-prog-0x3d0000 for ANY erase/write/rollback!
package main

import (
	"bytes"
	"crypto/sha256"
	_ "embed"
	"encoding/binary"
	"encoding/hex"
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

//go:embed prog.bin
var helper []byte

//go:embed load.bin
var trace []byte

const (
	progStart = 0x3d0000
	progSize  = 0x0c0000 // 768 KiB = 192 x 4 KiB sectors
	usb       = "/sys/bus/usb/devices/1-1"
	iface     = "1-1:1.0"
	storage   = "/sys/bus/usb/drivers/usb-storage"
)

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

type ctl struct {
	Typ, Req          uint8
	Value, Index, Len uint16
	Timeout           uint32
	Data              unsafe.Pointer
}

type bulk struct {
	Ep, Length, Timeout uint32
	Data                unsafe.Pointer
}

func attr(dir, key string) string {
	b, _ := os.ReadFile(filepath.Join(dir, key))
	return strings.TrimSpace(string(b))
}

func sendSG(f *os.File, cmd, data []byte, dir int32) error {
	var sense [64]byte
	h := sg{ID: 'S', Direction: dir, CmdLen: uint8(len(cmd)), MaxSense: 64, Len: uint32(len(data)), Timeout: 3000, Cmd: unsafe.Pointer(&cmd[0]), Sense: unsafe.Pointer(&sense[0])}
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
		return fmt.Errorf("status=%x host=%x driver=%x resid=%d", h.Status, h.Host, h.Driver, h.Resid)
	}
	return nil
}

func usbBulk(f *os.File, ep int, b []byte) error {
	p := bulk{uint32(ep), uint32(len(b)), 10000, unsafe.Pointer(&b[0])}
	n, _, e := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), 0xc0105502, uintptr(unsafe.Pointer(&p)))
	runtime.KeepAlive(f)
	runtime.KeepAlive(b)
	if e != 0 {
		return e
	}
	if n != uintptr(len(b)) {
		return fmt.Errorf("short %d/%d", n, len(b))
	}
	return nil
}

func load() {
	if attr(usb, "idVendor") != "04d6" || attr(usb, "idProduct") != "038e" {
		panic("expected TimeBox boot ROM 04d6:038e")
	}
	f, err := os.OpenFile("/dev/sda", os.O_RDONLY|syscall.O_NONBLOCK|syscall.O_NOFOLLOW, 0)
	if err != nil {
		panic(err)
	}
	defer f.Close()
	var st syscall.Stat_t
	if syscall.Fstat(int(f.Fd()), &st) != nil || st.Mode&syscall.S_IFMT != syscall.S_IFBLK ||
		fmt.Sprintf("%d:%d", (st.Rdev>>8)&4095, st.Rdev&255) != attr("/sys/block/sda", "dev") {
		panic("device node mismatch")
	}
	checkDisk()
	check := make([]byte, 36)
	if sendSG(f, []byte{0x12, 0, 0, 0, 36, 0}, check, -3) != nil || string(check[8:]) != "FDISK   UNIVERSAL       6168" {
		panic("inquiry failed")
	}
	ram := append(bytes.Clone(helper), bytes.Repeat([]byte{255}, 52)...)
	for i := 0; i < 26; i++ {
		cmd := trace[16*i : 16*i+16]
		off := (i % 13) * 4096
		src := ram[off:min(off+4096, len(ram))]
		if i < 13 {
			if e := sendSG(f, cmd, bytes.Clone(src), -2); e != nil {
				panic(e)
			}
		} else {
			got := make([]byte, len(src))
			if e := sendSG(f, cmd, got, -3); e != nil {
				panic(e)
			}
			if !bytes.Equal(got, src) {
				panic("bad RAM readback")
			}
		}
	}
	fmt.Fprintln(os.Stderr, "All 13 flash RAM blocks verified.")
	if e := sendSG(f, trace[416:], nil, -1); e != nil {
		panic(e)
	}
}

func refresh() {
	time.Sleep(2 * time.Second)
	if attr(usb, "idProduct") == "038e" {
		n, _ := strconv.Atoi(attr(usb, "devnum"))
		f, err := os.OpenFile(fmt.Sprintf("/dev/bus/usb/001/%03d", n), os.O_RDWR|syscall.O_NOFOLLOW, 0)
		if err != nil {
			return
		}
		defer f.Close()
		b := make([]byte, 18)
		c := ctl{0x80, 6, 0x0100, 0, 18, 2000, unsafe.Pointer(&b[0])}
		syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), 0xc0105500, uintptr(unsafe.Pointer(&c)))
		runtime.KeepAlive(b)
		if disk, e := os.OpenFile("/dev/sda", os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0); e == nil {
			disk.Close()
		}
	}
}

func openE101() (*os.File, func(), error) {
	time.Sleep(8 * time.Second)
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) {
		if attr(usb, "idVendor") == "04d6" && attr(usb, "idProduct") == "e101" {
			break
		}
		time.Sleep(250 * time.Millisecond)
	}
	if attr(usb, "idVendor") != "04d6" || attr(usb, "idProduct") != "e101" {
		return nil, nil, errors.New("e101 did not appear")
	}
	time.Sleep(1200 * time.Millisecond)
	n, _ := strconv.Atoi(attr(usb, "devnum"))
	f, err := os.OpenFile(fmt.Sprintf("/dev/bus/usb/001/%03d", n), os.O_RDWR|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, nil, err
	}
	var unbound bool
	if dr, _ := filepath.EvalSymlinks("/sys/bus/usb/devices/" + iface + "/driver"); dr == storage {
		if err := os.WriteFile(storage+"/unbind", []byte(iface), 0); err != nil {
			f.Close()
			return nil, nil, err
		}
		unbound = true
	}
	var ifn uint32
	if _, _, e := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), 0x8004550f, uintptr(unsafe.Pointer(&ifn))); e != 0 {
		if unbound {
			_ = os.WriteFile(storage+"/bind", []byte(iface), 0)
		}
		f.Close()
		return nil, nil, e
	}
	cleanup := func() {
		syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), 0x80045510, uintptr(unsafe.Pointer(&ifn)))
		if unbound {
			_ = os.WriteFile(storage+"/bind", []byte(iface), 0)
		}
		f.Close()
	}
	return f, cleanup, nil
}

func main() {
	if runtime.GOOS != "linux" || runtime.GOARCH != "arm" || os.Getenv("TIMEBOX_PORT") != "1-1" {
		panic("expected TIMEBOX_PORT=1-1 on Linux ARMv7")
	}
	if len(helper) != 51596 || len(trace) != 432 || unsafe.Sizeof(sg{}) != 64 || unsafe.Sizeof(ctl{}) != 16 {
		panic("unexpected loader or ABI")
	}
	if fmt.Sprintf("%x", sha256.Sum256(helper)) != "9bd427bb94d6b894c885b2b9f267539a8f504ec54e502c9c364e2beed8fbede3" ||
		fmt.Sprintf("%x", sha256.Sum256(trace)) != "3b45c62c17de7fea34d6955fb4195090c4bd756527191099aefa56454edeec10" {
		panic("unknown programmer or RAM plan")
	}
	mode := "verify-only"
	var payload []byte
	var expectCurSHA, gotSHA string
	if len(os.Args) != 2 || os.Args[1] != "--verify-only" {
		if len(os.Args) != 8 || (os.Args[1] != "--write" && os.Args[1] != "--rollback") || os.Args[3] != "--sha256" || os.Args[5] != "--expect-current-sha256" || os.Args[7] != "--confirm-write-prog-0x3d0000" {
			panic("use --verify-only or follow docs/flash.md exactly")
		}
		mode = strings.TrimPrefix(os.Args[1], "--")
		expectCurSHA = os.Args[6]
		if !knownPair(mode, expectCurSHA, os.Args[4]) {
			panic("unrecognized image pair")
		}
		var err error
		payload, err = os.ReadFile(os.Args[2])
		if err != nil || len(payload) != progSize {
			panic("missing or wrong-size image")
		}
		gotSHA = fmt.Sprintf("%x", sha256.Sum256(payload))
		if gotSHA != os.Args[4] {
			panic("image hash mismatch")
		}
	}
	checkDisk()
	load()
	refresh()
	f, cleanup, err := openE101()
	if err != nil {
		panic(err)
	}
	defer cleanup()

	tag := uint32(0)
	sendCDB := func(cdb [16]byte) ([]byte, error) {
		tag++
		cbw := make([]byte, 31)
		copy(cbw, "USBC")
		binary.LittleEndian.PutUint32(cbw[4:], tag)
		binary.LittleEndian.PutUint32(cbw[8:], 320)
		cbw[12] = 0x80
		cbw[14] = 16
		copy(cbw[15:], cdb[:])
		if err := usbBulk(f, 3, cbw); err != nil {
			return nil, err
		}
		data := make([]byte, 320)
		if err := usbBulk(f, 0x82, data); err != nil {
			return nil, err
		}
		csw := make([]byte, 13)
		if err := usbBulk(f, 0x82, csw); err != nil {
			return nil, err
		}
		if !bytes.Equal(csw[8:], make([]byte, 5)) || string(csw[:4]) != "USBS" || binary.LittleEndian.Uint32(csw[4:]) != tag {
			return nil, fmt.Errorf("bad csw %x", csw)
		}
		if string(data[:4]) != "PRG1" || binary.LittleEndian.Uint32(data[20:]) != uint32(cdb[4]) {
			return nil, errors.New("bad PRG1 response")
		}
		expected := tag
		if cdb[4] == 2 {
			expected &= 65535
		} else if binary.LittleEndian.Uint32(data[24:]) != binary.BigEndian.Uint32(cdb[4:8])&0xffffff || binary.LittleEndian.Uint32(data[12:]) != 0x1740c8 {
			return nil, errors.New("address or JEDEC mismatch")
		}
		if binary.LittleEndian.Uint32(data[4:]) != expected {
			return nil, errors.New("stale PRG1 reply")
		}
		st := binary.LittleEndian.Uint32(data[8:12])
		if st != 0 {
			return nil, fmt.Errorf("flash op=%d failed status=%d aux=%d", cdb[4], st, binary.LittleEndian.Uint32(data[16:20]))
		}
		return data, nil
	}

	opAddr := func(op byte, addr uint32) ([]byte, error) {
		var cdb [16]byte
		copy(cdb[:4], []byte{0xf1, 0xfa, 'P', 'G'})
		cdb[4] = op
		cdb[5] = byte(addr >> 16)
		cdb[6] = byte(addr >> 8)
		cdb[7] = byte(addr)
		binary.LittleEndian.PutUint32(cdb[8:], tag+1)
		return sendCDB(cdb)
	}

	readFullPROG := func() ([]byte, string) {
		cur := make([]byte, progSize)
		h := sha256.New()
		for off := 0; off < progSize; off += 256 {
			d, err := opAddr(0, uint32(progStart+off))
			if err != nil {
				panic(err)
			}
			copy(cur[off:off+256], d[0x40:0x140])
			h.Write(d[0x40:0x140])
		}
		return cur, hex.EncodeToString(h.Sum(nil))
	}

	if mode == "verify-only" {
		_, curSHA := readFullPROG()
		fmt.Printf("PROG (0x3d0000..0x48ffff) read-only SHA-256: %s\n", curSHA)
		return
	}

	// Differential write/rollback mode:
	// 1. Read full current PROG (768 KiB) and verify expected SHA-256 before any erase.
	cur, curSHA := readFullPROG()
	fmt.Printf("Current PROG SHA-256: %s\n", curSHA)
	if curSHA != expectCurSHA {
		panic(fmt.Sprintf("aborting before erase: current PROG SHA-256 %s != expected %s", curSHA, expectCurSHA))
	}

	if e := validateDiff(cur, payload); e != nil {
		panic(e)
	}

	// 2. Erase + program ONLY differing 4 KiB sectors.
	changed := 0
	// Install in descending order so that the entry sector is last.
	// Stock rollback uses ascending order, restoring its entry first.
	for i := 0; i < progSize; i += 4096 {
		s := i
		if mode == "write" {
			s = progSize - 4096 - i
		}
		if bytes.Equal(cur[s:s+4096], payload[s:s+4096]) {
			continue
		}
		if mode == "write" {
			if s != 0x22000 && s != 0x77000 && (s < 0x81000 || s > 0x90000) {
				panic("unexpected changed sector")
			}
			if s == 0x22000 && changed != 17 {
				panic("missing prerequisite sectors")
			}
		}
		changed++
		addr := uint32(progStart + s)
		if _, err := opAddr(1, addr); err != nil {
			panic(err)
		}
		for p := 0; p < 4096; p += 256 {
			chunk := payload[s+p : s+p+256]
			if bytes.Equal(chunk, bytes.Repeat([]byte{0xff}, 256)) {
				continue
			}
			for ch := 0; ch < 32; ch++ {
				var cdb [16]byte
				copy(cdb[:4], []byte{0xf1, 0xfa, 'P', 'G'})
				cdb[4] = 2
				cdb[5] = byte(ch)
				binary.LittleEndian.PutUint16(cdb[6:], uint16(tag+1))
				copy(cdb[8:], chunk[ch*8:(ch+1)*8])
				if _, err := sendCDB(cdb); err != nil {
					panic(err)
				}
			}
			if _, err := opAddr(3, addr+uint32(p)); err != nil {
				panic(err)
			}
		}
		for p := 0; p < 4096; p += 256 {
			d, err := opAddr(0, addr+uint32(p))
			if err != nil || !bytes.Equal(d[64:320], payload[s+p:s+p+256]) {
				panic(fmt.Sprintf("sector verify failed at %x", addr))
			}
		}
		fmt.Printf("Verified sector %d at %x\n", changed, addr)
	}
	fmt.Printf("Programmed %d/%d differing 4 KiB sectors; running full 768 KiB readback verify...\n", changed, progSize/4096)

	// 3. Independent full 768 KiB readback verification!
	_, rbSHA := readFullPROG()
	fmt.Printf("Readback PROG SHA-256: %s\n", rbSHA)
	if rbSHA != gotSHA {
		panic(fmt.Sprintf("FULL READBACK SHA-256 MISMATCH: got %s want %s", rbSHA, gotSHA))
	}
	fmt.Printf("PASS PROG %s (%d sectors changed) & full 768 KiB SHA-256 verified!\n", mode, changed)
}
