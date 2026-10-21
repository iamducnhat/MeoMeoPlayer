// Project-owned payload for QEMU virt, distinct from the direct HVF board.
// Flat ARM64 Image loader places this at 0x40080000. No Android code.
.section .text
.align 2
.global _start
.type _start, %function
_start:
    movz x1, #0
    movk x1, #0x0900, lsl #16 // virt PL011
    adr x2, .Lmessage
.Lwrite:
    ldrb w0, [x2], #1
    cbz w0, .Lsentinel
    strb w0, [x1]
    b .Lwrite
.Lsentinel:
    movz x3, #0x2000
    movk x3, #0x4008, lsl #16 // RAM at 0x40082000
    movz x4, #0x504c
    movk x4, #0x454f, lsl #16
    movk x4, #0x4d45, lsl #32
    movk x4, #0x4d4f, lsl #48
    str x4, [x3]
    dsb sy
.Lhalt:
    wfi
    b .Lhalt
.Lmessage:
    .asciz "MeoMeoPlayer QEMU HVF UART\n"
.align 2
.size _start, . - _start
