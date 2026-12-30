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
 check 1,0xf7
 check 2,0x46
 check 3,0x4d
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
 ldr r6,=0x80c650
 ldr r0,[r6,#4]
 cmp r0,#1
 bne report
 bl probe
report:
 ldr r2,=0x80c650
 ldr r0,=0x31304d46
 str r0,[r2,#12]
 ldr r0,[r2,#4]
 str r0,[r2,#16]
 ldr r0,=0x4000bc
 ldr r1,[r0,#4]
 str r1,[r2,#36]
 ldr r1,[r0]
 str r1,[r2,#32]
 subs r0,#32
 ldr r1,[r0]
 str r1,[r2,#40]
 subs r0,#4
 ldr r1,[r0]
 str r1,[r2,#44]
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
.macro set pin,val
 movs r0,#\pin
 movs r1,#\val
 ldr r3,=0x809629
 blx r3
.endm
.macro dir pin,val
 movs r0,#\pin
 movs r1,#\val
 ldr r3,=0x80969d
 blx r3
.endm
probe:
 push {r4-r7,lr}
 sub sp,#4
 set 38,0
 dir 38,1
 set 3,1
 dir 3,1
 dir 15,0
 dir 16,0
 set 15,0
 set 16,0
 set 6,0
 dir 6,1
 ldr r0,=1500000
settle:
 subs r0,#1
 bne settle
 ldr r4,=0x40007c
 movs r5,#3
 lsls r5,#15
 ldr r0,[r4,#64]
 ands r0,r5
 cmp r0,r5
 beq begin
 movs r0,#1
 str r0,[r6,#20]
 b off
begin:
 bl data_low
 bl clock_low
 movs r7,#0x21
 movs r5,#8
send:
 lsls r0,r7,#24
 bmi one
 bl data_low
 b pulse
one:
 bl data_high
pulse:
 bl clock_high
 bl clock_low
 lsls r7,#1
 subs r5,#1
 bne send
 bl data_high
 bl clock_high
 bl sample
 str r0,[sp]
 bl clock_low
 ldr r0,[sp]
 cmp r0,#0
 beq ack
 movs r0,#2
 str r0,[r6,#20]
 b stop
ack:
 adds r6,#24
 movs r7,#6
byte:
 movs r5,#8
 bl data_high
 movs r1,#0
bit:
 bl clock_high
 bl sample
 lsls r1,#1
 orrs r1,r0
 bl clock_low
 subs r5,#1
 bne bit
 strb r1,[r6]
 adds r6,#1
 cmp r7,#1
 beq nack
 bl data_low
nack:
 bl clock_high
 bl clock_low
 subs r7,#1
 bne byte
stop:
 bl data_low
 bl clock_high
 bl data_high
off:
 set 6,1
 set 3,0
 add sp,#4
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
