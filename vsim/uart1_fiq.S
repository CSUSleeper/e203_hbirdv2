/* 方案三最小实例。使用真实 UART1 发送空中断，INT3，单层直接切回。 */
    .option norvc
    .option norelax
    .section .text
    .globl _start
_start:
    j main
    .org 0x86                  /* tb_top 通过此 PC 和当前组的 gp 判定结果 */
finish:
    j finish
    .org 0x100
fail:
    li gp, 3
    j finish

main:
    csrci mstatus, 8
    la t0, fail
    csrw mtvec, t0
    csrw mscratch, zero
    li t0, 0x10050000
    la t1, uart1_isr
    sw t1, 12(t0)              /* IVT[3] */
    fence iorw, iorw
    csrsi 0x7c5, 8             /* FIQ_SEL[3]，UART1 从 PLIC 切到 FIC */
    csrsi 0x7c0, 8             /* IER[3] */
    li s0, 0x10023000
    li s1, 0x55
    csrsi mstatus, 8
    li t0, 2
    sw t0, 4(s0)               /* 打开 THRE，复位后的发送 FIFO 为空 */
    li t2, 256
wait_irq:
    csrr t0, mscratch
    bnez t0, check
    addi t2, t2, -1
    bnez t2, wait_irq
    j fail
check:
    li t0, 0x55
    bne s1, t0, fail
    csrr t0, 0x7c2
    bnez t0, fail
    csrr t0, 0x7c4
    li t1, 0x9000f000
    bne t0, t1, fail
    li gp, 1
    j finish

uart1_isr:
    /* RF1 不继承 RF0 的寄存器值，在使用前初始化。 */
    li s0, 0x10023000
    li s1, 0xaa
    sw zero, 4(s0)
    lw t0, 8(s0)               /* 读 IIR，消除本次发送空请求 */
    fence iorw, iorw
    csrr t0, mcause
    li t1, 0x80000013
    bne t0, t1, fail
    csrr t0, 0x7c2
    li t1, 0x13
    bne t0, t1, fail
    csrr t0, 0x7c4
    li t1, 0x9000ef84
    bne t0, t1, fail
    csrrwi t0, mscratch, 1
    bnez t0, fail
    mret
    nop
