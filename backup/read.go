package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
)

const pages = 32768
const pageSize = 256
const size = pages * pageSize

type readFunc func(int) ([]byte, error)
type channel struct {
	tag uint32
	io  func(int, []byte) error
}

func (c *channel) read(p int) ([]byte, error) {
	if p < 0 || p >= pages {
		return nil, errors.New("page range")
	}
	c.tag++
	b := make([]byte, 31)
	copy(b, "USBC")
	binary.LittleEndian.PutUint32(b[4:], c.tag)
	binary.LittleEndian.PutUint32(b[8:], 272)
	b[12] = 128
	b[14] = 16
	copy(b[15:], []byte{0xf1, 0xe2, 0x52, 0x4f, byte(p), byte(p >> 8)})
	if e := c.io(3, b); e != nil {
		return nil, fmt.Errorf("read request: %w", e)
	}
	data := make([]byte, 272)
	if e := c.io(0x82, data); e != nil {
		return nil, fmt.Errorf("read response: %w", e)
	}
	status := make([]byte, 13)
	if e := c.io(0x82, status); e != nil {
		return nil, fmt.Errorf("read status: %w", e)
	}
	if string(status[:4]) != "USBS" || binary.LittleEndian.Uint32(status[4:]) != c.tag || !bytes.Equal(status[8:], make([]byte, 5)) {
		return nil, errors.New("bad status, tag or partial response")
	}
	if string(data[:4]) != "TBR1" || binary.LittleEndian.Uint32(data[4:]) != uint32(p*pageSize) || binary.LittleEndian.Uint32(data[8:]) != 0x1740c8 || binary.LittleEndian.Uint32(data[12:]) != 256 {
		return nil, errors.New("bad signature, echoed address, ID or length")
	}
	return data[16:], nil
}
func collect(read readFunc) ([]byte, []byte, error) {
	samples := []int{0, 1, 2, 15, 16, 128, 255, 256, 257, 511, 1024, 2048, 4096, 8192, 12288, 16383, 16384, 20480, 24576, 28672, 32512, 32766, 32767}
	saved := map[int][]byte{}
	unique := map[[32]byte]bool{}
	for _, p := range samples {
		x, e := read(p)
		if e != nil {
			return nil, nil, fmt.Errorf("pilot page %d: %w", p, e)
		}
		if len(x) != pageSize {
			return nil, nil, errors.New("short page")
		}
		saved[p] = bytes.Clone(x)
		unique[sha256.Sum256(x)] = true
	}
	for j := len(samples) - 1; j >= 0; j-- {
		p := samples[j]
		x, e := read(p)
		if e != nil || !bytes.Equal(x, saved[p]) {
			return nil, nil, fmt.Errorf("pilot repeat failed at page %d", p)
		}
	}
	if len(unique) < 5 {
		return nil, nil, errors.New("insufficient pilot variation")
	}
	fmt.Fprintln(os.Stderr, "Pilot passed:", len(samples), "pages matched twice,", len(unique), "unique")
	a, b := make([]byte, size), make([]byte, size)
	for pass, buf := range [][]byte{a, b} {
		for i := 0; i < pages; i++ {
			p := i
			if pass == 1 {
				p = pages - 1 - i
			}
			x, e := read(p)
			if e != nil {
				return nil, nil, fmt.Errorf("pass %d page %d: %w", pass+1, p, e)
			}
			if len(x) != pageSize {
				return nil, nil, errors.New("short page")
			}
			if prev, ok := saved[p]; ok && !bytes.Equal(x, prev) {
				return nil, nil, fmt.Errorf("pilot mismatch page %d", p)
			}
			off := p * pageSize
			copy(buf[off:], x)
			if pass == 1 && !bytes.Equal(a[off:off+pageSize], x) {
				return nil, nil, fmt.Errorf("pass mismatch page %d", p)
			}
			if (i+1)%4096 == 0 {
				fmt.Fprintln(os.Stderr, "Pass", pass+1, "pages", i+1)
			}
		}
	}
	if !bytes.Equal(a, b) || bytes.Equal(a[:size/2], a[size/2:]) {
		return nil, nil, errors.New("mismatch or duplicated halves")
	}
	return a, b, nil
}
