package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// All paths come from the kernel. Tests substitute a private sysfs tree.
type system struct {
	usb, blocks, dev, mounts, storage string
}

var linux = system{
	usb: "/sys/bus/usb/devices", blocks: "/sys/block", dev: "/dev",
	mounts: "/proc/self/mountinfo", storage: "/sys/bus/usb/drivers/usb-storage",
}

const (
	bootPID   = "038e"
	helperPID = "e101"
)

type target struct {
	route, pid, usbNode, usbID, disk, diskID string
}

func (d target) iface() string { return d.route + ":1.0" }

func attr(dir, key string) string {
	b, _ := os.ReadFile(filepath.Join(dir, key))
	return strings.TrimSpace(string(b))
}

func (s system) driver(d target) string {
	path, _ := filepath.EvalSymlinks(filepath.Join(s.usb, d.iface(), "driver"))
	return path
}

var pending = errors.New("waiting for enumeration")

// Match only the two known IDs. Never choose the first of several candidates.
func (s system) find() (target, error) {
	var d target
	entries, err := os.ReadDir(s.usb)
	if err != nil {
		return d, err
	}
	for _, entry := range entries {
		route := entry.Name()
		if strings.Contains(route, ":") || !strings.Contains(route, "-") {
			continue
		}
		path := filepath.Join(s.usb, route)
		if attr(path, "idVendor") != "04d6" {
			continue
		}
		pid := attr(path, "idProduct")
		if pid != bootPID && pid != helperPID {
			continue
		}
		if d.route != "" {
			return target{}, fmt.Errorf("multiple matching USB devices (%s and %s), connect only one TimeBox", d.route, route)
		}
		d.route, d.pid = route, pid
	}
	if d.route == "" {
		return d, fmt.Errorf("%w: no TimeBox USB loader or helper", pending)
	}
	path := filepath.Join(s.usb, d.route)
	bus, err := strconv.Atoi(attr(path, "busnum"))
	num, e := strconv.Atoi(attr(path, "devnum"))
	if err != nil || e != nil || bus < 1 || num < 2 || num > 127 || !strings.HasPrefix(d.route, strconv.Itoa(bus)+"-") {
		return d, fmt.Errorf("%w: invalid bus or device number on %s", pending, d.route)
	}
	d.usbID = attr(path, "dev")
	if d.usbID != fmt.Sprintf("189:%d", (bus-1)*128+num-1) {
		return d, fmt.Errorf("%w: USB node mismatch", pending)
	}
	d.usbNode = filepath.Join(s.dev, "bus/usb", fmt.Sprintf("%03d/%03d", bus, num))
	return d, nil
}

func (s system) inspect(d target) (target, error) {
	path := filepath.Join(s.usb, d.route)
	intf := filepath.Join(s.usb, d.iface())
	want := "03"
	if d.pid == helperPID {
		want = "02"
	}
	if attr(path, "bcdDevice") != "0100" || attr(path, "bConfigurationValue") != "1" ||
		attr(intf, "bInterfaceClass") != "08" || attr(intf, "bInterfaceSubClass") != "06" ||
		attr(intf, "bInterfaceProtocol") != "50" || attr(intf, "bNumEndpoints") != want ||
		s.driver(d) != s.storage {
		return d, fmt.Errorf("%w: %s needs the expected USB storage interface and usb-storage driver", pending, d.route)
	}
	real, err := filepath.EvalSymlinks(intf)
	if err != nil {
		return d, err
	}
	entries, err := os.ReadDir(s.blocks)
	if err != nil {
		return d, err
	}
	// Match by USB ancestry and LUN, never by enumeration order or disk name.
	for _, entry := range entries {
		b := filepath.Join(s.blocks, entry.Name())
		parent, err := filepath.EvalSymlinks(filepath.Join(b, "device"))
		if err != nil || !strings.HasPrefix(parent, real+"/") {
			continue
		}
		id := attr(b, "dev")
		if id == "" || attr(b, "size") != "0" {
			return d, fmt.Errorf("refusing media or unknown size on %s", entry.Name())
		}
		if err := s.unused(b, id); err != nil {
			return d, err
		}
		if !strings.HasSuffix(parent, ":0") {
			continue
		}
		if d.disk != "" {
			return d, errors.New("ambiguous LUN 0")
		}
		if d.pid == bootPID && (attr(parent, "vendor") != "FDISK" || attr(parent, "model") != "UNIVERSAL" || attr(parent, "rev") != "6168") {
			return d, errors.New("wrong SCSI inquiry signature")
		}
		d.disk, d.diskID = filepath.Join(s.dev, entry.Name()), id
	}
	if d.disk == "" {
		return d, fmt.Errorf("%w: no empty LUN 0 on %s", pending, d.route)
	}
	return d, nil
}

func (s system) unused(block, id string) error {
	data, err := os.ReadFile(s.mounts)
	if err != nil {
		return err
	}
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 3 {
			return errors.New("cannot verify mount table")
		}
		if fields[2] == id {
			return fmt.Errorf("device %s is mounted", id)
		}
	}
	holders, err := os.ReadDir(filepath.Join(block, "holders"))
	if err != nil {
		return err
	}
	if len(holders) > 0 {
		return fmt.Errorf("device %s has holders", id)
	}
	children, err := os.ReadDir(block)
	if err != nil {
		return err
	}
	for _, child := range children {
		if child.IsDir() && attr(filepath.Join(block, child.Name()), "partition") != "" {
			return fmt.Errorf("device %s has partitions", id)
		}
	}
	return nil
}

func (s system) probe(pid, route string) (target, error) {
	d, err := s.find()
	if d.route != "" && route != "" && d.route != route {
		return d, errors.New("TimeBox moved to another USB port")
	}
	if err != nil {
		return d, err
	}
	if pid == bootPID && d.pid != bootPID {
		return d, errors.New("already in e101 mode, enter fresh 04d6:038e loader mode")
	}
	if pid != "" && d.pid != pid {
		return d, fmt.Errorf("%w: expected 04d6:%s", pending, pid)
	}
	return s.inspect(d)
}

func (s system) wait(pid, route string) (target, error) {
	deadline := time.Now().Add(22 * time.Second)
	for {
		d, err := s.probe(pid, route)
		if route == "" {
			route = d.route
		}
		if !errors.Is(err, pending) || time.Now().After(deadline) {
			return d, err
		}
		time.Sleep(200 * time.Millisecond)
	}
}

func (s system) recheck(d target) error {
	current, err := s.probe(d.pid, d.route)
	if err != nil {
		return err
	}
	if current != d {
		return errors.New("device identity changed during access")
	}
	return nil
}

// Linux new_encode_dev: minor numbers above 255 have bits in the high word.
func deviceID(rdev uint64) string {
	return fmt.Sprintf("%d:%d", (rdev>>8)&0xfff, (rdev&0xff)|((rdev>>12)&0xfff00))
}

func openNode(path, id string, kind uint32, flags int) (*os.File, error) {
	f, err := os.OpenFile(path, flags|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	var st syscall.Stat_t
	if syscall.Fstat(int(f.Fd()), &st) != nil || uint32(st.Mode)&syscall.S_IFMT != kind || deviceID(uint64(st.Rdev)) != id {
		f.Close()
		return nil, fmt.Errorf("%s does not match sysfs device %s", path, id)
	}
	return f, nil
}

func (s system) openDisk(d target) (*os.File, error) {
	if err := s.recheck(d); err != nil {
		return nil, err
	}
	f, err := openNode(d.disk, d.diskID, syscall.S_IFBLK, os.O_RDONLY)
	if err != nil {
		return nil, err
	}
	if err = s.recheck(d); err != nil {
		f.Close()
		return nil, err
	}
	return f, nil
}
