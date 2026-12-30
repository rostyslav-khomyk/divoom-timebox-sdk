// CT01 — Autonomous On-Device Controls, 3-Mode Volume, Menu, Clock, Running Text,
// FM Station Marquee/Logos & Display Engine @ 0x00823000 (8 KiB = 2 x 4 KiB blocks).
//
// RAM layout (well below SVC stack 0x00825ffc / IRQ stack 0x00826ffc):
//   0x00823000..0x00824a5f (6,752 B max): Thumb-1 code + fonts + station/menu tables
//   0x00824a60..0x00824cff (  672 B):     private AA 00 UART1 packet buffer (663 B + pad)
//   0x00824d00..0x00824dff (  256 B):     CT01 scalar + extended state (r6 = 0x00824d00)
//   0x00824e00..0x00824eff (  256 B):     16-entry x 8 B event ring
//   0x00824f00..0x00824f7f (  128 B):     marquee_buf (normalized text, <= 80 chars)
//   0x00824f80..0x00824fdf (   96 B):     internal 96 B FM02 reply scratch
//
// Entry table @ 0x00823000:
//   +0x00 (0x00823001): ctrl_tick()                                    (from idle_hook / usb_poll_hook)
//   +0x04 (0x00823005): ctrl_cmd(r0=out96, r1=subop, r2=arg16, r3=tag) (from UFW1 op=10 OP_CTRL)
//   +0x08 (0x00823009): ctrl_text(r0=buf512, r1=rgb_flags, r2=step_ms) (from UFW1 op=11 OP_TEXT)
//   +0x0c (0x0082300d): scan_matrix_raw() -> r0=10-bit button mask     (shared with UFW1 scan_buttons)
.syntax unified
.cpu arm926ej-s
.thumb
.text

.equ CT_BASE,     0x00823000
.equ AA_BUF,      0x00824a60
.equ CT_STATE,    0x00824d00
.equ EVT_RING,    0x00824e00
.equ MARQ_BUF,    0x00824f00
.equ FM_SCRATCH,  0x00824f80
.equ UFW_STATE,   0x0080c740
.equ FM_ENTRY,    0x00822001
.equ MIC_POLL,    0x00806a15
.equ LOCAL_BLEEP, 0x00806a19

// ---------------------------------------------------------------------------
// Entry table (strictly 4-byte spaced) + long-range BL trampolines
// ---------------------------------------------------------------------------
.balign 4
entry_tick:
    b j_tick
.org 4
entry_cmd:
    b j_cmd
.org 8
entry_text:
    b j_text
.org 12
entry_scan:
    b j_scan

j_tick:
    push {r4,lr}
    bl ctrl_tick
    pop {r4,pc}
j_cmd:
    push {r4,lr}
    bl ctrl_cmd
    pop {r4,pc}
j_text:
    push {r4,lr}
    bl ctrl_text
    pop {r4,pc}
j_scan:
    push {r4,lr}
    bl scan_matrix_raw
    pop {r4,pc}

// ---------------------------------------------------------------------------
// Helper: r2 = CT_STATE + 0x80 (extended state)
// ---------------------------------------------------------------------------
// (inline: adds r2,r6,#0; adds r2,#0x80)

// ---------------------------------------------------------------------------
// ctrl_tick() — autonomous main loop worker (runs in IDLE and MIC modes!)
// ---------------------------------------------------------------------------
ctrl_tick:
    push {r4-r7,lr}
    ldr r6,=CT_STATE
    ldr r0,[r6,#0x04]       // reentry guard
    cmp r0,#0
    beq 1f
    b ct_ret
1:  movs r0,#1
    str r0,[r6,#0x04]

    ldr r0,[r6,#0x00]       // inited
    cmp r0,#0
    bne ct_inited
    bl ctrl_init
ct_inited:
    bl update_time

    // Scan & debounce keys >= 2 ms interval even during MIC / SPK!
    ldr r0,[r6,#0x10]       // ms_now
    ldr r1,[r6,#0x14]       // last_scan_ms
    subs r2,r0,r1
    cmp r2,#2
    blo ct_after_scan
    ldr r3,[r6,#0x18]       // scan_count
    cmp r3,#0
    beq ct_no_gap
    ldr r1,[r6,#0x1c]       // max_scan_gap_ms
    cmp r2,r1
    bls ct_no_gap
    str r2,[r6,#0x1c]
ct_no_gap:
    str r0,[r6,#0x14]
    adds r3,#1
    str r3,[r6,#0x18]
    bl scan_and_debounce
ct_after_scan:

    // Run clock/overlay/marquee/UART in IDLE(0) or MIC(1); skip during SPK(2)
    ldr r4,=UFW_STATE
    ldr r0,[r4,#0]
    cmp r0,#2
    bhs ct_unlock

    // Deferred FM hardware start once UFW1 returns to IDLE(0)
    cmp r0,#0
    bne ct_no_pend_fm
    adds r2,r6,#0
    adds r2,#0x80
    ldr r0,[r2,#0x50]       // fm_pending_hw_on
    cmp r0,#0
    beq ct_no_pend_fm
    movs r0,#0
    str r0,[r2,#0x50]
    ldr r0,[r6,#0x40]
    cmp r0,#1               // still MODE_FM?
    bne ct_no_pend_fm
    movs r1,#1              // SUBOP_ON
    ldr r2,[r6,#0x48]
    bl call_fm
    bl fm_apply_level
ct_no_pend_fm:

    bl advance_clock

    // 10s local PTT watchdog so cyan LISTEN mic can never get stuck if host is silent
    adds r2,r6,#0
    adds r2,#0x80
    ldr r0,[r2,#0x4c]       // ptt_until_ms
    cmp r0,#0
    beq ct_no_ptt_to
    ldr r1,[r6,#0x10]       // ms_now
    subs r3,r1,r0
    bmi ct_no_ptt_to
    movs r0,#0
    str r0,[r2,#0x4c]
    ldr r0,[r6,#0x40]
    cmp r0,#2               // MODE_FM_MUTED -> resume FM if IDLE
    beq ct_ptt_to_fm
    cmp r0,#4               // MODE_UI_ICON
    bne ct_no_ptt_to
    ldr r0,[r2,#0x0c]       // ui_icon
    cmp r0,#1               // UI_LISTEN -> revert to CLOCK
    bne ct_no_ptt_to
    movs r0,#0
    str r0,[r6,#0x40]
    b ct_ptt_to_dirty
ct_ptt_to_fm:
    ldr r1,=UFW_STATE
    ldr r1,[r1,#0]
    cmp r1,#0
    bne ct_no_ptt_to
    bl fm_ensure_unmuted
ct_ptt_to_dirty:
    movs r0,#1
    str r0,[r6,#0x60]
    ldr r0,[r6,#0x64]
    adds r0,#1
    str r0,[r6,#0x64]
ct_no_ptt_to:

    // Overlay expiry (5s volume ladder or 550ms menu saved checkmark)
    ldr r0,[r6,#0x5c]       // overlay_until_ms
    cmp r0,#0
    beq ct_no_ovl
    ldr r1,[r6,#0x10]       // ms_now
    subs r2,r1,r0
    bmi ct_no_ovl
    movs r0,#0
    str r0,[r6,#0x5c]
    adds r2,r6,#0
    adds r2,#0x80
    str r0,[r2,#0x08]       // overlay_kind = 0
    movs r0,#1
    str r0,[r6,#0x60]       // dirty = 1
    ldr r0,[r6,#0x64]
    adds r0,#1
    str r0,[r6,#0x64]
ct_no_ovl:

    // On-device marquee advance
    adds r2,r6,#0
    adds r2,#0x80
    ldr r0,[r2,#0x30]       // marquee_active
    cmp r0,#0
    beq ct_no_marq
    ldr r1,[r6,#0x10]       // ms_now
    ldr r3,[r2,#0x40]       // marquee_next_ms
    subs r3,r1,r3
    bmi ct_no_marq
    ldr r3,[r2,#0x3c]       // marquee_step_ms
    adds r1,r1,r3
    str r1,[r2,#0x40]
    ldr r1,[r2,#0x38]       // marquee_px
    adds r1,#1
    ldr r3,[r2,#0x34]       // marquee_len
    movs r4,#6
    muls r3,r4,r3
    adds r3,#11             // total cols = 11 + len*6
    cmp r1,r3
    bls cm_keep
    cmp r0,#2               // loop?
    beq cm_wrap
    movs r0,#0
    str r0,[r2,#0x30]       // one-shot finished -> draw underlying mode!
    movs r1,#0
    b cm_keep
cm_wrap:
    movs r1,#0
cm_keep:
    str r1,[r2,#0x38]
    movs r0,#1
    str r0,[r6,#0x60]
ct_no_marq:

    // Flush coalesced dirty frame
    ldr r0,[r6,#0x60]
    cmp r0,#0
    beq ct_unlock
    movs r0,#0
    str r0,[r6,#0x60]
    bl render_current_frame

ct_unlock:
    movs r0,#0
    str r0,[r6,#0x04]
ct_ret:
    pop {r4-r7,pc}

ctrl_init:
    push {r4,lr}
    movs r0,#1
    str r0,[r6,#0x00]       // inited = 1
    str r0,[r6,#0x4c]       // fm_muted = 1 (boot straight to 24h Clock, never FM!)
    ldr r0,=1007
    str r0,[r6,#0x48]       // default Qmusic 100.7
    movs r0,#3
    str r0,[r6,#0x58]       // default media_vol = 3
    ldr r0,=0x0000010a
    str r0,[r6,#0x70]       // default clock color Red (10,1,0)
    adds r2,r6,#0
    adds r2,#0x80
    movs r0,#3
    str r0,[r2,#0x1c]       // saved_bright_idx = 3 (80)
    bl read_timer26
    str r0,[r6,#0x08]       // prev_ticks
    ldr r1,=UFW_STATE
    ldr r0,[r1,#0x10]       // only auto-draw clock on cold boot (led_inited==0)
    cmp r0,#0
    bne 1f
    movs r0,#1
    str r0,[r6,#0x60]       // dirty = 1
1:  pop {r4,pc}

// ---------------------------------------------------------------------------
// read_timer26() -> r0 = de-glitched 26-bit down-counter @ 0x00400104
// Reads twice; if t1 < t2 or (t1 - t2) > 255 ticks (ripple borrow / reload),
// re-reads a 3rd sample.
// ---------------------------------------------------------------------------
read_timer26:
    ldr r1,=0x00400104
    ldr r2,[r1]
    lsls r2,#6
    lsrs r2,#6              // t1
    ldr r0,[r1]
    lsls r0,#6
    lsrs r0,#6              // t2
    cmp r2,r0
    blo rt_retry
    subs r3,r2,r0
    cmp r3,#255
    bls rt_done
rt_retry:
    ldr r0,[r1]
    lsls r0,#6
    lsrs r0,#6              // t3
rt_done:
    bx lr

// ---------------------------------------------------------------------------
// update_time() — 26 MHz 26-bit down-counter @ 0x00400104, reload 0x03197500
// Guards against asynchronous ripple-borrow upward glitches (< 4,000,000 ticks)
// so glitches add 0 ms instead of a false +2,000 ms wraparound jump!
// ---------------------------------------------------------------------------
update_time:
    push {lr}
    bl read_timer26
    pop {r3}
    mov lr,r3
    ldr r2,[r6,#0x08]
    cmp r0,r2
    bhi ut_chk_wrap
    str r0,[r6,#0x08]
    subs r3,r2,r0
    b ut_acc
ut_chk_wrap:
    subs r3,r0,r2
    ldr r1,=4000000         // ~154 ms at 26 MHz: smaller upward jump is a glitch!
    cmp r3,r1
    blo ut_glitch_ret
    str r0,[r6,#0x08]
    ldr r3,=0x03197500
    cmp r0,r3
    bls 1f
    movs r3,#1
    lsls r3,#26             // 0x04000000 full 26-bit fallback
1:  subs r3,r3,r0
    adds r3,r3,r2
ut_acc:
    ldr r1,[r6,#0x0c]
    adds r1,r1,r3
    ldr r2,=26000
    cmp r1,r2
    blo ut_save_rem
    movs r3,#0
ut_lp:
    subs r1,r1,r2
    adds r3,#1
    cmp r1,r2
    bhs ut_lp
    ldr r0,[r6,#0x10]
    adds r0,r0,r3
    str r0,[r6,#0x10]
ut_save_rem:
    str r1,[r6,#0x0c]
ut_glitch_ret:
    bx lr

// ---------------------------------------------------------------------------
// advance_clock() — ticks local HH:MM:SS every 1000 ms
// ---------------------------------------------------------------------------
advance_clock:
    ldr r0,[r6,#0x10]
    ldr r1,[r6,#0x68]
    subs r2,r0,r1
    ldr r3,=1000
    cmp r2,r3
    blo ac_done
    adds r1,r1,r3
    str r1,[r6,#0x68]
    ldr r0,[r6,#0x6c]
    lsrs r1,r0,#16
    movs r2,#0xff
    ands r1,r2
    lsrs r2,r0,#8
    movs r3,#0xff
    ands r2,r3
    ands r0,r3
    adds r1,#1
    cmp r1,#60
    blo ac_store
    movs r1,#0
    adds r2,#1
    cmp r2,#60
    blo ac_mark
    movs r2,#0
    adds r0,#1
    cmp r0,#24
    blo ac_mark
    movs r0,#0
ac_mark:
    ldr r3,[r6,#0x40]
    cmp r3,#0
    bne ac_store
    movs r3,#1
    str r3,[r6,#0x60]
ac_store:
    lsls r2,#8
    lsls r1,#16
    orrs r0,r2
    orrs r0,r1
    str r0,[r6,#0x6c]
ac_done:
    bx lr

// ---------------------------------------------------------------------------
// scan_matrix_raw() -> r0 = 10-bit button mask (shared with UFW1 scan_buttons)
// ---------------------------------------------------------------------------
scan_matrix_raw:
    push {r4-r7,lr}
    movs r5,#0
    ldr r7,=0x0080969d      // gpio_set_dir
    ldr r4,=UFW_STATE
    ldr r0,[r4,#0x0c]       // btn_inited
    cmp r0,#1
    beq smr_scan
    movs r0,#1
    str r0,[r4,#0x0c]
    .irp pin,0,2,34,47,48,49
    movs r0,#\pin
    movs r1,#0
    blx r7
    .endr
    .irp pin,47,48,49
    movs r0,#\pin
    movs r1,#0
    ldr r3,=0x00809629
    blx r3
    .endr
smr_scan:
    movs r4,#49
smr_col:
    adds r0,r4,#0
    movs r1,#1
    blx r7
    movs r0,#150
smr_w:
    subs r0,#1
    bne smr_w
    ldr r0,=0x004000bc
    ldr r1,[r0]
    ldr r2,[r0,#4]
    movs r0,#4
    ands r2,r0
    ands r0,r1
    lsrs r0,#1
    orrs r2,r0
    movs r0,#1
    ands r0,r1
    orrs r2,r0
    movs r0,#7
    eors r2,r0
    lsls r5,#3
    orrs r5,r2
    adds r0,r4,#0
    movs r1,#0
    blx r7
    subs r4,#1
    cmp r4,#47
    bge smr_col
    ldr r0,=0x0040009c
    ldr r0,[r0]
    lsrs r0,#20
    movs r1,#1
    ands r0,r1
    lsls r0,#9
    orrs r5,r0
    adds r0,r5,#0
    pop {r4-r7,pc}

// ---------------------------------------------------------------------------
// scan_and_debounce() — 15ms debounce, boot-chord suppression,
// Power press (<2000ms) exits FM/Menu/UI immediately or wakes from MODE_OFF;
// Power hold (>=2000ms) enters MODE_OFF; Vol+/− repeat (750ms init, 380ms rep).
// ---------------------------------------------------------------------------
scan_and_debounce:
    push {r4-r7,lr}
    bl scan_matrix_raw
    str r0,[r6,#0x20]
    ldr r4,[r6,#0x10]

    ldr r1,[r6,#0x30]       // boot_chord_cleared
    cmp r1,#0
    bne sd_deb
    cmp r0,#0
    bne sd_ret
    movs r1,#1
    str r1,[r6,#0x30]
    str r0,[r6,#0x24]
    str r0,[r6,#0x2c]
    b sd_ret

sd_deb:
    ldr r1,[r6,#0x24]
    cmp r0,r1
    beq sd_same
    str r0,[r6,#0x24]
    str r4,[r6,#0x28]
    b sd_hold_check
sd_same:
    ldr r2,[r6,#0x2c]
    cmp r0,r2
    beq sd_hold_check
    ldr r3,[r6,#0x28]
    subs r5,r4,r3
    cmp r5,#15
    blo sd_hold_check
    str r0,[r6,#0x2c]
    cmp r0,#0
    beq sd_ret              // release: Power short/med already acted on press-down!
    str r4,[r6,#0x34]       // press_ms
    ldr r1,=750
    adds r1,r4,r1
    str r1,[r6,#0x3c]       // next_rep_ms = ms_now + 750
    ldr r1,=512
    cmp r0,r1
    bne sd_not_pwr
    ldr r2,[r6,#0x40]       // mode
    cmp r2,#6               // MODE_OFF?
    bne sd_pwr_on_press
    movs r1,#1
    str r1,[r6,#0x38]       // block re-triggering power-off on this wake hold!
    bl wake_from_off
    b sd_ret
sd_pwr_on_press:
    movs r1,#0
    str r1,[r6,#0x38]       // eligible for >=2000ms power-off hold
    bl dispatch_key
    b sd_ret
sd_not_pwr:
    ldr r2,[r6,#0x40]
    cmp r2,#6               // ignore all non-Power keys while OFF!
    beq sd_ret
    movs r1,#0
    str r1,[r6,#0x38]
    bl dispatch_key
    b sd_ret

sd_hold_check:
    ldr r0,[r6,#0x2c]
    cmp r0,#0
    beq sd_ret
    ldr r1,=512
    cmp r0,r1
    bne sd_repeat
    ldr r2,[r6,#0x38]
    cmp r2,#0
    bne sd_ret
    ldr r3,[r6,#0x34]
    subs r5,r4,r3
    ldr r1,=2000
    cmp r5,r1
    blo sd_ret
    movs r1,#1
    str r1,[r6,#0x38]
    // Long Power hold (>=2000ms): soft power-off (MODE_OFF = 6), blank display!
    ldr r0,[r6,#0x40]
    cmp r0,#1
    bne sd_ph_off_done
    ldr r1,=UFW_STATE
    ldr r1,[r1,#0]
    cmp r1,#0
    bne sd_ph_off_done
    movs r1,#5              // SUBOP_OFF
    movs r2,#0
    bl call_fm
sd_ph_off_done:
    movs r0,#6              // MODE_OFF
    str r0,[r6,#0x40]
    movs r0,#1
    str r0,[r6,#0x4c]       // fm_muted = 1
    str r0,[r6,#0x60]       // dirty = 1
    ldr r0,[r6,#0x64]
    adds r0,#1
    str r0,[r6,#0x64]       // snap_seq++
    // Clear transient timers/overlays/marquee/menu
    bl clear_transients
    movs r0,#0
    str r0,[r2,#0x10]       // menu_level = 0
    movs r0,#5              // EVT_POWER_OFF
    ldr r1,=512
    bl push_event
    b sd_ret

sd_repeat:
    ldr r2,[r6,#0x40]
    cmp r2,#6
    beq sd_ret
    cmp r0,#64
    beq sd_rep_chk
    cmp r0,#8
    bne sd_ret
sd_rep_chk:
    ldr r3,[r6,#0x3c]
    subs r5,r4,r3
    bmi sd_ret
    ldr r1,=380
    adds r1,r4,r1
    str r1,[r6,#0x3c]
    bl dispatch_key
sd_ret:
    pop {r4-r7,pc}

// Clears overlay_until_ms, overlay_kind, marquee_active, ptt_until_ms, fm_pending_hw_on; returns r2=CT_STATE+0x80
clear_transients:
    movs r0,#0
    str r0,[r6,#0x5c]
    adds r2,r6,#0
    adds r2,#0x80
    str r0,[r2,#0x08]
    str r0,[r2,#0x30]
    str r0,[r2,#0x4c]
    str r0,[r2,#0x50]
    bx lr

wake_from_off:
    push {r4,lr}
    bl clear_transients
    ldr r0,[r2,#0x00]
    adds r0,#1
    str r0,[r2,#0x00]       // key_actions++
    movs r0,#0
    str r0,[r6,#0x40]       // MODE_CLOCK
    movs r0,#1
    str r0,[r6,#0x60]       // dirty = 1
    ldr r0,[r6,#0x64]
    adds r0,#1
    str r0,[r6,#0x64]       // snap_seq++
    movs r0,#20             // EVT_POWER_ON
    movs r1,#1
    bl push_event
    pop {r4,pc}
.ltorg

// ---------------------------------------------------------------------------
// dispatch_key(r0=mask) — Strict button separation + 3 Volume Use Cases!
//   Play (128):   starts/resumes FM Radio (replays marquee if already in FM)
//   Snooze (4):   ALWAYS triggers Media PTT (except Menu Level 2 = SAVE)
//   Power (512):  immediate exit FM/Menu/UI on press; >=2000ms hold = MODE_OFF
// ---------------------------------------------------------------------------
dispatch_key:
    push {r4-r7,lr}
    adds r5,r0,#0           // mask
    ldr r4,[r6,#0x40]       // CT01 mode
    cmp r4,#6               // MODE_OFF ignores dispatch_key
    beq dk_ret
    adds r2,r6,#0
    adds r2,#0x80
    ldr r0,[r2,#0x00]
    adds r0,#1
    str r0,[r2,#0x00]       // key_actions++

    // Case 1: Settings Menu (MODE_MENU = 3)
    cmp r4,#3
    beq dk_menu_j
    // Case 2: Active FM Radio (MODE_FM = 1)
    cmp r4,#1
    beq dk_fm_j
    // Case 3: CLOCK(0), FM_MUTED(2), UI_ICON(4), DYNAMIC(5)
    cmp r5,#64              // Vol+ (Media — never unmutes FM!)
    beq dk_jv_up
    cmp r5,#8               // Vol- (Media — never unmutes FM!)
    beq dk_jv_dn
    cmp r5,#1               // Source -> enter Settings Menu
    beq dk_menu_enter
    cmp r5,#128             // Play/Pause -> Start/Resume FM Radio ONLY!
    beq dk_play_j
    cmp r5,#4               // Snooze -> Media PTT ONLY!
    beq dk_ptt_j
    ldr r1,=512
    cmp r5,r1               // Power press -> exit FM_MUTED/UI/DYNAMIC to Clock
    beq dk_pwr_exit
    // Otherwise queue raw event
    movs r0,#14
    adds r1,r5,#0
    bl push_event
dk_ret:
    pop {r4-r7,pc}
dk_menu_j:
    b dk_menu
dk_fm_j:
    b dk_fm
dk_play_j:
    b dk_play
dk_ptt_j:
    b dk_ptt
dk_pwr_exit:
    cmp r4,#2               // MODE_FM_MUTED -> full FM exit event
    beq dk_fm_exit_j
    bl clear_transients
    str r0,[r6,#0x40]       // MODE_CLOCK
    movs r0,#1
    str r0,[r6,#0x60]
    ldr r0,[r6,#0x64]
    adds r0,#1
    str r0,[r6,#0x64]
    pop {r4-r7,pc}
dk_fm_exit_j:
    b dk_fm_exit

dk_menu_enter:
    cmp r4,#2
    bne 1f
    movs r0,#1
    str r0,[r6,#0x4c]       // fm_muted = 1
1:  bl clear_transients
    movs r0,#3
    str r0,[r6,#0x40]       // MODE_MENU
    movs r0,#1
    str r0,[r2,#0x10]       // menu_level = 1
    movs r0,#0
    str r0,[r2,#0x14]       // menu_cat = 0 (BR)
    movs r0,#1
    str r0,[r6,#0x60]
    ldr r0,[r6,#0x64]
    adds r0,#1
    str r0,[r6,#0x64]
    movs r0,#17             // EVT_MENU_ENTER
    movs r1,#1
    bl push_event
    pop {r4-r7,pc}

dk_jv_up:
    ldr r0,[r6,#0x58]
    cmp r0,#5
    bhs dk_jv_show
    adds r0,#1
    b dk_jv_set
dk_jv_dn:
    ldr r0,[r6,#0x58]
    cmp r0,#1
    bls dk_jv_show
    subs r0,#1
dk_jv_set:
    str r0,[r6,#0x58]
    ldr r0,[r6,#0x64]
    adds r0,#1
    str r0,[r6,#0x64]
    movs r0,#16             // EVT_MEDIA_VOL
    ldr r1,[r6,#0x58]
    bl push_event
dk_jv_show:
    adds r2,r6,#0
    adds r2,#0x80
    movs r0,#2              // overlay_kind = MEDIA_VOL (5-bar ladder)
    str r0,[r2,#0x08]
    movs r0,#0
    str r0,[r2,#0x30]       // cancel marquee so ladder shows immediately
    ldr r0,[r6,#0x10]
    ldr r1,=5000
    adds r0,r0,r1
    str r0,[r6,#0x5c]
    movs r0,#1
    str r0,[r6,#0x60]
    pop {r4-r7,pc}

// ---------------------------------------------------------------------------
// Use Case 1: Hierarchical 2-level Settings Menu (BR, CL, VO, WK, LG)
// ---------------------------------------------------------------------------
dk_menu:
    adds r2,r6,#0
    adds r2,#0x80
    ldr r7,[r2,#0x10]       // menu_level (1 or 2)
    ldr r4,[r2,#0x14]       // menu_cat (0..4)
    cmp r7,#1
    beq dm_lv1
    // Level 2: edit draft
    cmp r5,#64              // Vol+
    beq dm_l2_up
    cmp r5,#8               // Vol-
    beq dm_l2_dn
    cmp r5,#4               // Snooze -> SAVE!
    beq dm_l2_save
    cmp r5,#1               // Source -> CANCEL to Level 1
    beq dm_l2_cancel
    ldr r1,=512
    cmp r5,r1               // short Power -> exit menu to Clock
    beq dm_exit_j
    pop {r4-r7,pc}
dm_exit_j:
    b dm_exit

dm_lv1:
    cmp r5,#2               // Next
    beq dm_l1_next
    cmp r5,#16              // Prev
    beq dm_l1_prev
    cmp r5,#64              // Vol+ -> enter Level 2 (+1)
    beq dm_l1_enter_p
    cmp r5,#8               // Vol- -> enter Level 2 (-1)
    beq dm_l1_enter_m
    cmp r5,#4               // Snooze -> exit Menu Level 1 & trigger Media PTT!
    beq dm_l1_ptt
    cmp r5,#1               // Source -> exit menu
    beq dm_exit
    ldr r1,=512
    cmp r5,r1               // Power press -> exit menu
    beq dm_exit
    pop {r4-r7,pc}
dm_l1_ptt:
    movs r0,#0
    str r0,[r2,#0x10]       // menu_level = 0
    b dk_ptt

dm_l1_next:
    adds r4,#1
    cmp r4,#5
    blo 1f
    movs r4,#0
1:  str r4,[r2,#0x14]
    b dm_redraw
dm_l1_prev:
    cmp r4,#0
    bne 1f
    movs r4,#5
1:  subs r4,#1
    str r4,[r2,#0x14]
    b dm_redraw
dm_l1_enter_p:
    movs r3,#1
    b dm_l1_enter
dm_l1_enter_m:
    movs r3,#0
dm_l1_enter:
    // Load saved[cat] from [r2 + 0x1c + cat*4]
    lsls r1,r4,#2
    adds r1,r1,r2
    ldr r0,[r1,#0x1c]
    // Load count[cat]
    ldr r7,=CT_BASE+(menu_counts-entry_tick)
    ldrb r7,[r7,r4]
    cmp r3,#0
    beq 1f
    adds r0,#1
    cmp r0,r7
    blo 2f
    movs r0,#0
    b 2f
1:  cmp r0,#0
    bne 3f
    adds r0,r7,#0
3:  subs r0,#1
2:  str r0,[r2,#0x18]       // menu_draft
    movs r0,#2
    str r0,[r2,#0x10]       // menu_level = 2
    b dm_redraw

dm_l2_up:
    ldr r0,[r2,#0x18]
    ldr r7,=CT_BASE+(menu_counts-entry_tick)
    ldrb r7,[r7,r4]
    adds r0,#1
    cmp r0,r7
    blo 1f
    movs r0,#0
1:  str r0,[r2,#0x18]
    b dm_redraw
dm_l2_dn:
    ldr r0,[r2,#0x18]
    ldr r7,=CT_BASE+(menu_counts-entry_tick)
    ldrb r7,[r7,r4]
    cmp r0,#0
    bne 1f
    adds r0,r7,#0
1:  subs r0,#1
    str r0,[r2,#0x18]
    b dm_redraw
dm_l2_save:
    ldr r0,[r2,#0x18]       // draft
    lsls r1,r4,#2
    adds r1,r1,r2
    str r0,[r1,#0x1c]       // saved[cat] = draft
    // Update clk_rgb immediately if cat == 1 (CL)
    cmp r4,#1
    bne 1f
    bl apply_color_idx
1:  movs r0,#1
    str r0,[r2,#0x10]       // back to menu_level = 1
    movs r0,#3              // overlay_kind = CHECK (550 ms)
    str r0,[r2,#0x08]
    ldr r0,[r6,#0x10]
    ldr r1,=550
    adds r0,r0,r1
    str r0,[r6,#0x5c]
    // Push EVT_MENU_SAVED (15, param=(cat<<8)|draft)
    lsls r1,r4,#8
    ldr r0,[r2,#0x18]
    orrs r1,r0
    movs r0,#15
    bl push_event
    b dm_redraw
dm_l2_cancel:
    movs r0,#1
    str r0,[r2,#0x10]
    b dm_redraw
dm_exit:
    movs r0,#0
    str r0,[r2,#0x10]
    str r0,[r2,#0x08]
    str r0,[r6,#0x5c]
    str r0,[r6,#0x40]       // MODE_CLOCK
    movs r0,#18             // EVT_MENU_EXIT
    movs r1,#0
    bl push_event
dm_redraw:
    movs r0,#1
    str r0,[r6,#0x60]
    ldr r0,[r6,#0x64]
    adds r0,#1
    str r0,[r6,#0x64]
    pop {r4-r7,pc}

// ---------------------------------------------------------------------------
// Use Case 2: FM Radio controls (Vol 0..6, Seek+Preset+Marquee, Exit, PTT)
// ---------------------------------------------------------------------------
dk_fm:
    ldr r1,=512
    cmp r5,r1               // Power press -> ALWAYS exit FM immediately!
    beq dk_fm_exit_j2
    cmp r5,#1               // Source -> ALWAYS exit FM immediately!
    beq dk_fm_exit_j2
    cmp r5,#4               // Snooze -> park FM & Media PTT!
    beq dk_fm_ptt_j
    cmp r5,#128             // Play -> replay station marquee (never PTT!)
    beq dk_fm_replay
    ldr r1,=UFW_STATE
    ldr r1,[r1,#0]
    cmp r1,#0
    bne dk_fm_queue         // during MIC/SPK, defer I2C FM commands via event queue
    cmp r5,#64              // Vol+
    beq dk_fm_up
    cmp r5,#8               // Vol-
    beq dk_fm_dn
    cmp r5,#2               // Next (seek up)
    beq dk_fm_next
    cmp r5,#16              // Prev (seek down)
    beq dk_fm_prev
dk_fm_queue:
    movs r0,#14
    adds r1,r5,#0
    bl push_event
    pop {r4-r7,pc}
dk_fm_exit_j2:
    b dk_fm_exit
dk_fm_ptt_j:
    b dk_ptt
dk_fm_replay:
    adds r2,r6,#0
    adds r2,#0x80
    movs r0,#0
    str r0,[r2,#0x08]       // cancel overlay
    str r0,[r6,#0x5c]
    ldr r0,[r6,#0x48]
    bl start_station_marquee_if_known
    movs r0,#1
    str r0,[r6,#0x60]
    ldr r0,[r6,#0x64]
    adds r0,#1
    str r0,[r6,#0x64]
    pop {r4-r7,pc}

// Play/Pause from CLOCK/FM_MUTED/UI_ICON/DYNAMIC -> Start/Resume FM Radio!
dk_play:
    bl clear_transients
    ldr r0,[r6,#0x44]       // fm_level
    cmp r0,#0
    bne 1f
    movs r0,#1
    str r0,[r6,#0x44]
1:  movs r0,#1              // MODE_FM
    str r0,[r6,#0x40]
    movs r0,#0
    str r0,[r6,#0x4c]       // fm_muted = 0
    ldr r0,[r6,#0x48]
    bl start_station_marquee_if_known
    ldr r1,=UFW_STATE
    ldr r1,[r1,#0]
    cmp r1,#0
    bne dp_defer_hw
    adds r2,r6,#0
    adds r2,#0x80
    movs r0,#0
    str r0,[r2,#0x50]       // fm_pending_hw_on = 0
    movs r1,#1              // SUBOP_ON
    ldr r2,[r6,#0x48]
    bl call_fm
    bl fm_apply_level
    b dp_emit
dp_defer_hw:
    adds r2,r6,#0
    adds r2,#0x80
    movs r0,#1
    str r0,[r2,#0x50]       // execute SUBOP_ON when UFW_STATE drops to 0!
dp_emit:
    movs r0,#1
    str r0,[r6,#0x60]
    ldr r0,[r6,#0x64]
    adds r0,#1
    str r0,[r6,#0x64]
    movs r0,#19             // EVT_FM_START
    ldr r1,[r6,#0x48]
    bl push_event
    pop {r4-r7,pc}

dk_fm_up:
    bl fm_ensure_unmuted
    ldr r0,[r6,#0x44]
    cmp r0,#6
    bhs dk_fm_vol_show
    adds r0,#1
    b dk_fm_vol_set
dk_fm_dn:
    bl fm_ensure_unmuted
    ldr r0,[r6,#0x44]
    cmp r0,#0
    beq dk_fm_vol_show
    subs r0,#1
dk_fm_vol_set:
    str r0,[r6,#0x44]
    bl fm_apply_level
    ldr r0,[r6,#0x64]
    adds r0,#1
    str r0,[r6,#0x64]
    movs r0,#1              // EVT_FM_VOL
    ldr r1,[r6,#0x44]
    bl push_event
dk_fm_vol_show:
    adds r2,r6,#0
    adds r2,#0x80
    movs r0,#1              // overlay_kind = FM_VOL (6-bar ladder)
    str r0,[r2,#0x08]
    movs r0,#0
    str r0,[r2,#0x30]       // cancel marquee
    ldr r0,[r6,#0x10]
    ldr r1,=5000
    adds r0,r0,r1
    str r0,[r6,#0x5c]
    movs r0,#1
    str r0,[r6,#0x60]
    pop {r4-r7,pc}

dk_fm_next:
    bl fm_ensure_unmuted
    movs r0,#1
    bl fm_do_seek_or_preset
    pop {r4-r7,pc}
dk_fm_prev:
    bl fm_ensure_unmuted
    movs r0,#0
    bl fm_do_seek_or_preset
    pop {r4-r7,pc}
dk_fm_exit:
    bl fm_do_off_local
    movs r0,#4              // EVT_FM_EXIT
    ldr r1,[r6,#0x48]
    bl push_event
    pop {r4-r7,pc}

// Instant local PTT: park FM if playing, show LISTEN cyan mic, play local RAM bleep if IDLE!
dk_ptt:
    ldr r4,[r6,#0x40]
    cmp r4,#1
    beq dp_park_fm
    cmp r4,#2
    beq dp_fm_muted
    movs r0,#4              // MODE_UI_ICON
    str r0,[r6,#0x40]
    adds r2,r6,#0
    adds r2,#0x80
    movs r0,#1              // UI_LISTEN
    str r0,[r2,#0x0c]
    b dp_ui
dp_park_fm:
    movs r0,#2              // MODE_FM_MUTED
    str r0,[r6,#0x40]
    movs r0,#1
    str r0,[r6,#0x4c]
    ldr r1,=UFW_STATE
    ldr r1,[r1,#0]
    cmp r1,#0
    bne dp_ui
    movs r1,#3              // SUBOP_MUTE(0)
    movs r2,#0
    bl call_fm
    movs r1,#5              // SUBOP_OFF
    movs r2,#0
    bl call_fm
dp_fm_muted:
dp_ui:
    bl clear_transients
    movs r0,#1
    str r0,[r6,#0x60]
    ldr r0,[r6,#0x64]
    adds r0,#1
    str r0,[r6,#0x64]
    // Render cyan mic BEFORE bleeping so visual feedback is instant (only if not mid-render!)
    adds r2,r6,#0
    adds r2,#0x80
    ldr r0,[r2,#0x48]       // in_render
    cmp r0,#0
    bne dp_no_bleep
    ldr r1,=UFW_STATE
    ldr r1,[r1,#0]
    cmp r1,#2
    bhs dp_no_bleep
    push {r5}
    bl render_current_frame
    pop {r5}
    movs r0,#0
    str r0,[r6,#0x60]
    // Play local RAM chirp if UFW1 is completely IDLE (mode == 0)
    ldr r1,=UFW_STATE
    ldr r1,[r1,#0]
    cmp r1,#0
    bne dp_no_bleep
    ldr r0,[r6,#0x58]       // media_vol (1..5)
    push {r5}
    ldr r3,=LOCAL_BLEEP
    blx r3
    pop {r5}
    lsls r0,#8              // bleeped flag in bit 8!
    orrs r5,r0
dp_no_bleep:
    // Refresh timer AFTER bleep and arm 12s local PTT watchdog (avoid literal 0 sentinel)
    bl update_time
    adds r2,r6,#0
    adds r2,#0x80
    ldr r0,[r6,#0x10]
    ldr r1,=12000
    adds r0,r0,r1
    bne 1f
    movs r0,#1
1:  str r0,[r2,#0x4c]       // ptt_until_ms
    movs r0,#6              // EVT_PTT
    adds r1,r5,#0
    bl push_event
    pop {r4-r7,pc}
.ltorg

// ---------------------------------------------------------------------------
// FM helpers (call FM02 @ 0x00822001 with scratch @ 0x00824f80)
// ---------------------------------------------------------------------------
call_fm:
    push {r4-r7,lr}
    ldr r0,=FM_SCRATCH
    ldr r3,[r6,#0x64]
    ldr r7,=FM_ENTRY
    blx r7
    ldr r1,=FM_SCRATCH
    ldr r0,[r1,#8]
    str r0,[r6,#0x50]
    pop {r4-r7,pc}

fm_ensure_unmuted:
    push {r4,lr}
    ldr r0,[r6,#0x40]
    cmp r0,#2
    bne 1f
    movs r0,#1
    str r0,[r6,#0x40]
    movs r0,#0
    str r0,[r6,#0x4c]
    movs r1,#1              // SUBOP_ON (re-enables after park)
    ldr r2,[r6,#0x48]
    bl call_fm
    bl fm_apply_level
1:  pop {r4,pc}

.balign 4
phys_gain_map:
    .byte 0, 1, 2, 5, 6, 7, 8, 8

fm_apply_level:
    push {r4,lr}
    ldr r0,[r6,#0x44]
    cmp r0,#6
    bls 1f
    movs r0,#6
1:  ldr r2,=CT_BASE+(phys_gain_map-entry_tick)
    ldrb r2,[r2,r0]
    movs r1,#4              // SUBOP_VOL
    bl call_fm
    pop {r4,pc}

fm_do_off_local:
    push {r4,lr}
    ldr r1,=UFW_STATE
    ldr r1,[r1,#0]
    cmp r1,#0
    bne 1f
    movs r1,#5              // SUBOP_OFF
    movs r2,#0
    bl call_fm
1:  bl clear_transients
    str r0,[r6,#0x40]       // MODE_CLOCK
    movs r0,#1
    str r0,[r6,#0x4c]       // fm_muted = 1
    str r0,[r6,#0x60]       // dirty = 1
    ldr r0,[r6,#0x64]
    adds r0,#1
    str r0,[r6,#0x64]
    pop {r4,pc}

// r0: 1=up, 0=down
fm_do_seek_or_preset:
    push {r4-r7,lr}
    adds r4,r0,#0
    ldr r5,[r6,#0x48]       // old freq10
    movs r1,#6              // SUBOP_SEEK
    adds r2,r4,#0
    bl call_fm
    ldr r7,=FM_SCRATCH
    ldr r0,[r7,#8]
    cmp r0,#0
    bne fsp_fallback
    ldrb r0,[r7,#12]
    movs r1,#0x40           // STC
    tst r0,r1
    beq fsp_fallback
    movs r1,#0x20           // SF
    tst r0,r1
    bne fsp_fallback
    movs r1,#0x03
    ands r0,r1
    lsls r0,#8
    ldrb r1,[r7,#13]
    orrs r0,r1
    ldr r1,=870
    adds r0,r0,r1
    cmp r0,r5
    beq fsp_fallback
    cmp r0,r1
    blo fsp_fallback
    ldr r1,=1080
    cmp r0,r1
    bhi fsp_fallback
    ldrb r2,[r7,#14]
    lsrs r2,#1
    str r2,[r6,#0x54]
    cmp r2,#20
    blo fsp_fallback
    // Seek succeeded!
    str r0,[r6,#0x48]
    adds r2,r6,#0
    adds r2,#0x80
    movs r1,#0
    str r1,[r2,#0x04]       // fm_last_preset = 0
    str r1,[r6,#0x4c]
    movs r1,#2              // EVT_FM_SEEK_OK
    b fsp_done
fsp_fallback:
    adds r0,r5,#0
    adds r1,r4,#0
    bl next_preset
    adds r7,r0,#0
    movs r1,#2              // SUBOP_TUNE
    adds r2,r7,#0
    bl call_fm
    ldr r0,[r6,#0x50]
    cmp r0,#0
    beq fsp_p_ok
    movs r1,#2
    adds r2,r5,#0
    bl call_fm
    adds r7,r5,#0
fsp_p_ok:
    str r7,[r6,#0x48]
    adds r2,r6,#0
    adds r2,#0x80
    movs r1,#1
    str r1,[r2,#0x04]       // fm_last_preset = 1
    movs r1,#0
    str r1,[r6,#0x4c]
    adds r0,r7,#0
    movs r1,#3              // EVT_FM_SEEK_PRESET
fsp_done:
    adds r2,r0,#0           // new freq10
    adds r0,r1,#0           // evt type
    adds r1,r2,#0
    bl push_event
    // Start one-shot station marquee if known, else static frequency!
    ldr r0,[r6,#0x48]
    bl start_station_marquee_if_known
    movs r0,#0
    str r0,[r6,#0x5c]
    adds r2,r6,#0
    adds r2,#0x80
    str r0,[r2,#0x08]       // overlay_kind = 0
    movs r0,#1
    str r0,[r6,#0x60]
    ldr r0,[r6,#0x64]
    adds r0,#1
    str r0,[r6,#0x64]
    pop {r4-r7,pc}

// Find station within +/-1 (0.1 MHz) of freq10 in r0 -> r0 = ptr to 8B entry, or 0
find_station:
    push {r4-r7,lr}
    adds r4,r0,#0
    ldr r5,=CT_BASE+(station_tbl-entry_tick)
    movs r6,#0
    movs r7,#0
    movs r3,#9
fs_lp:
    ldrh r1,[r5,#0]
    subs r2,r4,r1
    bpl 1f
    rsbs r2,r2,#0
1:  cmp r2,#1
    bhi fs_nxt
    cmp r2,r3
    bhs fs_nxt
    adds r3,r2,#0
    adds r7,r5,#0
fs_nxt:
    adds r5,#8
    adds r6,#1
    cmp r6,#15
    blo fs_lp
    adds r0,r7,#0
    pop {r4-r7,pc}

// If freq10 in r0 matches a known station, queue its name as one-shot marquee!
start_station_marquee_if_known:
    push {r4-r7,lr}
    bl find_station
    adds r4,r0,#0
    adds r2,r6,#0
    adds r2,#0x80
    cmp r4,#0
    bne 1f
    movs r0,#0
    str r0,[r2,#0x30]       // unknown station -> static freq
    pop {r4-r7,pc}
1:  // Copy NUL-terminated name from station_names + [r4+3] to MARQ_BUF
    ldrb r0,[r4,#3]         // name_off
    ldr r1,=CT_BASE+(station_names-entry_tick)
    adds r1,r1,r0
    ldr r3,=MARQ_BUF
    movs r5,#0
sm_cp:
    ldrb r0,[r1,r5]
    strb r0,[r3,r5]
    cmp r0,#0
    beq sm_cp_done
    adds r5,#1
    cmp r5,#32
    blo sm_cp
    movs r0,#0
    strb r0,[r3,r5]
sm_cp_done:
    str r5,[r2,#0x34]       // marquee_len
    movs r0,#0
    str r0,[r2,#0x38]       // marquee_px = 0
    movs r0,#65             // brisk 65 ms/column
    str r0,[r2,#0x3c]
    ldr r1,[r6,#0x10]
    adds r1,r1,r0
    str r1,[r2,#0x40]
    // Copy r/g/b unpacked from station_tbl (byte 4 = r|(g<<4), byte 5 = b)
    ldrb r0,[r4,#4]
    movs r1,#0xf
    ands r1,r0              // r
    lsrs r0,#4              // g
    lsls r0,#8
    orrs r1,r0
    ldrb r0,[r4,#5]         // b
    lsls r0,#16
    orrs r1,r0
    str r1,[r2,#0x44]       // marquee_rgb
    movs r0,#1              // one-shot!
    str r0,[r2,#0x30]
    pop {r4-r7,pc}

next_preset:
    ldr r2,=CT_BASE+(station_tbl-entry_tick)
    cmp r1,#0
    beq np_dn
    movs r3,#0
np_up_lp:
    lsls r1,r3,#3
    ldrh r1,[r2,r1]
    cmp r1,r0
    bhi np_ret
    adds r3,#1
    cmp r3,#15
    blo np_up_lp
    ldrh r1,[r2,#0]
    b np_ret
np_dn:
    movs r3,#14
np_dn_lp:
    lsls r1,r3,#3
    ldrh r1,[r2,r1]
    cmp r1,r0
    blo np_ret
    subs r3,#1
    bpl np_dn_lp
    movs r1,#112
    ldrh r1,[r2,r1]         // 14 * 8
np_ret:
    adds r0,r1,#0
    bx lr

// ---------------------------------------------------------------------------
// push_event(r0=type, r1=param) — 16-entry ring @ EVT_RING (0x00824e00)
// ---------------------------------------------------------------------------
push_event:
    ldr r2,[r6,#0x74]       // head
    ldr r3,[r6,#0x78]       // tail
    push {r4-r5}
    adds r4,r2,#1
    movs r5,#15
    ands r4,r5
    cmp r4,r3
    bne pe_ok
    ldr r3,[r6,#0x7c]
    adds r3,#1
    str r3,[r6,#0x7c]       // evt_overflow++
    pop {r4-r5}
    bx lr
pe_ok:
    lsls r3,r2,#3
    ldr r5,=EVT_RING
    adds r3,r3,r5
    strb r0,[r3,#0]         // type
    ldr r0,[r6,#0x40]
    strb r0,[r3,#1]         // mode
    strh r1,[r3,#2]         // param
    ldr r0,[r6,#0x10]
    str r0,[r3,#4]          // ts_ms
    str r4,[r6,#0x74]       // head = next
    pop {r4-r5}
    bx lr

apply_color_idx:
    adds r2,r6,#0
    adds r2,#0x80
    ldr r0,[r2,#0x20]       // saved_color_idx
    cmp r0,#6
    bls 1f
    movs r0,#0
1:  lsls r1,r0,#2
    ldr r3,=CT_BASE+(clock_colors-entry_tick)
    ldr r0,[r3,r1]
    str r0,[r6,#0x70]
    bx lr

// ---------------------------------------------------------------------------
// ctrl_text(r0=buf512, r1=rgb|(flags<<24), r2=step_ms) -> 1
// Normalizes UTF-8 (0xC2 0xB0 -> 0x7F degree, lowercase -> UPPER) into MARQ_BUF.
// ---------------------------------------------------------------------------
ctrl_text:
    push {r4-r7,lr}
    adds r4,r0,#0           // src512
    adds r5,r1,#0           // rgb | (flags<<24)
    adds r7,r2,#0           // step_ms
    ldr r6,=CT_STATE
    ldr r0,[r6,#0x00]
    cmp r0,#0
    bne 1f
    bl ctrl_init
1:  ldr r0,[r6,#0x40]
    cmp r0,#6               // MODE_OFF: ignore marquee writes
    bne 2f
    movs r0,#1
    pop {r4-r7,pc}
2:  ldr r3,=MARQ_BUF
    movs r1,#0              // src idx
    movs r2,#0              // dst idx
ct_norm:
    cmp r2,#80
    bhs ct_norm_done
    ldr r0,=512
    cmp r1,r0
    bhs ct_norm_done
    ldrb r0,[r4,r1]
    adds r1,#1
    cmp r0,#0
    beq ct_norm_done
    // UTF-8 degree sign: 0xC2 0xB0 -> 0x7F
    cmp r0,#0xc2
    bne ct_not_c2
    ldrb r0,[r4,r1]
    cmp r0,#0xb0
    bne ct_norm
    adds r1,#1
    movs r0,#0x7f
    b ct_store
ct_not_c2:
    // Lowercase a..z -> A..Z
    cmp r0,#'a'
    blo ct_store
    cmp r0,#'z'
    bhi ct_store
    subs r0,#32
ct_store:
    strb r0,[r3,r2]
    adds r2,#1
    b ct_norm
ct_norm_done:
    movs r0,#0
    strb r0,[r3,r2]         // NUL-terminate
    adds r4,r2,#0           // len
    adds r2,r6,#0
    adds r2,#0x80
    cmp r4,#0
    beq ct_stop_marq
    str r4,[r2,#0x34]       // marquee_len
    movs r0,#0
    str r0,[r2,#0x38]       // marquee_px = 0
    cmp r7,#0
    bne 1f
    movs r7,#75
1:  cmp r7,#30
    bhs 2f
    movs r7,#30
2:  cmp r7,#250
    bls 3f
    movs r7,#250
3:  str r7,[r2,#0x3c]       // marquee_step_ms
    ldr r0,[r6,#0x10]
    adds r0,r0,r7
    str r0,[r2,#0x40]       // marquee_next_ms
    lsls r0,r5,#8
    lsrs r0,r0,#8
    cmp r0,#0
    bne 4f
    ldr r0,=0x00060a00      // default teal (0,10,6)
4:  str r0,[r2,#0x44]       // marquee_rgb
    lsrs r5,#24             // flags
    movs r0,#1
    tst r5,r0
    beq 5f
    movs r0,#2              // loop
5:  str r0,[r2,#0x30]
    movs r0,#1
    str r0,[r6,#0x60]
    movs r0,#1
    pop {r4-r7,pc}
ct_stop_marq:
    movs r0,#0
    str r0,[r2,#0x30]
    movs r0,#1
    str r0,[r6,#0x60]
    movs r0,#1
    pop {r4-r7,pc}
.ltorg

// ---------------------------------------------------------------------------
// ctrl_cmd(r0=out96, r1=subop, r2=arg16, r3=tag) -> 1
//   0=SNAPSHOT        1=FM_START(freq10)  2=FM_STOP         3=FM_MUTE(0/1)
//   4=SET_CLOCK(h|m8) 5=SET_UI(0..6)      6=SET_FM_VOL(0..6) 7=SET_MEDIA_VOL(1..5)
//   8=SET_SETTINGS1   9=SET_SETTINGS2     10=FM_SEEK(0/1)
// ---------------------------------------------------------------------------
ctrl_cmd:
    push {r4-r7,lr}
    adds r4,r0,#0
    adds r5,r1,#0
    adds r7,r2,#0
    ldr r6,=CT_STATE
    push {r3}
    ldr r0,[r6,#0x00]
    cmp r0,#0
    bne cc_init_ok
    bl ctrl_init
cc_init_ok:
    cmp r5,#0
    beq cc_snap_j
    cmp r5,#1
    beq cc_fm_start
    cmp r5,#2
    beq cc_fm_stop
    cmp r5,#3
    beq cc_fm_mute
    cmp r5,#4
    beq cc_set_clock
    cmp r5,#5
    beq cc_set_ui
    cmp r5,#6
    beq 5f
    cmp r5,#7
    beq 1f
    cmp r5,#8
    beq 2f
    cmp r5,#9
    beq 3f
    cmp r5,#10
    beq 4f
cc_snap_j:
    b cc_snap
5:  b cc_set_fm_vol
1:  b cc_set_jv
2:  b cc_set_s1
3:  b cc_set_s2
4:  b cc_fm_seek

cc_fm_start:
    ldr r0,=UFW_STATE
    ldr r0,[r0,#0]
    cmp r0,#0
    bne cc_snap_j
    cmp r7,#0
    beq 1f
    str r7,[r6,#0x48]
1:  ldr r0,[r6,#0x44]
    cmp r0,#0
    bne 2f
    movs r0,#1
    str r0,[r6,#0x44]
2:  movs r1,#1              // SUBOP_ON
    ldr r2,[r6,#0x48]
    bl call_fm
    bl fm_apply_level
    bl clear_transients
    movs r0,#1              // MODE_FM
    str r0,[r6,#0x40]
    movs r0,#0
    str r0,[r6,#0x4c]
    ldr r0,[r6,#0x48]
    bl start_station_marquee_if_known
    movs r0,#1
    str r0,[r6,#0x60]
    ldr r0,[r6,#0x64]
    adds r0,#1
    str r0,[r6,#0x64]
    b cc_snap

cc_fm_stop:
    ldr r0,=UFW_STATE
    ldr r0,[r0,#0]
    cmp r0,#0
    bne cc_snap_j
    bl fm_do_off_local
    b cc_snap

cc_fm_mute:
    ldr r0,=UFW_STATE
    ldr r0,[r0,#0]
    cmp r0,#0
    bne cc_snap_j
    cmp r7,#0
    bne cc_fm_unmute
    ldr r0,[r6,#0x40]
    cmp r0,#1
    bne cc_snap_j
    movs r0,#2              // MODE_FM_MUTED
    str r0,[r6,#0x40]
    movs r0,#1
    str r0,[r6,#0x4c]
    adds r2,r6,#0
    adds r2,#0x80
    movs r0,#0
    str r0,[r2,#0x30]
    str r0,[r2,#0x4c]
    str r0,[r2,#0x50]
    movs r1,#3              // SUBOP_MUTE(0)
    movs r2,#0
    bl call_fm
    movs r1,#5              // SUBOP_OFF (park rail cleanly during TTS!)
    movs r2,#0
    bl call_fm
    b cc_snap
cc_fm_unmute:
    // Resume ONLY if still MODE_FM_MUTED (stale reply can never revive exited FM!)
    ldr r0,[r6,#0x40]
    cmp r0,#2
    bne cc_snap_j
    movs r0,#1
    str r0,[r6,#0x40]
    movs r0,#0
    str r0,[r6,#0x4c]
    adds r2,r6,#0
    adds r2,#0x80
    str r0,[r2,#0x4c]
    str r0,[r2,#0x50]
    movs r1,#1              // SUBOP_ON
    ldr r2,[r6,#0x48]
    bl call_fm
    bl fm_apply_level
    movs r0,#1
    str r0,[r6,#0x60]
    b cc_snap

cc_set_clock:
    str r7,[r6,#0x6c]
    ldr r0,[r6,#0x10]
    str r0,[r6,#0x68]
    ldr r0,[r6,#0x40]
    cmp r0,#0
    bne cc_snap_j
    movs r0,#1
    str r0,[r6,#0x60]
    b cc_snap

cc_set_ui:
    ldr r0,[r6,#0x40]
    cmp r0,#6               // MODE_OFF ignores host UI icons unless explicit wake (8)
    bne cc_set_ui_ok
    cmp r7,#8
    bne cc_snap_j
    movs r7,#0
cc_set_ui_ok:
    bl clear_transients
    str r7,[r2,#0x0c]       // ui_icon (0=CLOCK,1=LISTEN,2=THINK,3=SPEAK,4=CHECK,5=BLANK,6=DYNAMIC)
    cmp r7,#0
    beq cc_ui_clock
    cmp r7,#6
    beq cc_ui_dyn
    movs r0,#4              // MODE_UI_ICON
    str r0,[r6,#0x40]
    movs r0,#1
    str r0,[r6,#0x60]
    b cc_snap
cc_ui_clock:
    movs r0,#0
    str r0,[r6,#0x40]
    movs r0,#1
    str r0,[r6,#0x60]
    b cc_snap
cc_ui_dyn:
    movs r0,#5              // MODE_DYNAMIC (host owns OP_LED_FRAME)
    str r0,[r6,#0x40]
    b cc_snap

cc_set_fm_vol:
    cmp r7,#6
    bls 1f
    movs r7,#6
1:  str r7,[r6,#0x44]
    ldr r0,=UFW_STATE
    ldr r0,[r0,#0]
    cmp r0,#0
    bne cc_snap
    ldr r0,[r6,#0x40]
    cmp r0,#1
    bne cc_snap
    bl fm_apply_level
    adds r2,r6,#0
    adds r2,#0x80
    movs r0,#1
    str r0,[r2,#0x08]
    ldr r0,[r6,#0x10]
    ldr r1,=5000
    adds r0,r0,r1
    str r0,[r6,#0x5c]
    movs r0,#1
    str r0,[r6,#0x60]
    b cc_snap

cc_set_jv:
    cmp r7,#1
    bhs 1f
    movs r7,#1
1:  cmp r7,#5
    bls 2f
    movs r7,#5
2:  str r7,[r6,#0x58]
    b cc_snap

cc_set_s1:
    // bright_idx | (color_idx<<4) | (voice_idx<<8) | (wake_idx<<12)
    adds r2,r6,#0
    adds r2,#0x80
    movs r0,#0xf
    ands r0,r7
    cmp r0,#4
    bls 1f
    movs r0,#3
1:  str r0,[r2,#0x1c]
    lsrs r0,r7,#4
    movs r1,#0xf
    ands r0,r1
    cmp r0,#6
    bls 2f
    movs r0,#0
2:  str r0,[r2,#0x20]
    lsrs r0,r7,#8
    ands r0,r1
    str r0,[r2,#0x24]
    lsrs r0,r7,#12
    ands r0,r1
    str r0,[r2,#0x28]
    bl apply_color_idx
    movs r0,#1
    str r0,[r6,#0x60]
    b cc_snap

cc_set_s2:
    adds r2,r6,#0
    adds r2,#0x80
    str r7,[r2,#0x2c]       // saved_lang_idx
    b cc_snap

cc_fm_seek:
    ldr r0,=UFW_STATE
    ldr r0,[r0,#0]
    cmp r0,#0
    bne cc_snap
    bl fm_ensure_unmuted
    adds r0,r7,#0
    bl fm_do_seek_or_preset

cc_snap:
    movs r0,#0
    movs r1,#96
1:  subs r1,#4
    str r0,[r4,r1]
    bne 1b
    ldr r0,=0x31305443      // "CT01"
    str r0,[r4,#0]
    pop {r3}
    str r3,[r4,#4]
    ldr r0,[r6,#0x64]
    str r0,[r4,#8]          // snap_seq
    ldr r0,[r6,#0x40]
    strb r0,[r4,#12]        // mode
    ldr r0,[r6,#0x44]
    strb r0,[r4,#13]        // fm_level
    ldr r0,[r6,#0x4c]
    strb r0,[r4,#14]        // fm_muted
    adds r2,r6,#0
    adds r2,#0x80
    ldr r0,[r2,#0x04]
    strb r0,[r4,#15]        // fm_last_preset
    ldr r0,[r6,#0x48]
    strh r0,[r4,#16]        // fm_freq10
    ldr r0,[r6,#0x54]
    strh r0,[r4,#18]        // fm_last_rssi
    ldr r0,[r6,#0x18]
    str r0,[r4,#20]         // scan_count
    ldr r0,[r6,#0x1c]
    str r0,[r4,#24]         // max_scan_gap_ms
    ldr r0,[r6,#0x7c]
    str r0,[r4,#28]         // evt_overflow
    ldr r0,[r2,#0x00]
    str r0,[r4,#32]         // key_actions
    ldr r0,[r6,#0x2c]
    strh r0,[r4,#36]        // stable_mask
    ldr r0,[r6,#0x6c]
    strh r0,[r4,#38]        // clk_hm
    adds r3,r4,#0
    adds r3,#40
    ldr r0,[r2,#0x08]
    strb r0,[r3,#1]         // [41] overlay_kind
    ldr r0,[r6,#0x58]
    strb r0,[r3,#2]         // [42] media_vol
    ldr r0,[r2,#0x10]
    strb r0,[r3,#3]         // [43] menu_level
    ldr r0,[r2,#0x14]
    strb r0,[r3,#4]         // [44] menu_cat
    ldr r0,[r2,#0x1c]
    strb r0,[r3,#5]         // [45] bright_idx
    ldr r0,[r2,#0x20]
    strb r0,[r3,#6]         // [46] color_idx
    ldr r0,[r2,#0x0c]       // ui_icon (low nibble)
    ldr r1,[r2,#0x30]       // marquee_active (high nibble)
    lsls r1,#4
    orrs r0,r1
    strb r0,[r3,#7]         // [47] ui_icon | (marquee_active<<4)

    // Drain up to 6 events into [r4+48..95]
    movs r5,#0
    adds r7,r4,#0
    adds r7,#48
cs_pop_lp:
    cmp r5,#6
    bhs cs_pop_done
    ldr r2,[r6,#0x78]       // tail
    ldr r3,[r6,#0x74]       // head
    cmp r2,r3
    beq cs_pop_done
    lsls r1,r2,#3
    ldr r3,=EVT_RING
    adds r1,r1,r3
    ldr r0,[r1,#0]
    str r0,[r7,#0]
    ldr r0,[r1,#4]
    str r0,[r7,#4]
    adds r2,#1
    movs r0,#15
    ands r2,r0
    str r2,[r6,#0x78]
    adds r7,#8
    adds r5,#1
    b cs_pop_lp
cs_pop_done:
    adds r3,r4,#0
    adds r3,#40
    strb r5,[r3,#0]         // [40] evt_count
    movs r0,#1
    pop {r4-r7,pc}
.ltorg

// ---------------------------------------------------------------------------
// Direct On-Chip 11x11 Renderer (AA 00 <660B> BB @ private AA_BUF 0x00824900)
// ---------------------------------------------------------------------------
px_aa00:
    push {r4-r7,lr}
    cmp r0,#11
    bhs pa_ret
    cmp r1,#11
    bhs pa_ret
    ldr r4,=AA_BUF+2
    movs r5,#60
    muls r1,r5,r1
    adds r4,r4,r1
    movs r3,#10
    subs r3,r3,r0
    movs r5,#1
    lsls r5,r3
    lsrs r3,r5,#8
    movs r0,#0xff
    ands r5,r0
    movs r1,#0
pa_ch:
    lsls r0,r1,#3
    adds r6,r2,#0
    lsrs r6,r0
    movs r0,#0xff
    ands r6,r0
    cmp r6,#0
    beq pa_next
    lsls r7,r1,#1
    adds r7,r4,r7
pa_pl:
    ldrb r0,[r7,#0]
    orrs r0,r3
    strb r0,[r7,#0]
    ldrb r0,[r7,#1]
    orrs r0,r5
    strb r0,[r7,#1]
    adds r7,#6
    subs r6,#1
    bne pa_pl
pa_next:
    adds r1,#1
    cmp r1,#3
    blo pa_ch
pa_ret:
    pop {r4-r7,pc}

// Draw 3x5 glyph (r0=ptr to 5 bytes, r1=x0, r2=y0, r3=rgb)
draw_3x5:
    push {r4-r7,lr}
    adds r7,r0,#0
    adds r4,r1,#0
    adds r5,r2,#0
    adds r6,r3,#0
    movs r1,#0
d3_row:
    ldrb r3,[r7,r1]
    movs r2,#0
d3_col:
    movs r0,#2
    subs r0,r0,r2
    push {r1}
    adds r1,r3,#0
    lsrs r1,r0
    adds r0,r1,#0
    pop {r1}
    lsls r0,#31
    beq d3_skip
    push {r1-r3}
    adds r0,r4,r2
    adds r1,r5,r1
    adds r2,r6,#0
    bl px_aa00
    pop {r1-r3}
d3_skip:
    adds r2,#1
    cmp r2,#3
    blo d3_col
    adds r1,#1
    cmp r1,#5
    blo d3_row
    pop {r4-r7,pc}

// r0=digit 0..9, r1=x0, r2=y0, r3=rgb
draw_clock_digit:
    push {r4,lr}
    movs r4,#5
    muls r0,r4,r0
    ldr r4,=CT_BASE+(clock_digits-entry_tick)
    adds r0,r4,r0
    bl draw_3x5
    pop {r4,pc}

// Map ASCII char r0 ('0'-'9', 'A'-'Z') -> ptr to 5-byte font3x5 glyph
lookup_3x5:
    cmp r0,#'0'
    blo l3_sp
    cmp r0,#'9'
    bhi l3_alpha
    subs r0,#'0'
    b l3_ok
l3_alpha:
    cmp r0,#'A'
    blo l3_sp
    cmp r0,#'Z'
    bhi l3_sp
    subs r0,#'A'-10
    b l3_ok
l3_sp:
    movs r0,#36             // space
l3_ok:
    movs r1,#5
    muls r0,r1,r0
    ldr r1,=CT_BASE+(font3x5_tbl-entry_tick)
    adds r0,r1,r0
    bx lr

// Draw 2-char label (r0=c0, r1=c1, r2=y0, r3=rgb)
draw_two_char:
    push {r4-r7,lr}
    adds r4,r0,#0
    adds r5,r1,#0
    adds r6,r2,#0
    adds r7,r3,#0
    adds r0,r4,#0
    bl lookup_3x5
    movs r1,#2
    adds r2,r6,#0
    adds r3,r7,#0
    bl draw_3x5
    adds r0,r5,#0
    bl lookup_3x5
    movs r1,#6
    adds r2,r6,#0
    adds r3,r7,#0
    bl draw_3x5
    pop {r4-r7,pc}

// Div by 10: r0 -> r0=quot, r1=rem
div10:
    movs r1,#0
1:  cmp r0,#10
    blo 2f
    subs r0,#10
    adds r1,#1
    b 1b
2:  adds r2,r0,#0
    adds r0,r1,#0
    adds r1,r2,#0
    bx lr

// Map ASCII byte in r0 to font5x7 index (0..44) via compact table
lookup_5x7:
    cmp r0,#0x7f
    bne 1f
    movs r0,#44
    b l5_go
1:  cmp r0,#'0'
    blo 1f
    cmp r0,#'9'
    bhi 1f
    subs r0,#'0'-6
    b l5_go
1:  cmp r0,#'A'
    blo 1f
    cmp r0,#'Z'
    bhi 1f
    subs r0,#'A'-18
    b l5_go
1:  ldr r1,=CT_BASE+(punct_chars-entry_tick)
    movs r2,#0
2:  ldrb r3,[r1,r2]
    cmp r3,#0
    beq l5_sp
    cmp r3,r0
    beq 3f
    adds r2,#2
    b 2b
3:  adds r2,#1
    ldrb r0,[r1,r2]
    b l5_go
l5_sp:
    movs r0,#0
l5_go:
    movs r1,#5
    muls r0,r1,r0
    ldr r1,=CT_BASE+(font5x7_cols-entry_tick)
    adds r0,r1,r0
    bx lr

// Draw ascending volume ladder: r0=vol, r1=max_bars (5 or 6)
draw_ladder:
    push {r4-r7,lr}
    adds r7,r0,#0           // vol
    adds r6,r1,#0           // bars
    movs r4,#0
dl_bar:
    adds r5,r4,#1           // height 1..bars
    cmp r4,r7
    bhs dl_dim
    cmp r4,#2
    blo dl_grn
    cmp r4,#4
    blo dl_amb
    ldr r3,=0x0000020a      // red-orange
    b dl_go
dl_grn:
    ldr r3,=0x00030a00      // green
    b dl_go
dl_amb:
    ldr r3,=0x0000070a      // amber
    b dl_go
dl_dim:
    ldr r3,=0x00010101
dl_go:
    // x = 1 + bar*2 for 5 bars (Media), x = 2 + bar for 6 bars (FM)
    cmp r6,#5
    bne 1f
    lsls r0,r4,#1
    adds r0,#1
    b 2f
1:  adds r0,r4,#2
2:  push {r0}
    movs r2,#0
dl_px:
    ldr r0,[sp]
    movs r1,#9
    subs r1,r1,r2
    push {r2,r3}
    adds r2,r3,#0
    bl px_aa00
    pop {r2,r3}
    adds r2,#1
    cmp r2,r5
    blo dl_px
    pop {r0}
    adds r4,#1
    cmp r4,r6
    blo dl_bar
    pop {r4-r7,pc}

// Draw horizontal line: r0=x0, r1=x1(incl), r2=y, r3=rgb
draw_hline:
    push {r4-r7,lr}
    adds r4,r0,#0
    adds r5,r1,#0
    adds r6,r2,#0
    adds r7,r3,#0
dh_lp:
    adds r0,r4,#0
    adds r1,r6,#0
    adds r2,r7,#0
    bl px_aa00
    adds r4,#1
    cmp r4,r5
    bls dh_lp
    pop {r4-r7,pc}
.ltorg

// ---------------------------------------------------------------------------
// render_current_frame() — priority:
//   1. Overlay (FM_VOL, MEDIA_VOL, CHECK)
//   2. Active Marquee (OP_TEXT or FM station name)
//   3. MODE_DYNAMIC (skip draw — host owns the dynamic image)
//   4. MODE_MENU (BR, CL, VO, WK, LG)
//   5. MODE_FM (station logo / badge / freq)
//   6. MODE_FM_MUTED / MODE_UI_ICON (LISTEN, THINK, SPEAK, CHECK, BLANK)
//   7. MODE_CLOCK (stock 24h HH:MM)
// ---------------------------------------------------------------------------
render_current_frame:
    push {r4-r7,lr}
    adds r2,r6,#0
    adds r2,#0x80
    ldr r0,[r2,#0x08]       // overlay_kind
    ldr r1,[r2,#0x30]       // marquee_active
    ldr r3,[r6,#0x40]       // mode
    // Do NOT overwrite host dynamic image when no overlay/marquee is active
    cmp r3,#5
    bne 1f
    cmp r0,#0
    bne 1f
    cmp r1,#0
    bne 1f
    pop {r4-r7,pc}
1:
    movs r0,#1
    str r0,[r2,#0x48]       // in_render = 1
    // Zero 672 B private AA 00 buffer @ AA_BUF
    ldr r5,=AA_BUF
    movs r2,#168
    lsls r2,#2              // 672
    movs r0,#0
    movs r1,#0
rcf_z:
    str r0,[r5,r1]
    adds r1,#4
    cmp r1,r2
    blo rcf_z
    movs r0,#0xaa
    strb r0,[r5,#0]
    subs r2,#10             // 662
    movs r0,#0xbb
    strb r0,[r5,r2]

    adds r2,r6,#0
    adds r2,#0x80
    // 0. MODE_OFF always sends blank frame (ignores overlays/marquee!)
    ldr r0,[r6,#0x40]
    cmp r0,#6
    bne 1f
    b rcf_send
1:  // 1. Overlays
    ldr r0,[r2,#0x08]
    cmp r0,#1
    beq rcf_ovl_fm
    cmp r0,#2
    beq rcf_ovl_jv
    cmp r0,#3
    beq rcf_check_j
    // 2. Marquee
    ldr r0,[r2,#0x30]
    cmp r0,#0
    bne rcf_marq_j
    // 3. Mode dispatch
    ldr r0,[r6,#0x40]
    cmp r0,#3
    beq rcf_menu_j
    cmp r0,#1
    beq rcf_fm_j
    cmp r0,#2
    beq rcf_listen_j
    cmp r0,#4
    beq rcf_ui_j
    b rcf_clock
rcf_check_j:
    b rcf_check
rcf_marq_j:
    b rcf_marquee
rcf_menu_j:
    b rcf_menu
rcf_fm_j:
    b rcf_fm
rcf_listen_j:
    b rcf_listen
rcf_ui_j:
    b rcf_ui

rcf_ovl_fm:
    ldr r0,[r6,#0x44]
    movs r1,#6
    bl draw_ladder
    b rcf_send

rcf_ovl_jv:
    ldr r0,[r6,#0x58]
    movs r1,#5
    bl draw_ladder
    b rcf_send

rcf_clock:
    ldr r7,[r6,#0x6c]
    ldr r4,[r6,#0x70]
    movs r0,#0xff
    ands r0,r7
    bl div10
    push {r1}
    movs r1,#3
    movs r2,#0
    adds r3,r4,#0
    bl draw_clock_digit
    pop {r0}
    movs r1,#7
    movs r2,#0
    adds r3,r4,#0
    bl draw_clock_digit
    lsrs r0,r7,#8
    movs r1,#0xff
    ands r0,r1
    bl div10
    push {r1}
    movs r1,#3
    movs r2,#6
    adds r3,r4,#0
    bl draw_clock_digit
    pop {r0}
    movs r1,#7
    movs r2,#6
    adds r3,r4,#0
    bl draw_clock_digit
    movs r0,#1
    movs r1,#7
    adds r2,r4,#0
    bl px_aa00
    movs r0,#1
    movs r1,#9
    adds r2,r4,#0
    bl px_aa00
    b rcf_send

rcf_marquee:
    adds r2,r6,#0
    adds r2,#0x80
    ldr r4,[r2,#0x38]       // marquee_px
    ldr r5,[r2,#0x34]       // marquee_len
    ldr r7,[r2,#0x44]       // marquee_rgb
    movs r3,#0              // screen x = 0..10
rm_x:
    adds r0,r4,r3           // virtual col = marquee_px + x
    cmp r0,#11              // leading 11 blank cols
    blo rm_next_x
    subs r0,#11
    // charIdx = col / 6, colInChar = col % 6
    movs r1,#0
rm_div6:
    cmp r0,#6
    blo rm_d6_ok
    subs r0,#6
    adds r1,#1
    b rm_div6
rm_d6_ok:
    cmp r0,#5               // 1-col gap between glyphs
    beq rm_next_x
    cmp r1,r5
    bhs rm_next_x
    push {r0,r3,r4,r5}
    ldr r2,=MARQ_BUF
    ldrb r0,[r2,r1]         // char byte
    bl lookup_5x7           // r0 = 5-byte col-major glyph ptr
    pop {r1}                // colInChar
    ldrb r4,[r0,r1]         // 7-bit vertical column
    pop {r3}                // screen x
    movs r5,#0              // y = 0..6
rm_y:
    adds r0,r4,#0
    lsrs r0,r5
    lsls r0,#31
    beq rm_ny
    push {r3-r5}
    adds r0,r3,#0
    adds r1,r5,#2           // vertically centered at y+2
    adds r2,r7,#0
    bl px_aa00
    pop {r3-r5}
rm_ny:
    adds r5,#1
    cmp r5,#7
    blo rm_y
    pop {r4,r5}
    b rm_inc_x
rm_next_x:
rm_inc_x:
    adds r3,#1
    cmp r3,#11
    blo rm_x
    b rcf_send
.ltorg

rcf_menu:
    adds r2,r6,#0
    adds r2,#0x80
    ldr r4,[r2,#0x14]       // cat 0..4
    ldr r5,[r2,#0x10]       // level 1 or 2
    ldr r7,[r2,#0x18]       // draft
    // Determine menu RGB (live preview for cat==1 CL!)
    cmp r4,#1
    bne 1f
    cmp r5,#2
    beq 2f
    ldr r0,[r2,#0x20]       // saved color_idx
    b 3f
2:  adds r0,r7,#0           // draft color_idx
3:  lsls r0,#2
    ldr r1,=CT_BASE+(clock_colors-entry_tick)
    ldr r3,[r1,r0]
    b 4f
1:  lsls r0,r4,#2
    ldr r1,=CT_BASE+(menu_cat_rgb-entry_tick)
    ldr r3,[r1,r0]
4:  push {r3}               // save menu rgb
    // Top category dots at y=0, x=1,3,5,7,9
    movs r1,#0
dm_dots:
    push {r1,r2}
    lsls r0,r1,#1
    adds r0,#1
    cmp r1,r4
    beq 1f
    ldr r2,=0x00010101
    b 2f
1:  ldr r2,[sp,#8]
2:  movs r1,#0
    bl px_aa00
    pop {r1,r2}
    adds r1,#1
    cmp r1,#5
    blo dm_dots
    // Label: level 1 = cat label, level 2 = value label
    cmp r5,#2
    beq dm_val_lbl
    ldr r0,=CT_BASE+(menu_cat_labels-entry_tick)
    lsls r1,r4,#1
    adds r0,r0,r1
    b dm_draw_lbl
dm_val_lbl:
    ldr r0,=CT_BASE+(menu_val_off-entry_tick)
    ldrb r0,[r0,r4]
    adds r0,r0,r7
    lsls r0,#1
    ldr r1,=CT_BASE+(menu_val_labels-entry_tick)
    adds r0,r1,r0
dm_draw_lbl:
    ldrb r1,[r0,#1]
    ldrb r0,[r0,#0]
    movs r2,#2
    ldr r3,[sp]
    bl draw_two_char
    pop {r3}
    // Bottom row
    cmp r5,#2
    beq dm_l2_bar
    movs r0,#0
    movs r1,#5
    ldr r2,=0x00030303
    bl px_aa00
    movs r0,#10
    movs r1,#5
    ldr r2,=0x00030303
    bl px_aa00
    b rcf_send
dm_l2_bar:
    movs r4,#1
1:  movs r0,#1
    tst r4,r0
    beq 2f
    ldr r2,=0x00020a00
    b 3f
2:  ldr r2,=0x00010400
3:  adds r0,r4,#0
    movs r1,#9
    bl px_aa00
    adds r4,#1
    cmp r4,#10
    blo 1b
    // White cursor dot at (1 + draft*9/7, 10)
    adds r2,r6,#0
    adds r2,#0x80
    ldr r0,[r2,#0x18]
    movs r1,#9
    muls r0,r1,r0
    movs r1,#0
1:  cmp r0,#7
    blo 2f
    subs r0,#7
    adds r1,#1
    b 1b
2:  adds r0,r1,#1
    movs r1,#10
    ldr r2,=0x000a0a0a
    bl px_aa00
    b rcf_send

rcf_ui:
    adds r2,r6,#0
    adds r2,#0x80
    ldr r0,[r2,#0x0c]
    cmp r0,#1
    beq rcf_listen
    cmp r0,#2
    beq rcf_think
    cmp r0,#3
    beq rcf_speak
    cmp r0,#4
    beq 1f
    b rcf_send              // 5 = BLANK (buffer already zeroed!)
1:  b rcf_check

// Draw compact rect-span table: r0=ptr (4B: x0x1, y0y1, rg, b), r1=count
draw_spans:
    push {r4-r7,lr}
    adds r4,r0,#0
    adds r5,r1,#0
ds_lp:
    ldrb r0,[r4,#0]
    lsrs r6,r0,#4           // x0
    movs r7,#0xf
    ands r0,r7              // x1
    ldrb r2,[r4,#1]         // y0<<4 | y1
    lsrs r1,r2,#4           // y0
    ands r2,r7              // y1
    push {r1,r2}
    ldrb r3,[r4,#2]         // r | (g<<4)
    ands r7,r3              // r
    lsrs r3,#4              // g
    lsls r3,#8
    orrs r7,r3
    ldrb r3,[r4,#3]         // b
    lsls r3,#16
    orrs r3,r7              // rgb
    pop {r1,r2}
ds_y:
    push {r0-r6}
    adds r1,r0,#0           // x1
    adds r0,r6,#0           // x0
    ldr r2,[sp,#4]          // cur y (from pushed r1)
    bl draw_hline
    pop {r0-r6}
    adds r1,#1
    cmp r1,r2
    bls ds_y
    adds r4,#4
    subs r5,#1
    bne ds_lp
    pop {r4-r7,pc}

rcf_listen:
    ldr r0,=CT_BASE+(sp_listen-entry_tick)
    movs r1,#7
    bl draw_spans
    b rcf_send

rcf_think:
    ldr r0,=CT_BASE+(sp_think-entry_tick)
    movs r1,#9
    bl draw_spans
    b rcf_send

rcf_speak:
    ldr r0,=CT_BASE+(sp_speak-entry_tick)
    movs r1,#9
    bl draw_spans
    b rcf_send

rcf_check:
    ldr r4,=CT_BASE+(check_pts-entry_tick)
    movs r5,#0
1:  lsls r0,r5,#1
    ldrb r1,[r4,r0]
    adds r0,#1
    ldrb r2,[r4,r0]
    push {r1,r2}
    adds r0,r1,#0
    adds r1,r2,#0
    ldr r2,=0x00020a00
    bl px_aa00
    pop {r0,r1}
    adds r1,#1
    ldr r2,=0x00010600
    bl px_aa00
    adds r5,#1
    cmp r5,#9
    blo 1b
    b rcf_send
.ltorg

// ---------------------------------------------------------------------------
// rcf_fm — custom 11x11 station logos (QMUSIC/KINK/SKY/NL/538), 2-char badge,
// or compact static frequency when unknown!
// ---------------------------------------------------------------------------
rcf_fm:
    ldr r0,[r6,#0x48]
    bl find_station
    cmp r0,#0
    beq rf_freq_j
    adds r4,r0,#0
    ldrb r0,[r4,#2]         // logo_id
    cmp r0,#1
    beq rf_qmusic
    cmp r0,#2
    beq rf_kink
    cmp r0,#3
    beq rf_sky
    cmp r0,#4
    beq rf_nl
    cmp r0,#5
    beq 1f
    b rf_badge
1:  b rf_538
rf_badge:
    // Default 2-char badge with top accent bar
    ldrb r0,[r4,#4]
    movs r1,#0xf
    ands r1,r0
    lsrs r0,#4
    lsls r0,#8
    orrs r1,r0
    ldrb r0,[r4,#5]
    lsls r0,#16
    orrs r1,r0
    adds r3,r1,#0
    push {r3}
    movs r0,#3
    movs r1,#7
    movs r2,#1
    bl draw_hline
    pop {r3}
    ldrb r0,[r4,#6]
    ldrb r1,[r4,#7]
    movs r2,#3
    bl draw_two_char
    b rcf_send
rf_freq_j:
    b rf_freq

rf_qmusic:
    ldr r4,=CT_BASE+(q_pts-entry_tick)
    movs r5,#0
1:  lsls r0,r5,#1
    ldrb r1,[r4,r0]
    adds r0,#1
    ldrb r2,[r4,r0]
    adds r0,r1,#0
    adds r1,r2,#0
    ldr r2,=0x0001000a
    bl px_aa00
    adds r5,#1
    cmp r5,#18
    blo 1b
    // Tail pixels (6,6),(7,7) white, (8,8),(9,9) red
    movs r4,#6
1:  adds r0,r4,#0
    adds r1,r4,#0
    ldr r2,=0x0008080a
    cmp r4,#8
    blo 2f
    ldr r2,=0x0002020a
2:  bl px_aa00
    adds r4,#1
    cmp r4,#10
    blo 1b
    b rcf_send

rf_kink:
    ldr r0,=CT_BASE+(sp_kink-entry_tick)
    movs r1,#11
    bl draw_spans
    b rcf_send

rf_sky:
    ldr r0,=CT_BASE+(sp_sky-entry_tick)
    movs r1,#4
    bl draw_spans
    b rcf_send

rf_nl:
    ldr r0,=CT_BASE+(sp_nl-entry_tick)
    movs r1,#3
    bl draw_spans
    movs r0,#'N'
    movs r1,#'L'
    movs r2,#4
    ldr r3,=0x0000040a
    bl draw_two_char
    b rcf_send

rf_538:
    movs r0,#'5'
    movs r1,#'3'
    movs r2,#2
    ldr r3,=0x00020a00
    bl draw_two_char
    movs r0,#2
    movs r1,#8
    movs r2,#9
    ldr r3,=0x00020600
    bl draw_hline
    b rcf_send

rf_freq:
    ldr r7,[r6,#0x48]
    adds r0,r7,#0
    bl div10
    push {r1}               // decimal digit
    ldr r3,=0x0000060a
    push {r3}
    cmp r0,#100
    blo rs_2d
    subs r0,#100
    bl div10
    push {r1}
    push {r0}
    movs r4,#0
1:  movs r0,#1
    adds r1,r4,#0
    ldr r2,[sp,#8]
    bl px_aa00
    adds r4,#1
    cmp r4,#5
    blo 1b
    pop {r0}
    movs r1,#3
    movs r2,#0
    ldr r3,[sp,#4]
    bl draw_clock_digit
    pop {r0}
    movs r1,#7
    b rs_draw_ones
rs_2d:
    bl div10
    push {r1}
    movs r1,#2
    movs r2,#0
    ldr r3,[sp,#4]
    bl draw_clock_digit
    pop {r0}
    movs r1,#6
rs_draw_ones:
    movs r2,#0
    ldr r3,[sp]
    bl draw_clock_digit
    pop {r3}
rs_dec:
    movs r0,#3
    movs r1,#10
    ldr r2,=0x000a0900
    bl px_aa00
    pop {r0}
    movs r1,#5
    movs r2,#6
    ldr r3,=0x0006090a
    bl draw_clock_digit

// ---------------------------------------------------------------------------
// Self-initializing non-blocking chunked UART1 output (32 B chunks!)
// Scans keys AND polls MIC L2 FIFO between every single chunk!
// ---------------------------------------------------------------------------
rcf_send:
    bl ensure_led_ready
    cmp r0,#0
    beq rcf_done
    // Apply brightness command AA 01 <bright> BB if changed (0 when MODE_OFF)
    ldr r0,[r6,#0x40]
    cmp r0,#6
    bne rcf_br_norm
    movs r7,#0
    b rcf_br_apply
rcf_br_norm:
    adds r2,r6,#0
    adds r2,#0x80
    ldr r0,[r2,#0x1c]       // saved_bright_idx
    ldr r1,[r2,#0x10]       // menu_level
    cmp r1,#2
    bne 1f
    ldr r1,[r2,#0x14]       // menu_cat
    cmp r1,#0
    bne 1f
    ldr r0,[r2,#0x18]       // live preview brightness draft!
1:  cmp r0,#4
    bls 2f
    movs r0,#3
2:  ldr r1,=CT_BASE+(bright_presets-entry_tick)
    ldrb r7,[r1,r0]         // target bright
rcf_br_apply:
    ldr r4,=UFW_STATE
    ldr r0,[r4,#0x14]       // led_bright
    cmp r7,r0
    beq rcf_tx_frame
    sub sp,#4
    mov r1,sp
    movs r0,#0xaa
    strb r0,[r1,#0]
    movs r0,#1
    strb r0,[r1,#1]
    strb r7,[r1,#2]
    movs r0,#0xbb
    strb r0,[r1,#3]
    mov r0,sp
    movs r1,#4
    bl uart_send_chunked
    add sp,#4
    cmp r0,#0
    beq rcf_done
    ldr r4,=UFW_STATE
    str r7,[r4,#0x14]
rcf_tx_frame:
    ldr r0,=AA_BUF
    ldr r1,=663
    bl uart_send_chunked
rcf_done:
    adds r2,r6,#0
    adds r2,#0x80
    movs r0,#0
    str r0,[r2,#0x48]       // in_render = 0
    pop {r4-r7,pc}

ensure_led_ready:
    push {r4-r7,lr}
    ldr r4,=UFW_STATE
    ldr r0,[r4,#0x10]       // led_inited
    cmp r0,#1
    beq elr_ok
    // Only cold-init LED controller when UFW1 is IDLE (0)
    ldr r0,[r4,#0]
    cmp r0,#0
    bne elr_no
    // Do not clobber GPIO38/GPIO6 if FM radio is currently playing!
    ldr r0,[r6,#0x40]
    cmp r0,#1
    beq elr_gpio_skip
    movs r0,#38
    movs r1,#0
    bl ct_gpio_out
    movs r0,#6
    movs r1,#1
    bl ct_gpio_out
elr_gpio_skip:
    movs r0,#41
    movs r1,#0
    bl ct_gpio_out
    movs r0,#1
    movs r1,#1
    bl ct_gpio_out
    movs r0,#150
    bl ct_delay_scan
    movs r0,#41
    movs r1,#1
    ldr r3,=0x00809629
    blx r3
    movs r0,#80
    bl ct_delay_scan
    movs r0,#1
    ldr r1,=150000
    ldr r3,=0x00809fd9      // uart_init(1, 150000)
    blx r3
    sub sp,#4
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
    bl uart_send_chunked
    add sp,#4
    cmp r0,#0
    beq elr_no
    ldr r4,=UFW_STATE
    movs r0,#1
    str r0,[r4,#0x10]       // led_inited = 1
    movs r0,#0xff
    str r0,[r4,#0x14]       // force brightness sync
elr_ok:
    movs r0,#1
    pop {r4-r7,pc}
elr_no:
    movs r0,#0
    pop {r4-r7,pc}

ct_gpio_out:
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

ct_delay_scan:
    push {r4-r5,lr}
    adds r4,r0,#0
    ldr r5,[r6,#0x10]
cds_lp:
    bl update_time
    bl scan_and_debounce
    ldr r0,[r6,#0x10]
    subs r0,r0,r5
    cmp r0,r4
    blo cds_lp
    pop {r4-r5,pc}

uart_wait_tx:
    ldr r1,=0x004f6004
    movs r2,#1
    lsls r2,#19
    ldr r3,=0x00040000
uwt_lp:
    ldr r0,[r1]
    tst r0,r2
    bne uwt_ok
    subs r3,#1
    bne uwt_lp
    movs r0,#0
    bx lr
uwt_ok:
    movs r0,#1
    bx lr

uart_send_chunked:
    push {r4-r7,lr}
    adds r4,r0,#0           // ptr
    adds r5,r1,#0           // remaining
usc_lp:
    cmp r5,#0
    beq usc_done
    movs r7,#32             // 32 B chunk for responsive key+MIC polling!
    cmp r5,r7
    bhs 1f
    adds r7,r5,#0
1:  bl uart_wait_tx
    cmp r0,#0
    beq usc_err
    movs r0,#1
    adds r1,r4,#0
    adds r2,r7,#0
    ldr r3,=0x0080a2e1      // uart_write(1, ptr, len)
    blx r3
    adds r4,r4,r7
    subs r5,r5,r7
    bl update_time
    bl scan_and_debounce
    ldr r3,=MIC_POLL        // safe ADC L2 drain if MIC is active!
    blx r3
    b usc_lp
usc_done:
    bl uart_wait_tx
    pop {r4-r7,pc}
usc_err:
    movs r0,#0
    pop {r4-r7,pc}
.ltorg

// ---------------------------------------------------------------------------
// Data Tables (station table, menus, colors, icons, 3x5 + 5x7 fonts)
// ---------------------------------------------------------------------------
.balign 4
bright_presets:
    .byte 15, 30, 50, 80, 100
menu_counts:
    .byte 5, 7, 4, 2, 5
menu_val_off:
    .byte 0, 5, 12, 16, 18
menu_cat_labels:
    .ascii "BRCLVOWKLG"
menu_val_labels:
    .ascii "B1B2B3B4B5"       // 0..4
    .ascii "RDORWHCYGRBLPU"   // 5..11
    .ascii "SIDARESA"         // 12..15
    .ascii "ONOF"             // 16..17
    .ascii "AUNRUKENNL"       // 18..22
check_pts:
    .byte 1,5, 2,6, 3,7, 4,8, 5,7, 6,6, 7,5, 8,4, 9,3
q_pts:
    .byte 4,1, 5,1, 6,1, 3,2, 7,2, 2,3, 8,3, 2,4, 8,4
    .byte 2,5, 8,5, 2,6, 8,6, 3,7, 7,7, 4,8, 5,8, 6,8

// Rect-span tables: (x0<<4)|x1, (y0<<4)|y1, r|(g<<4), b
sp_listen:
    .byte 0x46,0x15,0x90,10, 0x22,0x45,0x50,8,  0x88,0x45,0x50,8
    .byte 0x37,0x66,0x50,8,  0x46,0x77,0x50,8,  0x55,0x88,0x50,8,  0x37,0x99,0x60,9
sp_think:
    .byte 0x28,0x11,0x07,10, 0x28,0x99,0x07,10, 0x37,0x22,0x05,9,  0x37,0x88,0x05,9
    .byte 0x46,0x33,0x16,10, 0x46,0x77,0x16,10, 0x55,0x44,0x39,10, 0x55,0x55,0x5a,10, 0x55,0x66,0x39,10
sp_speak:
    .byte 0x12,0x46,0xa0,2,  0x33,0x37,0xa0,2,  0x44,0x28,0xa0,3
    .byte 0x66,0x33,0x90,4,  0x66,0x77,0x90,4,  0x77,0x46,0x90,4
    .byte 0x88,0x22,0x60,2,  0x99,0x37,0x60,2,  0x88,0x88,0x60,2
sp_sky:
    .byte 0x46,0x33,0x95,10, 0x37,0x44,0x82,10, 0x28,0x55,0x71,10, 0x28,0x66,0x50,10
sp_nl:
    .byte 0x0a,0x00,0x0a,0,  0x0a,0x11,0x99,9,  0x0a,0x22,0x30,10
sp_kink:
    .byte 0x22,0x19,0x18,10, 0x33,0x19,0x06,10
    .byte 0x44,0x55,0x3a,10, 0x55,0x44,0x3a,10, 0x66,0x33,0x3a,10
    .byte 0x77,0x22,0x90,10, 0x88,0x11,0xa0,10
    .byte 0x55,0x66,0x18,10, 0x66,0x77,0x18,10, 0x77,0x88,0x18,10, 0x88,0x99,0x18,10
punct_chars:
    .byte ' ',0, '!',1, '%',2, '-',3, '.',4, '/',5, ':',16, '?',17, 0,0

.balign 4
clock_colors:
    .word 0x0000010a  // RD (10,1,0)
    .word 0x0000040a  // OR (10,4,0)
    .word 0x0008090a  // WH (10,9,8)
    .word 0x000a0900  // CY (0,9,10)
    .word 0x00020a00  // GR (0,10,2)
    .word 0x000a0401  // BL (1,4,10)
    .word 0x000a0108  // PU (8,1,10)

menu_cat_rgb:
    .word 0x0000070a  // BR
    .word 0x0000010a  // CL
    .word 0x000a0900  // VO
    .word 0x00020a04  // WK
    .word 0x000a0603  // LG

// 15 verified NL stations: .hword freq10; .byte logo_id, name_off, r|(g<<4), b, c0, c1 (8 B)
// logo_id: 0=2ch badge, 1=QMUSIC, 2=KINK, 3=SKY, 4=NL, 5=538
.balign 4
station_tbl:
    .hword 907;  .byte 0,   0, 0x1a,  8, 'Y','S'
    .hword 926;  .byte 0,  15, 0x4a,  0, 'R','2'
    .hword 931;  .byte 0,  27, 0x90,  8, 'R','M'
    .hword 943;  .byte 0,  43, 0x8a,  2, 'K','L'
    .hword 950;  .byte 4,  56, 0x4a,  0, 'N','L'
    .hword 968;  .byte 0,  64, 0x90, 10, '3','F'
    .hword 976;  .byte 2,  72, 0x18, 10, 'K','I'
    .hword 978;  .byte 0,  77, 0x1a,  1, '1','0'
    .hword 989;  .byte 0,  86, 0x51, 10, 'R','1'
    .hword 1001; .byte 0,  98, 0x9a,  0, 'B','N'
    .hword 1007; .byte 1, 102, 0x0a,  1, 'Q','M'
    .hword 1015; .byte 3, 109, 0x82, 10, 'S','K'
    .hword 1019; .byte 5, 119, 0xa0,  2, '5','3'
    .hword 1027; .byte 5, 119, 0xa0,  2, '5','3'
    .hword 1038; .byte 0, 129, 0x4a,  3, 'J','O'

station_names:
    .asciz "YOURSAFE RADIO"   // 0 (15 B)
    .asciz "NPO RADIO 2"      // 15 (12 B)
    .asciz "RADIO M UTRECHT"  // 27 (16 B)
    .asciz "NPO KLASSIEK"     // 43 (13 B)
    .asciz "100% NL"          // 56 (8 B)
    .asciz "NPO 3FM"          // 64 (8 B)
    .asciz "KINK"             // 72 (5 B)
    .asciz "RADIO 10"         // 77 (9 B)
    .asciz "NPO RADIO 1"      // 86 (12 B)
    .asciz "BNR"              // 98 (4 B)
    .asciz "QMUSIC"           // 102 (7 B)
    .asciz "SKY RADIO"        // 109 (10 B)
    .asciz "RADIO 538"        // 119 (10 B)
    .asciz "JOE"              // 129 (4 B)

.balign 4
clock_digits:
    .byte 7,5,5,5,7  // 0
    .byte 1,1,1,1,1  // 1
    .byte 7,1,7,4,7  // 2
    .byte 7,1,7,1,7  // 3
    .byte 5,5,7,1,1  // 4
    .byte 7,4,7,1,7  // 5
    .byte 7,4,7,5,7  // 6
    .byte 7,1,1,1,1  // 7
    .byte 7,5,7,5,7  // 8
    .byte 7,5,7,1,7  // 9

font3x5_tbl:
    .byte 7,5,5,5,7  // 0
    .byte 2,6,2,2,7  // 1
    .byte 6,1,2,4,7  // 2
    .byte 6,1,2,1,6  // 3
    .byte 5,5,7,1,1  // 4
    .byte 7,4,6,1,6  // 5
    .byte 3,4,7,5,7  // 6
    .byte 7,1,2,2,2  // 7
    .byte 7,5,7,5,7  // 8
    .byte 7,5,7,1,6  // 9
    .byte 2,5,7,5,5  // A
    .byte 6,5,6,5,6  // B
    .byte 3,4,4,4,3  // C
    .byte 6,5,5,5,6  // D
    .byte 7,4,6,4,7  // E
    .byte 7,4,6,4,4  // F
    .byte 3,4,5,5,3  // G
    .byte 5,5,7,5,5  // H
    .byte 7,2,2,2,7  // I
    .byte 1,1,1,5,2  // J
    .byte 5,5,6,5,5  // K
    .byte 4,4,4,4,7  // L
    .byte 5,7,7,5,5  // M
    .byte 5,7,7,7,5  // N
    .byte 2,5,5,5,2  // O
    .byte 6,5,6,4,4  // P
    .byte 2,5,5,7,3  // Q
    .byte 6,5,6,5,5  // R
    .byte 3,4,2,1,6  // S
    .byte 7,2,2,2,2  // T
    .byte 5,5,5,5,7  // U
    .byte 5,5,5,5,2  // V
    .byte 5,5,7,7,5  // W
    .byte 5,5,2,5,5  // X
    .byte 5,5,2,2,2  // Y
    .byte 7,1,2,4,7  // Z
    .byte 0,0,0,0,0  // space (36)

// 45 glyphs, column-major (bit 0 = top row y=0 .. bit 6 = y=6)
font5x7_cols:
    .byte 0x00, 0x00, 0x00, 0x00, 0x00  // ' '
    .byte 0x00, 0x00, 0x5f, 0x00, 0x00  // '!'
    .byte 0x63, 0x13, 0x08, 0x64, 0x63  // '%'
    .byte 0x08, 0x08, 0x08, 0x08, 0x08  // '-'
    .byte 0x00, 0x00, 0x40, 0x00, 0x00  // '.'
    .byte 0x40, 0x30, 0x08, 0x06, 0x01  // '/'
    .byte 0x3e, 0x51, 0x49, 0x45, 0x3e  // '0'
    .byte 0x00, 0x42, 0x7f, 0x40, 0x00  // '1'
    .byte 0x42, 0x61, 0x51, 0x49, 0x46  // '2'
    .byte 0x21, 0x41, 0x45, 0x4b, 0x31  // '3'
    .byte 0x18, 0x14, 0x12, 0x7f, 0x10  // '4'
    .byte 0x27, 0x45, 0x45, 0x45, 0x39  // '5'
    .byte 0x3c, 0x4a, 0x49, 0x49, 0x30  // '6'
    .byte 0x01, 0x71, 0x09, 0x05, 0x03  // '7'
    .byte 0x36, 0x49, 0x49, 0x49, 0x36  // '8'
    .byte 0x06, 0x49, 0x49, 0x29, 0x1e  // '9'
    .byte 0x00, 0x00, 0x22, 0x00, 0x00  // ':'
    .byte 0x02, 0x01, 0x51, 0x09, 0x06  // '?'
    .byte 0x7e, 0x09, 0x09, 0x09, 0x7e  // 'A'
    .byte 0x7f, 0x49, 0x49, 0x49, 0x36  // 'B'
    .byte 0x3e, 0x41, 0x41, 0x41, 0x22  // 'C'
    .byte 0x7f, 0x41, 0x41, 0x22, 0x1c  // 'D'
    .byte 0x7f, 0x49, 0x49, 0x49, 0x41  // 'E'
    .byte 0x7f, 0x09, 0x09, 0x09, 0x01  // 'F'
    .byte 0x3e, 0x41, 0x49, 0x49, 0x7a  // 'G'
    .byte 0x7f, 0x08, 0x08, 0x08, 0x7f  // 'H'
    .byte 0x00, 0x41, 0x7f, 0x41, 0x00  // 'I'
    .byte 0x20, 0x40, 0x41, 0x3f, 0x01  // 'J'
    .byte 0x7f, 0x08, 0x14, 0x22, 0x41  // 'K'
    .byte 0x7f, 0x40, 0x40, 0x40, 0x40  // 'L'
    .byte 0x7f, 0x02, 0x0c, 0x02, 0x7f  // 'M'
    .byte 0x7f, 0x02, 0x04, 0x08, 0x7f  // 'N'
    .byte 0x3e, 0x41, 0x41, 0x41, 0x3e  // 'O'
    .byte 0x7f, 0x09, 0x09, 0x09, 0x06  // 'P'
    .byte 0x3e, 0x41, 0x51, 0x21, 0x5e  // 'Q'
    .byte 0x7f, 0x09, 0x19, 0x29, 0x46  // 'R'
    .byte 0x46, 0x49, 0x49, 0x49, 0x31  // 'S'
    .byte 0x01, 0x01, 0x7f, 0x01, 0x01  // 'T'
    .byte 0x3f, 0x40, 0x40, 0x40, 0x3f  // 'U'
    .byte 0x1f, 0x20, 0x40, 0x20, 0x1f  // 'V'
    .byte 0x7f, 0x20, 0x18, 0x20, 0x7f  // 'W'
    .byte 0x63, 0x14, 0x08, 0x14, 0x63  // 'X'
    .byte 0x03, 0x04, 0x78, 0x04, 0x03  // 'Y'
    .byte 0x61, 0x51, 0x49, 0x45, 0x43  // 'Z'
    .byte 0x00, 0x06, 0x09, 0x09, 0x06  // DEG (0x7f)
