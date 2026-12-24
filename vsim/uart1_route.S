/* 同一 UART1 连续走 PLIC -> FIC -> PLIC。只在处理结束后换路。 */
    .option norvc
    .option norelax
    .section .text
    .globl _start
    .equ UART1, 0x10023000
    .equ CLAIM, 0x0c200004

    .macro trigger stage
    li t0, UART1
    li t1, 2
    sw t1, 4(t0)
    li t2, 256
1:  csrr t0, mscratch
    li t1, \stage
    beq t0, t1, 2f
    addi t2, t2, -1
    bnez t2, 1b
    j fail
2:  csrr t0, 0x7c2
    bnez t0, fail
    csrr t0, 0x7c4
    li t1, 0x9000f000
    bne t0, t1, fail
    .endm

    .macro clear_uart
    li t3, UART1
    sw zero, 4(t3)
    lw t4, 8(t3)
    fence iorw, iorw
    .endm

_start:
    j main
    .org 0x86
finish:
    j finish
    .org 0x100
fail:
    li gp, 3
    j finish
main:
    csrci mstatus, 8
    la t0, plic_isr
    csrw mtvec, t0
    csrw mscratch, zero
    li t0, 0x10050000
    la t1, fiq_isr
    sw t1, 24(t0)
    li t1, 0x30000060        /* FIQ 写 x5、x6、x28、x29 */
    sw t1, 28(t0)
    li t0, 0x0c000010        /* PLIC ID4 priority */
    li t1, 1
    sw t1, 0(t0)
    li t0, 0x0c002000
    li t1, 16
    sw t1, 0(t0)
    li t0, 0x0c200000
    sw zero, 0(t0)
    fence iorw, iorw
    li t0, 0x800
    csrs mie, t0
    csrsi 0x7c0, 8
    csrsi mstatus, 8
    trigger 1
    csrsi 0x7c5, 8
    csrr t0, 0x7c5
    li t1, 8
    bne t0, t1, fail
    trigger 2
    csrci 0x7c5, 8
    csrr t0, 0x7c5
    bnez t0, fail
    trigger 3
    li gp, 1
    j finish

plic_isr:
    /* 普通中断沿用原路径，本例约定普通 ISR 可改写 t3..t6。 */
    csrr t3, mcause
    li t4, 0x8000000b
    bne t3, t4, fail
    csrr t3, 0x7c2
    bnez t3, fail
    li t5, CLAIM
    lw t6, 0(t5)
    li t3, 4
    bne t6, t3, fail
    clear_uart
    sw t6, 0(t5)             /* 先清外设再 complete */
    fence iorw, iorw
    csrr t3, mscratch
    beqz t3, 1f
    li t4, 2
    bne t3, t4, fail
1:  addi t3, t3, 1
    csrw mscratch, t3
    mret

fiq_isr:
    clear_uart
    csrr t0, mcause
    li t1, 0x80000013
    bne t0, t1, fail
    csrr t0, 0x7c2
    li t1, 0x13
    bne t0, t1, fail
    csrci 0x7c5, 8             /* 活动 FIQ 中写路由应被锁住 */
    csrr t0, 0x7c5
    li t1, 8
    bne t0, t1, fail
    csrrwi t0, mscratch, 2
    li t1, 1
    bne t0, t1, fail
    mret
    nop
