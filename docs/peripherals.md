# Peripherals on the reference board

The addresses below come from code paths exercised on one speaker or from stock routines inspected offline. Registers often share functions. Preserve unrelated bits and restore the old state when a probe exits. The linked assembly is the exact sequencing reference.

## Buttons and timer

[CT01](../firmware/ctrl_ext.S) reads an active-low matrix. It sets column latches low and drives one column at a time, leaving the others as inputs. Rows are GPIO 0, 2 and 34. Bit number is `3 × column_index + row_index`. Power is an independent active-high sample from bit 20 of `0x40009c`.

| Column | GPIO 0 | GPIO 2 | GPIO 34 |
|---|---|---|---|
| GPIO 47 | Source 1 | Next 2 | Display / Snooze 4 |
| GPIO 48 | Volume − 8 | Previous 16 | Unassigned 32 |
| GPIO 49 | Volume + 64 | Play 128 | Unassigned 256 |

Power has mask 512. The GPIO direction and latch pairs are at `40007c/400080` and `400084/400088`. The scan samples `4000bc` and `4000c0`. The matrix order is 49, 48, 47, with a left shift of three between samples. [Try it in Unicorn](../examples/emulate.py). Electrical ghosting and arbitrary combinations have not been characterized.

The firmware ignores a held boot combination until all buttons are released. A candidate must remain stable for 15 ms. A Power press exits a local mode, a hold of about two seconds enters soft standby. That state leaves USB powered. Clock updates, repeats and deadlines use a 26-bit down-counter at `400104` with an assumed 26 MHz timebase. Consecutive samples reject implausible jumps around reload. This is a running clock with no persistent date source in the custom firmware. Set it after startup.

## 11 × 11 RGB matrix

An independent display controller receives UART1 commands at 150,000 bit/s (`4f6000`). The observed startup raises GPIO 1, holds GPIO 41 low for about 150 ms, then releases it high and waits roughly 80 ms. Keep UART writes short. The working path chunks frame data.

| UART bytes, hex | Meaning |
|---|---|
| `aa 02 01 bb` | Enable |
| `aa 01 B bb` | Brightness, 0–100 decimal |
| `aa 05 R G B bb` | Solid color, each component 0–10 |
| `aa 00 … bb` | 660 data bytes plus three framing bytes |

The **USB frame** is plain RGB, 363 bytes followed by zero padding to 512. The **UART frame** is a set of intensity masks. For row y, threshold p from 0 to 9, then channel c in RGB order, write a big-endian 16-bit mask at packet offset `2 + 60*y + 6*p + 2*c`. Set bit `10-x` when the pixel component exceeds p. A red value of 10 at the upper left sets `04 00` in all ten red masks of row zero. See [the reference encoder](../firmware/simulate.py) and [corner tests](../tests/test_offline.py).

## Speaker and microphone

[UFW1](../firmware/ufw.S) shares one 16 KiB buffer between playback and capture. The modes are half-duplex. The L2 peripheral FIFO is separate from the CPU caches. A channel is 512 bytes, divided into eight 64-byte blocks. The code queries its actual address and ID before use.

| Component | Observed location or behavior |
|---|---|
| Analog path | `40005c`, `400064`, `400068`, `40006c` and LDO trim at `40008c` |
| DAC / ADC | `480000` / `490000`, L2 controls include `410020` / `41002c` |
| Amplifier | GPIO 38 high on the tested playback path. GPIO 3 and GPIO 6 also participate in startup |
| Clock gating | Producer module IDs 5 for DAC, 6 for ADC, 8 for associated clocking |

**Playback.** Two 8 KiB banks each hold 16 USB packets. The callback services the DAC around reception and while polling. The working path uses the 804-word anti-pop ramp and 12,800 warm-up frames before content. Skipping warm-up lost the first consonant. Keeping transfers at 512 bytes removed clicks that persisted at 1,024 bytes even with a nonempty queue. A packet holds 256 mono signed little-endian 16-bit samples. The firmware interpolates five output frames per two input samples and drives both channels.

Source clips at 16 kHz were intelligible. From the observed roughly 32,086 output frames/s, the host estimates about **12,834 input samples/s** for natural pitch. This is a calibration estimate. The host's `play` RPC does not resample the supplied bytes. Its rate argument only affects an optional chime. [dsp.go](../firmware/dsp.go) normalizes peak level, adds silence and pads to an even packet count. At most 4,096 packets fit per request. Successive turns reuse the running firmware. Gapless infinite playback has not been demonstrated.

**Capture.** Allow microphone bias to settle. The tested ADC setup uses divider 24 and 512× oversampling with a nominal 19,531.25 samples/s. One measured run returned about 19,530.9. The SRAM ring holds 256 blocks or about 419 ms. Each 512-byte USB reply contains a 64-byte header and seven blocks, 224 mono samples. The poll hook drains L2 while USB is busy. The bounded capture RPC removes DC and resamples to 16 kHz. A full ring, a stalled host or missing sequence is an error. Monitor both peak occupancy counters.

## FM tuner and AUX

[FM02](../firmware/fm_ext.S) drives a two-wire bus on GPIO 15 (clock) and GPIO 16 (data). The observed response ended in `58 03`, consistent with the RDA58xx family. Use 7-bit address `0x10`, wire bytes `20/21` hex. GPIO 6 low participates in radio power. The [isolated probe](../radio/radio.S) reads the sequential interface without enabling amplifier audio. In normal operation CT01 owns station changes, mute, seek and overlays. Logical FM levels 0 through 6 map to driver codes 0, 1, 2, 5, 6, 7, 8. The nonuniform map compensates for large jumps near the top. The station table contains example Dutch broadcast labels. These are frequency matches, not received station names. A preset fallback does not prove a successful seek.

Inspection of the second application suggests line-in enable at `40005c` bit 14 and line-to-ADC routing at `400068` bit 29. Repeated jack insertions did not produce a reliable change in the sampled GPIO banks. Automatic AUX sensing remains unresolved. Bluetooth behavior belongs to the original application.

## Temperature

[therm.S](../thermal/therm.S) exercises the 10-bit SAR at `400070`, checks ready bit 30 and restores clocks and mux settings. Eight conversions allow outlier rejection. For a 3.3 V divider, use `mV = count × 3300 / 1024`. For 0 < mV < 3300, estimate degrees Celsius as

```text
1 / (1 / 298.15 + ln(mV / (3300 - mV)) / 3435) - 273.15
```

A count near 534 gave about 23 °C. This is a 10 kΩ NTC model without independent calibration or compensation for heating inside the enclosure. The standalone experiment has no UFW1 temperature opcode.
