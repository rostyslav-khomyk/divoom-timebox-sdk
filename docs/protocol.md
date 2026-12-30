# USB and application protocol

Three layers matter. The cold loader starts a RAM program. That program serves vendor commands over bulk-only USB. A Go host translates the running firmware's commands into framed messages for local applications. See [cold loading](backup.md) and [programmer protocol](flash.md) for the other programs. A PID of e101 alone does not distinguish them.

## USB bulk-only transport

The active interface uses endpoint `03` OUT and `82` IN. Send a 31-byte command block wrapper, one data phase and a 13-byte status wrapper. The command wrapper contains ASCII USBC, a little-endian 32-bit tag and transfer length, direction byte (80 hex for IN or zero for OUT), LUN 0, CDB length 16 and the command descriptor. Require USBS, the same tag, zero residue and success status. Validate the response signature before using fields. USB full-speed packet size and application transaction size are different units.

The 16-byte UFW descriptor starts with `f1 fa 55 46` (UF). Byte 4 selects the operation. Unused bytes are zero. Offsets below are relative to the CDB. Integers are little-endian except where noted. IN is from the speaker. Implementation in [exchange](../firmware/main.go) and [scsi_req](../firmware/ufw.S).

| Op | Data phase | CDB parameters |
|---|---|---|
| 0 status | IN 96 | Tag u32 at 8 |
| 1 LED frame | OUT 512 | Brightness at 5, sequence u16 at 6, reset at 8 |
| 2 start capture | IN 96 | Tag at 8 |
| 3 read capture | IN 512 | Sequence u16 at 6, starts at 1 |
| 4 stop capture | IN 96 | Tag at 8 |
| 5 speaker packet | OUT 512 | Hardware volume at 5, zero-based sequence u16 at 6, total u16 at 8 |
| 6 playback report | IN 96 | Tag at 8, after final packet |
| 7 abort | IN 96 | Tag at 8 |
| 8 local bleep | IN 96 | Level at 5, zero uses controller level, tag at 8 |
| 9 raw tuner | IN 96 | Sub-operation at 5, u16 argument at 6, tag at 8 |
| 10 controller | IN 96 | Same fields as tuner |
| 11 scrolling text | OUT 512 | RGB at 5–7, step ms u16 at 8, loop flag at 10 |

**Status** starts with UFW1. Successive u32 fields from offset 4 are tag, transport mode, buttons, LED frames, mic turns, speaker turns, last error, shared buffer pointer and brightness. Transport modes 0/1/2 mean idle, capture and playback. The UI has a separate mode field.

**Mic data** starts with UFM1. Successive u32 fields from offset 4 give sequence, status, ring read count, peak L2, peak software occupancy, button mask and pending event bit with media level in bits 8–15. PCM occupies bytes 64–511. A nonzero status is a failure. **Playback** returns SP11 telemetry. See [parseSP11](../firmware/dsp.go) for counters, reason codes and packed fields.

## Controller snapshots

Operation 10 returns CT01, even for many state-changing requests. Examine resulting state. For instance, an FM request while audio is busy can leave the state unchanged. Use controller commands for day-to-day radio operation. Raw FM commands bypass the UI's state machine.

| Sub-op | Argument |
|---|---|
| 0 | Snapshot and drain queued events |
| 1 / 2 | Start FM in tenths of MHz (0 resumes) / exit FM |
| 3 | Park FM with 0, resume a parked session with 1 |
| 4 | Set time, hour in low byte and minute in high byte |
| 5 | UI selection, 0 clock, 1 listen, 2 think, 3 speak, 4 check, 5 blank, 6 dynamic |
| 6 / 7 | FM level 0–6 / media level 1–5 |
| 8 / 9 | Packed settings, see cc_set_s1 and cc_set_s2 in [CT01](../firmware/ctrl_ext.S) |
| 10 | Seek down 0, up 1 |

| Byte offset | Contents |
|---|---|
| 0, 4, 8 | CT01, tag u32, snapshot sequence u32 |
| 12–15 | Mode, FM level, muted flag, preset fallback |
| 16, 18 | Frequency in 100 kHz units and RSSI, each u16 |
| 20, 24, 28, 32 | Scan count, maximum scan gap in ms, event overflow, key actions, each u32 |
| 36, 38, 39 | Stable mask u16, hour, minute |
| 40–47 | Event count, overlay, media volume, menu level, category, brightness index, color index, packed icon and marquee |
| 48–95 | Up to six 8-byte events, type u8, mode u8, parameter u16, timestamp ms u32 |

A 16-entry ring decouples local actions from polling. Examples include FM volume (1), successful seek (2), preset fallback (3), FM exit (4), standby (5), push-to-talk request (6), menu save (15), media volume (16), menu enter/exit (17/18), FM start (19) and wake (20). The push-to-talk event itself does not open the host microphone stream.

## Local RPC framing

Run `timebox --attach --rpc` only with a known UFW1 session. `--require-cold` explicitly requests a RAM upload. Attachment can abort an unfinished audio turn. Use a single owner and keep the pipe local to trusted clients.

```text
u32le JSON byte count | UTF-8 JSON | u32le payload byte count | payload
```

Headers are limited to 65,536 bytes and inbound payloads to 4 MiB. Both lengths are required even when the binary payload is empty. The reply uses the same framing and an ok field. Diagnostic text goes to stderr. [client.py](../examples/client.py) implements the framing.

| JSON command | Use |
|---|---|
| `status`, `ctrl` | Read transport status or issue a controller subop with arg |
| `set_clock`, `set_icon` | Supply hour and minute, or name |
| `set_frame`, `scroll` | Send a 512-byte RGB payload with bright, or text with r, g, b, delay_ms and loop |
| `play`, `bleep` | Send raw mono S16LE, or request the local chirp |
| `capture` | Bounded mic read with max_packets and vad. Returns PCM plus metadata |
| `mic_open`, `mic_chunk`, `mic_close` | Continuous host capture, fetch chunks with packets, then close explicitly |
| `fm` | Low-level FM02 access, inspect [fm_ext.S](../firmware/fm_ext.S) before use |
| `quit` | Close capture, end session and release interface |

Use simple uppercase ASCII for display text, at most 80 characters. For working sessions see [examples](examples.md).
