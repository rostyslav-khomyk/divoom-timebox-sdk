// RAM-only cold entry. Original BOOT's table builder, pager and stack handoff.
// All calls use the device's stock backup addresses.
.syntax unified
.cpu arm926ej-s
.arm
.text
.macro call addr
    ldr r3,=\addr
    blx r3
.endm
start:
    msr cpsr_c,#0xd3
    mov r0,#0
    ldr r1,=0x400034
    str r0,[r1]
    ldr sp,=0x828000
    // Replicate BOOT BSS clear and reset caches before table setup.
    mcr p15,0,r0,c7,c10,4
    mcr p15,0,r0,c7,c7,0
    mcr p15,0,r0,c8,c7,0
    call 0x808351
    mov r0,#0
    mov r1,#2
    call 0x80853d
    cmp r0,#1
    movne r11,#10
    bne halt
    mov r0,#0
    mov r1,#2
    call 0x80556d
    mov r0,#0
    mov r1,#2
    call 0x80559d
    ldr sp,=0x807800
    // Same callback pointers and state as BOOT after 808432 and 801370.
    adr r0,callbacks
    mov r1,#0
    mov r2,#0x200000
    call 0x8005c7
    ldr r0,=0x806334
    ldr r1,=0x00293d00
    str r1,[r0]
    mov r1,#192
    str r1,[r0,#4]
    mov r1,#12
    strb r1,[r0,#24]
    mov r1,#5
    strb r1,[r0,#25]
    mov r11,#2
    ldr r4,=0x828000
    ldr r1,[r4,#32]
    ldr r2,=0x807811
    cmp r1,r2
    bne halt
    mov r11,#3
    ldr r1,[r4,#36]
    ldr r2,=0x807c11
    cmp r1,r2
    bne halt
    mov r11,#4
    ldr r4,=0x807800
    ldr r1,[r4,#16]
    ldr r2,=0x804ffa
    cmp r1,r2
    bne halt
    mov r11,#5
    mov r0,#0
    mcr p15,0,r0,c7,c10,4
    call 0x8035f7
    adr r4,requests
    mov r5,#4
1:  ldr r0,[r4],#4
    mov r1,r0
    ldr r2,=0xa00000
    call 0x80097f
    // Pin already-used slots to prevent eviction of preloaded RAM pages.
    ldr r0,=0x806284
    ldrb r1,[r0]
    mov r1,r1,lsl #1
    orr r1,r1,#1
    strb r1,[r0]
    subs r5,r5,#1
    bne 1b
    // Assert translations, toggles, and the original hook's stack.
    ldr r4,=0x807800
    adr r5,requests
    adr r6,descs
    mov r7,#4
2:  ldr r0,[r5],#4
    sub r0,r0,#0x800000
    mov r0,r0,lsr #12
    ldr r1,[r4,r0,lsl #2]
    ldr r2,[r6],#4
    cmp r1,r2
    bne halt
    subs r7,r7,#1
    bne 2b
    mov r11,#6
    mrc p15,0,r0,c1,c0,0
    ldr r1,=0x1005
    and r0,r0,r1
    cmp r0,r1
    bne halt
    mov r11,#0
    ldr pc,=0x8000f4
halt:
    msr cpsr_c,#0xd3
    mrc p15,0,r0,c1,c0,0
    bic r0,r0,#5
    bic r0,r0,#0x1000
    mcr p15,0,r0,c1,c0,0
    mov r0,#0
    mcr p15,0,r0,c7,c7,0
    mcr p15,0,r0,c8,c7,0
    nop
    nop
    ldr sp,=0x807800
    push {r0-r7,lr}
    ldr pc,=ENTRY
.org 0x200
    mov r11,#7
    b halt
    mov r11,#8
    b halt
    mov r11,#9
    b halt
requests: .word 0x9ff000,0x84b000,0x852000,0x8a0000
descs: .word 0x808ffa,0x80900a,0x80a00a,0x80b00a
.ltorg
callbacks: .word 0x800219,0x8002bd
