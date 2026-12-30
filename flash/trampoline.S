// Offline candidate. Intercept the first BL after the original stack push.
// BL 0x84b324 at 0x84b150. Thumb LR remains 0x84b155 for the stock path.
.syntax unified
.cpu arm926ej-s
.arm
.text

.equ SPI0_BASE,   0x004a0000
.equ GPIO_DIR1,   0x0040007c
.equ GPIO_OUT1,   0x00400080
.equ GPIO_DIR2,   0x00400084
.equ GPIO_OUT2,   0x00400088
.equ GPIO_IN1,    0x004000bc
.equ STAGE1_ADDR, 0x00807200
.equ STAGE2_ADDR, 0x00825000
.equ STAGE2_SP,   0x00825ff0
.equ UFW_ENTRY,   0x00800000

.equ SEG0_SPI,    0x00451000
.equ SEG0_DST,    0x00800000
.equ SEG0_LEN,    51648       // 51,596 B ufw_helper.bin + 52 B 0xFF = 807 x 64 B

.equ SEG1_SPI,    0x0045e000
.equ SEG1_DST,    0x00822000
.equ SEG1_LEN,    4096        // fm_ext.bin = 64 x 64 B

.equ SEG2_SPI,    0x0045f000
.equ SEG2_DST,    0x00823000
.equ SEG2_LEN,    8192        // ctrl_ext.bin = 128 x 64 B

// Thumb entry at 0x8a0040. BX PC lands on the aligned ARM instruction.
.thumb
_start:
    bx pc
    nop
.arm
    push {r0-r7,lr}
    mrs r7, cpsr
    orr r0, r7, #0xc0
    msr cpsr_c, r0
    ldr r0, =GPIO_DIR1
    ldr r4, [r0]
    ldr r5, [r0,#8]
    ldr r6, [r0,#12]
    orr r1,r4,#1
    str r1,[r0]
    orr r1,r5,#0x38000
    str r1,[r0,#8]         // tri-state before changing the output latch
    bic r2,r6,#0x8000
    str r2,[r0,#12]
    bic r1,r1,#0x8000
    str r1,[r0,#8]
    mov r2,#200
1:  subs r2,r2,#1
    bne 1b
    ldr r3,=GPIO_IN1
    ldr r1,[r3]
    tst r1,#1
    beq restore             // any low sample favors stock
    ldr r2,=200000
2:  subs r2,r2,#1
    bne 2b
    ldr r1,[r3]
    tst r1,#1
restore:
    orr r2,r5,#0x38000
    str r2,[r0,#8]
    str r6,[r0,#12]
    str r5,[r0,#8]
    str r4,[r0]
    bne media
stock:
    msr cpsr_cf, r7
    pop {r0-r7,lr}
    ldr pc,=0x0084b325     // ARMv5T interworking, original BL target
media:
    pop {r0-r7,lr}
    // Mask IRQ & FIQ, stay in SVC mode
    msr     CPSR_c, #0xd3

    // Copy Stage 1+2 from this already-paged 4 KiB page to 0x00807200,
    // cleaning D-cache lines by MVA for Harvard cache coherency on ARM926EJ-S.
    adr     r0, stage1_start
    ldr     r1, =STAGE1_ADDR
    adr     r2, stage2_end
3:  ldr     r3, [r0], #4
    str     r3, [r1]
    mcr     p15, 0, r1, c7, c10, 1  // clean D-cache line by MVA
    add     r1, r1, #4
    cmp     r0, r2
    blo     3b

    mov     r0, #0
    mcr     p15, 0, r0, c7, c10, 4  // drain write buffer
    mcr     p15, 0, r0, c7, c5, 0   // invalidate I-cache
    ldr     pc, =STAGE1_ADDR
.ltorg

// ---------------------------------------------------------------------------
// Stage 1 — copied to & executes at 0x00807200 (identity-mapped by BOOT)
// ---------------------------------------------------------------------------
.balign 4
stage1_start:
    // Disable MMU (bit 0), D-cache (bit 2), I-cache (bit 12)
    mrc     p15, 0, r0, c1, c0, 0
    bic     r0, r0, #0x0005
    bic     r0, r0, #0x1000
    mcr     p15, 0, r0, c1, c0, 0
    mov     r0, #0
    mcr     p15, 0, r0, c7, c7, 0   // invalidate I+D caches
    mcr     p15, 0, r0, c8, c7, 0   // invalidate unified TLB
    nop
    nop

    // Copy Stage 2 to physical SRAM 0x00825000 (below SVC SP 0x00825ffc)
    adr     r0, stage2_start
    ldr     r1, =STAGE2_ADDR
    adr     r2, stage2_end
4:  ldr     r3, [r0], #4
    str     r3, [r1], #4
    cmp     r0, r2
    blo     4b

    ldr     sp, =STAGE2_SP
    ldr     pc, =STAGE2_ADDR
.ltorg

// ---------------------------------------------------------------------------
// Stage 2 — copied to & executes at 0x00825000 (flat physical SRAM, MMU OFF)
// ---------------------------------------------------------------------------
.balign 4
stage2_start:
    // Ensure SPI0 CS deasserted before starting
    ldr     r4, =SPI0_BASE
    ldr     r0, [r4, #0x00]
    bic     r0, r0, #0x30000 // stock 0x8010a6 single-wire mode
    bic     r0, r0, #0x20
    str     r0, [r4, #0x00]
    mov     r0, #0
    str     r0, [r4, #0x10]
    str     r0, [r4, #0x14]

    // Load 3 segments: (spi_off, dst_ram, byte_len)
    adr     r5, seg_table
    mov     r6, #3
seg_loop:
    ldr     r7, [r5], #4        // cur spi_addr
    ldr     r8, [r5], #4        // cur dst_ram
    ldr     r9, [r5], #4        // bytes left (multiple of 64)
sl_chunk:
    // Assert CS (bit 5) + TX mode (bit 1), clear RX bit (bit 0)
    ldr     r0, [r4, #0x00]
    bic     r0, r0, #0x01
    orr     r0, r0, #0x22
    str     r0, [r4, #0x00]
    mov     r0, #0
    str     r0, [r4, #0x10]
    mov     r0, #4
    str     r0, [r4, #0x0c]     // TX count = 4

    // Pack READ (0x03) + 24-bit big-endian spi_addr as little-endian word
    mov     r0, #0x03
    and     r1, r7, #0x00ff0000
    orr     r0, r0, r1, lsr #8  // byte 1 = addr[23:16]
    and     r1, r7, #0x0000ff00
    orr     r0, r0, r1, lsl #8  // byte 2 = addr[15:8]
    and     r1, r7, #0x000000ff
    orr     r0, r0, r1, lsl #24 // byte 3 = addr[7:0]

    // Wait TX ready (STA bit 2) and write 4-byte command
    mov     r10, #0x10000
tx_wait:
    ldr     r2, [r4, #0x04]
    tst     r2, #0x04
    bne     tx_wait_ok
    subs    r10, r10, #1
    bne     tx_wait
    mov     r10, #1
    b       failed
tx_wait_ok:
    str     r0, [r4, #0x18]

    // Wait TX complete (STA bit 8)
    mov     r10, #0x10000
tx_done:
    ldr     r2, [r4, #0x04]
    tst     r2, #0x100
    bne     tx_done_ok
    subs    r10, r10, #1
    bne     tx_done
    mov     r10, #2
    b       failed
tx_done_ok:

    // Switch to RX mode (bit 0 = 1, bit 1 = 0, keep CS bit 5 = 1)
    ldr     r0, [r4, #0x00]
    orr     r0, r0, #0x01
    bic     r0, r0, #0x02
    str     r0, [r4, #0x00]
    mov     r0, #0
    str     r0, [r4, #0x14]
    mov     r0, #64
    str     r0, [r4, #0x0c]     // RX count = 64

    mov     r3, #16             // 16 x 32-bit words
rx_wait_loop:
    mov     r10, #0x10000
rx_wait:
    ldr     r2, [r4, #0x04]
    tst     r2, #0x40           // STA bit 6 (RX FIFO >= 4 bytes, matching producer.bin 0x8057ea)
    bne     rx_wait_ok
    subs    r10, r10, #1
    bne     rx_wait
    mov     r10, #3
    b       failed
rx_wait_ok:
    ldr     r0, [r4, #0x1c]
    str     r0, [r8], #4
    subs    r3, r3, #1
    bne     rx_wait_loop

    // Stock polled 0x80108e proceeds straight to CS hold after the last
    // full word. A fresh bit-8 transition is not guaranteed here.
    mov     r2, #30
rx_hold:
    subs    r2, r2, #1
    bne     rx_hold

    // Release CS (clear bit 5)
    ldr     r0, [r4, #0x00]
    bic     r0, r0, #0x20
    str     r0, [r4, #0x00]

    add     r7, r7, #64
    subs    r9, r9, #64
    bne     sl_chunk
    subs    r6, r6, #1
    bne     seg_loop

    // Verify 32-bit FNV-1a checksum over all 3 segments
    ldr     r7, =0x811c9dc5     // FNV-1a offset basis
    ldr     r8, =0x01000193     // FNV-1a prime
    adr     r5, seg_table
    mov     r6, #3
hash_seg:
    add     r5, r5, #4          // skip spi_off
    ldr     r1, [r5], #4        // dst_ram
    ldr     r2, [r5], #4        // byte_len
hash_byte:
    ldrb    r0, [r1], #1
    eor     r7, r7, r0
    mul     r7, r8, r7
    subs    r2, r2, #1
    bne     hash_byte
    subs    r6, r6, #1
    bne     hash_seg

    ldr     r0, expected_fnv
    cmp     r7, r0
    movne   r10, #4
    bne     failed

    // Invalidate I-cache before jumping into freshly loaded code @ 0x00800000
    mov     r0, #0
    mcr     p15, 0, r0, c7, c5, 0
    nop
    nop
    ldr     pc, =UFW_ENTRY

// BOOT may already be overwritten. Never branch into a partial image.
// Release CS and park with reason in r10 (TX ready, TX end, RX ready, hash).
failed:
    ldr     r0, [r4]
    bic     r0, r0, #0x20
    str     r0, [r4]
park:
    b       park

.balign 4
seg_table:
    .word SEG0_SPI, SEG0_DST, SEG0_LEN
    .word SEG1_SPI, SEG1_DST, SEG1_LEN
    .word SEG2_SPI, SEG2_DST, SEG2_LEN
.ltorg
.balign 4
expected_fnv:
    .word 0x00000000            // patched by build_perm_prog.py
stage2_end:
