// Offline model, Thumb-1, in the unregistered dispatch table of the pinned image.
// No USB OUT handler, configurable opcode, status register or flash setup calls.
// Header 16 bytes, followed by two independent 128-byte 03h reads.
// Control = F1 E2 52 4F page_lo page_hi, length 272. No external pointers.
.syntax unified
.cpu arm926ej-s
.thumb
.text
.balign 4
reject:
    movs r0,#0
    bx lr
.org 4
request:
    ldr r2,=0x0080c650
    movs r3,#0
    str r3,[r2]            // cancel previous request, including on failure
    cmp r0,#0
    beq reject
    movs r3,#68
    lsls r3,r3,#2
    cmp r1,r3
    bne reject
    ldrb r1,[r0]
    cmp r1,#0xf1
    bne reject
    ldrb r1,[r0,#1]
    cmp r1,#0xe2
    bne reject
    ldrb r1,[r0,#2]
    cmp r1,#0x52
    bne reject
    ldrb r1,[r0,#3]
    cmp r1,#0x4f
    bne reject
    ldrb r1,[r0,#5]
    cmp r1,#128
    bhs reject
    lsls r1,r1,#8
    ldrb r0,[r0,#4]
    adds r1,r1,r0
    adds r1,#1
    str r1,[r2]
    movs r0,#1
    bx lr
.ltorg
.org 80
respond:
    push {r4,r5,r6,r7,lr}
    sub sp,#4
    adds r4,r0,#0
    ldr r2,=0x0080c650
    ldr r5,[r2]
    movs r0,#0
    str r0,[r2]
    cmp r4,#0
    beq failure
    movs r3,#3
    tst r4,r3
    bne failure
    movs r3,#68
    lsls r3,r3,#2
    cmp r1,r3
    bne failure
    // Reject malformed or stale requests. Clear the complete reply first.
clear:
    subs r3,#4
    str r0,[r4,r3]
    bne clear
    subs r5,#1
    lsrs r3,r5,#15
    bne failure
    movs r1,#0
    ldr r3,=0x0080a485    // initialize SPI controller 0, same path as ID test
    blx r3
    cmp r0,#1
    bne failure
    ldr r3,=0x0080addd    // read JEDEC ID
    blx r3
    ldr r1,=0x001740c8
    cmp r0,r1
    bne failure
    str r0,[r4,#8]
    lsls r0,r5,#8
    str r0,[r4,#4]
    movs r0,#1
    lsls r0,r0,#8
    str r0,[r4,#12]
    movs r6,#0
    adds r7,r4,#0
    adds r7,#16
next:
    mov r1,sp
    movs r0,#3
    strb r0,[r1]
    lsrs r0,r5,#8
    strb r0,[r1,#1]
    strb r5,[r1,#2]
    strb r6,[r1,#3]
    movs r0,#0
    movs r1,#0
    ldr r3,=0x0080a765
    blx r3
    movs r0,#0
    mov r1,sp
    movs r2,#4
    movs r3,#0
    ldr r5,=0x008056c7
    blx r5
    cmp r0,#1
    bne release
    movs r0,#0
    adds r1,r7,r6
    movs r2,#128
    movs r3,#1
    ldr r5,=0x0080574d
    blx r5
release:
    adds r5,r0,#0
    movs r0,#0
    movs r1,#0
    ldr r3,=0x0080a795
    blx r3
    cmp r5,#1
    bne failure
    ldr r5,[r4,#4]
    lsrs r5,r5,#8
    adds r6,#128
    cmp r6,#128
    beq next
    ldr r0,=0x31524254    // TBR1, written only after both reads
    str r0,[r4]
    movs r0,#1
    b done
failure:
    movs r0,#0
done:
    add sp,#4
    pop {r4,r5,r6,r7,pc}
.ltorg
