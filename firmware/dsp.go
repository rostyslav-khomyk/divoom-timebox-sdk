package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"math"
)

const (
	micSampleRate   = 19531.25
	micSamplesPkt   = 224 // 7 blocks * 64 B / 2
	targetRate      = 16000
	sp11InputRate   = 12834 // 32,086.0 Hz hardware DAC / 2.5 (5/2 interp) = 1.000x pitch
	vadFrameSamples = 1600  // 100 ms @ 16 kHz
)

var sp11ReasonNames = map[byte]string{
	0:  "ok",
	1:  "l2_alloc_failed",
	2:  "l2_query_invalid",
	3:  "initial_fifo_not_empty",
	4:  "clock_handshake_timeout",
	5:  "stream_fifo_timeout",
	6:  "drain_fifo_timeout",
	7:  "ramp_fifo_timeout",
	8:  "l2_address_conflict",
	9:  "host_starved",
	10: "aborted",
}

type sp11Telemetry struct {
	Magic      string
	HPVol      byte
	EmptyFIFO  byte
	Count      uint16
	Frames     uint32
	Reason     byte
	MaxOcc     byte
	LastStatus byte
	Blocks     uint32
	RampWords  uint32
	IdleCalls  uint32
	L2Addr     uint32
	L2ID       byte
	OSRIdx     byte
	RegDiv     byte
	SerialDiv  byte
	SarOK      byte
}

func parseSP11Telemetry(data []byte, wantHPVol byte, wantCount uint16) (sp11Telemetry, error) {
	if len(data) != 96 {
		return sp11Telemetry{}, fmt.Errorf("unexpected SP11 length %d (want 96)", len(data))
	}
	if string(data[:4]) != "SP11" {
		return sp11Telemetry{}, fmt.Errorf("bad SP11 magic %q raw=%x", string(data[:4]), data[:12])
	}
	cmdWord := binary.LittleEndian.Uint32(data[4:8])
	hpVol := byte(cmdWord & 0xff)
	emptyFIFO := byte((cmdWord >> 8) & 0xff)
	count := uint16((cmdWord >> 16) & 0xffff)
	if hpVol != wantHPVol || count != wantCount {
		return sp11Telemetry{}, fmt.Errorf("SP11 echo mismatch: got vol=%d count=%d, want %d/%d", hpVol, count, wantHPVol, wantCount)
	}
	statusWord := binary.LittleEndian.Uint32(data[12:16])
	meta := binary.LittleEndian.Uint32(data[76:80])
	counts := binary.LittleEndian.Uint32(data[88:92])
	return sp11Telemetry{
		Magic:      "SP11",
		HPVol:      hpVol,
		EmptyFIFO:  emptyFIFO,
		Count:      count,
		Frames:     binary.LittleEndian.Uint32(data[8:12]),
		Reason:     byte((statusWord >> 16) & 0xff),
		MaxOcc:     byte((statusWord >> 8) & 0xff),
		LastStatus: byte(statusWord & 0xff),
		L2Addr:     binary.LittleEndian.Uint32(data[72:76]),
		L2ID:       byte((meta >> 21) & 7),
		OSRIdx:     byte((meta >> 16) & 7),
		SerialDiv:  byte((meta >> 8) & 0xff),
		RegDiv:     byte(meta & 0xff),
		SarOK:      byte((meta >> 27) & 1),
		IdleCalls:  binary.LittleEndian.Uint32(data[84:88]),
		Blocks:     counts & 0xffff,
		RampWords:  (counts >> 16) & 0xffff,
	}, nil
}

func formatSP11(t sp11Telemetry) string {
	rn := sp11ReasonNames[t.Reason]
	if rn == "" {
		rn = fmt.Sprintf("unknown_%d", t.Reason)
	}
	return fmt.Sprintf("SP11 reason=%d(%s) vol=%d count=%d frames=%d blocks=%d ramp=%d empty_fifo=%d max_occ=%d final=%d idle=%d l2=%d@0x%x sar=%d",
		t.Reason, rn, t.HPVol, t.Count, t.Frames, t.Blocks, t.RampWords, t.EmptyFIFO, t.MaxOcc, t.LastStatus, t.IdleCalls, t.L2ID, t.L2Addr, t.SarOK)
}

func sinc(x float64) float64 {
	if math.Abs(x) < 1e-12 {
		return 1.0
	}
	px := math.Pi * x
	return math.Sin(px) / px
}

// resample19k5To16k applies a 63-tap Hamming-sinc low-pass filter (7,400 Hz),
// linearly resamples to 16 kHz, and removes DC/drift via a 201-tap moving average.
func resample19k5To16k(samples []int16, rate float64) []int16 {
	if len(samples) == 0 || rate < 8000 || rate > 48000 {
		return nil
	}
	x := make([]float64, len(samples))
	for i, s := range samples {
		x[i] = float64(s)
	}
	if rate > float64(targetRate) {
		const taps = 63
		half := (taps - 1) / 2
		cutoff := 7400.0 / rate
		h := make([]float64, taps)
		var sum float64
		for n := 0; n < taps; n++ {
			k := float64(n - half)
			w := 0.54 - 0.46*math.Cos(2.0*math.Pi*float64(n)/float64(taps-1))
			h[n] = sinc(2.0*cutoff*k) * w
			sum += h[n]
		}
		for n := range h {
			h[n] /= sum
		}
		y := make([]float64, len(x))
		for i := range x {
			var acc float64
			for n := 0; n < taps; n++ {
				j := i + n - half
				if j >= 0 && j < len(x) {
					acc += x[j] * h[n]
				}
			}
			y[i] = acc
		}
		x = y
	}

	step := rate / float64(targetRate)
	outLen := int(math.Ceil(float64(len(x)) / step))
	if outLen <= 0 {
		return nil
	}
	res := make([]float64, outLen)
	last := len(x) - 1
	for i := 0; i < outLen; i++ {
		pos := float64(i) * step
		idx := int(pos)
		if idx >= last {
			res[i] = x[last]
		} else {
			frac := pos - float64(idx)
			res[i] = x[idx]*(1.0-frac) + x[idx+1]*frac
		}
	}

	// 201-tap moving average DC removal with edge padding (matches listen.py)
	const dcWin = 201
	const dcHalf = 100
	prefix := make([]float64, len(res)+dcWin+1)
	for i := 0; i < len(res)+dcWin; i++ {
		j := i - dcHalf
		if j < 0 {
			j = 0
		} else if j >= len(res) {
			j = len(res) - 1
		}
		prefix[i+1] = prefix[i] + res[j]
	}
	out := make([]int16, len(res))
	for i := range res {
		avg := (prefix[i+dcWin] - prefix[i]) / float64(dcWin)
		v := math.Round(res[i] - avg)
		if v > 32767 {
			v = 32767
		} else if v < -32768 {
			v = -32768
		}
		out[i] = int16(v)
	}
	return out
}

func pcm16BytesToSamples(b []byte) []int16 {
	n := len(b) / 2
	out := make([]int16, n)
	for i := 0; i < n; i++ {
		out[i] = int16(binary.LittleEndian.Uint16(b[2*i:]))
	}
	return out
}

func samplesToPCM16Bytes(s []int16) []byte {
	out := make([]byte, len(s)*2)
	for i, v := range s {
		binary.LittleEndian.PutUint16(out[2*i:], uint16(v))
	}
	return out
}

// hpFilter is a 1st-order ~120 Hz high-pass filter (removes MICBIAS settling drift).
type hpFilter struct {
	prevX float64
	prevY float64
}

func (f *hpFilter) applyRMS(samples []int16) float64 {
	if len(samples) == 0 {
		return 0
	}
	var sq float64
	for _, s := range samples {
		x := float64(s)
		y := x - f.prevX + 0.962*f.prevY
		f.prevX = x
		f.prevY = y
		sq += y * y
	}
	return math.Sqrt(sq / float64(len(samples)))
}

// vadTracker detects speech onset and end-of-utterance on ~100 ms HPF RMS frames.
type vadTracker struct {
	noiseSamples []float64
	noiseFloor   float64
	calibrated   bool
	speechFrames int
	speechPeak   float64
	silenceCount int
	activeCount  int
	totalFrames  int
}

type vadResult int

const (
	vadContinue vadResult = iota
	vadSpeechEnd
	vadNoSpeechTimeout
	vadMaxDuration
)

func (v *vadTracker) pushFrame(rms float64) vadResult {
	v.totalFrames++
	if !v.calibrated {
		v.noiseSamples = append(v.noiseSamples, rms)
		if len(v.noiseSamples) >= 4 {
			cp := make([]float64, len(v.noiseSamples))
			copy(cp, v.noiseSamples)
			for i := 0; i < len(cp); i++ {
				for j := i + 1; j < len(cp); j++ {
					if cp[j] < cp[i] {
						cp[i], cp[j] = cp[j], cp[i]
					}
				}
			}
			v.noiseFloor = cp[len(cp)/2]
			v.calibrated = true
		}
		return vadContinue
	}

	openThresh := math.Max(v.noiseFloor*1.9, v.noiseFloor+35.0)
	if v.speechFrames == 0 {
		if rms > openThresh {
			v.activeCount++
			if rms > v.speechPeak {
				v.speechPeak = rms
			}
			if v.activeCount >= 2 {
				v.speechFrames = v.activeCount
				v.silenceCount = 0
			}
		} else {
			v.activeCount = 0
			v.speechPeak = 0
			v.noiseFloor = 0.85*v.noiseFloor + 0.15*rms
		}
		if v.totalFrames >= 50 && v.speechFrames == 0 {
			return vadNoSpeechTimeout
		}
	} else {
		if rms > v.speechPeak {
			v.speechPeak = rms
		}
		holdThresh := math.Max(math.Max(v.noiseFloor*1.7, v.noiseFloor+25.0), 0.18*v.speechPeak)
		if rms > holdThresh {
			v.speechFrames++
			v.silenceCount = 0
		} else {
			v.silenceCount++
			if v.silenceCount >= 7 {
				return vadSpeechEnd // ~700-750 ms trailing silence
			}
		}
	}
	if v.totalFrames >= 95 {
		return vadMaxDuration
	}
	return vadContinue
}

func blockRMS(samples []int16) float64 {
	if len(samples) == 0 {
		return 0
	}
	var sum float64
	for _, s := range samples {
		sum += float64(s)
	}
	mean := sum / float64(len(samples))
	var sq float64
	for _, s := range samples {
		d := float64(s) - mean
		sq += d * d
	}
	return math.Sqrt(sq / float64(len(samples)))
}

// encodeSP11 scales mono S16LE PCM to the requested user volume (1..5),
// preserving 256 silent lead-in samples and padding to even 512 B packet pairs.
// Volume 3 uses hpVol=1 (0x18) and peak=1008 — identical to verified SP11.
func encodeSP11(raw []byte, vol int) ([]byte, byte, error) {
	if len(raw) < 2 || len(raw)%2 != 0 || len(raw) > 2096128 {
		return nil, 0, errors.New("invalid PCM length")
	}
	var hpVol byte
	var targetPeak int64
	switch vol {
	case 1:
		hpVol, targetPeak = 1, 280
	case 2:
		hpVol, targetPeak = 1, 550
	case 3:
		hpVol, targetPeak = 1, 1008
	case 4:
		hpVol, targetPeak = 2, 760
	case 5:
		hpVol, targetPeak = 2, 1008
	default:
		return nil, 0, fmt.Errorf("volume %d out of range 1..5", vol)
	}
	peak := 0
	for i := 0; i < len(raw); i += 2 {
		v := int(int16(binary.LittleEndian.Uint16(raw[i:])))
		if v < 0 {
			v = -v
		}
		if v > peak {
			peak = v
		}
	}
	if peak < 32 {
		return nil, 0, errors.New("no usable audio signal")
	}
	frames := len(raw) / 2
	pcm := make([]byte, ((frames+512+511)/512)*1024)
	den := int64(peak)
	for j := 0; j < frames; j++ {
		num := int64(int16(binary.LittleEndian.Uint16(raw[2*j:]))) * targetPeak
		if num < 0 {
			num -= den / 2
		} else {
			num += den / 2
		}
		binary.LittleEndian.PutUint16(pcm[512+2*j:], uint16(int16(num/den)))
	}
	return pcm, hpVol, nil
}

// attentionChime generates a gentle 120 ms two-tone chime (660 Hz -> 880 Hz)
// with raised-cosine envelopes, plus 60 ms trailing silence.
func attentionChime(sampleRate int) []byte {
	toneSamples := sampleRate * 60 / 1000
	gapSamples := sampleRate * 60 / 1000
	total := toneSamples*2 + gapSamples
	out := make([]byte, total*2)
	writeTone := func(offset int, freq float64) {
		for i := 0; i < toneSamples; i++ {
			t := float64(i) / float64(sampleRate)
			env := 0.5 * (1.0 - math.Cos(2.0*math.Pi*float64(i)/float64(toneSamples-1)))
			s := math.Sin(2.0*math.Pi*freq*t) * env * 12000.0
			binary.LittleEndian.PutUint16(out[(offset+i)*2:], uint16(int16(math.Round(s))))
		}
	}
	writeTone(0, 660.0)
	writeTone(toneSamples, 880.0)
	return out
}
