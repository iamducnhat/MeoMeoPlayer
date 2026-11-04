// Tiny project-owned AArch64 bare-metal guest payload.
//
// It deliberately uses only instructions that are useful for the first native
// Hypervisor.framework bring-up: a byte store to an unmapped PL011-like UART
// address (handled by the host on a synchronous data-abort exit), a direct
// store to guest RAM, and HVC #0 to hand control back to the host.

.section .text
.align 2
.global _start
.type _start, %function

.equ UART_BASE, 0x10000000
.equ SENTINEL_ADDR, 0x2000
.equ SENTINEL_VALUE, 0x4d4f4d45454f504c

_start:
    // x1 = the intentionally unmapped PL011-style UART address.
    movz    x1, #0x0000
    movk    x1, #0x1000, lsl #16

    // x2 = the link-time address of the message in this flat payload.
    adr     x2, .Lmessage

.Lwrite:
    ldrb    w0, [x2], #1
    cbz     w0, .Lsentinel
    strb    w0, [x1]
    b       .Lwrite

.Lsentinel:
    // The host verifies this value through its mapped guest RAM pointer.
    movz    x3, #SENTINEL_ADDR
    movz    x4, #0x504c
    movk    x4, #0x454f, lsl #16
    movk    x4, #0x4d45, lsl #32
    movk    x4, #0x4d4f, lsl #48
    str     x4, [x3]

    // HVC is the explicit guest-to-host completion boundary.
    hvc     #0

    // Should the host elect to resume us, remain in a bounded self-loop.
.Lhalt:
    b       .Lhalt

.Lmessage:
    .asciz  "MeoMeoPlayer HVF UART\n"
.align 2
.size _start, . - _start
