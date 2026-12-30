package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"testing"
)

func TestFrames(t *testing.T) {
	if !pinned() {
		t.Fatal("pins")
	}
	for fault := 0; fault <= 9; fault++ {
		n := 0
		c := channel{io: func(ep int, b []byte) error {
			n++
			if n == fault {
				return errors.New("simulated failure")
			}
			switch n {
			case 1:
				if ep != 3 || len(b) != 31 || !bytes.Equal(b[15:], []byte{241, 226, 82, 79, 255, 127, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}) || binary.LittleEndian.Uint32(b[8:]) != 272 || b[12] != 128 || b[13] != 0 || b[14] != 16 {
					t.Fatal("command")
				}
			case 2:
				if ep != 130 || len(b) != 272 {
					t.Fatal("data")
				}
				copy(b, []byte{'T', 'B', 'R', '1', 0, 255, 127, 0, 200, 64, 23, 0, 0, 1, 0, 0})
				if fault >= 4 && fault <= 7 {
					b[(fault-4)*4]++
				}
			case 3:
				if ep != 130 || len(b) != 13 {
					t.Fatal("status")
				}
				copy(b, "USBS")
				b[4] = 1
				if fault == 8 {
					b[4]++
				}
				if fault == 9 {
					b[8]++
				}
			default:
				t.Fatal("unexpected transfer")
			}
			return nil
		}}
		for _, p := range []int{-1, 32768} {
			if _, e := c.read(p); e == nil || n != 0 {
				t.Fatal("range")
			}
		}
		_, e := c.read(32767)
		if (e == nil) != (fault == 0) {
			t.Fatal(fault, e)
		}
	}
}
func TestCollect(t *testing.T) {
	for bad := 0; bad < 6; bad++ {
		count := 0
		a, b, e := collect(func(p int) ([]byte, error) {
			count++
			x := make([]byte, 256)
			if bad == 1 {
				return x, nil
			}
			if bad == 2 && count == 28 {
				return nil, errors.New("fault")
			}
			if bad == 3 {
				p = p % 16384
			}
			if bad == 4 && count == 36000 {
				p++
			}
			if bad == 5 && count == 6000 {
				return x[:128], nil
			}
			binary.LittleEndian.PutUint32(x, uint32(p))
			return x, nil
		})
		if bad == 0 {
			if e != nil || len(a) != size || !bytes.Equal(a, b) || count != 65536+46 {
				t.Fatal("collection", e)
			}
			for p := 0; p < pages; p++ {
				if int(binary.LittleEndian.Uint32(a[p*256:])) != p {
					t.Fatal("offset", p)
				}
			}
		} else if e == nil || a != nil || b != nil {
			t.Fatal("accepted bad data", bad)
		}
	}
}
