// UFW1 — Unified Persistent Multi-Turn RAM Firmware for Divoom TimeBox (AK1050C).
// Combines LED2 (11x11 RGB AA 00), SP11 (double-buffered 16kHz DAC speech),
// MIS5 (continuous 19.5kHz ADC room mic with 16 KiB SRAM ring), and KEY1 (8 buttons).
//
// Memory map (producer.bin BASE = 0x00800000, 51,596 B):
//   0x00805600..0x0080628f: stock_ramp.bin (3,216 B, dead SD/MMC slot)
//   0x00806a00..0x008081af: ufw.S Thumb-1 code (max 6,064 B = 0x17b0 B)
//   0x008081b0..0x0080844f: scratch buffer (672 B: LED AA 00 pkt / MIC 512B reply)
//   0x0080c650..0x0080c86f: persistent state (544 B, zeroed at build time)
//
// USB Bulk protocol: cdb[0..3] = 0xF1 0xFA 'U' 'F', cdb[4] = op
//   op=0 OP_STATUS      (96B IN)   any mode
//   op=1 OP_LED_FRAME   (512B OUT) IDLE only; cdb[5]=bright, cdb[6..7]=seq, cdb[8]=reset_seq
//   op=2 OP_MIC_START   (96B IN)   IDLE only; cdb[8..11]=tag
//   op=3 OP_MIC_READ    (512B IN)  cdb[6..7]=seq (1..4096)
//   op=4 OP_MIC_STOP    (96B IN)   any mode; cdb[8..11]=tag
//   op=5 OP_SPK_PKT     (512B OUT) cdb[5]=hp_vol(1..5), cdb[6..7]=seq, cdb[8..9]=count
//   op=6 OP_SPK_STATUS  (96B IN)   IDLE + spk_done==1
//   op=7 OP_ABORT       (96B IN)   any mode; cdb[8..11]=tag
//   op=8 OP_BLEEP       (96B IN)   IDLE only; cdb[5]=vol(0=CT01 media_vol, 1..5), instant RAM chirp
//   op=9 OP_FM          (96B IN)   IDLE only; FM02-EXT @ 0x00822001
//   op=10 OP_CTRL       (96B IN)   any mode; CT01 @ 0x00823005
//   op=11 OP_TEXT       (512B OUT) IDLE/MIC; CT01 @ 0x00823009 on-device marquee

.syntax unified
.cpu arm926ej-s
.thumb
.text

// ---------------------------------------------------------------------------
// Entry table @ 0x00806a00 (strictly 4-byte spaced)
// ---------------------------------------------------------------------------
.balign 4
entry_out:
    b bulk_out
.org 4
entry_in:
    b bulk_in
.org 8
entry_req:
    b scsi_req
.org 12
entry_idle:
    b idle_hook
.org 16
entry_usb_poll:
    b usb_poll_hook
.org 20
entry_mic_poll:
    b mic_poll_hook
.org 24
entry_local_bleep:
    b local_bleep_entry

// ---------------------------------------------------------------------------
// Hooks
// ---------------------------------------------------------------------------
idle_hook:
    push {r4-r7,lr}
    sub sp,#4
    ldr r3,=0x0080b63d
    blx r3
    ldr r3,=0x00823001      // CT01 autonomous ctrl_tick() (keys/FM/clock/display)
    blx r3
    ldr r4,=0x0080c740
    ldr r0,[r4,#0]          // mode
    cmp r0,#1
    beq ih_mic
    cmp r0,#2
    bne ih_done
    ldr r4,=0x0080c720
    ldr r1,[r4,#0]          // spk_active
    cmp r1,#0
    beq ih_done
    ldr r1,[r4,#12]         // spk_idle_calls
    adds r1,#1
    str r1,[r4,#12]
    bl spk_service
    b ih_done
ih_mic:
    ldr r6,=0x0080c780
    ldr r0,[r6,#4]          // mic_active
    cmp r0,#1
    bne ih_done
    ldr r0,[r6,#28]         // wd_polls
    adds r0,#1
    str r0,[r6,#28]
    lsrs r0,#20
    beq ih_done
    movs r0,#6
    str r0,[r6,#44]         // mic_err = 6 (abandoned)
    bl stop_adc
ih_done:
    add sp,#4
    pop {r4-r7,pc}

usb_poll_hook:
    push {r4-r7,lr}
    sub sp,#4
    ldr r3,=0x0080b1a1
    blx r3
    str r0,[sp]
    ldr r3,=0x00823001      // CT01 autonomous ctrl_tick() (runs even mid-USB!)
    blx r3
    ldr r4,=0x0080c740
    ldr r0,[r4,#0]          // mode
    cmp r0,#1
    bne uph_done
    ldr r6,=0x0080c780
    ldr r1,[r6,#4]          // mic_active
    cmp r1,#1
    bne uph_done
    bl drain_l2
    cmp r0,#0
    beq uph_done
    str r0,[r6,#44]
    bl stop_adc
uph_done:
    ldr r0,[sp]
    add sp,#4
    pop {r4-r7,pc}

mic_poll_hook:
    push {r4-r7,lr}
    ldr r4,=0x0080c740
    ldr r0,[r4,#0]
    cmp r0,#1
    bne mph_ok
    ldr r6,=0x0080c780
    ldr r0,[r6,#4]
    cmp r0,#1
    bne mph_ok
    bl drain_l2
    cmp r0,#0
    beq mph_ok
    str r0,[r6,#44]
    bl stop_adc
    movs r0,#1
    pop {r4-r7,pc}
mph_ok:
    movs r0,#0
    pop {r4-r7,pc}

local_bleep_entry:
    push {r4-r7,lr}
    ldr r4,=0x0080c740
    ldr r1,[r4,#0]
    cmp r1,#0
    bne lbe_skip
    str r0,[r4,#0x38]
    bl bleep_play_core
    movs r0,#1
    pop {r4-r7,pc}
lbe_skip:
    movs r0,#0
    pop {r4-r7,pc}
.ltorg

// ---------------------------------------------------------------------------
// scsi_req(r0=cdb, r1=len) -> 1 accept, 0 reject
// ---------------------------------------------------------------------------
scsi_req:
    push {r4-r7,lr}
    ldr r4,=0x0080c740
    movs r3,#0
    str r3,[r4,#4]          // req_pending = 0
    cmp r0,#0
    beq sr_rej
    ldrb r3,[r0,#0]
    cmp r3,#0xf1
    bne sr_rej
    ldrb r3,[r0,#1]
    cmp r3,#0xfa
    bne sr_rej
    ldrb r3,[r0,#2]
    cmp r3,#0x55            // 'U'
    bne sr_rej
    ldrb r3,[r0,#3]
    cmp r3,#0x46            // 'F'
    bne sr_rej
    // Save tag_echo from cdb[8..11] (byte-safe)
    ldrb r2,[r0,#8]
    ldrb r3,[r0,#9]
    lsls r3,#8
    orrs r2,r3
    ldrb r3,[r0,#10]
    lsls r3,#16
    orrs r2,r3
    ldrb r3,[r0,#11]
    lsls r3,#24
    orrs r2,r3
    str r2,[r4,#8]

    ldrb r2,[r0,#4]         // op
    cmp r2,#0
    beq sr_status
    cmp r2,#1
    beq sr_led
    cmp r2,#2
    beq sr_mic_start
    cmp r2,#3
    beq sr_mic_read
    cmp r2,#4
    beq sr_mic_stop
    cmp r2,#5
    beq sr_spk_pkt
    cmp r2,#6
    beq sr_ss_j
    cmp r2,#7
    beq sr_abort_j
    cmp r2,#8
    beq sr_bleep_j
    cmp r2,#9
    beq sr_fm_j
    cmp r2,#10
    beq sr_ctrl_j
    cmp r2,#11
    beq sr_text_j
    b sr_rej
sr_ss_j:
    b sr_spk_status
sr_abort_j:
    b sr_abort
sr_bleep_j:
    b sr_bleep
sr_fm_j:
    b sr_fm
sr_ctrl_j:
    b sr_ctrl
sr_text_j:
    b sr_text
sr_rej:
    movs r0,#0
    pop {r4-r7,pc}

sr_status:
    cmp r1,#96
    bne sr_rej
    movs r0,#1
    b sr_acc

sr_led:
    movs r3,#2
    lsls r3,#8
    cmp r1,r3
    bne sr_rej
    ldr r3,[r4,#0]          // require IDLE
    cmp r3,#0
    bne sr_rej
    ldrb r3,[r0,#5]         // bright 0..100
    cmp r3,#100
    bhi sr_rej
    ldrb r1,[r0,#6]         // seq LE16
    ldrb r2,[r0,#7]
    lsls r2,#8
    orrs r1,r2
    ldrb r2,[r0,#8]         // reset_seq
    cmp r2,#1
    bhi sr_rej
    beq sr_led_reset
    ldr r2,[r4,#0x1c]       // led_seq_expected
    cmp r1,r2
    bne sr_rej
    b sr_led_ok
sr_led_reset:
    str r1,[r4,#0x1c]
sr_led_ok:
    str r3,[r4,#0x20]       // led_pending_bright
    movs r0,#2
    b sr_acc

sr_mic_start:
    cmp r1,#96
    bne sr_rej
    ldr r3,[r4,#0]          // require IDLE
    cmp r3,#0
    bne sr_rej
    movs r0,#3
    b sr_acc

sr_mic_read:
    movs r3,#2
    lsls r3,#8
    cmp r1,r3
    bne sr_rej
    ldrb r1,[r0,#6]
    ldrb r2,[r0,#7]
    lsls r2,#8
    orrs r1,r2
    str r1,[r4,#0x30]       // pending_arg = seq
    movs r0,#4
    b sr_acc

sr_mic_stop:
    cmp r1,#96
    bne sr_rej
    movs r0,#5
    b sr_acc

sr_spk_pkt:
    movs r3,#2
    lsls r3,#8
    cmp r1,r3
    bne sr_rej
    ldrb r5,[r0,#5]         // hp_vol 1..5
    cmp r5,#1
    blo sr_rej
    cmp r5,#5
    bhi sr_rej
    ldrb r1,[r0,#6]         // seq LE16
    ldrb r2,[r0,#7]
    lsls r2,#8
    orrs r1,r2
    ldrb r2,[r0,#8]         // count LE16
    ldrb r3,[r0,#9]
    lsls r3,#8
    orrs r2,r3
    movs r3,#1
    lsls r3,#12             // 4096
    cmp r2,r3
    bhi sr_rej
    cmp r1,r2
    bhs sr_rej
    ldr r6,=0x0080c650
    cmp r1,#0
    bne sr_spk_cont
    ldr r3,[r4,#0]          // seq==0 requires IDLE
    cmp r3,#0
    bne sr_rej
    // Initialize spk_reply_ptr so OP_ABORT before so_init is safe
    adds r3,r6,#0
    adds r3,#0x70
    str r3,[r6,#0x08]
    movs r3,#0
    str r3,[r6,#0x00]       // bleep_mode = 0
    str r3,[r6,#0x60]       // spk_next_seq = 0
    str r2,[r6,#0x64]       // spk_count = count
    str r3,[r6,#0x6c]       // spk_done = 0
    ldr r7,=0x0080c720
    str r3,[r7,#0]          // spk_active = 0
    str r3,[r7,#4]          // spk_cursor = 0
    str r3,[r7,#8]          // spk_starve = 0
    str r3,[r7,#12]         // spk_idle_calls = 0
    str r3,[r6,#0x18]       // spk_ring_idx = 0
    lsls r2,#16
    orrs r2,r5
    str r2,[r6,#0x04]       // spk_cmd_word = (count<<16)|hp_vol
    movs r3,#2
    str r3,[r4,#0]          // mode = SPK
    movs r0,#6
    b sr_acc
sr_spk_cont:
    ldr r3,[r4,#0]
    cmp r3,#2
    bne sr_rej
    ldr r3,[r6,#0x6c]       // spk_done
    cmp r3,#0
    bne sr_rej
    ldr r3,[r6,#0x60]       // spk_next_seq
    cmp r1,r3
    bne sr_rej
    ldr r3,[r6,#0x64]       // spk_count
    cmp r2,r3
    bne sr_rej
    bl spk_service
    ldr r3,[r6,#0x6c]
    cmp r3,#0
    bne sr_rej
    movs r0,#6
    b sr_acc

sr_spk_status:
    cmp r1,#96
    beq sr_ss_len_ok
    b sr_rej
sr_ss_len_ok:
    ldr r3,[r4,#0]
    cmp r3,#0
    beq sr_ss_mode_ok
    b sr_rej
sr_ss_mode_ok:
    ldr r6,=0x0080c650
    ldr r3,[r6,#0x6c]
    cmp r3,#1
    beq sr_ss_done_ok
    b sr_rej
sr_ss_done_ok:
    movs r0,#7
    b sr_acc

sr_abort:
    cmp r1,#96
    beq sr_ab_ok
    b sr_rej
sr_ab_ok:
    movs r0,#8
    b sr_acc
sr_bleep:
    cmp r1,#96
    bne sr_rej_j
    ldr r3,[r4,#0]          // require IDLE
    cmp r3,#0
    bne sr_rej_j
    ldrb r2,[r0,#5]         // 0=CT01 media_vol, else 1..5
    cmp r2,#5
    bhi sr_rej_j
    cmp r2,#0
    bne 1f
    ldr r3,=0x00824d58      // CT01 media_vol
    ldr r2,[r3]
    cmp r2,#1
    blo 2f
    cmp r2,#5
    bls 1f
2:  movs r2,#3
1:  str r2,[r4,#0x38]       // bleep_vol (1..5)
    movs r0,#9
    b sr_acc
sr_fm:
    cmp r1,#96
    bne sr_rej_j
    ldr r3,[r4,#0]          // require IDLE
    cmp r3,#0
    bne sr_rej_j
    movs r5,#10
    b sr_fm_arg
sr_ctrl:
    cmp r1,#96
    bne sr_rej_j
    movs r5,#11
sr_fm_arg:
    ldrb r2,[r0,#5]         // subop
    lsls r2,#16
    ldrb r3,[r0,#6]         // arg16 LE
    orrs r2,r3
    ldrb r3,[r0,#7]
    lsls r3,#8
    orrs r2,r3
    str r2,[r4,#0x38]       // (subop<<16)|arg16
    adds r0,r5,#0
    b sr_acc
sr_text:
    movs r3,#2
    lsls r3,#8
    cmp r1,r3               // require 512B OUT
    bne sr_rej_j
    ldr r3,[r4,#0]          // allow IDLE(0) or MIC(1)
    cmp r3,#1
    bhi sr_rej_j
    ldrb r2,[r0,#5]         // r
    ldrb r3,[r0,#6]         // g
    lsls r3,#8
    orrs r2,r3
    ldrb r3,[r0,#7]         // b
    lsls r3,#16
    orrs r2,r3
    ldrb r3,[r0,#10]        // flags
    lsls r3,#24
    orrs r2,r3
    str r2,[r4,#0x38]       // r|(g<<8)|(b<<16)|(flags<<24)
    ldrb r2,[r0,#8]         // step_ms LE16
    ldrb r3,[r0,#9]
    lsls r3,#8
    orrs r2,r3
    str r2,[r4,#0x3c]
    movs r0,#12
    b sr_acc
sr_rej_j:
    b sr_rej
sr_acc:
    str r0,[r4,#4]
    movs r0,#1
    pop {r4-r7,pc}
.ltorg

// ---------------------------------------------------------------------------
// bulk_out(r0=buf, r1=len) -> 1 ok, 0 fail
// ---------------------------------------------------------------------------
bulk_out:
    push {r4-r7,lr}
    ldr r4,=0x0080c740
    ldr r3,[r4,#4]          // req_pending
    movs r2,#0
    str r2,[r4,#4]
    cmp r0,#0
    beq bo_fail
    movs r2,#2
    lsls r2,#8
    cmp r1,r2
    bne bo_fail
    cmp r3,#2
    beq bo_led
    cmp r3,#6
    beq bo_spk
    cmp r3,#12
    beq bo_text
bo_fail:
    movs r0,#0
    pop {r4-r7,pc}
bo_led:
    bl led_frame_out
    pop {r4-r7,pc}
bo_spk:
    bl spk_out
    pop {r4-r7,pc}
bo_text:
    ldr r1,[r4,#0x38]       // rgb | (flags<<24)
    ldr r2,[r4,#0x3c]       // step_ms
    ldr r3,=0x00823009      // CT01 ctrl_text
    blx r3
    pop {r4-r7,pc}

// ---------------------------------------------------------------------------
// bulk_in(r0=buf, r1=len) -> 1 ok, 0 fail
// ---------------------------------------------------------------------------
bulk_in:
    push {r4-r7,lr}
    adds r5,r0,#0           // host buf (may be unaligned)
    adds r7,r1,#0           // len
    ldr r4,=0x0080c740
    ldr r3,[r4,#4]          // req_pending
    movs r2,#0
    str r2,[r4,#4]
    cmp r5,#0
    beq bi_fail
    cmp r3,#1
    beq bi_status
    cmp r3,#3
    beq bi_mic_start
    cmp r3,#4
    beq bi_mic_read
    cmp r3,#5
    beq bi_mic_stop
    cmp r3,#7
    beq bi_spk_status
    cmp r3,#8
    beq bi_abort
    cmp r3,#9
    beq bi_bleep
    cmp r3,#10
    beq bi_fm
    cmp r3,#11
    beq bi_ctrl
bi_fail:
    movs r0,#0
    pop {r4-r7,pc}
bi_fm:
    ldr r6,=0x00822001
    b bi_ext
bi_ctrl:
    ldr r6,=0x00823005
bi_ext:
    adds r0,r5,#0
    ldr r2,[r4,#0x38]
    lsrs r1,r2,#16
    lsls r2,#16
    lsrs r2,#16
    ldr r3,[r4,#8]
    blx r6
    pop {r4-r7,pc}

bi_status:
    cmp r7,#96
    bne bi_fail
    bl scan_buttons
    ldr r2,=0x0080c7d0
    bl fill_ufw_status
    b bi_send96

bi_mic_start:
    cmp r7,#96
    bne bi_fail
    bl mic_start
    ldr r2,=0x0080c7d0
    bl zero_96
    ldr r1,=0x31574655      // "UFW1"
    str r1,[r2,#0]
    ldr r1,[r4,#8]          // tag_echo
    str r1,[r2,#4]
    str r0,[r2,#8]          // status (0 ok, 1 err)
    b bi_send96

bi_mic_read:
    movs r3,#2
    lsls r3,#8
    cmp r7,r3
    bne bi_fail
    adds r0,r5,#0
    bl mic_read
    movs r0,#1
    pop {r4-r7,pc}

bi_mic_stop:
    cmp r7,#96
    bne bi_fail
    ldr r6,=0x0080c780
    ldr r0,[r4,#0]
    cmp r0,#1
    bne bi_ms_reply
    bl stop_adc
bi_ms_reply:
    ldr r2,=0x0080c7d0
    bl zero_96
    ldr r1,=0x31574655
    str r1,[r2,#0]
    ldr r1,[r4,#8]
    str r1,[r2,#4]
    ldr r1,[r4,#0]          // mode (0)
    str r1,[r2,#8]
    ldr r1,[r6,#8]          // ring_rd
    str r1,[r2,#12]
    ldr r1,[r6,#24]         // peak_l2
    str r1,[r2,#16]
    ldr r1,[r6,#40]         // peak_sw
    str r1,[r2,#20]
    ldr r1,[r6,#44]         // mic_err
    str r1,[r2,#24]
    b bi_send96

bi_spk_status:
    cmp r7,#96
    bne bi_fail
    ldr r6,=0x0080c650
    movs r0,#0
    str r0,[r6,#0x6c]       // clear spk_done
    adds r2,r6,#0
    adds r2,#0x70
    b bi_send96

bi_abort:
    cmp r7,#96
    bne bi_fail
    ldr r0,[r4,#0]
    cmp r0,#1
    beq bi_ab_mic
    cmp r0,#2
    beq bi_ab_spk
    b bi_ab_done
bi_ab_mic:
    ldr r6,=0x0080c780
    bl stop_adc
    b bi_ab_done
bi_ab_spk:
    ldr r6,=0x0080c650
    movs r0,#10
    str r0,[r6,#0x24]       // reason = 10 (aborted)
    bl spk_cleanup
bi_ab_done:
    bl scan_buttons
    ldr r2,=0x0080c7d0
    bl fill_ufw_status
    b bi_send96
bi_bleep:
    cmp r7,#96
    bne bi_fail
    bl bleep_play_core
    cmp r0,#0
    bne bb_ok
    adds r2,r4,#0
    adds r2,#0x90           // 0x0080c7d0
    bl zero_96
    b bi_send96
bb_ok:
    ldr r2,=0x0080c6c0      // 0x0080c650 + 0x70
    b bi_send96

bleep_play_core:
    push {r4-r7,lr}
    ldr r4,=0x0080c740
    bl ensure_shared_buf
    ldr r6,=0x0080c650
    cmp r0,#0
    bne bb_go
    movs r0,#1
    str r0,[r4,#0x2c]       // last_err = 1
    movs r0,#0
    pop {r4-r7,pc}
bb_go:
    // Load volume-scaled params matching SP11 (media_vol 1..5 in [r4+0x38])
    ldr r7,[r4,#0x38]
    cmp r7,#1
    bhs 1f
    movs r7,#1
1:  cmp r7,#5
    bls 2f
    movs r7,#5
2:  subs r7,#1              // idx 0..4
    adr r2,bleep_tbl
    ldrb r2,[r2,r7]         // (hp-1)<<7 | (step1/4)
    lsrs r5,r2,#7
    adds r5,#1              // r5 = hp_vol (1 or 2)
    lsls r7,r2,#25
    lsrs r7,r7,#23          // r7 = step1 = (b & 0x7f) * 4

    // Generate 200 ms two-tone triangle chirp directly in shared_buf (10*512 B = 2560 samples)
    adds r1,r0,#0           // dst ptr
    movs r2,#0
    movs r3,#64             // 128 zeros = 64 words
bb_lead:
    str r2,[r1]
    adds r1,#4
    subs r3,#1
    bne bb_lead
    // Tone 1: 92 cycles x 12 samples, step = r7
    movs r3,#92
    movs r0,#12
    adds r2,r7,#0
    bl bb_tone
    // Tone 2: 148 cycles x 8 samples, step = r7 * 3 / 2
    movs r3,#148
    movs r0,#8
    lsrs r2,r7,#1
    adds r2,r2,r7
    bl bb_tone
    // Tail: 144 zeros = 72 words
    movs r2,#0
    movs r3,#72
bb_tail:
    str r2,[r1]
    adds r1,#4
    subs r3,#1
    bne bb_tail

    adds r3,r6,#0
    adds r3,#0x70
    str r3,[r6,#0x08]       // spk_reply_ptr
    movs r3,#10
    str r3,[r6,#0x60]       // spk_next_seq = 10
    str r3,[r6,#0x64]       // spk_count = 10
    movs r3,#0
    str r3,[r6,#0x6c]       // spk_done = 0
    ldr r7,=0x0080c720
    str r3,[r7,#0]
    str r3,[r7,#4]
    str r3,[r7,#8]
    str r3,[r7,#12]
    str r3,[r6,#0x18]       // spk_ring_idx = 0
    movs r3,#10
    lsls r3,#16
    orrs r3,r5              // hp_vol
    str r3,[r6,#0x04]       // spk_cmd_word = (10<<16)|hp_vol
    movs r3,#2
    str r3,[r4,#0]          // mode = SPK
    bl spk_bleep_run
    movs r0,#0
    str r0,[r6,#0x6c]       // clear spk_done
    movs r0,#1
    pop {r4-r7,pc}

// r1=dst, r2=step, r3=cycles, r0=period (12 or 8)
bb_tone:
    push {r4-r7,lr}
    adds r4,r0,#0           // period
    lsrs r5,r4,#2           // q1 = period / 4
    subs r6,r4,r5           // q2 = period * 3 / 4
bt_cyc:
    movs r0,#0
    movs r7,#0
bt_ph:
    strh r0,[r1]
    adds r1,#2
    cmp r7,r5
    blo bt_add
    cmp r7,r6
    blo bt_sub
bt_add:
    adds r0,r0,r2
    b bt_nxt
bt_sub:
    subs r0,r0,r2
bt_nxt:
    adds r7,#1
    cmp r7,r4
    blo bt_ph
    subs r3,#1
    bne bt_cyc
    pop {r4-r7,pc}

.balign 4
bleep_tbl:
    .byte 24, 46, 84, 191, 212   // (hp-1)<<7 | (step1/4) for vol 1..5
.balign 4

spk_bleep_run:
    push {r4-r7,lr}
    b so_init

bi_send96:
    movs r1,#96
bi_copy:
    subs r1,#1
    ldrb r0,[r2,r1]
    strb r0,[r5,r1]
    bne bi_copy
    movs r0,#1
    pop {r4-r7,pc}

zero_96:
    movs r1,#0
    movs r3,#96
z96_lp:
    subs r3,#4
    str r1,[r2,r3]
    bne z96_lp
    bx lr

fill_ufw_status:
    push {r0,lr}
    bl zero_96
    ldr r1,=0x31574655      // "UFW1"
    str r1,[r2,#0]
    ldr r1,[r4,#8]          // tag_echo
    str r1,[r2,#4]
    ldr r1,[r4,#0]          // mode
    str r1,[r2,#8]
    ldr r1,[r4,#0x34]       // last_buttons
    str r1,[r2,#12]
    ldr r1,[r4,#0x18]       // led_frames
    str r1,[r2,#16]
    ldr r1,[r4,#0x24]       // mic_turns
    str r1,[r2,#20]
    ldr r1,[r4,#0x28]       // spk_turns
    str r1,[r2,#24]
    ldr r1,[r4,#0x2c]       // last_err
    str r1,[r2,#28]
    ldr r1,=0x0080c6b8
    ldr r1,[r1]             // shared_buf
    str r1,[r2,#32]
    ldr r1,[r4,#0x14]       // led_bright
    str r1,[r2,#36]
    pop {r0,pc}
.ltorg

// ---------------------------------------------------------------------------
// ensure_shared_buf() -> r0 = 16 KiB heap buffer (allocated once), or 0 fail
// ---------------------------------------------------------------------------
ensure_shared_buf:
    push {r4,lr}
    ldr r4,=0x0080c6b8      // state.shared_buf
    ldr r0,[r4]
    cmp r0,#0
    bne esb_ok
    movs r0,#1
    lsls r0,#14             // 16384 B
    ldr r3,=0x0080142f
    blx r3
    ldr r1,=0x0080d000
    cmp r0,r1
    blo esb_fail
    ldr r1,=0x00818000
    cmp r0,r1
    bhi esb_fail
    movs r1,#3
    tst r0,r1
    bne esb_fail
    str r0,[r4]
esb_ok:
    pop {r4,pc}
esb_fail:
    movs r0,#0
    pop {r4,pc}
.ltorg

// ---------------------------------------------------------------------------
// KEY1 button matrix scan delegated to CT01 scan_matrix_raw @ 0x0082300d
scan_buttons:
    push {r4,lr}
    ldr r4,=0x0080c740
    ldr r3,=0x0082300d
    blx r3
    str r0,[r4,#0x34]       // last_buttons
    pop {r4,pc}
.ltorg

// ---------------------------------------------------------------------------
// LED2 per-pixel 11x11 RGB frame encoder (AA 00 <660B> BB @ 0x008081b0)
// r0 = 512B input buf, r4 = 0x0080c740
// ---------------------------------------------------------------------------
led_frame_out:
    push {r4-r7,lr}
    sub sp,#12
    adds r4,r0,#0           // input buf
    ldr r6,=0x0080c740
    ldr r2,=363
    movs r1,#0
lf_val_rgb:
    ldrb r3,[r4,r1]
    cmp r3,#10
    bhi lf_fail_j
    adds r1,#1
    cmp r1,r2
    blo lf_val_rgb
    movs r2,#2
    lsls r2,#8
lf_val_pad:
    ldrb r3,[r4,r1]
    cmp r3,#0
    bne lf_fail_j
    adds r1,#1
    cmp r1,r2
    blo lf_val_pad
    b lf_ok
lf_fail_j:
    b lf_fail
lf_ok:
    ldr r5,=0x008081b0
    ldr r2,=672
    movs r1,#0
    movs r0,#0
lf_zero:
    str r0,[r5,r1]
    adds r1,#4
    cmp r1,r2
    blo lf_zero
    movs r0,#0xaa
    strb r0,[r5,#0]
    movs r0,#0
    strb r0,[r5,#1]
    ldr r2,=662
    movs r0,#0xbb
    strb r0,[r5,r2]

    adds r5,#2
    movs r0,#0
    str r0,[sp,#4]          // y = 0
lf_row:
    movs r0,#0
    str r0,[sp,#8]          // x = 0
lf_col:
    movs r0,#10
    ldr r1,[sp,#8]
    subs r0,r0,r1
    movs r2,#1
    lsls r2,r0              // mask = 1 << (10 - x)
    lsrs r3,r2,#8           // hi_bit
    movs r0,#0xff
    ands r2,r0              // lo_bit
    movs r1,#0              // c = 0
lf_ch:
    ldrb r0,[r4,r1]
    cmp r0,#0
    beq lf_ch_next
    mov r12,r1
    lsls r7,r1,#1
    adds r7,r5,r7
lf_plane:
    cmp r3,#0
    beq lf_plo
    ldrb r1,[r7,#0]
    orrs r1,r3
    strb r1,[r7,#0]
lf_plo:
    cmp r2,#0
    beq lf_pstep
    ldrb r1,[r7,#1]
    orrs r1,r2
    strb r1,[r7,#1]
lf_pstep:
    adds r7,#6
    subs r0,#1
    bne lf_plane
    mov r1,r12
lf_ch_next:
    adds r1,#1
    cmp r1,#3
    blo lf_ch
    adds r4,#3
    ldr r0,[sp,#8]
    adds r0,#1
    str r0,[sp,#8]
    cmp r0,#11
    blo lf_col
    adds r5,#60
    ldr r0,[sp,#4]
    adds r0,#1
    str r0,[sp,#4]
    cmp r0,#11
    blo lf_row

    ldr r0,[r6,#0x10]       // led_inited
    cmp r0,#0
    bne lf_bright
    movs r0,#38
    movs r1,#0
    bl gpio_out
    movs r0,#6
    movs r1,#1
    bl gpio_out
    movs r0,#41
    movs r1,#0
    bl gpio_out
    movs r0,#1
    movs r1,#1
    bl gpio_out
    movs r0,#150
    bl bounded_ms_delay
    movs r0,#41
    movs r1,#1
    ldr r3,=0x00809629
    blx r3
    movs r0,#80
    bl bounded_ms_delay
    movs r0,#1
    ldr r1,=150000
    ldr r3,=0x00809fd9      // uart_init(1, 150000)
    blx r3
    mov r1,sp
    movs r0,#0xaa
    strb r0,[r1,#0]
    movs r0,#2
    strb r0,[r1,#1]
    movs r0,#1
    strb r0,[r1,#2]
    movs r0,#0xbb
    strb r0,[r1,#3]
    mov r0,sp
    movs r1,#4
    bl uart_send_all
    cmp r0,#0
    beq lf_fail
    movs r0,#1
    str r0,[r6,#0x10]
    movs r0,#0xff
    str r0,[r6,#0x14]
lf_bright:
    ldr r4,[r6,#0x20]       // led_pending_bright
    ldr r0,[r6,#0x14]       // led_bright
    cmp r4,r0
    beq lf_send
    mov r1,sp
    movs r0,#0xaa
    strb r0,[r1,#0]
    movs r0,#1
    strb r0,[r1,#1]
    strb r4,[r1,#2]
    movs r0,#0xbb
    strb r0,[r1,#3]
    mov r0,sp
    movs r1,#4
    bl uart_send_all
    cmp r0,#0
    beq lf_fail
    str r4,[r6,#0x14]
lf_send:
    ldr r0,=0x008081b0
    ldr r1,=663
    bl uart_send_all
    cmp r0,#0
    beq lf_fail
    ldr r0,[r6,#0x18]
    adds r0,#1
    str r0,[r6,#0x18]       // led_frames++
    ldr r0,[r6,#0x1c]
    adds r0,#1
    str r0,[r6,#0x1c]       // led_seq_expected++
    movs r0,#1
    b lf_done
lf_fail:
    movs r0,#0
lf_done:
    add sp,#12
    pop {r4-r7,pc}

uart_send_all:
    push {r4-r7,lr}
    adds r4,r0,#0
    adds r5,r1,#0
usa_lp:
    cmp r5,#0
    beq usa_wait_end
    movs r7,#64
    cmp r5,r7
    bhs usa_go
    adds r7,r5,#0
usa_go:
    bl wait_uart_tx
    cmp r0,#0
    beq usa_err
    movs r0,#1
    adds r1,r4,#0
    adds r2,r7,#0
    ldr r3,=0x0080a2e1      // uart_write(1, ptr, chunk)
    blx r3
    cmp r0,#0
    beq usa_err
    adds r4,r4,r7
    subs r5,r5,r7
    b usa_lp
usa_wait_end:
    bl wait_uart_tx
    pop {r4-r7,pc}
usa_err:
    movs r0,#0
    pop {r4-r7,pc}

wait_uart_tx:
    ldr r1,=0x004f6004
    movs r2,#1
    lsls r2,#19
    ldr r3,=0x00040000
wut_lp:
    ldr r0,[r1]
    tst r0,r2
    bne wut_ok
    subs r3,#1
    bne wut_lp
    movs r0,#0
    bx lr
wut_ok:
    movs r0,#1
    bx lr

gpio_out:
    push {r4-r5,lr}
    adds r4,r0,#0
    adds r5,r1,#0
    movs r1,#1
    ldr r3,=0x0080969d
    blx r3
    adds r0,r4,#0
    adds r1,r5,#0
    ldr r3,=0x00809629
    blx r3
    pop {r4-r5,pc}
.ltorg

// ---------------------------------------------------------------------------
// MIS5 continuous room-mic capture (multi-turn safe)
// ---------------------------------------------------------------------------
mic_start:
    push {r4-r7,lr}
    ldr r4,=0x0080c740
    ldr r6,=0x0080c780
    bl ensure_shared_buf
    cmp r0,#0
    bne ms_have_buf
    b ms_fail
ms_have_buf:
    str r0,[r6,#32]         // mic_ring_buf = shared_buf
    movs r0,#0
    str r0,[r6,#0]          // mic_seq = 0
    str r0,[r6,#4]          // mic_active = 0
    str r0,[r6,#8]          // ring_rd = 0
    str r0,[r6,#24]         // peak_l2 = 0
    str r0,[r6,#28]         // wd_polls = 0
    str r0,[r6,#36]         // ring_wr = 0
    str r0,[r6,#40]         // peak_sw = 0
    str r0,[r6,#44]         // mic_err = 0

    movs r0,#38
    movs r1,#0
    bl gpio_out
    movs r0,#6
    movs r1,#1
    bl gpio_out
    bl bios_cold_pmu_init
    bl board_ldo_trim
    bl codec_sys_init

    movs r0,#0
    ldr r3,=0x00809b05      // l2_alloc(0)
    blx r3
    cmp r0,#0
    beq ms_fail
    movs r0,#0
    adds r1,r6,#0
    adds r1,#12
    adds r2,r6,#0
    adds r2,#16
    adds r3,r6,#0
    adds r3,#20
    ldr r7,=0x008098a9      // l2_query(0, &addr, &len, &id)
    blx r7
    cmp r0,#0
    beq ms_fail
    ldr r0,[r6,#16]
    ldr r1,=512
    cmp r0,r1
    bne ms_fail
    ldr r0,[r6,#20]
    cmp r0,#3
    bhi ms_fail
    lsls r1,r0,#9
    ldr r2,=0x00827000
    adds r1,r1,r2
    ldr r2,[r6,#12]
    cmp r1,r2
    bne ms_fail
    // Multi-turn L2 reset & enable
    movs r1,#0
    ldr r3,=0x00809911      // l2_clr_status(adc_id, 0)
    blx r3
    ldr r0,[r6,#20]
    bl l2_enable_bit
    ldr r0,[r6,#20]
    ldr r3,=0x00809945
    blx r3
    cmp r0,#0
    bne ms_fail

    movs r0,#8
    movs r1,#1
    ldr r3,=0x008095e9
    blx r3
    movs r0,#6
    movs r1,#1
    ldr r3,=0x008095e9
    blx r3
    movs r0,#6
    ldr r3,=0x008095b9
    blx r3
    ldr r4,=0x00400000
    .macro mod off,clear,set
    ldr r0,[r4,#\off]
    ldr r1,=\clear
    bics r0,r1
    ldr r1,=\set
    orrs r0,r1
    str r0,[r4,#\off]
    .endm
    mod 8,0x02800ff0,0x1170
    mod 0x64,0x1000,0
    mod 8,0,0x800000
    mod 0x28,3,2
    mod 0x58,0x04000000,0
    mod 0x6c,0,0x1000
    mod 0x5c,0x3ff,0
    mod 0x68,0x097e0014,0x46800140
    mod 0x68,0x1e00,0x1a00
    movs r0,#100
    bl bounded_ms_delay
    ldr r5,=0x00490000
    ldr r0,=0x8003
    str r0,[r5]
    movs r0,#1
    str r0,[r6,#4]          // mic_active = 1
    ldr r4,=0x0080c740
    str r0,[r4,#0]          // mode = MIC
    ldr r0,[r4,#0x24]
    adds r0,#1
    str r0,[r4,#0x24]       // mic_turns++
    movs r0,#0
    pop {r4-r7,pc}
ms_fail:
    ldr r4,=0x0080c740
    movs r0,#1
    str r0,[r4,#0x2c]       // last_err = 1
    pop {r4-r7,pc}
.ltorg

drain_l2:
    push {r4-r7,lr}
    ldr r0,[r6,#4]
    cmp r0,#1
    bne dl_ok
    ldr r0,[r6,#20]
    ldr r3,=0x00809945
    blx r3
    cmp r0,#0
    beq dl_ok
    cmp r0,#8
    bhs dl_full
    adds r4,r0,#0
    ldr r1,[r6,#24]
    cmp r0,r1
    bls dl_lp
    str r0,[r6,#24]
dl_lp:
    ldr r5,[r6,#36]         // ring_wr
    ldr r1,[r6,#8]          // ring_rd
    subs r2,r5,r1
    movs r3,#255
    cmp r2,r3
    bhi dl_swfull
    adds r2,#1
    ldr r1,[r6,#40]
    cmp r2,r1
    bls dl_cp
    str r2,[r6,#40]
dl_cp:
    movs r1,#7
    ands r1,r5
    lsls r1,#6
    ldr r2,[r6,#12]
    adds r1,r1,r2
    movs r2,#255
    ands r2,r5
    lsls r2,#6
    ldr r3,[r6,#32]
    adds r2,r2,r3
    movs r3,#16
dl_wd:
    ldmia r1!,{r7}
    stmia r2!,{r7}
    subs r3,#1
    bne dl_wd
    adds r5,#1
    str r5,[r6,#36]
    subs r4,#1
    beq dl_ok
    ldr r0,[r6,#20]
    ldr r3,=0x00809945
    blx r3
    cmp r0,#0
    beq dl_ok
    cmp r0,#8
    bhs dl_full
    ldr r1,[r6,#24]
    cmp r0,r1
    bls dl_lp
    str r0,[r6,#24]
    b dl_lp
dl_ok:
    movs r0,#0
    pop {r4-r7,pc}
dl_full:
    movs r0,#4
    pop {r4-r7,pc}
dl_swfull:
    movs r0,#5
    pop {r4-r7,pc}

mic_read:
    push {r4-r7,lr}
    sub sp,#8
    str r0,[sp,#4]          // host out buf
    ldr r4,=0x0080c740
    ldr r6,=0x0080c780
    ldr r0,[r4,#0x30]       // requested seq
    ldr r1,[r6,#0]          // mic_seq
    adds r1,#1
    cmp r0,r1
    bne mr_bad
    ldr r3,=4096
    cmp r0,r3
    bhi mr_bad
    str r1,[r6,#0]
    ldr r0,[r6,#4]          // mic_active
    cmp r0,#1
    bne mr_inactive
    movs r0,#0
    str r0,[r6,#28]         // wd_polls = 0
    ldr r5,=114688
mr_wait:
    ldr r0,[r6,#36]
    ldr r1,[r6,#8]
    subs r0,r1
    cmp r0,#7
    bhs mr_copy7
    bl drain_l2
    cmp r0,#0
    bne mr_derr
    ldr r0,[r6,#36]
    ldr r1,[r6,#8]
    subs r0,r1
    cmp r0,#7
    bhs mr_copy7
    subs r5,#1
    bne mr_wait
    movs r5,#2
    b mr_shut
mr_bad:
    movs r5,#9
    ldr r0,[r6,#4]
    cmp r0,#0
    beq mr_resp
    bl stop_adc
    b mr_resp
mr_inactive:
    ldr r5,[r6,#44]
    cmp r5,#0
    bne mr_resp
    movs r5,#3
    b mr_resp
mr_derr:
    adds r5,r0,#0
mr_shut:
    str r5,[r6,#44]
    bl stop_adc
    b mr_resp
mr_copy7:
    ldr r7,=0x008081f0      // scratch + 0x40
    movs r0,#7
    str r0,[sp,#0]
mr_blk:
    ldr r0,[r6,#8]
    movs r1,#255
    ands r1,r0
    adds r0,#1
    str r0,[r6,#8]
    lsls r1,#6
    ldr r2,[r6,#32]
    adds r1,r1,r2
    movs r2,#16
mr_wd:
    ldmia r1!,{r3}
    stmia r7!,{r3}
    subs r2,#1
    bne mr_wd
    ldr r0,[sp,#0]
    subs r0,#1
    str r0,[sp,#0]
    bne mr_blk
    bl drain_l2
    cmp r0,#0
    bne mr_derr
    movs r5,#0
    ldr r0,[r6,#0]
    ldr r1,=4096
    cmp r0,r1
    bne mr_resp
    bl stop_adc
mr_resp:
    bl scan_buttons
    ldr r2,=0x008081b0
    ldr r0,=0x314d4655      // "UFM1"
    str r0,[r2,#0]
    ldr r0,[r6,#0]          // seq
    str r0,[r2,#4]
    str r5,[r2,#8]          // status
    ldr r0,[r6,#8]          // ring_rd
    str r0,[r2,#12]
    ldr r0,[r6,#24]         // peak_l2
    str r0,[r2,#16]
    ldr r0,[r6,#40]         // peak_sw
    str r0,[r2,#20]
    ldr r0,[r4,#0x34]       // buttons
    str r0,[r2,#24]
    // Embed CT01 event_pending (bit 0) | (media_vol << 8) at offset 28
    ldr r1,=0x00824d00
    ldr r0,[r1,#0x74]       // evt_head
    ldr r3,[r1,#0x78]       // evt_tail
    cmp r0,r3
    beq 1f
    movs r0,#1
    b 2f
1:  movs r0,#0
2:  ldr r3,[r1,#0x58]       // media_vol
    lsls r3,#8
    orrs r0,r3
    str r0,[r2,#28]
    movs r0,#0
    movs r1,#32
mr_zpad:
    str r0,[r2,r1]
    adds r1,#4
    cmp r1,#64
    blo mr_zpad
    ldr r4,[sp,#4]
    movs r1,#2
    lsls r1,#8
mr_out:
    subs r1,#1
    ldrb r0,[r2,r1]
    cmp r5,#0
    beq mr_st
    cmp r1,#28
    blo mr_st
    movs r0,#0
mr_st:
    strb r0,[r4,r1]
    movs r0,#0
    strb r0,[r2,r1]
    cmp r1,#0
    bne mr_out
    add sp,#8
    pop {r4-r7,pc}

stop_adc:
    push {r4,lr}
    movs r0,#0
    str r0,[r6,#4]          // mic_active = 0
    ldr r4,=0x00400000
    ldr r1,=0x00490000
    str r0,[r1]
    // Cleanly clear MICBIAS, ADC mux, boost, PGA before any speaker turn
    mod 0x68,0x46801f00,0x54
    mod 0x6c,0x1000,0
    mod 0x28,0,3
    mod 8,0x00801ff0,0x02000000
    movs r0,#6
    movs r1,#0
    ldr r3,=0x008095e9
    blx r3
    movs r0,#8
    movs r1,#0
    ldr r3,=0x008095e9
    blx r3
    ldr r0,[r6,#20]         // adc_l2_id
    bl l2_disable_bit
    ldr r1,=0x0040008c
    ldr r0,[r1]
    movs r2,#1
    lsls r2,#29
    bics r0,r2
    str r0,[r1]
    ldr r4,=0x0080c740
    movs r0,#0
    str r0,[r4,#0]          // mode = IDLE
    pop {r4,pc}
.ltorg

l2_enable_bit:
    ldr r1,=0x0041002c
    ldr r2,[r1]
    movs r3,#1
    lsls r3,r0
    orrs r2,r3
    str r2,[r1]
    bx lr

l2_disable_bit:
    ldr r1,=0x0041002c
    ldr r2,[r1]
    movs r3,#1
    lsls r3,r0
    bics r2,r3
    str r2,[r1]
    bx lr

board_ldo_trim:
    ldr r1,=0x0040008c
    ldr r0,[r1]
    movs r2,#7
    lsls r2,#12
    bics r0,r2
    ldr r2,=0x80014008
    orrs r0,r2
    str r0,[r1]
    ldr r0,[r1]
    ldr r2,=0x1c0
    bics r0,r2
    ldr r2,=0x180
    orrs r0,r2
    str r0,[r1]
    bx lr
.ltorg

// ---------------------------------------------------------------------------
// SP11 double-buffered 16kHz speech playback (multi-turn safe, ramp @ 0x805600)
// ---------------------------------------------------------------------------
spk_out:
    push {r4-r7,lr}
    adds r4,r0,#0
    ldr r6,=0x0080c650
    ldr r5,[r6,#0x60]       // spk_next_seq
    cmp r5,#0
    bne so_have_buf
    bl ensure_shared_buf
    cmp r0,#0
    beq so_no_buf
so_have_buf:
    cmp r5,#32
    blo so_slot
    movs r0,#15
    tst r5,r0
    bne so_slot
so_wait:
    ldr r0,=0x0080c720
    ldr r1,[r0,#4]          // cursor
    lsrs r1,#12
    lsrs r2,r5,#4
    subs r2,#1
    cmp r1,r2
    bhs so_slot
    bl spk_service
    ldr r0,[r6,#0x6c]
    cmp r0,#0
    bne so_acc
    b so_wait
so_slot:
    ldr r0,[r6,#0x68]
    movs r1,#31
    ands r1,r5
    lsls r1,#9
    adds r0,r0,r1
    movs r1,#2
    lsls r1,#8
so_cp:
    subs r1,#1
    ldrb r2,[r4,r1]
    strb r2,[r0,r1]
    bne so_cp
    adds r5,#1
    str r5,[r6,#0x60]
    ldr r0,[r6,#0x64]
    cmp r5,#32
    beq so_init
    cmp r0,r5
    bne so_acc
    cmp r5,#32
    blo so_init
so_fin:
    bl spk_service
    ldr r0,[r6,#0x6c]
    cmp r0,#0
    beq so_fin
so_acc:
    bl spk_service
    movs r0,#1
    pop {r4-r7,pc}
so_no_buf:
    ldr r4,=0x0080c740
    movs r0,#0
    str r0,[r4,#0]          // mode = IDLE
    movs r0,#1
    str r0,[r4,#0x2c]       // last_err = 1
    movs r0,#0
    pop {r4-r7,pc}

so_init:
    adds r4,r6,#0
    adds r4,#0x70        // spk_reply[96]
    movs r0,#0
    movs r1,#0
si_zout:
    str r0,[r4,r1]
    adds r1,#4
    cmp r1,#96
    blo si_zout
    movs r1,#8
si_zst:
    str r0,[r6,r1]
    adds r1,#4
    cmp r1,#0x60
    blo si_zst
    str r4,[r6,#0x08]

    movs r0,#38
    movs r1,#0
    bl gpio_out
    movs r0,#6
    movs r1,#1
    bl gpio_out
    bl bios_cold_pmu_init
    movs r0,#3
    movs r1,#1
    bl gpio_out
    bl board_ldo_trim
    movs r0,#20
    bl bounded_ms_delay
    bl codec_sys_init

    movs r0,#5
    movs r1,#1
    ldr r3,=0x008095e9
    blx r3
    movs r0,#5
    ldr r3,=0x008095b9
    blx r3
    ldr r5,=0x00400000
    ldr r0,[r5,#0x08]
    ldr r1,=0x05000000
    bics r0,r1
    ldr r1,=0x013fe000
    orrs r0,r1
    str r0,[r5,#0x08]
    ldr r0,[r5,#0x64]
    movs r1,#1
    lsls r1,#13
    orrs r0,r1
    str r0,[r5,#0x64]
    ldr r0,[r5,#0x58]
    movs r1,#1
    lsls r1,#24
    orrs r0,r1
    lsls r1,#1
    bics r0,r1
    str r0,[r5,#0x58]
    ldr r0,=0x00480000
    movs r1,#0x2f
    str r1,[r0,#4]
    movs r1,#0x13
    str r1,[r0]

    movs r0,#1
    ldr r3,=0x00809b05      // l2_alloc(1)
    blx r3
    cmp r0,#0
    bne si_l2a
    movs r0,#1
    b si_fail
si_l2a:
    movs r0,#1
    adds r1,r6,#0
    adds r1,#0x0c
    adds r2,r6,#0
    adds r2,#0x10
    adds r3,r6,#0
    adds r3,#0x14
    ldr r7,=0x008098a9
    blx r7
    cmp r0,#0
    beq si_l2q_fail
    ldr r0,[r6,#0x10]
    ldr r1,=512
    cmp r0,r1
    bne si_l2q_fail
    ldr r0,[r6,#0x14]
    cmp r0,#3
    bls si_l2_ok
si_l2q_fail:
    movs r0,#2
    b si_fail
si_l2_ok:
    ldr r0,[r6,#0x0c]
    ldr r1,=0x00827000
    cmp r0,r1
    blo si_l2_conf
    ldr r1,=0x00827600
    cmp r0,r1
    bls si_l2_clr
si_l2_conf:
    movs r0,#8
    b si_fail
si_l2_clr:
    // Multi-turn L2 reset & enable
    ldr r0,[r6,#0x14]
    movs r1,#0
    ldr r3,=0x00809911      // l2_clr_status(dac_id, 0)
    blx r3
    ldr r0,[r6,#0x14]
    bl l2_enable_bit
    ldr r0,[r6,#0x14]
    ldr r3,=0x00809945
    blx r3
    str r0,[r6,#0x2c]
    str r0,[r6,#0x28]
    cmp r0,#0
    beq si_clk
    movs r0,#3
    b si_fail
si_clk:
    bl setup_dac_clocks
    cmp r0,#0
    beq si_ana
    movs r0,#4
    b si_fail
si_ana:
    bl analog_cold_start
    cmp r0,#0
    beq si_gain
    movs r0,#7
    b si_fail
si_gain:
    ldr r0,[r6,#0x04]
    lsls r0,#24
    lsrs r0,#24
    adr r1,hp_gain_tbl
    ldrb r0,[r1,r0]
    lsls r0,#20
    b si_gain_apply
.balign 4
hp_gain_tbl:
    .byte 0x00, 0x18, 0x14, 0x12, 0x11, 0x10, 0x00, 0x00
si_gain_apply:
    ldr r5,=0x0040005c
    ldr r1,[r5]
    ldr r2,=0x01f04000 @ clear FM line-in before enabling DAC
    bics r1,r2
    orrs r1,r0
    movs r2,#1
    lsls r2,#13
    orrs r1,r2
    str r1,[r5]
    movs r0,#38
    movs r1,#1
    ldr r3,=0x00809629
    blx r3
    bl snapshot_active_regs
    ldr r0,=0x00400104
    ldr r0,[r0]
    lsls r0,#6
    lsrs r0,#6
    str r0,[r6,#0x34]
    movs r5,#200
    lsls r5,#6              // 12800 warm-up frames (~400ms, ensures GPIO38 amp unmutes!)
si_warm:
    movs r0,#0
    movs r1,#0
    bl l2_push_word
    cmp r0,#0
    beq si_warm_ok
    movs r0,#5
    b si_fail
si_warm_ok:
    subs r5,#1
    bne si_warm
    ldr r0,=0x0080c720
    movs r1,#1
    str r1,[r0]             // spk_active = 1
    ldr r0,[r6,#0x60]
    ldr r1,[r6,#0x64]
    cmp r0,r1
    bne si_ret
    b so_fin
si_fail:
    str r0,[r6,#0x24]
    bl spk_cleanup
si_ret:
    movs r0,#1
    pop {r4-r7,pc}
.ltorg

spk_service:
    push {r4-r7,lr}
    ldr r6,=0x0080c650
    ldr r3,=0x0080c720
    ldr r0,[r3]
    cmp r0,#0
    bne ss_active
    pop {r4-r7,pc}
ss_active:
    ldr r4,[r3,#4]
    ldr r5,[r6,#0x64]
    lsls r5,#8
    subs r5,r5,r4
    ldr r0,[r6,#0x60]
    lsls r0,#8
    subs r0,r0,r4
    cmp r0,r5
    beq ss_play
    cmp r0,#32
    bhi ss_play
    ldr r0,[r3,#8]
    adds r0,#1
    str r0,[r3,#8]
    lsrs r0,#15
    beq ss_ret
    movs r0,#9
    str r0,[r6,#0x24]
    bl spk_cleanup
    pop {r4-r7,pc}
ss_play:
    movs r0,#0
    str r0,[r3,#8]
    ldr r0,[r6,#0x14]
    ldr r3,=0x00809945
    blx r3
    cmp r0,#0
    bne ss_filled
    ldrb r0,[r6,#5]
    cmp r0,#255
    beq ss_filled
    adds r0,#1
    strb r0,[r6,#5]
ss_filled:
    lsls r4,#19
    lsrs r4,#18
    ldr r0,[r6,#0x68]
    adds r4,r4,r0
ss_loop:
    movs r1,#0
    ldrsh r0,[r4,r1]
    movs r1,#2
    cmp r5,#1
    beq ss_dup
    ldr r2,[r6,#0x68]
    subs r3,r4,r2
    adds r3,#2
    lsrs r3,#14
    beq ss_next
    movs r1,#0
    ldrsh r1,[r2,r1]
    b ss_interp
ss_dup:
    movs r1,#0
ss_next:
    ldrsh r1,[r4,r1]
ss_interp:
    subs r1,r1,r0
    ldr r2,=13107
    muls r1,r2,r1
    lsls r0,#16
    movs r2,#1
    lsls r2,#15
    adds r0,r0,r2
    movs r7,#3
    movs r2,#1
    tst r5,r2
    beq ss_even
    adds r0,r0,r1
    subs r7,#1
ss_even:
    lsls r1,#1
ss_phase:
    push {r0,r1}
    asrs r0,#16
    movs r1,#63
    lsls r1,#4
    cmp r0,r1
    ble ss_min
    adds r0,r1,#0
ss_min:
    negs r1,r1
    cmp r0,r1
    bge ss_st
    adds r0,r1,#0
ss_st:
    lsls r0,#16
    lsrs r0,#16
    lsls r1,r0,#16
    orrs r0,r1
    movs r1,#1
    bl l2_push_word
    pop {r1,r2}
    cmp r0,#0
    beq ss_ok
    movs r0,#5
    str r0,[r6,#0x24]
    bl spk_cleanup
    pop {r4-r7,pc}
ss_ok:
    ldr r0,[r6,#0x1c]
    adds r0,#1
    str r0,[r6,#0x1c]
    adds r0,r1,r2
    adds r1,r2,#0
    subs r7,#1
    bne ss_phase
    adds r4,#2
    subs r5,#1
    movs r0,#31
    tst r5,r0
    bne ss_loop
    ldr r3,=0x0080c720
    ldr r0,[r3,#4]
    adds r0,#32
    str r0,[r3,#4]
    cmp r5,#0
    bne ss_ret
    movs r0,#0
    bl wait_status
    cmp r0,#0
    beq ss_done
    movs r0,#6
    str r0,[r6,#0x24]
    bl spk_cleanup
    pop {r4-r7,pc}
ss_done:
    ldr r0,=0x00400104
    ldr r0,[r0]
    lsls r0,#6
    lsrs r0,#6
    str r0,[r6,#0x44]
    movs r0,#0
    str r0,[r6,#0x24]
    bl spk_cleanup
ss_ret:
    pop {r4-r7,pc}
.ltorg

spk_cleanup:
    push {r4-r7,lr}
    ldr r0,=0x0080c720
    movs r1,#0
    str r1,[r0]
    movs r0,#38
    movs r1,#0
    ldr r3,=0x00809629
    blx r3
    ldr r5,=0x0040005c
    ldr r0,[r5]
    movs r1,#1
    lsls r1,#13
    bics r0,r1
    lsrs r0,#10
    lsls r0,#10
    str r0,[r5]
    ldr r0,[r5,#0x0c]
    movs r1,#0x40
    orrs r0,r1
    movs r1,#0x1f
    lsls r1,#17
    bics r0,r1
    str r0,[r5,#0x0c]
    ldr r5,=0x00400000
    ldr r0,[r5,#0x64]
    movs r1,#1
    lsls r1,#13
    bics r0,r1
    str r0,[r5,#0x64]
    ldr r0,=0x00480000
    ldr r1,[r0]
    movs r2,#1
    bics r1,r2
    str r1,[r0]
    ldr r0,[r5,#0x08]
    ldr r1,=0x00200000
    bics r0,r1
    ldr r1,=0x04000000
    orrs r0,r1
    str r0,[r5,#0x08]
    ldr r0,[r5,#0x10]
    movs r1,#1
    lsls r1,#9
    orrs r0,r1
    str r0,[r5,#0x10]
    movs r0,#5
    movs r1,#0
    ldr r3,=0x008095e9
    blx r3
    ldr r0,[r6,#0x14]         // dac_l2_id
    bl l2_disable_bit
    ldr r5,=0x0040008c
    ldr r0,[r5]
    movs r1,#1
    lsls r1,#29
    bics r0,r1
    str r0,[r5]
    movs r0,#5
    bl bounded_ms_delay
    movs r0,#3
    movs r1,#0
    ldr r3,=0x00809629
    blx r3
    movs r0,#1
    str r0,[r6,#0x6c]       // spk_done = 1
    ldr r4,=0x0080c740
    movs r0,#0
    str r0,[r4,#0]          // mode = IDLE
    ldr r0,[r4,#0x28]
    adds r0,#1
    str r0,[r4,#0x28]       // spk_turns++
    // Build 96-byte SP11 telemetry reply
    ldr r4,[r6,#0x08]
    cmp r4,#0
    bne sc_have_rptr
    adds r4,r6,#0
    adds r4,#0x70
    str r4,[r6,#0x08]
sc_have_rptr:
    ldr r0,=0x31315053      // "SP11"
    str r0,[r4,#0x00]
    ldr r0,[r6,#0x04]
    str r0,[r4,#0x04]
    ldr r0,[r6,#0x1c]
    str r0,[r4,#0x08]
    ldr r0,[r4,#0x10]
    cmp r0,#0
    bne sc_snap_ok
    bl snapshot_active_regs
sc_snap_ok:
    ldr r0,[r6,#0x5c]
    lsls r0,#24
    ldr r1,[r6,#0x24]
    lsls r1,#24
    lsrs r1,#8
    orrs r0,r1
    ldr r1,[r6,#0x20]
    lsls r1,#24
    lsrs r1,#16
    orrs r0,r1
    ldr r1,[r6,#0x28]
    lsls r1,#24
    lsrs r1,#24
    orrs r0,r1
    str r0,[r4,#0x0c]
    ldr r0,[r6,#0x0c]
    str r0,[r4,#0x48]
    ldr r1,[r6,#0x50]
    lsrs r2,r1,#3
    movs r3,#1
    ands r2,r3
    lsrs r1,#6
    ands r1,r3
    lsls r1,#1
    orrs r2,r1
    ldr r1,[r6,#0x58]
    lsrs r1,#3
    ands r1,r3
    lsls r1,#2
    orrs r2,r1
    ldr r1,[r6,#0x54]
    ands r1,r3
    lsls r1,#3
    orrs r2,r1
    ldr r0,[r6,#0x2c]
    lsls r0,#28
    lsls r2,#24
    orrs r0,r2
    ldr r1,[r6,#0x14]
    lsls r1,#29
    lsrs r1,#8
    orrs r0,r1
    ldr r1,[r6,#0x38]
    lsls r1,#29
    lsrs r1,#13
    orrs r0,r1
    ldr r1,[r6,#0x40]
    lsls r1,#24
    lsrs r1,#16
    orrs r0,r1
    ldr r1,[r6,#0x3c]
    lsls r1,#24
    lsrs r1,#24
    orrs r0,r1
    str r0,[r4,#0x4c]
    ldr r0,[r6,#0x30]
    str r0,[r4,#0x50]
    ldr r0,=0x0080c720
    ldr r0,[r0,#12]
    str r0,[r4,#0x54]
    ldr r0,[r6,#0x4c]
    lsls r0,#16
    ldr r1,[r6,#0x48]
    lsls r1,#16
    lsrs r1,#16
    orrs r0,r1
    str r0,[r4,#0x58]
    pop {r4-r7,pc}
.ltorg

snapshot_active_regs:
    push {r4,r5,lr}
    ldr r4,[r6,#0x08]
    ldr r5,=0x00400000
    ldr r0,[r5,#0x04]
    str r0,[r4,#0x10]
    ldr r0,[r5,#0x08]
    str r0,[r4,#0x14]
    ldr r0,[r5,#0x0c]
    str r0,[r4,#0x18]
    ldr r0,[r5,#0x10]
    str r0,[r4,#0x1c]
    ldr r0,[r5,#0x5c]
    str r0,[r4,#0x20]
    ldr r0,[r5,#0x64]
    str r0,[r4,#0x24]
    ldr r0,[r5,#0x68]
    str r0,[r4,#0x28]
    ldr r0,[r5,#0x6c]
    str r0,[r4,#0x2c]
    ldr r0,[r5,#0x50]
    str r0,[r6,#0x58]
    ldr r1,=0x00480000
    ldr r0,[r1,#0x00]
    lsls r0,#16
    lsrs r0,#16
    ldr r1,[r1,#0x04]
    lsls r1,#16
    orrs r0,r1
    str r0,[r4,#0x30]
    ldr r1,=0x00400080
    ldr r0,[r1,#0x00]
    str r0,[r6,#0x50]
    ldr r0,[r1,#0x04]
    str r0,[r4,#0x40]
    ldr r0,[r1,#0x08]
    str r0,[r4,#0x44]
    ldr r0,[r1,#0x0c]
    str r0,[r4,#0x34]
    ldr r0,[r1,#0x14]
    str r0,[r4,#0x38]
    ldr r0,[r1,#0x18]
    str r0,[r4,#0x3c]
    ldr r1,=0x00410020
    ldr r0,[r1,#0x00]
    str r0,[r4,#0x5c]
    ldr r0,[r1,#0x0c]
    str r0,[r6,#0x5c]
    pop {r4,r5,pc}

// ---------------------------------------------------------------------------
// Shared BIOS PMU / codec / delay / clock / ramp / L2 helpers
// ---------------------------------------------------------------------------
bios_cold_pmu_init:
    push {r4,r5,r7,lr}
    ldr r4,=0x00400050
    ldr r5,=0x00400080
    ldr r0,[r4,#0x18]
    movs r1,#0x80
    bics r0,r1
    str r0,[r4,#0x18]
    ldr r0,[r4,#0x1c]
    lsls r1,#16
    orrs r0,r1
    str r0,[r4,#0x1c]
    movs r0,#30
    bl bounded_ms_delay
    ldr r0,[r5,#0x24]
    ldr r1,=0x0807f400
    bics r0,r1
    ldr r1,=0x000003f8
    orrs r0,r1
    str r0,[r5,#0x24]
    ldr r1,=0x08000000
    orrs r0,r1
    str r0,[r5,#0x24]
    ldr r7,=0x00020000
    movs r2,#1
    lsls r2,#26
sar_lp:
    ldr r0,[r5,#0x2c]
    tst r0,r2
    bne sar_ok_l
    subs r7,#1
    bne sar_lp
    b sar_aft
sar_ok_l:
    ldr r3,=0x0080c650
    movs r0,#1
    str r0,[r3,#0x54]
sar_aft:
    ldr r0,[r5,#0x2c]
    orrs r0,r2
    str r0,[r5,#0x2c]
    ldr r0,[r5,#0x24]
    lsls r1,r2,#1
    bics r0,r1
    str r0,[r5,#0x24]
    ldr r0,[r5,#0x24]
    ldr r1,=0x00000400
    orrs r0,r1
    str r0,[r5,#0x24]
    ldr r0,[r5,#0x0c]
    ldr r1,=0x10020000
    orrs r0,r1
    ldr r1,=0x00000200
    bics r0,r1
    str r0,[r5,#0x0c]
    ldr r0,[r5,#0x18]
    movs r1,#0x67
    orrs r0,r1
    str r0,[r5,#0x18]
    ldr r0,[r4,#0x00]
    movs r1,#0x08
    orrs r0,r1
    str r0,[r4,#0x00]
    ldr r0,[r5,#0x14]
    movs r1,#1
    lsls r1,#17
    orrs r0,r1
    str r0,[r5,#0x14]
    movs r0,#5
    bl bounded_ms_delay
    ldr r0,[r5,#0x0c]
    movs r1,#1
    lsls r1,#29
    orrs r0,r1
    str r0,[r5,#0x0c]
    movs r0,#5
    bl bounded_ms_delay
    ldr r0,[r5,#0x0c]
    ldr r1,=0x00000400
    bics r0,r1
    lsls r1,#1
    orrs r0,r1
    str r0,[r5,#0x0c]
    pop {r4,r5,r7,pc}
.ltorg

bounded_ms_delay:
    push {r4,r5,r7,lr}
    adds r4,r0,#0
    ldr r1,=0x0040001c
    ldr r1,[r1]
    movs r2,#1
    lsls r2,#26
    tst r1,r2
    beq bd_fb
    adds r0,r4,#0
    ldr r3,=0x00809f99
    blx r3
    pop {r4,r5,r7,pc}
bd_fb:
    ldr r1,=2000
    muls r4,r1,r4
    cmp r4,#0
    beq bd_done
bd_sp:
    subs r4,#1
    bne bd_sp
bd_done:
    pop {r4,r5,r7,pc}

codec_sys_init:
    push {r4,r5,r7,lr}
    ldr r4,=0x00400000
    ldr r7,=0x00400094
    ldr r0,[r4,#0x08]
    ldr r1,=0x3ffffff8
    ands r0,r1
    ldr r1,=0xc0400001
    orrs r0,r1
    str r0,[r4,#0x08]
    ldr r0,[r4,#0x08]
    movs r1,#8
    orrs r0,r1
    str r0,[r4,#0x08]
    ldr r0,[r7]
    movs r1,#1
    bics r0,r1
    str r0,[r7]
    ldr r0,[r7]
    ldr r1,=0x80040008
    orrs r0,r1
    ldr r1,=0x00000104
    bics r0,r1
    str r0,[r7]
    lsls r0,#1
    lsrs r0,#1
    str r0,[r7]
    ldr r0,[r7]
    movs r1,#1
    orrs r0,r1
    str r0,[r7]
    ldr r0,[r4,#0x08]
    movs r1,#8
    bics r0,r1
    str r0,[r4,#0x08]
    ldr r5,=0x0040005c
    ldr r0,[r5]
    lsls r0,#2
    lsrs r0,#2
    str r0,[r5]
    ldr r0,[r5]
    movs r1,#1
    bics r0,r1
    str r0,[r5]
    movs r0,#100
    bl bounded_ms_delay
    ldr r0,[r4,#0x6c]
    ldr r1,=0x01800000
    orrs r0,r1
    ldr r1,=0x00001400
    bics r0,r1
    str r0,[r4,#0x6c]
    ldr r0,[r5]
    movs r1,#1
    orrs r0,r1
    str r0,[r5]
    ldr r0,[r5]
    ldr r1,=0xe0040000
    orrs r0,r1
    str r0,[r5]
    ldr r0,[r4,#0x68]
    ldr r1,=0x00000180
    bics r0,r1
    str r0,[r4,#0x68]
    ldr r0,[r4,#0x70]
    movs r1,#1
    lsls r1,#30
    bics r0,r1
    str r0,[r4,#0x70]
    pop {r4,r5,r7,pc}
.ltorg

setup_dac_clocks:
    push {r4,r5,r7,lr}
    sub sp,#0x14
    ldr r4,=0x00400000
    ldr r0,[r4,#0x04]
    movs r1,#0x3f
    ands r1,r0
    lsls r1,#2
    adds r1,#180
    ldr r2,=1000000
    muls r1,r2,r1
    lsrs r0,#27
    movs r2,#0xf
    ands r0,r2
    adds r0,#1
    adds r2,r0,#0
    adds r0,r1,#0
    adds r1,r2,#0
    bl udiv32
    str r0,[sp,#0x0c]
    ldr r1,=25000000
    bl udiv32
    adds r0,#1
    str r0,[sp,#0x10]
    movs r0,#0
    mvns r0,r0
    str r0,[sp,#0x00]
    ldr r0,[sp,#0x10]
    str r0,[sp,#0x04]
    movs r0,#0
    str r0,[sp,#0x08]
    movs r3,#0
sdc_osr:
    adr r0,osr_table
    lsls r1,r3,#1
    ldrh r2,[r0,r1]
    ldr r1,=16000
    muls r2,r1,r2
    ldr r5,[sp,#0x10]
    ldr r1,=256
    cmp r5,r1
    bhi sdc_next_osr
sdc_div:
    adds r0,r2,#0
    muls r0,r5,r0
    ldr r1,[sp,#0x0c]
    cmp r0,r1
    bhs sdc_ge
    subs r0,r1,r0
    b sdc_chk
sdc_ge:
    subs r0,r0,r1
sdc_chk:
    ldr r1,[sp,#0x00]
    cmp r0,r1
    bhs sdc_ndiv
    str r0,[sp,#0x00]
    str r5,[sp,#0x04]
    str r3,[sp,#0x08]
sdc_ndiv:
    adds r5,#1
    ldr r1,=256
    cmp r5,r1
    bls sdc_div
sdc_next_osr:
    adds r3,#1
    cmp r3,#8
    blo sdc_osr
    ldr r5,[sp,#0x04]
    cmp r5,#0
    beq sdc_z
    subs r5,#1
sdc_z:
    ldr r1,=255
    cmp r5,r1
    bls sdc_cl
    adds r5,r1,#0
sdc_cl:
    ldr r3,[sp,#0x08]
    str r3,[r6,#0x38]
    str r5,[r6,#0x3c]
    adr r0,osr_table
    lsls r1,r3,#1
    ldrh r0,[r0,r1]
    adds r1,r5,#1
    muls r0,r1,r0
    ldr r1,=1500
    bl udiv32
    cmp r0,#1
    blo sdc_sz
    subs r0,#1
sdc_sz:
    lsls r0,#24
    lsrs r0,#24
    str r0,[r6,#0x40]
    ldr r1,[r4,#0x08]
    movs r2,#1
    lsls r2,#24
    bics r1,r2
    str r1,[r4,#0x08]
    ldr r1,[r4,#0x10]
    ldr r2,=0x000002ff
    bics r1,r2
    orrs r1,r0
    movs r2,#1
    lsls r2,#8
    orrs r1,r2
    str r1,[r4,#0x10]
    ldr r7,=0x00020000
sdc_poll:
    ldr r1,[r4,#0x10]
    ands r1,r2
    beq sdc_ok
    subs r7,#1
    bne sdc_poll
    movs r0,#1
    add sp,#0x14
    pop {r4,r5,r7,pc}
sdc_ok:
    ldr r1,[r4,#0x08]
    ldr r2,=0x001fe000
    bics r1,r2
    lsls r2,r5,#13
    orrs r1,r2
    str r1,[r4,#0x08]
    ldr r3,[r6,#0x38]
    ldr r1,[r4,#0x64]
    movs r2,#7
    lsls r2,#14
    bics r1,r2
    lsls r2,r3,#14
    orrs r1,r2
    str r1,[r4,#0x64]
    ldr r1,[r4,#0x08]
    movs r2,#1
    lsls r2,#21
    orrs r1,r2
    str r1,[r4,#0x08]
    lsls r2,#3
    orrs r1,r2
    str r1,[r4,#0x08]
    ldr r1,[r4,#0x5c]
    movs r2,#1
    lsls r2,#12
    orrs r1,r2
    str r1,[r4,#0x5c]
    bics r1,r2
    str r1,[r4,#0x5c]
    movs r0,#0
    add sp,#0x14
    pop {r4,r5,r7,pc}
.ltorg

analog_cold_start:
    push {r4,r5,r7,lr}
    ldr r4,=0x0040005c
    ldr r0,[r4,#0x0c]
    movs r1,#0x40
    bics r0,r1
    str r0,[r4,#0x0c]
    ldr r0,[r4]
    movs r1,#0x19
    bics r0,r1
    str r0,[r4]
    ldr r0,[r4]
    movs r1,#1
    lsls r1,#16
    bics r0,r1
    str r0,[r4]
    movs r0,#1
    bl bounded_ms_delay
    ldr r0,[r4]
    ldr r1,=0xe0040000
    orrs r0,r1
    str r0,[r4]
    ldr r0,[r4]
    movs r1,#0xf
    lsls r1,#25
    bics r0,r1
    str r0,[r4]
    movs r0,#1
    bl bounded_ms_delay
    ldr r0,[r4]
    movs r1,#1
    lsls r1,#17
    bics r0,r1
    str r0,[r4]
    movs r0,#1
    bl bounded_ms_delay
    movs r7,#28
acs_bias:
    ldr r0,[r4]
    movs r1,#1
    lsls r1,r7
    orrs r0,r1
    str r0,[r4]
    movs r0,#1
    bl bounded_ms_delay
    subs r7,#1
    cmp r7,#25
    bhs acs_bias
    ldr r0,[r4]
    lsls r0,#3
    lsrs r0,#3
    str r0,[r4]
    movs r0,#1
    bl bounded_ms_delay
    ldr r0,[r4]
    movs r1,#1
    lsls r1,#18
    bics r0,r1
    str r0,[r4]
    movs r0,#1
    bl bounded_ms_delay
    ldr r0,[r4]
    movs r1,#3
    lsls r1,#10
    bics r0,r1
    str r0,[r4]
    ldr r0,[r4]
    movs r1,#1
    lsls r1,#12
    orrs r0,r1
    str r0,[r4]
    bics r0,r1
    str r0,[r4]
    ldr r0,[r4]
    movs r1,#0x1f
    lsls r1,#5
    bics r0,r1
    str r0,[r4]
    ldr r0,[r4]
    ldr r1,=0xe0040000
    orrs r0,r1
    str r0,[r4]
    ldr r0,=0x00480000
    ldr r1,[r0]
    movs r2,#2
    bics r1,r2
    str r1,[r0]
    orrs r1,r2
    str r1,[r0]
    ldr r0,=0x80008000
    movs r1,#0
    bl l2_push_word
    cmp r0,#0
    bne acs_fail_j
    ldr r0,[r6,#0x4c]
    adds r0,#1
    str r0,[r6,#0x4c]
    ldr r0,=0x80008000
    movs r1,#0
    bl l2_flush_pad
    cmp r0,#0
    bne acs_fail_j
    movs r0,#0
    bl wait_status
    cmp r0,#0
    bne acs_fail_j
    b acs_vcm_go
acs_fail_j:
    b acs_fail
acs_vcm_go:
    ldr r0,[r4,#0x10]
    movs r1,#1
    lsls r1,#14
    orrs r0,r1
    str r0,[r4,#0x10]
    ldr r0,[r4,#0x0c]
    movs r1,#0x1f
    lsls r1,#17
    bics r0,r1
    adds r7,r0,#0
    adr r2,vcm_table
    ldrh r1,[r2,#0]
    lsls r1,#17
    orrs r1,r7
    str r1,[r4,#0x0c]
    ldr r0,[r4]
    movs r1,#6
    bics r0,r1
    str r0,[r4]
    ldrh r0,[r2,#2]
    bl bounded_ms_delay
    movs r3,#1
acs_vcm:
    push {r3}
    adr r2,vcm_table
    lsls r0,r3,#2
    adds r2,r2,r0
    ldrh r1,[r2,#0]
    ldrh r0,[r2,#2]
    cmp r1,#0xff
    bne acs_cur
    push {r0}
    ldr r1,[r4,#0x10]
    movs r2,#1
    lsls r2,#13
    bics r1,r2
    str r1,[r4,#0x10]
    pop {r0}
    bl bounded_ms_delay
    ldr r1,[r4,#0x10]
    movs r2,#1
    lsls r2,#13
    orrs r1,r2
    str r1,[r4,#0x10]
    b acs_vnext
acs_cur:
    lsls r1,#17
    orrs r1,r7
    str r1,[r4,#0x0c]
    cmp r0,#0
    beq acs_vnext
    bl bounded_ms_delay
acs_vnext:
    pop {r3}
    adds r3,#1
    cmp r3,#19
    blo acs_vcm
    // Stock anti-pop DC ramp relocated to 0x00805600 (dead SD/MMC slot)
    ldr r7,=0x00805600
    ldr r3,=804
acs_ramp:
    ldr r0,[r7]
    push {r3}
    movs r1,#0
    bl l2_push_word
    pop {r3}
    cmp r0,#0
    bne acs_fail
    ldr r0,[r6,#0x4c]
    adds r0,#1
    str r0,[r6,#0x4c]
    adds r7,#4
    subs r3,#1
    bne acs_ramp
    subs r7,#4
    ldr r0,[r7]
    movs r1,#0
    bl l2_flush_pad
    cmp r0,#0
    bne acs_fail
    movs r0,#0
    bl wait_status
    cmp r0,#0
    bne acs_fail
    ldr r0,[r4,#0x10]
    movs r1,#1
    lsls r1,#13
    orrs r0,r1
    str r0,[r4,#0x10]
    ldr r0,[r4,#0x0c]
    movs r1,#0x1f
    lsls r1,#17
    bics r0,r1
    movs r1,#0x0f
    lsls r1,#18
    orrs r0,r1
    str r0,[r4,#0x0c]
    ldr r0,[r4,#0x10]
    movs r1,#1
    lsls r1,#14
    bics r0,r1
    str r0,[r4,#0x10]
    movs r0,#0
    movs r1,#0
    bl l2_push_word
    cmp r0,#0
    bne acs_fail
    ldr r0,[r6,#0x4c]
    adds r0,#1
    str r0,[r6,#0x4c]
    movs r0,#0
    movs r1,#0
    bl l2_flush_pad
    cmp r0,#0
    bne acs_fail
    movs r0,#0
    bl wait_status
    cmp r0,#0
    bne acs_fail
    movs r0,#5
    bl bounded_ms_delay
    ldr r0,[r4]
    ldr r1,=0xe0040000
    bics r0,r1
    str r0,[r4]
    ldr r0,=0x00480000
    ldr r1,[r0]
    movs r2,#2
    bics r1,r2
    str r1,[r0]
    orrs r1,r2
    str r1,[r0]
    movs r0,#0
    pop {r4,r5,r7,pc}
acs_fail:
    movs r0,#1
    pop {r4,r5,r7,pc}
.ltorg

l2_push_word:
    push {r4,r5,lr}
    adds r4,r1,#0
    ldr r1,[r6,#0x18]
    ldr r2,[r6,#0x0c]
    lsls r3,r1,#2
    str r0,[r2,r3]
    adds r1,#1
    lsls r1,#25
    lsrs r1,#25
    str r1,[r6,#0x18]
    lsls r0,r1,#28
    bne lpw_ok
    cmp r4,#0
    beq lpw_nc
    ldr r0,[r6,#0x48]
    adds r0,#1
    str r0,[r6,#0x48]
lpw_nc:
    movs r0,#6
    bl wait_status
    cmp r0,#6
    bhi lpw_tmo
lpw_ok:
    movs r0,#0
    pop {r4,r5,pc}
lpw_tmo:
    movs r0,#1
    pop {r4,r5,pc}

l2_flush_pad:
    push {r4,r5,lr}
    adds r4,r0,#0
    adds r5,r1,#0
lfp_lp:
    ldr r0,[r6,#0x18]
    lsls r0,#28
    beq lfp_ok
    adds r0,r4,#0
    adds r1,r5,#0
    bl l2_push_word
    cmp r0,#0
    bne lfp_err
    cmp r5,#0
    bne lfp_lp
    ldr r0,[r6,#0x4c]
    adds r0,#1
    str r0,[r6,#0x4c]
    b lfp_lp
lfp_ok:
    movs r0,#0
lfp_err:
    pop {r4,r5,pc}

wait_status:
    push {r4,r5,r7,lr}
    adds r4,r0,#0
    ldr r5,=0x00020000
    ldr r7,=0x00809945
ws_lp:
    ldr r0,[r6,#0x14]
    blx r7
    str r0,[r6,#0x28]
    ldr r1,[r6,#0x30]
    adds r1,#1
    str r1,[r6,#0x30]
    ldr r1,[r6,#0x20]
    cmp r0,r1
    bls ws_nm
    str r0,[r6,#0x20]
ws_nm:
    cmp r0,r4
    bls ws_done
    subs r5,#1
    bne ws_lp
ws_done:
    pop {r4,r5,r7,pc}

udiv32:
    cmp r1,#0
    beq ud_z
    movs r2,#0
    movs r3,#1
ud_al:
    cmp r1,#0
    bmi ud_sub
    cmp r1,r0
    bhs ud_sub
    lsls r1,#1
    lsls r3,#1
    bpl ud_al
ud_sub:
    cmp r0,r1
    blo ud_sk
    subs r0,r0,r1
    orrs r2,r3
ud_sk:
    lsrs r1,#1
    lsrs r3,#1
    bne ud_sub
    adds r0,r2,#0
    bx lr
ud_z:
    movs r0,#0
    bx lr

.balign 4
osr_table:
    .hword 256, 272, 264, 248, 240, 136, 128, 120

.balign 4
vcm_table:
    .hword 30, 5
    .hword 16, 5
    .hword 15, 30
    .hword 16, 8
    .hword 30, 10
    .hword 16, 1
    .hword 30, 0
    .hword 255, 1
    .hword 16, 1
    .hword 15, 1
    .hword 14, 1
    .hword 7, 1
    .hword 12, 1
    .hword 6, 1
    .hword 3, 1
    .hword 8, 1
    .hword 4, 1
    .hword 2, 1
    .hword 1, 1

.ltorg
