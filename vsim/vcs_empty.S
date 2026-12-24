/* EIVT 未配置完整应隔离，显式空位图则合法。ISR 不改写通用寄存器。 */
    .option norvc
    .option norelax
    .section .text
    .globl _start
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
    la t0, fail
    csrw mtvec, t0
    csrw mscratch, zero
    li s0, 0x10050000
    la t0, isr
    sw t0, 24(s0)              /* 先只写入口，刻意留下未初始化的位图 */
    fence iorw, iorw
    lw t1, 28(s0)
    bnez t1, fail
    csrsi 0x7c5, 8
    csrsi 0x7c0, 8
    csrsi mstatus, 8
    li s1, 0x10023000
    li t1, 2
    sw t1, 4(s1)
    li t2, 256
1:  csrr t0, 0x7c3
    andi t0, t0, 8
    bnez t0, repair
    addi t2, t2, -1
    bnez t2, 1b
    j fail
repair:
    csrr t0, mscratch
    bnez t0, fail
    csrci 0x7c0, 8             /* 清除该源的错误隔离位，等待更新完成 */
    sw zero, 28(s0)
    fence iorw, iorw
    csrr t0, 0x7c3
    bnez t0, fail
    csrsi 0x7c0, 8
    li t2, 256
2:  csrr t0, mscratch
    bnez t0, check
    addi t2, t2, -1
    bnez t2, 2b
    j fail
check:
    sw zero, 4(s1)
    lw t0, 8(s1)
    csrr t0, 0x7c4
    li t1, 0x9000f000
    bne t0, t1, fail
    csrr t0, 0x7c2
    bnez t0, fail
    li gp, 1
    j finish
isr:
    csrci 0x7c0, 8             /* 仅使用立即数，电平由主程序撤销 */
    csrwi mscratch, 1
    mret
    nop
