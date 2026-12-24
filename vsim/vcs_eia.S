/* 同一用例用 -DEIA_ON=0 关闭提前执行。所有比较通过才写 gp=1。
 * 向量的位图在服务中被更新，当前返回仍须使用已锁存的旧位图。
 */
#ifndef EIA_ON
#define EIA_ON 1
#endif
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
    csrwi 0x7c6, EIA_ON
    csrr t0, 0x7c6
    li t1, EIA_ON
    bne t0, t1, fail
    li t0, 0x10050000
    la t1, isr
    sw t1, 24(t0)
    li t1, -1                 /* 忽略 x0，实际搬运 31 字 */
    sw t1, 28(t0)
    fence iorw, iorw
    csrsi 0x7c5, 8
    csrsi 0x7c0, 8
    .irp n,2,3,4,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    li x\n, (100 + \n)
    .endr
    la ra, resumed
    li t0, 0x10023000
    li t1, 2
    csrsi mstatus, 8
    sw t1, 4(t0)
    /* 在这段连续 ALU 指令间被打断。恢复先到 x31，再到 x30。
       检查恢复早发时写回并行、旧值依赖和断点准确性。 */
    .rept 20
    addi t5, t5, 1
    .endr
    jalr zero, 0(ra)          /* 不能使用尚未恢复的 x1 预测 */
    j fail

resumed:
    addi t6, t6, -131
    bnez t6, fail
    li t6, 150
    bne t5, t6, fail
    li t6, 0x10023000
    bne t0, t6, fail
    li t6, 2
    bne t1, t6, fail
    .irp n,2,3,4,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29
    li t0, (100 + \n)
    bne x\n, t0, fail
    .endr
    csrr t0, mscratch
    li t1, 1
    bne t0, t1, fail
    csrr t0, 0x7c4
    li t1, 0x9000f000
    bne t0, t1, fail
    li gp, 1
    j finish

isr:
    /* 按顺序覆盖前几个寄存器，随后故意提前写 x31 造成写依赖。 */
    la ra, fail
    .irp n,2,3,4,5,6,7,8,9,10,11,12,31,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30
    li x\n, (500 + \n)
    .endr
    li t0, 0x10023000
    sw zero, 4(t0)
    lw t1, 8(t0)
    fence iorw, iorw
    csrr t0, 0x7c4
    li t1, 0x9000ef84
    bne t0, t1, fail
    csrci 0x7c0, 8
    li t0, 0x10050000
    sw zero, 28(t0)
    fence iorw, iorw
    lw t1, 28(t0)
    bnez t1, fail
    csrwi mscratch, 1
    mret
    nop
