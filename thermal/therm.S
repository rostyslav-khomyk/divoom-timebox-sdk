.syntax unified
.cpu arm926ej-s
.thumb
.text
.balign 4
reject:
 movs r0,#0
 bx lr
.org 4
 b reply
.org 8
 ldr r2,=0x80c650
 movs r3,#0
 str r3,[r2]
 cmp r0,#0
 beq reject
 cmp r1,#96
 bne reject
 .macro check off,val
 ldrb r3,[r0,#\off]
 cmp r3,#\val
 bne reject
 .endm
 check 0,0xf1
 check 1,0xf5
 check 2,0x54
 check 3,0x43
 .irp i,4,5,6,7
 ldrb r3,[r0,#\i]
 strb r3,[r2,#\i]
 .endr
 movs r0,#1
 str r0,[r2]
 bx lr

reply:
 ldr r2,=0x80c650
 ldr r3,[r2]
 cmp r3,#1
 bne reject
 movs r3,#0
 str r3,[r2]
 cmp r0,#0
 beq reject
 cmp r1,#96
 bne reject
 push {r4-r7,lr}
 sub sp,#4
 adds r4,r0,#0
 // BIOS1 39cc,3a60,3aa4. Restore the original clock and mux.
 ldr r6,=0x400000
 ldr r7,=0x400094
 ldr r0,[r6,#8]
 ldr r1,[r7]
 ldr r2,[r6,#0x64]
 push {r0-r2}
 movs r3,#8
 orrs r0,r3
 str r0,[r6,#8]
 movs r3,#1
 bics r1,r3
 str r1,[r7]
 movs r3,#32
 orrs r1,r3
 str r1,[r7]
 movs r3,#1
 lsls r3,#10
 orrs r2,r3
 str r2,[r6,#0x64]
 movs r5,#1
 lsls r5,#16
 adds r3,r5,#0
poll:
 ldr r0,[r6,#0x70]
 lsls r1,r0,#1
 bmi ready
 subs r3,#1
 bne poll
 b restore
ready:
 movs r1,#1
 lsls r1,#30
 bics r0,r1
 str r0,[r6,#0x70]
 lsls r5,r0,#22
 lsrs r5,#22
restore:
 pop {r0-r2}
 str r2,[r6,#0x64]
 str r1,[r7]
 str r0,[r6,#8]
 ldr r2,=0x80c650
 ldr r0,=0x31504d54
 str r0,[r2,#12]
 ldr r0,[r2,#4]
 str r0,[r2,#16]
 str r5,[r2,#20]
 adds r2,#12
 movs r1,#96
copy:
 subs r1,#1
 ldrb r0,[r2,r1]
 strb r0,[r4,r1]
 bne copy
 movs r0,#1
 add sp,#4
 pop {r4-r7,pc}
.ltorg
