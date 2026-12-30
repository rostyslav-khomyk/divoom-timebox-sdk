// UFW1 — Unified USB firmware host.
// Loads ufw_helper.bin into volatile RAM (04d6:038e -> 04d6:e101) OR attaches
// to an already-running UFW1 helper, driving LED2, SP11, MIS5, and KEY1 across
// repeated turns without rebooting the TimeBox.
package main

import (
	"bufio"
	"bytes"
	_ "embed"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"
)

//go:embed ufw_helper.bin
var helper []byte

//go:embed fm_ext.bin
var fmExt []byte

//go:embed ctrl_ext.bin
var ctrlExt []byte

//go:embed load.bin
var trace []byte

const (
	usbDir  = "/sys/bus/usb/devices/1-1"
	usbIf   = "1-1:1.0"
	storage = "/sys/bus/usb/drivers/usb-storage"

	opStatus    = 0
	opLEDFrame  = 1
	opMicStart  = 2
	opMicRead   = 3
	opMicStop   = 4
	opSpkPkt    = 5
	opSpkStatus = 6
	opAbort     = 7
	opBleep     = 8
	opFM        = 9
	opCtrl      = 10
	opText      = 11

	btnSource    uint32 = 1
	btnNext      uint32 = 2
	btnDisplay   uint32 = 4
	btnVolMinus  uint32 = 8
	btnPrev      uint32 = 16
	btnVolPlus   uint32 = 64
	btnPlayPause uint32 = 128
	btnPower     uint32 = 512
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

type ufwStatus struct {
	Magic     string
	Tag       uint32
	Mode      uint32
	Buttons   uint32
	LEDFrames uint32
	MicTurns  uint32
	SpkTurns  uint32
	LastErr   uint32
	SharedBuf uint32
	LEDBright uint32
}

type timebox struct {
	f        *os.File
	devnum   string
	rebound  bool
	ledSeq   uint16
	ledReset bool
	bright   byte
	vol      int
	tag      uint32
	usbMu    sync.Mutex
	// Persistent button debounce state for microphone telemetry
	btnLastMask uint32
	btnCandMask uint32
	btnCandCnt  int
	btnPressAt  time.Time
	btnHeldSent bool
	// Continuous mic stream state, drained on the USB host
	micStreamOpen bool
	micStreamSeq  uint16
	micMu         sync.Mutex
	micStopCh     chan struct{}
	micDoneCh     chan struct{}
	micPCM        []byte
	micBtn        string
	micHeld       bool
	micEvtPend    bool
	micErr        error
	// Pre-allocated zero-alloc buffers for real-time audio/status
	cbw [31]byte
	csw [13]byte
	r96 [96]byte
	pkt [512]byte
}

func sendSG(f *os.File, cmd, data []byte, dir int32) error {
	var sense [64]byte
	h := sg{
		ID: 'S', Direction: dir, CmdLen: uint8(len(cmd)), MaxSense: 64, Len: uint32(len(data)), Timeout: 3000,
		Cmd: unsafe.Pointer(&cmd[0]), Sense: unsafe.Pointer(&sense[0]),
	}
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

func field(key string) string {
	b, e := os.ReadFile(filepath.Join(usbDir, key))
	if e != nil {
		panic(e)
	}
	return strings.TrimSpace(string(b))
}

func nomount() {
	b, e := os.ReadFile("/proc/mounts")
	if e != nil || strings.Contains(string(b), "/dev/sd") {
		panic("storage in use")
	}
}

func findBootLUN0(pid string) (*os.File, string, error) {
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
			if prod != pid || usb != "" {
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
		if pid == "038e" && attr(intf, "bNumEndpoints") != "03" {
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

func requestDesc(f *os.File, typ uint8, l int) ([]byte, error) {
	b := make([]byte, l)
	c := ctl{0x80, 6, uint16(typ) << 8, 0, uint16(l), 2000, unsafe.Pointer(&b[0])}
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

func openUSB(n int) *os.File {
	f, e := os.OpenFile(fmt.Sprintf("/dev/bus/usb/001/%03d", n), os.O_RDWR|syscall.O_NOFOLLOW, 0)
	if e != nil {
		panic(e)
	}
	return f
}

func liveDescriptor(f *os.File) {
	d, e := requestDesc(f, 1, 18)
	if e != nil || fmt.Sprintf("%x", d) != "1201000200000040d60401e1000101020001" {
		panic("expected active RAM helper 04d6:e101")
	}
	c, e := requestDesc(f, 2, 32)
	if e != nil {
		panic(e)
	}
	conf := fmt.Sprintf("%x", c)
	if conf != "0902200001010080c8090400000208065000070582024000000705030240000a" && conf != "0902200001010080c8090400000208065000070582020002000705030200020a" {
		panic("wrong endpoints")
	}
}

func loadCold() {
	nomount()
	if field("idVendor") != "04d6" || field("idProduct") != "038e" || field("busnum") != "1" {
		panic("expected TimeBox boot ROM 04d6:038e")
	}
	disk, path, e := findBootLUN0("038e")
	if e != nil {
		panic(e)
	}
	defer disk.Close()
	if path != usbDir || disk.Name() != "/dev/sda" {
		panic("unexpected path")
	}
	check := make([]byte, 36)
	if sendSG(disk, []byte{0x12, 0, 0, 0, 36, 0}, check, -3) != nil || string(check[8:]) != "FDISK   UNIVERSAL       6168" {
		panic("inquiry failed")
	}
	ram := append(bytes.Clone(helper), bytes.Repeat([]byte{255}, 52)...)
	for i := 0; i < 26; i++ {
		cmd := trace[16*i : 16*i+16]
		off := (i % 13) * 4096
		src := ram[off:min(off+4096, len(ram))]
		if i < 13 {
			if e := sendSG(disk, cmd, bytes.Clone(src), -2); e != nil {
				panic(e)
			}
		} else {
			got := make([]byte, len(src))
			if e := sendSG(disk, cmd, got, -3); e != nil {
				panic(e)
			}
			if !bytes.Equal(got, src) {
				panic("bad RAM readback")
			}
		}
	}
	fmt.Fprintln(os.Stderr, "All 13 UFW1 RAM blocks verified.")
	// Load & verify 14th 4 KiB block: FM02-EXT @ 0x00822000
	if len(fmExt) != 4096 {
		panic(fmt.Sprintf("bad fm_ext.bin size %d", len(fmExt)))
	}
	loadRAMBlock(disk, "FM02-EXT", 0x00822000, fmExt)
	// Load & verify 15th & 16th 4 KiB blocks: CT01 @ 0x00823000..0x00824fff
	if len(ctrlExt) != 8192 {
		panic(fmt.Sprintf("bad ctrl_ext.bin size %d", len(ctrlExt)))
	}
	loadRAMBlock(disk, "CT01-0", 0x00823000, ctrlExt[:4096])
	loadRAMBlock(disk, "CT01-1", 0x00824000, ctrlExt[4096:])
	if e := sendSG(disk, trace[416:], nil, -1); e != nil {
		panic(e)
	}
	time.Sleep(2 * time.Second)
	if attr(usbDir, "idProduct") == "038e" {
		n, _ := strconv.Atoi(field("devnum"))
		f := openUSB(n)
		defer f.Close()
		liveDescriptor(f)
		if d, e := os.OpenFile("/dev/sda", os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0); e == nil {
			d.Close()
		}
	}
}

func usbDriver() string {
	a, _ := filepath.EvalSymlinks("/sys/bus/usb/devices/" + usbIf + "/driver")
	return a
}

func storageOp(k string) error {
	w, e := os.OpenFile(storage+"/"+k, os.O_WRONLY, 0)
	if e != nil {
		return e
	}
	defer w.Close()
	_, e = w.WriteString(usbIf)
	return e
}

func openTimeBox(cold bool) (*timebox, error) {
	if cold {
		loadCold()
		// Allow legacy usb-storage probe to settle before unbinding
		time.Sleep(8 * time.Second)
	}
	deadline := time.Now().Add(20 * time.Second)
	stable := ""
	consecutive := 0
	for time.Now().Before(deadline) {
		if attr(usbDir, "idVendor") == "04d6" && attr(usbDir, "idProduct") == "e101" {
			num := attr(usbDir, "devnum")
			if n, _ := strconv.Atoi(num); n > 0 && num == stable {
				consecutive++
				if consecutive >= (func() int {
					if cold {
						return 5
					}
					return 2
				}()) {
					break
				}
			} else {
				stable = num
				consecutive = 0
			}
		} else {
			stable = ""
			consecutive = 0
		}
		time.Sleep(200 * time.Millisecond)
	}
	if stable == "" || field("idVendor") != "04d6" || field("idProduct") != "e101" {
		return nil, errors.New("expected active e101 UFW1 helper")
	}
	nomount()
	num := field("devnum")
	n, _ := strconv.Atoi(num)
	f := openUSB(n)
	liveDescriptor(f)
	rebound := false
	if usbDriver() == storage {
		if e := storageOp("unbind"); e != nil {
			f.Close()
			return nil, e
		}
		rebound = true
	}
	var ifaceNum uint32
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), 0x8004550f, uintptr(unsafe.Pointer(&ifaceNum)))
	runtime.KeepAlive(f)
	if errno != 0 {
		if rebound && attr(usbDir, "devnum") == num && attr(usbDir, "idProduct") == "e101" && usbDriver() == "" {
			_ = storageOp("bind")
		}
		f.Close()
		return nil, errno
	}
	tb := &timebox{
		f:        f,
		devnum:   num,
		rebound:  rebound,
		ledReset: !cold,
		bright:   80,
		vol:      3,
	}
	st, err := tb.status()
	if err != nil {
		tb.close()
		return nil, err
	}
	if st.Mode != 0 {
		fmt.Fprintf(os.Stderr, "UFW1 attached in mode=%d; sending OP_ABORT\n", st.Mode)
		if _, err := tb.abort(); err != nil {
			tb.close()
			return nil, err
		}
	}
	return tb, nil
}

func (tb *timebox) close() {
	if tb.f == nil {
		return
	}
	_ = tb.micClose()
	_, _ = tb.abort()
	var ifaceNum uint32
	_, _, e := syscall.Syscall(syscall.SYS_IOCTL, tb.f.Fd(), 0x80045510, uintptr(unsafe.Pointer(&ifaceNum)))
	runtime.KeepAlive(tb.f)
	fmt.Fprintln(os.Stderr, "Release interface:", e)
	tb.f.Close()
	tb.f = nil
	if tb.rebound && attr(usbDir, "devnum") == tb.devnum && attr(usbDir, "idProduct") == "e101" && usbDriver() == "" {
		fmt.Fprintln(os.Stderr, "Storage rebind:", storageOp("bind"))
	}
}

func (tb *timebox) bulkIO(ep uint32, b []byte, timeoutMs uint32) error {
	p := bulk{Ep: ep, Length: uint32(len(b)), Timeout: timeoutMs, Data: unsafe.Pointer(&b[0])}
	n, _, e := syscall.Syscall(syscall.SYS_IOCTL, tb.f.Fd(), 0xc0105502, uintptr(unsafe.Pointer(&p)))
	runtime.KeepAlive(tb.f)
	runtime.KeepAlive(b)
	if e != 0 {
		return e
	}
	if n != uintptr(len(b)) {
		return fmt.Errorf("short bulk %d/%d", n, len(b))
	}
	return nil
}

func (tb *timebox) nextTag() uint32 {
	return atomic.AddUint32(&tb.tag, 1)
}

func (tb *timebox) exchange(op, b5 byte, seq, arg uint16, tag uint32, data []byte, read bool, timeoutMs uint32) error {
	tb.usbMu.Lock()
	defer tb.usbMu.Unlock()
	copy(tb.cbw[0:4], "USBC")
	binary.LittleEndian.PutUint32(tb.cbw[4:8], tag)
	binary.LittleEndian.PutUint32(tb.cbw[8:12], uint32(len(data)))
	ep := uint32(3)
	tb.cbw[12] = 0
	if read {
		tb.cbw[12] = 0x80
		ep = 0x82
	}
	tb.cbw[13] = 0
	tb.cbw[14] = 16
	for i := 15; i < 31; i++ {
		tb.cbw[i] = 0
	}
	tb.cbw[15], tb.cbw[16], tb.cbw[17], tb.cbw[18] = 0xf1, 0xfa, 'U', 'F'
	tb.cbw[19] = op
	tb.cbw[20] = b5
	if op == opStatus || op == opMicStart || op == opMicStop || op == opSpkStatus || op == opAbort || op == opBleep {
		binary.LittleEndian.PutUint32(tb.cbw[23:27], tag)
	} else if op == opFM || op == opCtrl {
		binary.LittleEndian.PutUint16(tb.cbw[21:23], seq)
		binary.LittleEndian.PutUint32(tb.cbw[23:27], tag)
	} else if op == opText {
		// b5=r, seq=step_ms LE16, arg=g|(b<<8), tag low byte=flags
		tb.cbw[21] = byte(arg)
		tb.cbw[22] = byte(arg >> 8)
		binary.LittleEndian.PutUint16(tb.cbw[23:25], seq)
		tb.cbw[25] = byte(tag)
	} else if op == opLEDFrame {
		binary.LittleEndian.PutUint16(tb.cbw[21:23], seq)
		tb.cbw[23] = byte(arg)
	} else if op == opMicRead {
		binary.LittleEndian.PutUint16(tb.cbw[21:23], seq)
	} else if op == opSpkPkt {
		binary.LittleEndian.PutUint16(tb.cbw[21:23], seq)
		binary.LittleEndian.PutUint16(tb.cbw[23:25], arg)
	}
	if err := tb.bulkIO(3, tb.cbw[:], timeoutMs); err != nil {
		return fmt.Errorf("cbw op=%d: %w", op, err)
	}
	if err := tb.bulkIO(ep, data, timeoutMs); err != nil {
		return fmt.Errorf("data op=%d: %w", op, err)
	}
	if err := tb.bulkIO(0x82, tb.csw[:], timeoutMs); err != nil {
		return fmt.Errorf("csw op=%d: %w", op, err)
	}
	if tb.csw[0] != 'U' || tb.csw[1] != 'S' || tb.csw[2] != 'B' || tb.csw[3] != 'S' ||
		binary.LittleEndian.Uint32(tb.csw[4:8]) != tag ||
		tb.csw[8]|tb.csw[9]|tb.csw[10]|tb.csw[11]|tb.csw[12] != 0 {
		return fmt.Errorf("bad CSW op=%d %x", op, tb.csw)
	}
	return nil
}

func (tb *timebox) status() (ufwStatus, error) {
	tag := tb.nextTag()
	var r96 [96]byte
	if err := tb.exchange(opStatus, 0, 0, 0, tag, r96[:], true, 6000); err != nil {
		return ufwStatus{}, err
	}
	if string(r96[:4]) != "UFW1" {
		return ufwStatus{}, fmt.Errorf("bad UFW1 magic %q raw=%x", string(r96[:4]), r96[:16])
	}
	return ufwStatus{
		Magic:     "UFW1",
		Tag:       binary.LittleEndian.Uint32(r96[4:8]),
		Mode:      binary.LittleEndian.Uint32(r96[8:12]),
		Buttons:   binary.LittleEndian.Uint32(r96[12:16]),
		LEDFrames: binary.LittleEndian.Uint32(r96[16:20]),
		MicTurns:  binary.LittleEndian.Uint32(r96[20:24]),
		SpkTurns:  binary.LittleEndian.Uint32(r96[24:28]),
		LastErr:   binary.LittleEndian.Uint32(r96[28:32]),
		SharedBuf: binary.LittleEndian.Uint32(r96[32:36]),
		LEDBright: binary.LittleEndian.Uint32(r96[36:40]),
	}, nil
}

func (tb *timebox) abort() (ufwStatus, error) {
	tag := tb.nextTag()
	var r96 [96]byte
	if err := tb.exchange(opAbort, 0, 0, 0, tag, r96[:], true, 6000); err != nil {
		return ufwStatus{}, err
	}
	return ufwStatus{
		Magic:   string(r96[:4]),
		Mode:    binary.LittleEndian.Uint32(r96[8:12]),
		Buttons: binary.LittleEndian.Uint32(r96[12:16]),
	}, nil
}

func (tb *timebox) sendFrame(frame []byte) error {
	if len(frame) != 512 {
		return errors.New("frame must be 512 bytes")
	}
	var rst uint16
	if tb.ledReset {
		rst = 1
		tb.ledReset = false
	}
	tag := tb.nextTag()
	if err := tb.exchange(opLEDFrame, tb.bright, tb.ledSeq, rst, tag, frame, false, 6000); err != nil {
		return err
	}
	tb.ledSeq++
	return nil
}

func (tb *timebox) playBleep() (sp11Telemetry, error) {
	// b5=0 tells UFW1 to read CT01 media_vol (1..5) and scale chirp amplitude + hp_vol on-device.
	tag := tb.nextTag()
	var r96 [96]byte
	if err := tb.exchange(opBleep, 0, 0, 0, tag, r96[:], true, 6000); err != nil {
		return sp11Telemetry{}, err
	}
	hpVol := byte(binary.LittleEndian.Uint32(r96[4:8]) & 0xFF)
	t, err := parseSP11Telemetry(r96[:], hpVol, 10)
	if err != nil {
		return sp11Telemetry{}, err
	}
	if t.Reason != 0 || t.LastStatus != 0 {
		return t, fmt.Errorf("OP_BLEEP failed: %s", formatSP11(t))
	}
	return t, nil
}

func (tb *timebox) playPCM(raw16k []byte, chime bool) (sp11Telemetry, error) {
	return tb.playPCMWithRate(raw16k, chime, sp11InputRate)
}

func (tb *timebox) playPCMWithRate(raw []byte, chime bool, chimeRate int) (sp11Telemetry, error) {
	input := raw
	if chime {
		if chimeRate < 8000 || chimeRate > 48000 {
			chimeRate = sp11InputRate
		}
		c := attentionChime(chimeRate)
		input = append(c, raw...)
	}
	pcm, hpVol, err := encodeSP11(input, tb.vol)
	if err != nil {
		return sp11Telemetry{}, err
	}
	chunks := len(pcm) / 512
	if chunks > 4096 {
		return sp11Telemetry{}, fmt.Errorf("audio too long: %d packets > 4096", chunks)
	}
	for i := 0; i < chunks; i++ {
		tag := tb.nextTag()
		if err := tb.exchange(opSpkPkt, hpVol, uint16(i), uint16(chunks), tag, pcm[i*512:(i+1)*512], false, 8000); err != nil {
			return sp11Telemetry{}, fmt.Errorf("spk pkt %d/%d: %w", i+1, chunks, err)
		}
	}
	tag := tb.nextTag()
	var r96 [96]byte
	if err := tb.exchange(opSpkStatus, 0, 0, 0, tag, r96[:], true, 6000); err != nil {
		return sp11Telemetry{}, err
	}
	t, err := parseSP11Telemetry(r96[:], hpVol, uint16(chunks))
	if err != nil {
		return sp11Telemetry{}, err
	}
	if t.Reason != 0 || t.LastStatus != 0 {
		return t, fmt.Errorf("SP11 playback failed: %s", formatSP11(t))
	}
	return t, nil
}

type captureStats struct {
	Reason  string
	Packets int
	PeakL2  uint32
	PeakSW  uint32
	RateHz  float64
	RMS     float64
	Peak    int
}

// captureMic streams continuous 19.5 kHz audio with zero heap allocations per packet
// (GC paused during capture, matching verified MIS5).
func (tb *timebox) captureMic(maxPackets int, useVAD bool) ([]int16, captureStats, error) {
	if maxPackets < 1 || maxPackets > 4096 {
		maxPackets = 860 // ~9.8 s
	}
	tag := tb.nextTag()
	var r96 [96]byte
	if err := tb.exchange(opMicStart, 0, 0, 0, tag, r96[:], true, 6000); err != nil {
		return nil, captureStats{}, err
	}
	if string(r96[:4]) != "UFW1" || binary.LittleEndian.Uint32(r96[8:12]) != 0 {
		return nil, captureStats{}, fmt.Errorf("MIC_START failed: %x", r96[:16])
	}

	raw := make([]int16, 0, maxPackets*micSamplesPkt)
	var vad vadTracker
	var hpf hpFilter
	var stats captureStats
	stats.Reason = "max_duration"
	var lastBtns uint32
	const vadGroup = 9
	var rmsScratch [vadGroup * micSamplesPkt]int16
	rmsFill := 0

	start := time.Now()
	prevGC := debug.SetGCPercent(-1)
	var err error
	var packets int
	for seq := 1; seq <= maxPackets; seq++ {
		tag := tb.nextTag()
		if e := tb.exchange(opMicRead, 0, uint16(seq), 0, tag, tb.pkt[:], true, 13000); e != nil {
			err = fmt.Errorf("mic pkt %d: %w", seq, e)
			break
		}
		if tb.pkt[0] != 'U' || tb.pkt[1] != 'F' || tb.pkt[2] != 'M' || tb.pkt[3] != '1' {
			err = fmt.Errorf("bad UFM1 magic at pkt %d: %x", seq, tb.pkt[:16])
			break
		}
		st := binary.LittleEndian.Uint32(tb.pkt[8:12])
		if st != 0 {
			err = fmt.Errorf("mic pkt %d status %d", seq, st)
			break
		}
		pl2 := binary.LittleEndian.Uint32(tb.pkt[16:20])
		psw := binary.LittleEndian.Uint32(tb.pkt[20:24])
		btns := binary.LittleEndian.Uint32(tb.pkt[24:28])
		if pl2 > stats.PeakL2 {
			stats.PeakL2 = pl2
		}
		if psw > stats.PeakSW {
			stats.PeakSW = psw
		}
		packets = seq
		for k := 0; k < micSamplesPkt; k++ {
			s := int16(binary.LittleEndian.Uint16(tb.pkt[64+2*k:]))
			raw = append(raw, s)
			if useVAD {
				rmsScratch[rmsFill] = s
				rmsFill++
			}
		}
		if seq > 25 && ((btns&btnPlayPause) != 0 && (lastBtns&btnPlayPause) == 0 || (btns&btnDisplay) != 0 && (lastBtns&btnDisplay) == 0) {
			stats.Reason = "ptt_stop"
			lastBtns = btns
			break
		}
		lastBtns = btns
		if useVAD && rmsFill == len(rmsScratch) {
			rms := hpf.applyRMS(rmsScratch[:])
			rmsFill = 0
			if seq > 28 {
				vr := vad.pushFrame(rms)
				if vr == vadSpeechEnd {
					stats.Reason = "speech_end"
					break
				} else if vr == vadNoSpeechTimeout {
					stats.Reason = "no_speech"
					break
				} else if vr == vadMaxDuration {
					stats.Reason = "max_duration"
					break
				}
			}
		}
	}
	debug.SetGCPercent(prevGC)
	elapsed := time.Since(start).Seconds()

	tag = tb.nextTag()
	stopErr := tb.exchange(opMicStop, 0, 0, 0, tag, r96[:], true, 6000)
	if err == nil && stopErr != nil {
		err = stopErr
	}
	stats.Packets = packets
	if elapsed > 0 && packets > 0 {
		stats.RateHz = float64(packets*micSamplesPkt) / elapsed
	}
	if len(raw) > 0 {
		stats.RMS = blockRMS(raw)
		for _, s := range raw {
			v := int(s)
			if v < 0 {
				v = -v
			}
			if v > stats.Peak {
				stats.Peak = v
			}
		}
	}
	return raw, stats, err
}

func buttonName(mask uint32) string {
	switch mask {
	case btnSource:
		return "source"
	case btnNext:
		return "next"
	case btnDisplay:
		return "snooze"
	case btnVolMinus:
		return "vol_minus"
	case btnPrev:
		return "prev"
	case btnVolPlus:
		return "vol_plus"
	case btnPlayPause:
		return "play"
	case btnPower:
		return "power"
	default:
		return "none"
	}
}

func (tb *timebox) stepButton(mask uint32) (string, bool) {
	if mask != tb.btnCandMask {
		tb.btnCandMask = mask
		tb.btnCandCnt = 1
	} else {
		tb.btnCandCnt++
	}
	if tb.btnCandCnt >= 2 && tb.btnCandMask != tb.btnLastMask {
		prevMask := tb.btnLastMask
		prevHeld := tb.btnHeldSent
		tb.btnLastMask = tb.btnCandMask
		tb.btnHeldSent = false
		if tb.btnLastMask != 0 {
			tb.btnPressAt = time.Now()
			if tb.btnLastMask != btnPower {
				return buttonName(tb.btnLastMask), false
			}
		} else if prevMask == btnPower && !prevHeld {
			// Short press Power released in < 650 ms (e.g. exit Radio Mode cleanly!)
			return "power", false
		}
	} else if tb.btnLastMask == btnPower && !tb.btnHeldSent && time.Since(tb.btnPressAt) >= 650*time.Millisecond {
		tb.btnHeldSent = true
		return "power", true
	}
	return "none", false
}

func (tb *timebox) micOpen() error {
	if tb.micStreamOpen {
		return nil
	}
	tag := tb.nextTag()
	var r96 [96]byte
	if err := tb.exchange(opMicStart, 0, 0, 0, tag, r96[:], true, 6000); err != nil {
		return err
	}
	if string(r96[:4]) != "UFW1" || binary.LittleEndian.Uint32(r96[8:12]) != 0 {
		return fmt.Errorf("MIC_START failed: %x", r96[:16])
	}
	tb.micStreamOpen = true
	tb.micStreamSeq = 0
	tb.micMu.Lock()
	tb.micPCM = tb.micPCM[:0]
	tb.micBtn = "none"
	tb.micHeld = false
	tb.micErr = nil
	tb.micMu.Unlock()
	tb.micStopCh = make(chan struct{})
	tb.micDoneCh = make(chan struct{})

	go func(stopCh <-chan struct{}, doneCh chan<- struct{}) {
		defer close(doneCh)
		raw := make([]int16, 0, 9*micSamplesPkt)
		warmup := 28 // discard initial ~320 ms MICBIAS transient
		var lr96 [96]byte
		for {
			select {
			case <-stopCh:
				return
			default:
			}
			tb.micStreamSeq++
			if tb.micStreamSeq > 60000 {
				t1 := tb.nextTag()
				_ = tb.exchange(opMicStop, 0, 0, 0, t1, lr96[:], true, 6000)
				t2 := tb.nextTag()
				if err := tb.exchange(opMicStart, 0, 0, 0, t2, lr96[:], true, 6000); err != nil {
					tb.micMu.Lock()
					tb.micErr = err
					tb.micMu.Unlock()
					return
				}
				tb.micStreamSeq = 1
				warmup = 28
			}
			t3 := tb.nextTag()
			if err := tb.exchange(opMicRead, 0, tb.micStreamSeq, 0, t3, tb.pkt[:], true, 13000); err != nil {
				tb.micMu.Lock()
				tb.micErr = err
				tb.micMu.Unlock()
				return
			}
			if tb.pkt[0] != 'U' || tb.pkt[1] != 'F' || tb.pkt[2] != 'M' || tb.pkt[3] != '1' {
				tb.micMu.Lock()
				tb.micErr = fmt.Errorf("bad UFM1 magic: %x", tb.pkt[:16])
				tb.micMu.Unlock()
				return
			}
			if st := binary.LittleEndian.Uint32(tb.pkt[8:12]); st != 0 {
				t4 := tb.nextTag()
				_ = tb.exchange(opMicStop, 0, 0, 0, t4, lr96[:], true, 6000)
				t5 := tb.nextTag()
				if err := tb.exchange(opMicStart, 0, 0, 0, t5, lr96[:], true, 6000); err != nil {
					tb.micMu.Lock()
					tb.micErr = fmt.Errorf("mic_bg recover failed: %w", err)
					tb.micMu.Unlock()
					return
				}
				tb.micStreamSeq = 0
				warmup = 28
				raw = raw[:0]
				continue
			}
			evtPend := (tb.pkt[28] & 1) != 0
			if jv := int(tb.pkt[29]); jv >= 1 && jv <= 5 {
				tb.vol = jv
			}
			if evtPend {
				tb.micMu.Lock()
				tb.micEvtPend = true
				tb.micMu.Unlock()
			}
			btns := binary.LittleEndian.Uint32(tb.pkt[24:28])
			if b, h := tb.stepButton(btns); b != "none" {
				tb.micMu.Lock()
				if tb.micBtn == "none" {
					tb.micBtn = b
					tb.micHeld = h
				}
				tb.micMu.Unlock()
			}
			if warmup > 0 {
				warmup--
				continue
			}
			for k := 0; k < micSamplesPkt; k++ {
				raw = append(raw, int16(binary.LittleEndian.Uint16(tb.pkt[64+2*k:])))
			}
			if len(raw) >= 9*micSamplesPkt {
				pcm := samplesToPCM16Bytes(resample19k5To16k(raw, micSampleRate))
				raw = raw[:0]
				tb.micMu.Lock()
				tb.micPCM = append(tb.micPCM, pcm...)
				if len(tb.micPCM) > 64000 { // cap 2.0 s ring buffer
					tb.micPCM = append(tb.micPCM[:0], tb.micPCM[len(tb.micPCM)-32000:]...)
				}
				tb.micMu.Unlock()
			}
		}
	}(tb.micStopCh, tb.micDoneCh)
	return nil
}

func (tb *timebox) micClose() error {
	if !tb.micStreamOpen {
		return nil
	}
	close(tb.micStopCh)
	<-tb.micDoneCh
	tb.micStreamOpen = false
	tb.micStreamSeq = 0
	tag := tb.nextTag()
	var r96 [96]byte
	return tb.exchange(opMicStop, 0, 0, 0, tag, r96[:], true, 6000)
}

func (tb *timebox) micReadChunk(nPkts int, stopCh <-chan os.Signal) ([]byte, string, bool, bool, error) {
	if !tb.micStreamOpen {
		if err := tb.micOpen(); err != nil {
			return nil, "none", false, false, err
		}
	}
	wantBytes := nPkts * 368 // ~9*368 = ~3312 B (~103 ms @ 16 kHz)
	if wantBytes < 1600 {
		wantBytes = 3200
	}
	deadline := time.Now().Add(110 * time.Millisecond)
	for {
		select {
		case <-stopCh:
			return nil, "power", true, true, nil
		default:
		}
		tb.micMu.Lock()
		err := tb.micErr
		btn := tb.micBtn
		held := tb.micHeld
		evtPend := tb.micEvtPend
		avail := len(tb.micPCM)
		if err != nil {
			tb.micMu.Unlock()
			_ = tb.micClose()
			return nil, "none", false, evtPend, err
		}
		if evtPend || btn != "none" || avail >= wantBytes || time.Now().After(deadline) {
			out := make([]byte, avail)
			copy(out, tb.micPCM)
			tb.micPCM = tb.micPCM[:0]
			tb.micBtn = "none"
			tb.micHeld = false
			tb.micEvtPend = false
			tb.micMu.Unlock()
			return out, btn, held, evtPend, nil
		}
		tb.micMu.Unlock()
		time.Sleep(15 * time.Millisecond)
	}
}

// Binary framed RPC over stdin/stdout:
//
//	[uint32 LE hdrLen][hdrLen JSON][uint32 LE payloadLen][payload]
func readRPC(r io.Reader) (map[string]any, []byte, error) {
	var lb [4]byte
	if _, err := io.ReadFull(r, lb[:]); err != nil {
		return nil, nil, err
	}
	hn := binary.LittleEndian.Uint32(lb[:])
	if hn > 65536 {
		return nil, nil, errors.New("RPC header too large")
	}
	hb := make([]byte, hn)
	if _, err := io.ReadFull(r, hb); err != nil {
		return nil, nil, err
	}
	var hdr map[string]any
	if err := json.Unmarshal(hb, &hdr); err != nil {
		return nil, nil, err
	}
	if _, err := io.ReadFull(r, lb[:]); err != nil {
		return nil, nil, err
	}
	pn := binary.LittleEndian.Uint32(lb[:])
	if pn > 4*1024*1024 {
		return nil, nil, errors.New("RPC payload too large")
	}
	var payload []byte
	if pn > 0 {
		payload = make([]byte, pn)
		if _, err := io.ReadFull(r, payload); err != nil {
			return nil, nil, err
		}
	}
	return hdr, payload, nil
}

func writeRPC(w *bufio.Writer, hdr map[string]any, payload []byte) error {
	hb, err := json.Marshal(hdr)
	if err != nil {
		return err
	}
	var lb [4]byte
	binary.LittleEndian.PutUint32(lb[:], uint32(len(hb)))
	if _, err := w.Write(lb[:]); err != nil {
		return err
	}
	if _, err := w.Write(hb); err != nil {
		return err
	}
	binary.LittleEndian.PutUint32(lb[:], uint32(len(payload)))
	if _, err := w.Write(lb[:]); err != nil {
		return err
	}
	if len(payload) > 0 {
		if _, err := w.Write(payload); err != nil {
			return err
		}
	}
	return w.Flush()
}

func intField(m map[string]any, key string, def int) int {
	if v, ok := m[key].(float64); ok {
		return int(v)
	}
	return def
}

func strField(m map[string]any, key, def string) string {
	if v, ok := m[key].(string); ok {
		return v
	}
	return def
}

func loadRAMBlock(disk *os.File, name string, addr uint32, data []byte) {
	if len(data) != 4096 {
		panic(fmt.Sprintf("bad %s size %d", name, len(data)))
	}
	wr := []byte{0xf1, 0x3f, 0, 0, 0, byte(addr), byte(addr >> 8), byte(addr >> 16), byte(addr >> 24), 0x00, 0x10, 0x00, 0x00, 0x68, 0, 0}
	rd := []byte{0xf1, 0x7f, 0, 0, 0, byte(addr), byte(addr >> 8), byte(addr >> 16), byte(addr >> 24), 0x00, 0x10, 0x00, 0x00, 0, 0, 0}
	if e := sendSG(disk, wr, bytes.Clone(data), -2); e != nil {
		panic(fmt.Errorf("%s write failed: %w", name, e))
	}
	got := make([]byte, 4096)
	if e := sendSG(disk, rd, got, -3); e != nil {
		panic(fmt.Errorf("%s readback failed: %w", name, e))
	}
	if !bytes.Equal(got, data) {
		first := -1
		for i := range data {
			if got[i] != data[i] {
				first = i
				break
			}
		}
		panic(fmt.Sprintf("bad %s RAM readback at off=0x%x (addr=0x%x): got=%x want=%x", name, first, addr+uint32(first), got[first:min(first+16, len(got))], data[first:min(first+16, len(data))]))
	}
	fmt.Fprintf(os.Stderr, "%s RAM block @ 0x%x verified.\n", name, addr)
}

func (tb *timebox) fmCommand(subop byte, arg uint16) map[string]any {
	tag := tb.nextTag()
	var r96 [96]byte
	if e := tb.exchange(opFM, subop, arg, 0, tag, r96[:], true, 12000); e != nil {
		return map[string]any{"ok": false, "err": e.Error()}
	}
	st := binary.LittleEndian.Uint32(r96[8:12])
	vol := binary.LittleEndian.Uint32(r96[20:24])
	muted := binary.LittleEndian.Uint32(r96[24:28])
	reg3 := binary.LittleEndian.Uint32(r96[28:32])
	r5c := binary.LittleEndian.Uint32(r96[32:36])
	raw := r96[12:18]
	stc := (raw[0] & 0x40) != 0
	sf := (raw[0] & 0x20) != 0
	stereo := (raw[0] & 0x04) != 0
	rchan := int(raw[0]&0x03)<<8 | int(raw[1])
	rssi := int(raw[2] >> 1)
	fmTrue := (raw[2] & 0x01) != 0 // register 0x0B, bit 8
	freq10 := 870 + rchan
	return map[string]any{
		"ok": st == 0, "status": st, "magic": string(r96[:4]),
		"vol": vol, "muted": muted == 1, "reg3": fmt.Sprintf("0x%04x", reg3),
		"line_gain": (binary.LittleEndian.Uint32(r96[36:40]) >> 13) & 15, "reg5c": fmt.Sprintf("0x%08x", r5c),
		"stc": stc, "sf": sf, "stereo": stereo, "fm_true": fmTrue,
		"rssi": rssi, "freq_100khz": freq10,
		"raw": fmt.Sprintf("%x", raw),
	}
}

type ct01Event struct {
	Type  uint8  `json:"type"`
	Mode  uint8  `json:"mode"`
	Param uint16 `json:"param"`
	TsMs  uint32 `json:"ts_ms"`
}

func parseCT01(raw []byte, wantTag uint32) (map[string]any, error) {
	if len(raw) < 96 || string(raw[:4]) != "CT01" {
		return nil, fmt.Errorf("bad CT01 magic %x", raw[:min(16, len(raw))])
	}
	te := binary.LittleEndian.Uint32(raw[4:8])
	if wantTag != 0 && te != wantTag {
		return nil, fmt.Errorf("CT01 tag mismatch: got %d want %d", te, wantTag)
	}
	ecnt := int(raw[40])
	if ecnt > 6 {
		ecnt = 6
	}
	events := make([]ct01Event, 0, ecnt)
	for i := 0; i < ecnt; i++ {
		off := 48 + i*8
		events = append(events, ct01Event{
			Type:  raw[off],
			Mode:  raw[off+1],
			Param: binary.LittleEndian.Uint16(raw[off+2 : off+4]),
			TsMs:  binary.LittleEndian.Uint32(raw[off+4 : off+8]),
		})
	}
	return map[string]any{
		"ok":              true,
		"magic":           "CT01",
		"seq":             binary.LittleEndian.Uint32(raw[8:12]),
		"mode":            int(raw[12]),
		"fm_level":        int(raw[13]),
		"fm_muted":        raw[14] != 0,
		"fm_last_preset":  raw[15] != 0,
		"freq_100khz":     int(binary.LittleEndian.Uint16(raw[16:18])),
		"rssi":            int(binary.LittleEndian.Uint16(raw[18:20])),
		"scan_count":      binary.LittleEndian.Uint32(raw[20:24]),
		"max_scan_gap_ms": binary.LittleEndian.Uint32(raw[24:28]),
		"evt_overflow":    binary.LittleEndian.Uint32(raw[28:32]),
		"key_actions":     binary.LittleEndian.Uint32(raw[32:36]),
		"stable_mask":     int(binary.LittleEndian.Uint16(raw[36:38])),
		"clk_hour":        int(raw[38]),
		"clk_min":         int(raw[39]),
		"overlay_kind":    int(raw[41]),
		"media_vol":       int(raw[42]),
		"menu_level":      int(raw[43]),
		"menu_cat":        int(raw[44]),
		"bright_idx":      int(raw[45]),
		"color_idx":       int(raw[46]),
		"ui_icon":         int(raw[47] & 0x0f),
		"marquee_active":  int(raw[47] >> 4),
		"events":          events,
	}, nil
}

func (tb *timebox) ctrlCommand(subop byte, arg uint16) map[string]any {
	tag := tb.nextTag()
	var r96 [96]byte
	if e := tb.exchange(opCtrl, subop, arg, 0, tag, r96[:], true, 12000); e != nil {
		return map[string]any{"ok": false, "err": e.Error()}
	}
	res, err := parseCT01(r96[:], tag)
	if err != nil {
		return map[string]any{"ok": false, "err": err.Error()}
	}
	if jv, ok := res["media_vol"].(int); ok && jv >= 1 && jv <= 5 {
		tb.vol = jv
	}
	return res
}

func (tb *timebox) sendText(text string, r, g, b byte, stepMs uint16, flags byte) error {
	var buf [512]byte
	copy(buf[:511], text)
	arg := uint16(g) | (uint16(b) << 8)
	_ = tb.nextTag()
	return tb.exchange(opText, r, stepMs, arg, uint32(flags), buf[:], false, 6000)
}

func uiIconCode(name string) uint16 {
	switch name {
	case "clock", "idle":
		return 0
	case "listen":
		return 1
	case "think":
		return 2
	case "speak":
		return 3
	case "check":
		return 4
	case "blank":
		return 5
	case "dynamic":
		return 6
	default:
		return 0
	}
}

func runRPC(tb *timebox, stopCh <-chan os.Signal) error {
	go func() {
		if _, ok := <-stopCh; ok {
			tb.close()
			os.Exit(0)
		}
	}()
	r := bufio.NewReader(os.Stdin)
	w := bufio.NewWriter(os.Stdout)
	for {
		hdr, payload, err := readRPC(r)
		if err != nil {
			if errors.Is(err, io.EOF) {
				_ = tb.micClose()
				snap := tb.ctrlCommand(0, 0)
				if m, _ := snap["mode"].(int); m != 1 && m != 6 {
					_ = tb.ctrlCommand(5, 0) // UI_CLOCK
				}
				return nil
			}
			return err
		}
		cmd := strField(hdr, "cmd", "")
		// Ensure continuous TimeBox mic stream is paused before any speaker/FM/status command
		if tb.micStreamOpen && cmd != "mic_chunk" && cmd != "mic_open" && cmd != "mic_close" && cmd != "ctrl" && cmd != "scroll" {
			_ = tb.micClose()
		}
		switch cmd {
		case "mic_open":
			if e := tb.micOpen(); e != nil {
				_ = writeRPC(w, map[string]any{"ok": false, "err": e.Error()}, nil)
			} else {
				_ = writeRPC(w, map[string]any{"ok": true}, nil)
			}
		case "mic_close":
			if e := tb.micClose(); e != nil {
				_ = writeRPC(w, map[string]any{"ok": false, "err": e.Error()}, nil)
			} else {
				_ = writeRPC(w, map[string]any{"ok": true}, nil)
			}
		case "mic_chunk":
			np := intField(hdr, "packets", 9)
			pcm, btn, held, evtPend, e := tb.micReadChunk(np, stopCh)
			if e != nil {
				_ = writeRPC(w, map[string]any{"ok": false, "err": e.Error()}, nil)
			} else {
				_ = writeRPC(w, map[string]any{"ok": true, "button": btn, "held": held, "event_pending": evtPend, "media_vol": tb.vol, "samples": len(pcm) / 2}, pcm)
			}
		case "ctrl":
			subop := byte(intField(hdr, "subop", 0))
			arg := uint16(intField(hdr, "arg", 0))
			_ = writeRPC(w, tb.ctrlCommand(subop, arg), nil)
		case "status":
			st, e := tb.status()
			if e != nil {
				_ = writeRPC(w, map[string]any{"ok": false, "err": e.Error()}, nil)
				continue
			}
			_ = writeRPC(w, map[string]any{
				"ok": true, "mode": st.Mode, "buttons": st.Buttons,
				"led_frames": st.LEDFrames, "mic_turns": st.MicTurns, "spk_turns": st.SpkTurns,
				"last_err": st.LastErr, "shared_buf": fmt.Sprintf("0x%x", st.SharedBuf),
				"vol": tb.vol, "bright": int(tb.bright),
			}, nil)
		case "set_icon":
			name := strField(hdr, "name", "clock")
			_ = writeRPC(w, tb.ctrlCommand(5, uiIconCode(name)), nil)
		case "set_clock":
			hr := intField(hdr, "hour", 0)
			mn := intField(hdr, "minute", 0)
			arg := uint16((hr & 0xFF) | ((mn & 0xFF) << 8))
			_ = writeRPC(w, tb.ctrlCommand(4, arg), nil)
		case "scroll":
			txt := strField(hdr, "text", "")
			cr := byte(intField(hdr, "r", 0))
			cg := byte(intField(hdr, "g", 10))
			cb := byte(intField(hdr, "b", 6))
			stepMs := uint16(intField(hdr, "delay_ms", 75))
			var flags byte
			if lp, ok := hdr["loop"].(bool); ok && lp {
				flags = 1
			}
			if e := tb.sendText(txt, cr, cg, cb, stepMs, flags); e != nil {
				_ = writeRPC(w, map[string]any{"ok": false, "err": e.Error()}, nil)
			} else {
				_ = writeRPC(w, map[string]any{"ok": true}, nil)
			}
		case "capture":
			useVAD := true
			if v, ok := hdr["vad"].(bool); ok {
				useVAD = v
			}
			maxPkts := intField(hdr, "max_packets", 860)
			_ = tb.ctrlCommand(5, 1) // UI_LISTEN
			raw, stats, e := tb.captureMic(maxPkts, useVAD)
			if e != nil {
				_ = writeRPC(w, map[string]any{"ok": false, "err": e.Error()}, nil)
				continue
			}
			out := samplesToPCM16Bytes(resample19k5To16k(raw, micSampleRate))
			_ = writeRPC(w, map[string]any{
				"ok": true, "reason": stats.Reason, "packets": stats.Packets,
				"samples": len(out) / 2, "peak_l2": stats.PeakL2, "peak_sw": stats.PeakSW,
				"rate_hz": stats.RateHz, "rms": stats.RMS, "peak": stats.Peak,
			}, out)
		case "bleep":
			sp11, e := tb.playBleep()
			if e != nil {
				_ = writeRPC(w, map[string]any{"ok": false, "err": e.Error()}, nil)
			} else {
				_ = writeRPC(w, map[string]any{"ok": true, "sp11": formatSP11(sp11), "vol": tb.vol}, nil)
			}
		case "fm":
			subop := byte(intField(hdr, "subop", 0))
			arg := uint16(intField(hdr, "arg", 0))
			_ = writeRPC(w, tb.fmCommand(subop, arg), nil)
		case "play":
			chime := false
			if v, ok := hdr["chime"].(bool); ok {
				chime = v
			}
			chimeRate := intField(hdr, "rate", sp11InputRate)
			_ = tb.ctrlCommand(5, 3) // UI_SPEAK
			sp11, e := tb.playPCMWithRate(payload, chime, chimeRate)
			if e != nil {
				_ = writeRPC(w, map[string]any{"ok": false, "err": e.Error()}, nil)
			} else {
				_ = writeRPC(w, map[string]any{"ok": true, "sp11": formatSP11(sp11), "vol": tb.vol}, nil)
			}
		case "set_frame":
			// Dynamic frames: enter MODE_DYNAMIC so CT01 won't overwrite it.
			if len(payload) != 512 {
				_ = writeRPC(w, map[string]any{"ok": false, "err": "frame must be 512 bytes"}, nil)
				continue
			}
			if _, hasB := hdr["bright"]; hasB {
				bv := intField(hdr, "bright", int(tb.bright))
				if bv < 0 {
					bv = 0
				} else if bv > 100 {
					bv = 100
				}
				tb.bright = byte(bv)
			}
			_ = tb.ctrlCommand(5, 6) // MODE_DYNAMIC
			if e := tb.sendFrame(payload); e != nil {
				_ = writeRPC(w, map[string]any{"ok": false, "err": e.Error()}, nil)
			} else {
				_ = writeRPC(w, map[string]any{"ok": true, "bright": int(tb.bright)}, nil)
			}
		case "set_vol":
			nv := intField(hdr, "vol", tb.vol)
			if nv < 1 {
				nv = 1
			} else if nv > 5 {
				nv = 5
			}
			_ = writeRPC(w, tb.ctrlCommand(7, uint16(nv)), nil)
		case "quit":
			_ = tb.micClose()
			snap := tb.ctrlCommand(0, 0)
			if m, _ := snap["mode"].(int); m != 1 && m != 6 {
				_ = tb.ctrlCommand(5, 0) // UI_CLOCK (leave 24h Clock / FM / Standby intact!)
			}
			_ = writeRPC(w, map[string]any{"ok": true}, nil)
			return nil
		default:
			_ = writeRPC(w, map[string]any{"ok": false, "err": "unknown cmd: " + cmd}, nil)
		}
	}
}

func main() {
	if len(helper) != 51596 || len(fmExt) != 4096 || len(ctrlExt) != 8192 || len(trace) != 432 {
		panic("embedded image size mismatch")
	}
	if runtime.GOOS != "linux" || runtime.GOARCH != "arm" || os.Getenv("TIMEBOX_PORT") != "1-1" {
		panic("expected TIMEBOX_PORT=1-1 on Linux ARMv7 host")
	}
	if len(os.Args) != 3 || (os.Args[1] != "--require-cold" && os.Args[1] != "--attach") || os.Args[2] != "--rpc" {
		fmt.Fprintln(os.Stderr, "usage: timebox (--require-cold | --attach) --rpc")
		os.Exit(2)
	}
	cold := os.Args[1] == "--require-cold"
	tb, err := openTimeBox(cold)
	if err != nil {
		panic(err)
	}
	defer tb.close()

	stopCh := make(chan os.Signal, 1)
	signal.Notify(stopCh, syscall.SIGINT, syscall.SIGTERM)

	err = runRPC(tb, stopCh)
	if err != nil {
		panic(err)
	}
}
