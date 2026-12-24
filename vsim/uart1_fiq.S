/* 方案四 UART1 最小用例。仅保护 ISR 会改写的 x1、x2、x5、x6、x9、x31。 */
    .option norvc
    .option norelax
    .section .text
    .globl _start
_start:
    j main
    .org 0x86                  /* tb_top 的结束 PC，gp=1 通过 */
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
    sw t1, 24(t0)              /* EIVT[3] 入口 */
    li t1, 0x80000266
    sw t1, 28(t0)              /* EIVT[3] 位图，bit i 对应 xi */
    fence iorw, iorw
    lw t2, 28(t0)
    bne t2, t1, fail
    csrsi 0x7c5, 8             /* UART1 从 PLIC 切到 FIC INT3 */
    csrsi 0x7c0, 8
    li ra, 11
    li sp, 22
    li s1, 33
    li t6, 44
    li t0, 0x10023000
    li t1, 2
    csrsi mstatus, 8
    sw t1, 4(t0)               /* UART1 发送 FIFO 为空，打开 THRE */
    li t2, 256
poll:
    csrr t0, mscratch
    bnez t0, check
    addi t2, t2, -1
    bnez t2, poll
    j fail
check:
    li t0, 11
    bne ra, t0, fail
    li t0, 22
    bne sp, t0, fail
    li t0, 33
    bne s1, t0, fail
    li t0, 44
    bne t6, t0, fail
    csrr t0, 0x7c2
    bnez t0, fail
    csrr t0, 0x7c4
    li t1, 0x9000f000
    bne t0, t1, fail
    li gp, 1
    j finish

uart1_isr:
    addi ra, ra, 1             /* x1 已经保存时，后续项仍可在搬运 */
    addi sp, sp, 1
    li t6, 77                  /* x31 最后保存，不能提前覆盖 */
    li s1, 88
    li t0, 0x10023000
    sw zero, 4(t0)
    lw t1, 8(t0)               /* 关闭中断并读 IIR */
    fence iorw, iorw
    csrr t0, mcause
    li t1, 0x80000013
    bne t0, t1, fail
    csrr t0, 0x7c2
    li t1, 0x13
    bne t0, t1, fail
    csrr t0, 0x7c4
    li t1, 0x9000efe8          /* 仅 6 个字，24 字节 */
    bne t0, t1, fail
    csrrwi t0, mscratch, 1
    bnez t0, fail
    mret
    nop
