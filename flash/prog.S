// PRG1. Restrict addresses to PROG [0x3d0000,0x490000).
// F1 FA 'P' 'G', op, BE24 address, LE32 tag. Reply is 320 bytes.
// 0 read page, 1 erase sector, 3 commit staged page.
// For op 2 only, bytes 5..15 are chunk index, LE16 tag, eight data bytes.
// All 32 chunks must arrive before commit.
.syntax unified
.cpu arm926ej-s
.thumb
.text

// Clean non-overlapping layout inside 0x0080c650..0x0080c86f (0x220 = 544 B):
//   +0x00: pending, +0x04: op, +0x08: addr, +0x0c: tag, +0x10: chunk, +0x14: stage_mask (u32, 32 chunks!)
//   +0x20..+0x5f: reply header (64B)
//   +0x60..+0x15f: staged 256B write buffer (256B)
//   +0x160..+0x1df: 128B read/verify scratch (128B)
//   total = 0x1e0 = 480 B <= 544 B!

.balign 4
reject:
    movs r0,#0
    bx lr
.org 4
    b reply
.org 8
    ldr r2,=0x0080c650
    movs r3,#0
    str r3,[r2]             // pending = 0
    cmp r0,#0
    beq reject
    movs r3,#160
    lsls r3,r3,#1           // 320 B
    cmp r1,r3
    bne reject
    ldrb r3,[r0,#0]
    cmp r3,#0xf1
    bne reject
    ldrb r3,[r0,#1]
    cmp r3,#0xfa
    bne reject
    ldrb r3,[r0,#2]
    cmp r3,#0x50            // 'P'
    bne reject
    ldrb r3,[r0,#3]
    cmp r3,#0x47            // 'G'
    bne reject
    ldrb r3,[r0,#4]         // op 0..3
    cmp r3,#3
    bhi reject
    str r3,[r2,#4]
    cmp r3,#2
    beq req_stage
    // op 0,1,3: cdb[5..7] = 24-bit big-endian addr
    ldrb r1,[r0,#5]
    lsls r1,r1,#16
    ldrb r3,[r0,#6]
    lsls r3,r3,#8
    orrs r1,r3
    ldrb r3,[r0,#7]
    orrs r1,r3
    str r1,[r2,#8]
    // tag from cdb[8..11]
    ldrb r1,[r0,#8]
    strb r1,[r2,#12]
    ldrb r1,[r0,#9]
    strb r1,[r2,#13]
    ldrb r1,[r0,#10]
    strb r1,[r2,#14]
    ldrb r1,[r0,#11]
    strb r1,[r2,#15]
    b req_ok
req_stage:
    // op 2: cdb[5] = chunk (0..31), cdb[6..7] = tag, cdb[8..15] = 8 payload bytes
    ldrb r1,[r0,#5]
    cmp r1,#31
    bhi reject
    str r1,[r2,#16]         // chunk
    ldrb r3,[r0,#6]
    strb r3,[r2,#12]
    ldrb r3,[r0,#7]
    strb r3,[r2,#13]
    movs r3,#0
    strb r3,[r2,#14]
    strb r3,[r2,#15]
    lsls r1,r1,#3           // chunk * 8
    adds r1,r1,#0x60        // offset in r2
    adds r1,r1,r2
    movs r3,#0
st_cp:
    adds r0,r0,#8
    ldrb r2,[r0,r3]
    subs r0,r0,#8
    strb r2,[r1,r3]
    adds r3,#1
    cmp r3,#8
    blo st_cp
    ldr r2,=0x0080c650
    ldr r1,[r2,#16]
    movs r3,#1
    lsls r3,r1
    ldr r1,[r2,#20]
    orrs r1,r3
    str r1,[r2,#20]
req_ok:
    movs r0,#1
    str r0,[r2]
    bx lr

reply:
    ldr r2,=0x0080c650
    ldr r3,[r2]
    cmp r3,#1
    bne reject
    movs r3,#0
    str r3,[r2]
    cmp r0,#0
    beq reject
    movs r3,#160
    lsls r3,r3,#1           // 320 B
    cmp r1,r3
    bne reject
    push {r4-r7,lr}
    adds r4,r0,#0           // host out buf (320 B)
    ldr r6,=0x0080c650
    // Clear reply header [r6+0x20 .. r6+0x5f]
    movs r0,#0
    movs r1,#0x20
cl_hdr:
    str r0,[r6,r1]
    adds r1,#4
    cmp r1,#0x60
    blo cl_hdr

    ldr r5,[r6,#4]          // op
    cmp r5,#2
    beq op_stage_ack

    // Strict PROG bounds check BEFORE touching SPI: 0x3d0000 <= addr < 0x490000
    ldr r7,[r6,#8]          // addr
    ldr r0,=0x003d0000
    cmp r7,r0
    blo err_bounds
    ldr r0,=0x00490000
    cmp r7,r0
    bhs err_bounds
    // op 0/3 require 256B alignment; op 1 requires 4 KiB alignment
    cmp r5,#1
    beq chk_4k
    movs r0,#0xff
    tst r7,r0
    bne err_bounds
    ldr r0,=0x0048ff00
    cmp r7,r0
    bhi err_bounds
    b bounds_ok
chk_4k:
    ldr r0,=0x00000fff
    tst r7,r0
    bne err_bounds
    ldr r0,=0x0048f000
    cmp r7,r0
    bhi err_bounds
bounds_ok:

    // Initialize SPI0 and verify JEDEC ID == 0x001740c8
    movs r0,#0
    movs r1,#0
    ldr r3,=0x0080a485
    blx r3
    cmp r0,#1
    beq spi_ok
    movs r0,#1
    b rep_done
spi_ok:
    ldr r3,=0x0080addd
    blx r3
    str r0,[r6,#0x2c]       // jedec
    ldr r1,=0x001740c8
    cmp r0,r1
    beq id_ok
    movs r0,#2
    b rep_done
id_ok:
    cmp r5,#0
    beq op_read256
    cmp r5,#1
    beq op_erase4k
    b op_commit256

err_bounds:
    movs r0,#10             // err 10: out of PROG bounds / misaligned
    b rep_done

op_stage_ack:
    ldr r0,[r6,#20]         // stage_mask
    str r0,[r6,#0x30]
    movs r0,#0
    b rep_done

j_rep_done:
    b rep_done

op_read256:
    adds r1,r4,#0
    adds r1,#0x40           // read directly into host reply[0x40..0xbf]
    adds r2,r7,#0
    bl spi_read128_addr
    cmp r0,#0
    bne j_rep_done
    adds r1,r4,#0
    adds r1,#0x40
    adds r1,#0x80           // host reply[0xc0..0x13f]
    adds r2,r7,#0
    adds r2,#0x80
    bl spi_read128_addr
    b rep_done

op_erase4k:
    adds r2,r7,#0
    bl do_erase_addr
    cmp r0,#0
    bne j_rep_done
    // Verify all 4096 B == 0xFF (32 x 128B reads into [r6+0x160..0x1df])
    movs r5,#0              // offset
ef_lp:
    adds r1,r6,#0
    adds r1,#0x80
    adds r1,#0x80
    adds r1,#0x60           // r6+0x160
    adds r2,r7,r5
    bl spi_read128_addr
    cmp r0,#0
    bne j_rep_done
    adds r1,r6,#0
    adds r1,#0x80
    adds r1,#0x80
    adds r1,#0x60
    movs r3,#0
ef_b:
    ldrb r0,[r1,r3]
    cmp r0,#0xff
    bne ef_dirty
    adds r3,#1
    cmp r3,#128
    blo ef_b
    adds r5,#128
    movs r2,#1
    lsls r2,#12
    cmp r5,r2
    blo ef_lp
    movs r0,#0
    b rep_done
ef_dirty:
    adds r3,r3,r5
    str r3,[r6,#0x30]
    movs r0,#3
    b rep_done

op_commit256:
    // Require all 32 chunks staged (stage_mask == 0xffffffff)
    ldr r0,[r6,#20]
    mvns r1,r0
    cmp r1,#0
    beq st_full
    movs r0,#11             // err 11: incomplete staged 256B page
    b rep_done
st_full:
    movs r0,#0
    str r0,[r6,#20]         // consume stage_mask
    bl spi_wren
    cmp r0,#0
    bne rep_done
    // PP(0x02, addr, staged 256B)
    movs r0,#0
    movs r1,#0
    ldr r3,=0x0080a765
    blx r3
    sub sp,#4
    mov r1,sp
    movs r0,#0x02
    strb r0,[r1,#0]
    lsrs r0,r7,#16
    strb r0,[r1,#1]
    lsrs r0,r7,#8
    strb r0,[r1,#2]
    strb r7,[r1,#3]
    movs r0,#0
    movs r2,#4
    movs r3,#0              // keep CS asserted for 256B PP payload
    ldr r5,=0x008056c7
    blx r5
    add sp,#4
    cmp r0,#1
    bne pp_fail
    movs r0,#0
    adds r1,r6,#0
    adds r1,#0x60           // staged 256B buffer
    movs r2,#1
    lsls r2,#8              // 256
    movs r3,#1              // release CS at end of PP!
    ldr r5,=0x008056c7
    blx r5
pp_fail:
    adds r5,r0,#0
    movs r0,#0
    movs r1,#0
    ldr r3,=0x0080a795
    blx r3
    cmp r5,#1
    beq pp_poll
    movs r0,#5
    b rep_done
pp_poll:
    bl spi_wait_wip
    cmp r0,#0
    bne rep_done
    // Read back 256B into reply[0x40..0x13f] and compare against staged [r6+0x60..0x15f]
    adds r1,r4,#0
    adds r1,#0x40
    adds r2,r7,#0
    bl spi_read128_addr
    cmp r0,#0
    bne rep_done
    adds r1,r4,#0
    adds r1,#0x40
    adds r1,#0x80
    adds r2,r7,#0
    adds r2,#0x80
    bl spi_read128_addr
    cmp r0,#0
    bne rep_done
    adds r2,r6,#0
    adds r2,#0x60
    adds r3,r4,#0
    adds r3,#0x40
    movs r1,#0
    movs r5,#1
    lsls r5,#8              // 256
cm_lp:
    ldrb r0,[r2,r1]
    ldrb r7,[r3,r1]
    cmp r0,r7
    bne cm_bad
    adds r1,#1
    cmp r1,r5
    blo cm_lp
    movs r0,#0
    b rep_done
cm_bad:
    str r1,[r6,#0x30]
    movs r0,#6
    b rep_done

rep_done:
    str r0,[r6,#0x28]       // status
    ldr r0,=0x31475250      // "PRG1"
    str r0,[r6,#0x20]
    ldr r0,[r6,#12]         // tag
    str r0,[r6,#0x24]
    ldr r0,[r6,#4]          // op echo
    str r0,[r6,#0x34]
    ldr r0,[r6,#8]          // addr echo
    str r0,[r6,#0x38]
    adds r2,r6,#0
    adds r2,#0x20
    movs r1,#64
cp_hdr:
    subs r1,#1
    ldrb r0,[r2,r1]
    strb r0,[r4,r1]
    bne cp_hdr
    movs r0,#1
    pop {r4-r7,pc}
.ltorg

// Read 128B from addr r2 into r1
spi_read128_addr:
    push {r4-r7,lr}
    sub sp,#4
    adds r4,r1,#0
    adds r7,r2,#0
    movs r0,#0
    movs r1,#0
    ldr r3,=0x0080a765
    blx r3
    mov r1,sp
    movs r0,#0x03
    strb r0,[r1,#0]
    lsrs r0,r7,#16
    strb r0,[r1,#1]
    lsrs r0,r7,#8
    strb r0,[r1,#2]
    strb r7,[r1,#3]
    movs r0,#0
    movs r2,#4
    movs r3,#0              // keep CS for spi_read
    ldr r5,=0x008056c7
    blx r5
    cmp r0,#1
    bne sr_rel
    movs r0,#0
    adds r1,r4,#0
    movs r2,#128
    movs r3,#1              // release CS at end of READ
    ldr r5,=0x0080574d
    blx r5
sr_rel:
    adds r5,r0,#0
    movs r0,#0
    movs r1,#0
    ldr r3,=0x0080a795
    blx r3
    movs r0,#0
    cmp r5,#1
    beq sr_ok
    movs r0,#4
sr_ok:
    add sp,#4
    pop {r4-r7,pc}

do_erase_addr:
    push {r4-r7,lr}
    adds r7,r2,#0
    bl spi_wren
    cmp r0,#0
    bne de_ret
    movs r0,#0
    movs r1,#0
    ldr r3,=0x0080a765
    blx r3
    sub sp,#4
    mov r1,sp
    movs r0,#0x20
    strb r0,[r1,#0]
    lsrs r0,r7,#16
    strb r0,[r1,#1]
    lsrs r0,r7,#8
    strb r0,[r1,#2]
    strb r7,[r1,#3]
    movs r0,#0
    movs r2,#4
    movs r3,#1              // release CS at end of SE!
    ldr r5,=0x008056c7
    blx r5
    add sp,#4
    adds r5,r0,#0
    movs r0,#0
    movs r1,#0
    ldr r3,=0x0080a795
    blx r3
    cmp r5,#1
    beq de_poll
    movs r0,#7
    b de_ret
de_poll:
    bl spi_wait_wip
de_ret:
    pop {r4-r7,pc}

spi_wren:
    push {r4-r5,lr}
    movs r0,#0
    movs r1,#0
    ldr r3,=0x0080a765
    blx r3
    sub sp,#4
    mov r1,sp
    movs r0,#0x06
    strb r0,[r1,#0]
    movs r0,#0
    movs r2,#1
    movs r3,#1              // release CS at end of WREN!
    ldr r5,=0x008056c7
    blx r5
    add sp,#4
    adds r5,r0,#0
    movs r0,#0
    movs r1,#0
    ldr r3,=0x0080a795
    blx r3
    movs r0,#0
    cmp r5,#1
    beq sw_ok
    movs r0,#8
sw_ok:
    pop {r4-r5,pc}

spi_wait_wip:
    push {r4-r7,lr}
    ldr r7,=50000
wip_lp:
    movs r0,#0
    movs r1,#0
    ldr r3,=0x0080a765
    blx r3
    sub sp,#4
    mov r1,sp
    movs r0,#0x05
    strb r0,[r1,#0]
    movs r0,#0
    movs r2,#1
    movs r3,#0              // keep CS for spi_read
    ldr r5,=0x008056c7
    blx r5
    cmp r0,#1
    bne wip_rel
    movs r0,#0
    mov r1,sp
    movs r2,#1
    movs r3,#1              // release CS
    ldr r5,=0x0080574d
    blx r5
wip_rel:
    adds r5,r0,#0
    mov r1,sp
    ldrb r4,[r1,#0]
    add sp,#4
    movs r0,#0
    movs r1,#0
    ldr r3,=0x0080a795
    blx r3
    cmp r5,#1
    bne wip_err
    movs r0,#1
    tst r4,r0
    beq wip_ok
    subs r7,#1
    bne wip_lp
wip_err:
    movs r0,#9
    b wip_ret
wip_ok:
    movs r0,#0
wip_ret:
    pop {r4-r7,pc}
.ltorg
