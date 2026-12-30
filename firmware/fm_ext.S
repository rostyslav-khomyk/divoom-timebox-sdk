// FM02-EXT — Relocatable RDA5803 (0x5803) FM Tuner module @ 0x00822000 (4 KiB slot).
// Called from UFW1 op=9 (OP_FM):
//   r0 = host out buf (96 B)
//   r1 = subop: 0=PROBE, 1=ON, 2=TUNE, 3=MUTE(0=mute,1=unmute), 4=VOL(0..8), 5=OFF, 6=SEEK(0=down,1=up)
//   r2 = arg16 (freq_100khz 870..1080 for ON/TUNE; 0/1 for MUTE; 0..8 for VOL)
//   r3 = tag
// Uses ONLY sequential I2C addr 0x20 (write) / 0x21 (read) — NEVER 0x22 or 0x40006c bit 14!
// Safe default level = 1/8. State lives at 0x00822f00 (inside this 4 KiB slot).
.syntax unified
.cpu arm926ej-s
.thumb
.text

.balign 4
fm_entry:
    push {r4-r7,lr}
    adds r4,r0,#0           // host out buf96
    adds r5,r1,#0           // subop
    adds r7,r2,#0           // arg16
    ldr r6,=0x00822f00      // private FM state block
    str r3,[r6,#0x10]       // saved tag

    // Clear reply area [r6+0x20 .. r6+0x7f]
    movs r0,#0
    movs r1,#0x20
cl_lp:
    str r0,[r6,r1]
    adds r1,#4
    cmp r1,#0x80
    blo cl_lp

    // Default cur_vol=1 and cur_reg3=(976-870)<<6 | 0x10 if uninitialized
    ldr r0,[r6,#0x04]
    cmp r0,#0
    bne st_ok
    ldr r0,=0x00001a90      // (106 << 6) | 0x10 = 97.6 MHz
    str r0,[r6,#0x04]
    movs r0,#1
    str r0,[r6,#0x08]
st_ok:
    cmp r5,#0
    beq do_probe
    cmp r5,#1
    beq do_on
    cmp r5,#2
    beq do_tune
    cmp r5,#3
    beq do_mute
    cmp r5,#4
    beq do_vol
    cmp r5,#5
    beq j_off
    cmp r5,#6
    beq j_seek
    movs r0,#9              // bad subop
    b rep_err
j_off:
    b do_off
j_seek:
    b do_seek
j_rep_err:
    b rep_err

do_probe:
    bl fm_bus_on
    bl i2c_read6
    str r0,[r6,#0x28]
    b build_reply

do_on:
    bl fm_bus_on
    // Optional freq in r7 (870..1080); otherwise keep cur_reg3 (default 97.6 MHz)
    cmp r7,#0
    beq on_go
    ldr r2,=870
    cmp r7,r2
    blo bad_arg
    ldr r2,=1080
    cmp r7,r2
    bhi bad_arg
    ldr r2,=870
    subs r7,r7,r2
    lsls r7,r7,#6
    movs r2,#0x10
    orrs r7,r7,r2
    str r7,[r6,#0x04]
    b on_go
bad_arg:
    movs r0,#8
    b rep_err
on_go:
    ldr r0,[r6,#0x04]       // reg3
    ldr r1,[r6,#0x08]       // vol (default 1)
    bl i2c_write_full_seq
    cmp r0,#0
    bne j_rep_err
    ldr r0,=1200000
    bl spin_delay
    // Power analog rail (GPIO3=1, GPIO6=0, AVDD LDO bit 29) + line-in bit 14 + GPIO38=1
    bl amp_on
    movs r0,#0
    str r0,[r6,#0x0c]       // muted = 0
    bl i2c_read6
    str r0,[r6,#0x28]
    b build_reply

do_tune:
    ldr r2,=870
    cmp r7,r2
    blo bad_arg
    ldr r2,=1080
    cmp r7,r2
    bhi bad_arg
    ldr r2,=870
    subs r7,r7,r2           // chan = freq_100khz - 870
    lsls r7,r7,#6
    movs r2,#0x10           // TUNE=1, EU 87-108, 100kHz
    orrs r7,r7,r2
    str r7,[r6,#0x04]       // save cur_reg3
    bl amp_off
    adds r0,r7,#0
    ldr r1,[r6,#0x08]       // keep cur_vol
    bl i2c_write_full_seq
    cmp r0,#0
    bne j_rep_err
    ldr r0,=1000000
    bl spin_delay
    bl amp_on
    bl i2c_read6
    str r0,[r6,#0x28]
    b build_reply

do_mute:
    cmp r7,#0
    beq dm_mute
    // Re-assert full FM power rail + restore current station & volume after SP11/MIS5 teardown!
    bl amp_off
    bl fm_bus_on
    ldr r0,=300000
    bl spin_delay
    ldr r0,[r6,#0x04]
    movs r2,#0x10
    orrs r0,r2              // speech can reset tuner: explicitly retune
    ldr r1,[r6,#0x08]
    bl i2c_write_full_seq
    cmp r0,#0
    bne j_rep_err
    ldr r0,=1200000
    bl spin_delay
    bl amp_on
    bl i2c_read6
    movs r1,#0
    str r1,[r6,#0x0c]       // muted = 0
    str r0,[r6,#0x28]
    b build_reply
dm_mute:
    // Hardware-mute RDA5803 (DMUTE=0 -> 0x8005) AND shut off line-in/amp so ZERO FM leaks into Media TTS!
    bl amp_off
    movs r0,#0x80           // DHIZ=1, DMUTE=0 (hard mute!)
    bl i2c_write_seek_seq
    cmp r0,#0
    bne j_rep_err
    movs r0,#1
    str r0,[r6,#0x0c]       // muted = 1
dm_ok:
    movs r0,#0
    str r0,[r6,#0x28]
    b build_reply

do_vol:
    cmp r7,#8
    bls vol_valid
    b bad_arg
vol_valid:
    str r7,[r6,#0x08]       // logical FM step
    cmp r7,#0
    bne vol_live
    bl amp_off
vol_live:
    ldr r0,[r6,#0x04]       // keep cur_reg3 (clear TUNE bit 4 so we don't retune!)
    movs r2,#0x10
    bics r0,r2
    adds r1,r7,#0
    bl i2c_write_full_seq
    cmp r0,#0
    beq 1f
    b rep_err
1:
    ldr r0,=150000
    bl spin_delay
    bl amp_on
    bl i2c_read6
    str r0,[r6,#0x28]
    b build_reply

do_seek:
    // Keep the speaker disconnected during seek. Clear TUNE first.
    bl amp_off
    ldr r0,[r6,#4]
    movs r2,#16
    bics r0,r2
    ldr r1,[r6,#8]
    bl i2c_write_full_seq
    cmp r0,#0
    bne sk_fail
    movs r5,#0x81
    cmp r7,#0
    beq sk_go
    movs r5,#0x83
sk_go:
    adds r0,r5,#0
    bl i2c_write_seek_seq
    cmp r0,#0
    bne sk_fail
    // Poll STC (reg 0x0A bit 14 == raw[0] & 0x40) up to 40 times
    movs r7,#40
sk_poll:
    ldr r0,=120000
    bl spin_delay
    bl i2c_read6
    cmp r0,#0
    bne sk_fail
    adds r2,r6,#0
    adds r2,#0x2c
    ldrb r0,[r2,#0]         // reg 0x0A hi
    movs r1,#0x40           // STC bit
    tst r0,r1
    bne sk_done
    subs r7,#1
    bne sk_poll
    b sk_fail
sk_done:
    movs r1,#0x20
    tst r0,r1
    bne sk_fail
    // Extract actual READCHAN (10 bits) -> save cur_reg3 = chan << 6
    adds r2,r6,#0
    adds r2,#0x2c
    ldrb r0,[r2,#0]
    movs r1,#0x03
    ands r0,r1
    lsls r0,#8
    ldrb r1,[r2,#1]
    orrs r0,r1              // chan (0..210)
    cmp r0,#210
    bhi sk_fail
    lsls r0,#6
    str r0,[r6,#0x04]       // save actual tuned cur_reg3
    // Clear SEEK bit keeping ENABLE/DHIZ/DMUTE/NEW_METHOD + EU 50us + AFC + SOFTMUTE + SEEKTH + cur_vol
    ldr r1,[r6,#0x08]
    bl i2c_write_full_seq
    cmp r0,#0
    bne sk_fail
    ldr r0,=200000
    bl spin_delay
    bl amp_on
    movs r0,#0
    movs r1,#0
    str r1,[r6,#0x0c]       // muted = 0
    str r0,[r6,#0x28]
    b build_reply

sk_fail:
    // Abort the seek and restore the old channel before returning failure.
    ldr r0,[r6,#4]
    movs r1,#16
    orrs r0,r1
    ldr r1,[r6,#8]
    bl i2c_write_full_seq
    cmp r0,#0
    bne rep_err
    movs r0,#10
    b rep_err

do_off:
    bl amp_off
    bl i2c_write_off_seq
    movs r0,#6
    movs r1,#1
    bl set_gpio
    movs r0,#3
    movs r1,#0
    bl set_gpio
    movs r0,#0
    str r0,[r6,#0x00]       // bus_inited = 0
    movs r0,#1
    str r0,[r6,#0x0c]       // muted = 1
    movs r0,#0
    str r0,[r6,#0x28]
    b build_reply

rep_err:
    str r0,[r6,#0x28]

build_reply:
    ldr r0,=0x32304d46      // "FM02"
    str r0,[r6,#0x20]
    ldr r0,[r6,#0x10]       // tag
    str r0,[r6,#0x24]
    ldr r0,[r6,#0x08]       // cur_vol
    str r0,[r6,#0x34]
    ldr r0,[r6,#0x0c]       // muted
    str r0,[r6,#0x38]
    ldr r0,[r6,#0x04]       // cur_reg3
    str r0,[r6,#0x3c]
    ldr r5,=0x40005c
    ldr r0,[r5]
    str r0,[r6,#0x40]
    ldr r5,=0x400068
    ldr r0,[r5]
    str r0,[r6,#0x44]
    adds r2,r6,#0
    adds r2,#0x20
    movs r1,#96
cp_lp:
    subs r1,#1
    ldrb r0,[r2,r1]
    strb r0,[r4,r1]
    bne cp_lp
    movs r0,#1
    pop {r4-r7,pc}
.ltorg

// Gain codes from stock PROG 43b664 and PROG1 5018c0.
// FM line input gain (stock 4ccbe6). Use low codes before stepping the DAC.
fm_line:
    .byte 0,0,1,2,3,3,3,3,3
.balign 4
fm_gain:
    .byte 0,0x18,0x18,0x18,0x18,0x18,0x18,0x18,0x18
.balign 4
amp_on:
    ldr r0,[r6,#8]
    cmp r0,#0
    beq amp_off
    push {r4-r5,lr}
    // Always re-assert GPIO3=1, GPIO6=0, AVDD LDO (0x40008c bit 29), clean factory line-in 0x40005c=0xff0f5fff, GPIO38=1
    // because SP11 and MIS5 leave 0x40005c as 0xff4c4000 (wrong PGA/mux!) and clear GPIO3 & AVDD LDO!
    movs r0,#3
    movs r1,#1
    bl set_gpio
    movs r0,#6
    movs r1,#0
    bl set_gpio
    ldr r5,=0x40008c
    ldr r0,[r5]
    ldr r1,=0x20000000      // bit 29 = AVDD LDO ON
    orrs r0,r1
    str r0,[r5]
    ldr r5,=0x400068
    ldr r1,[r5]
    ldr r2,=0x1e000
    bics r1,r2
    ldr r2,=0x822000+(fm_line-fm_entry)
    ldr r0,[r6,#8]
    ldrb r2,[r2,r0]
    lsls r2,#13
    orrs r1,r2
    str r1,[r5]
    ldr r5,=0x40005c
    ldr r1,=0xfe0f5fff
    ldr r2,=0x822000+(fm_gain-fm_entry)
    ldr r0,[r6,#8]
    ldrb r2,[r2,r0]
    lsls r2,#20
    orrs r1,r2
    str r1,[r5]
    movs r0,#38
    movs r1,#1
    bl set_gpio
    pop {r4-r5,pc}

amp_off:
    push {r4-r5,lr}
    movs r0,#38
    movs r1,#0
    bl set_gpio
    ldr r5,=0x40005c
    ldr r0,[r5]
    ldr r1,=0x00004000
    bics r0,r1
    str r0,[r5]
    // Also clear bit 13 only during full FM_OFF; leave DAC path clean for SP11!
    pop {r4-r5,pc}

set_gpio:
    push {r4,lr}
    adds r4,r1,#0
    movs r1,#1
    push {r0}
    ldr r3,=0x0080969d      // gpio_set_dir
    blx r3
    pop {r0}
    adds r1,r4,#0
    ldr r3,=0x00809629      // gpio_set_val
    blx r3
    pop {r4,pc}

dir_in:
    movs r1,#0
    ldr r3,=0x0080969d
    bx r3

fm_bus_on:
    push {r4-r5,lr}
    ldr r0,[r6,#0x00]       // bus_inited
    cmp r0,#1
    beq fbo_done
    movs r0,#38
    movs r1,#0
    bl set_gpio
    movs r0,#3
    movs r1,#1
    bl set_gpio
    movs r0,#15
    bl dir_in
    movs r0,#16
    bl dir_in
    movs r0,#15
    movs r1,#0
    ldr r3,=0x00809629
    blx r3
    movs r0,#16
    movs r1,#0
    ldr r3,=0x00809629
    blx r3
    movs r0,#6
    movs r1,#0
    bl set_gpio
    ldr r0,=1500000
    bl spin_delay
    movs r0,#1
    str r0,[r6,#0x00]
fbo_done:
    pop {r4-r5,pc}

spin_delay:
    cmp r0,#0
    beq sd_done
sd_lp:
    subs r0,#1
    bne sd_lp
sd_done:
    bx lr

// Sequential 0x20 write:
//   reg 0x02 = 0xC005 (DHIZ=1, DMUTE=1, NEW_METHOD=1, ENABLE=1)
//   reg 0x03 = reg3 (EU 87-108 MHz, 100 kHz step, TUNE bit optional)
//   reg 0x04 = 0x0A00 (DE=1 50us Europe, SOFTMUTE_EN=1, AFCD=0 AFC ON!)
//   reg 0x05 = 0x8A80 | vol (SEEKTH=0x0A strong stations only, LNAP, vol 0..8)
// r0 = reg3, r1 = vol (0..8)
.balign 4
fm_dac:
    .byte 0,1,1,1,1,2,3,4,5
.balign 4
i2c_write_full_seq:
    push {r4-r7,lr}
    adds r5,r0,#0           // reg3
    ldr r2,=0x822000+(fm_dac-fm_entry)
    ldrb r1,[r2,r1]
    movs r2,#0x80
    orrs r1,r2
    adds r7,r1,#0           // 0x80 | vol
    bl i2c_start
    cmp r0,#0
    bne iwfs_err
    movs r0,#0x20
    bl i2c_tx_byte
    cmp r0,#0
    bne iwfs_stop
    movs r0,#0xC0
    bl i2c_tx_byte
    cmp r0,#0
    bne iwfs_stop
    movs r0,#0x05           // NEW_METHOD=1 | ENABLE=1
    bl i2c_tx_byte
    cmp r0,#0
    bne iwfs_stop
    lsrs r0,r5,#8
    movs r2,#0xff
    ands r0,r2
    bl i2c_tx_byte
    cmp r0,#0
    bne iwfs_stop
    movs r2,#0xff
    ands r5,r2
    adds r0,r5,#0
    bl i2c_tx_byte
    cmp r0,#0
    bne iwfs_stop
    movs r0,#0x0A           // DE=1 (50us Europe!) | SOFTMUTE_EN=1 | AFCD=0 (AFC ON!)
    bl i2c_tx_byte
    cmp r0,#0
    bne iwfs_stop
    movs r0,#0x00
    bl i2c_tx_byte
    cmp r0,#0
    bne iwfs_stop
    movs r0,#0x8A           // INT_MODE=1 | SEEKTH=0x0A (fast lock, skips static!)
    bl i2c_tx_byte
    cmp r0,#0
    bne iwfs_stop
    adds r0,r7,#0
    bl i2c_tx_byte
    cmp r0,#0
    bne iwfs_stop
    bl i2c_stop
    movs r0,#0
    pop {r4-r7,pc}
iwfs_stop:
    bl i2c_stop
    movs r0,#1
iwfs_err:
    pop {r4-r7,pc}

// Sequential 0x20 SEEK command: [hi(r0), 0x05] (NEW_METHOD=1 | ENABLE=1)
i2c_write_seek_seq:
    push {r4-r5,lr}
    adds r5,r0,#0
    bl i2c_start
    cmp r0,#0
    bne iws_err
    movs r0,#0x20
    bl i2c_tx_byte
    cmp r0,#0
    bne iws_stop
    adds r0,r5,#0
    bl i2c_tx_byte
    cmp r0,#0
    bne iws_stop
    movs r0,#0x05           // NEW_METHOD=1 | ENABLE=1
    bl i2c_tx_byte
    cmp r0,#0
    bne iws_stop
    bl i2c_stop
    movs r0,#0
    pop {r4-r5,pc}
iws_stop:
    bl i2c_stop
    movs r0,#1
iws_err:
    pop {r4-r5,pc}

// Sequential 0x20 power-down: [00, 00]
i2c_write_off_seq:
    push {r4-r5,lr}
    bl i2c_start
    cmp r0,#0
    bne iwo_err
    movs r0,#0x20
    bl i2c_tx_byte
    cmp r0,#0
    bne iwo_stop
    movs r0,#0x00
    bl i2c_tx_byte
    cmp r0,#0
    bne iwo_stop
    movs r0,#0x00
    bl i2c_tx_byte
    cmp r0,#0
    bne iwo_stop
    bl i2c_stop
    movs r0,#0
    pop {r4-r5,pc}
iwo_stop:
    bl i2c_stop
    movs r0,#1
iwo_err:
    pop {r4-r5,pc}

// Sequential 0x21 read: 6 status bytes into [r6+0x2c..0x31]
i2c_read6:
    push {r4-r7,lr}
    bl i2c_start
    cmp r0,#0
    bne ir6_err
    movs r0,#0x21
    bl i2c_tx_byte
    cmp r0,#0
    bne ir6_stop
    ldr r4,=0x40007c        // CRITICAL: restore GPIO base after i2c_start/i2c_tx_byte!
    adds r5,r6,#0
    adds r5,#0x2c
    movs r7,#6
ir6_byte:
    movs r3,#8
    bl data_high
    movs r1,#0
ir6_bit:
    bl clock_high
    bl sample
    lsls r1,#1
    orrs r1,r0
    bl clock_low
    subs r3,#1
    bne ir6_bit
    strb r1,[r5]
    adds r5,#1
    cmp r7,#1
    beq ir6_nack
    bl data_low
    b ir6_clk
ir6_nack:
    bl data_high
ir6_clk:
    bl clock_high
    bl clock_low
    subs r7,#1
    bne ir6_byte
    bl i2c_stop
    movs r0,#0
    pop {r4-r7,pc}
ir6_stop:
    bl i2c_stop
ir6_err:
    pop {r4-r7,pc}

i2c_start:
    push {r4,lr}
    ldr r4,=0x40007c
    bl data_high
    bl clock_high
    ldr r0,[r4,#64]
    movs r1,#3
    lsls r1,#15
    ands r0,r1
    cmp r0,r1
    beq is_ok
    movs r0,#200
    bl spin_delay
    ldr r0,[r4,#64]
    ands r0,r1
    cmp r0,r1
    beq is_ok
    movs r0,#1
    pop {r4,pc}
is_ok:
    bl data_low
    bl clock_low
    movs r0,#0
    pop {r4,pc}

i2c_stop:
    push {r4,lr}
    ldr r4,=0x40007c
    bl data_low
    bl clock_high
    bl data_high
    pop {r4,pc}

i2c_tx_byte:
    push {r4-r7,lr}
    ldr r4,=0x40007c
    adds r7,r0,#0
    movs r5,#8
itx_bit:
    lsls r0,r7,#24
    bmi itx_one
    bl data_low
    b itx_clk
itx_one:
    bl data_high
itx_clk:
    bl clock_high
    bl clock_low
    lsls r7,#1
    subs r5,#1
    bne itx_bit
    bl data_high
    bl clock_high
    bl sample
    adds r5,r0,#0
    bl clock_low
    cmp r5,#0
    beq itx_ack
    movs r0,#2
    pop {r4-r7,pc}
itx_ack:
    movs r0,#0
    pop {r4-r7,pc}

sample:
    ldr r0,[r4,#64]
    lsls r0,#15
    lsrs r0,#31
    bx lr

.macro line name,pin,op
\name:
    movs r2,#1
    lsls r2,#\pin
    ldr r0,[r4]
    \op r0,r2
    str r0,[r4]
    movs r0,#200
1:
    subs r0,#1
    bne 1b
    bx lr
.endm
line clock_low,15,bics
line clock_high,15,orrs
line data_low,16,bics
line data_high,16,orrs
.ltorg
