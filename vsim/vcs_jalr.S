/* 两次 UART1 快速中断。主动把 mepc 指向间接跳转，令返回后的
 * 第一条指令必须使用恢复值。若 IFU 提前采用 ISR 改写的基址，就会跳到 fail。
 */
    .option norvc
    .option norelax
    .section .text
    .globl _start
    .macro raise_uart
    li t2, 0x10023000
    li t1, 2
    sw t1, 4(t2)
    li t1, 256
1:  addi t1, t1, -1
    bnez t1, 1b
    j fail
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
    la t0, fail
    csrw mtvec, t0
    csrw mscratch, zero
    li t0, 0x10050000
    la t1, isr
    sw t1, 24(t0)
    li t1, -1
    sw t1, 28(t0)
    fence iorw, iorw
    csrsi 0x7c5, 8
    csrsi 0x7c0, 8
    /* 整帧赋确定值，便于逐字比对原始值和 DTCM 读回值。 */
    .irp n,3,4,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    li x\n, (200 + \n)
    .endr
    li sp, 123
    la ra, next_round
    la t0, complete
    csrsi mstatus, 8
    raise_uart

return_ra:
    jalr zero, 0(ra)           /* x1 是最后恢复的一项 */
    j fail
next_round:
    csrr t1, mscratch
    li t2, 1
    bne t1, t2, fail
    raise_uart

return_t0:
    .option push
    .option rvc
    c.jr t0                    /* 第二次用普通 rs1，覆盖压缩间接跳转 */
    c.nop                      /* 保持后续标签整字对齐 */
    .option pop
    j fail
complete:
    csrr t1, mscratch
    li t2, 2
    bne t1, t2, fail
    csrr t1, 0x7c4
    li t2, 0x9000f000
    bne t1, t2, fail
    csrr t1, 0x7c2
    bnez t1, fail
    li gp, 1
    j finish

isr:
    add t1, zero, sp           /* 首条指令要使用刚刚归还的 RegFile 第二读口 */
    li t2, 123
    bne t1, t2, fail
    li t2, 0x10023000
    sw zero, 4(t2)
    lw t1, 8(t2)
    fence iorw, iorw
    la ra, fail
    la t0, fail
    csrr t1, mscratch
    bnez t1, second
    la t2, return_ra
    j redirect
second:
    la t2, return_t0
redirect:
    csrw mepc, t2
    addi t1, t1, 1
    csrw mscratch, t1
    mret
    nop
