# What the experiments established

These notes track reproducible observations from one original TimeBox. They separate behavior on the physical unit from what the public simulation can establish.

## From the updater to a read-only backup

Both reviewed 8M and 16M updater kits contained an identical 51,596-byte AK10xxC SPI producer. Their capacity labels and supported-chip lists disagreed. USB mass-storage inquiry strings and the number of logical units did not establish capacity either. The read-ID path returned `c8 40 17` twice on the reference unit. The [Linux SPI NOR table](https://github.com/torvalds/linux/blob/master/drivers/mtd/spi-nor/gigadevice.c) provides a family cross-check.

The original update workflow includes configuration paths capable of changing flash status or erasing. The presence of an upload function in an updater library did not establish a working whole-chip read path in this producer. The SDK generates only RAM load, compare and start commands, then uses a dedicated read-only helper for preservation. In particular it verifies the partial final block. The C mock models the earlier identification experiment. Do not run a vendor updater to acquire a backup.

The reference pilot found 17 distinct contents in 23 sampled pages. Both complete reads agreed. All eight 1 MiB regions differed, and 1,189 of the 2,048 sectors had distinct contents. Those figures are diagnostics from one unit, never acceptance criteria for another.

## Display, audio and input

- To establish orientation, an asymmetric frame put red in the top left, green top right, blue bottom left and yellow bottom right. A white cross checked centering. This also distinguishes a reversed column mask from swapped red and blue.
- A drained DAC queue did not prove audible output. The working version combined rail setup, trim, amplifier control and a ramp. No single change was isolated as the sole reason for the earlier silence.
- A buffered 16 kHz word test restored the initial consonant after adding warm-up silence. With longer playback, 1,024-byte transactions clicked even when no empty queues were recorded. Switching to 512-byte transactions produced clear speech on two tests. The longer test sent 590 packets, 37 bank loads and 151,040 padded source samples. The 9.4-second source took about 12.5 seconds including startup and drain.
- A microphone experiment returned 980 packets, 6,860 ADC blocks, peak hardware occupancy 1/8 and software occupancy 11/256. Speech was intelligible. No reference recordings are distributed.
- All eight keys were identified by individual physical taps. The local scan counter advanced by 506 and 509 in separate one-second samples. One clock update raised the maximum observed gap from 3 to 46 ms. A fast average does not guarantee a short worst case.
- The tuner acknowledged its two-wire address and returned ID 5803. Reception, loudness steps and seek behavior depend on the antenna and station. A fallback preset can look like a successful seek. AUX jack movement did not produce a repeatable GPIO event.

## Why the boot experiment took several iterations

The first permanent attempt showed a battery symbol but failed to start either application. The Volume − recovery path still worked. Restoring the original PROG and checking its entire readback recovered the original clock.

| Experiment | Observation | Design consequence |
|---|---|---|
| Visible startup markers | Source advanced the display. The first SPI path stalled after the third marker | Treat key sampling and SPI completion as separate tests |
| SPI on real hardware | No fresh receive-finished bit at the first sample on 1,000 reads | Consume the known number of words, bound the waits and release chip select |
| Relocation without stock page setup | Both copy stages reached the running payload | Keep the relocation pair while examining earlier initialization |
| Mapping fixture with both peripheral calls skipped | Clock and increasing scan counter | Mapping plus relocation can work |
| Restoring only the second initializer | Dark display and USB timeout | Hook before both calls. This does not isolate a particular GPIO as the cause |
| Revised early hook with Source held | Stock entry marker 12:35 | Verify the actual stock application separately |
| Combined RAM fixture | Real stock SPI setup, 1,000 read-only checks, expected checksum and 12:34 | Proceed to a distinct reviewed permanent test on the reference unit |
| Reference installation | 18 changed sectors, full readback matched, repeated red clock boots, original Divoom startup also seen | Preserve the [verified hashes and button timing](flash.md) |

The permanent build's repeatable result is meaningful because it exercises power-on behavior omitted by the fixtures. It does not show that the same offsets work on every speaker. Areas for further work include a wider selector window, timing instrumentation during drawing, generalized USB enumeration, AUX detection and removing the dependency on the proprietary producer.
