package main

import (
	"encoding/binary"
	"math"
	"testing"
	"time"
)

func TestResampleAndDC(t *testing.T) {
	const n = 19531
	in := make([]int16, n)
	for i := 0; i < n; i++ {
		in[i] = int16(1200 + 2000.0*math.Sin(2*math.Pi*440*float64(i)/micSampleRate))
	}
	out := resample19k5To16k(in, micSampleRate)
	if len(out) < 15990 || len(out) > 16010 {
		t.Fatalf("unexpected resampled length %d", len(out))
	}
	var sum float64
	for _, s := range out[500 : len(out)-500] {
		sum += float64(s)
	}
	mean := sum / float64(len(out)-1000)
	if math.Abs(mean) > 40 {
		t.Fatalf("DC offset not removed: mean=%.1f", mean)
	}
}

func TestVAD(t *testing.T) {
	var v vadTracker
	// Silence timeout
	for i := 0; i < 60; i++ {
		r := v.pushFrame(25)
		if r == vadNoSpeechTimeout {
			goto gotTimeout
		}
	}
	t.Fatal("expected vadNoSpeechTimeout")
gotTimeout:
	// Speech onset + trailing silence
	var v2 vadTracker
	for i := 0; i < 6; i++ {
		if r := v2.pushFrame(25); r != vadContinue {
			t.Fatalf("unexpected early trigger %v", r)
		}
	}
	for i := 0; i < 10; i++ {
		if r := v2.pushFrame(250); r != vadContinue {
			t.Fatalf("unexpected stop during speech %v", r)
		}
	}
	ended := false
	for i := 0; i < 15; i++ {
		if v2.pushFrame(25) == vadSpeechEnd {
			ended = true
			break
		}
	}
	if !ended {
		t.Fatal("expected vadSpeechEnd")
	}
}

func TestEncodeSP11Volumes(t *testing.T) {
	raw := make([]byte, 3200)
	for i := 0; i < 1600; i++ {
		s := int16(10000.0 * math.Sin(2*math.Pi*440*float64(i)/16000))
		binary.LittleEndian.PutUint16(raw[2*i:], uint16(s))
	}
	want := []struct {
		vol  int
		hp   byte
		peak int
	}{
		{1, 1, 280},
		{2, 1, 550},
		{3, 1, 1008},
		{4, 2, 760},
		{5, 2, 1008},
	}
	for _, w := range want {
		pcm, hp, err := encodeSP11(raw, w.vol)
		if err != nil {
			t.Fatalf("vol %d error: %v", w.vol, err)
		}
		if hp != w.hp || len(pcm)%1024 != 0 {
			t.Fatalf("vol %d bad hp=%d len=%d", w.vol, hp, len(pcm))
		}
		mx := 0
		for i := 0; i < len(pcm); i += 2 {
			v := int(int16(binary.LittleEndian.Uint16(pcm[i:])))
			if v < 0 {
				v = -v
			}
			if v > mx {
				mx = v
			}
		}
		if mx > w.peak || mx < w.peak-2 {
			t.Fatalf("vol %d peak=%d want~=%d", w.vol, mx, w.peak)
		}
	}
}

func TestAttentionChime(t *testing.T) {
	c := attentionChime(16000)
	if len(c) != 16000*180/1000*2 {
		t.Fatalf("unexpected chime len %d", len(c))
	}
	_, hp, err := encodeSP11(c, 3)
	if err != nil || hp != 1 {
		t.Fatalf("chime failed encodeSP11: hp=%d err=%v", hp, err)
	}
}

func TestParseSP11Telemetry(t *testing.T) {
	b := make([]byte, 96)
	copy(b[:4], "SP11")
	binary.LittleEndian.PutUint32(b[4:8], uint32(1)|(uint32(35)<<16))
	binary.LittleEndian.PutUint32(b[8:12], 35*640)
	binary.LittleEndian.PutUint32(b[12:16], 0)
	binary.LittleEndian.PutUint32(b[72:76], 0x00827200)
	binary.LittleEndian.PutUint32(b[76:80], (1<<21)|(1<<27))
	binary.LittleEndian.PutUint32(b[88:92], (804<<16)|700)
	tel, err := parseSP11Telemetry(b, 1, 35)
	if err != nil {
		t.Fatal(err)
	}
	if tel.Frames != 22400 || tel.Blocks != 700 || tel.RampWords != 804 || tel.L2ID != 1 || tel.SarOK != 1 {
		t.Fatalf("unexpected telemetry: %+v", tel)
	}
}

func TestFMButtonEdges(t *testing.T) {
	var tb timebox
	check := func(m uint32, want string, held bool) {
		t.Helper()
		b, h := tb.stepButton(m)
		if b != want || h != held {
			t.Fatalf("mask %d: %s %v", m, b, h)
		}
	}
	for _, m := range []uint32{btnNext, btnPrev, btnSource, btnVolPlus, btnVolMinus} {
		check(m, "none", false)
		check(m, buttonName(m), false)
		check(m, "none", false)
		check(0, "none", false)
		check(0, "none", false)
	}
	for _, hold := range []bool{false, true} {
		check(btnPower, "none", false)
		check(btnPower, "none", false)
		if hold {
			tb.btnPressAt = time.Now().Add(-time.Second)
			check(btnPower, "power", true)
		}
		check(0, "none", false)
		if hold {
			check(0, "none", false)
		} else {
			check(0, "power", false)
		}
	}
}

func TestParseCT01Snapshot(t *testing.T) {
	b := make([]byte, 96)
	copy(b[:4], "CT01")
	binary.LittleEndian.PutUint32(b[4:8], 42)
	binary.LittleEndian.PutUint32(b[8:12], 7)
	b[12] = 1                                      // MODE_FM
	b[13] = 3                                      // fm_level
	b[14] = 0                                      // unmuted
	b[15] = 1                                      // preset
	binary.LittleEndian.PutUint16(b[16:18], 1015)  // Sky Radio
	binary.LittleEndian.PutUint16(b[18:20], 35)    // rssi
	binary.LittleEndian.PutUint32(b[20:24], 12345) // scans
	binary.LittleEndian.PutUint32(b[24:28], 18)    // max_gap
	binary.LittleEndian.PutUint32(b[28:32], 0)     // overflow
	binary.LittleEndian.PutUint32(b[32:36], 6)     // key_actions
	binary.LittleEndian.PutUint16(b[36:38], 0)     // stable_mask
	b[38], b[39] = 12, 34
	b[40] = 2 // 2 events
	b[41] = 1 // FM_VOL overlay
	b[42] = 4 // media_vol
	b[43] = 0 // menu_level
	b[44] = 0 // menu_cat
	b[45] = 3 // bright_idx
	b[46] = 1 // color_idx
	b[47] = 0x10 | 0x02
	// Event 0: EVT_FM_VOL(1), mode=1, param=3, ts=1000
	b[48], b[49] = 1, 1
	binary.LittleEndian.PutUint16(b[50:52], 3)
	binary.LittleEndian.PutUint32(b[52:56], 1000)
	// Event 1: EVT_MENU_SAVED(15), mode=3, param=(1<<8)|2, ts=2000
	b[56], b[57] = 15, 3
	binary.LittleEndian.PutUint16(b[58:60], (1<<8)|2)
	binary.LittleEndian.PutUint32(b[60:64], 2000)

	snap, err := parseCT01(b, 42)
	if err != nil {
		t.Fatal(err)
	}
	if snap["mode"] != 1 || snap["freq_100khz"] != 1015 || snap["fm_level"] != 3 || snap["media_vol"] != 4 {
		t.Fatalf("bad snap fields: %+v", snap)
	}
	if snap["ui_icon"] != 2 || snap["marquee_active"] != 1 || snap["color_idx"] != 1 || snap["bright_idx"] != 3 {
		t.Fatalf("bad packed fields: %+v", snap)
	}
	evts := snap["events"].([]ct01Event)
	if len(evts) != 2 || evts[0].Type != 1 || evts[0].Param != 3 || evts[1].Type != 15 || evts[1].Param != 0x0102 {
		t.Fatalf("bad events: %+v", evts)
	}
	if _, err := parseCT01(b, 99); err == nil {
		t.Fatal("expected tag mismatch error")
	}
}

func TestUIIconCode(t *testing.T) {
	if uiIconCode("clock") != 0 || uiIconCode("listen") != 1 || uiIconCode("think") != 2 ||
		uiIconCode("speak") != 3 || uiIconCode("check") != 4 || uiIconCode("blank") != 5 || uiIconCode("dynamic") != 6 {
		t.Fatal("unexpected uiIconCode mapping")
	}
}
