// 方案二全寄存器自检。UART1 触发 INT3，ISR 在 RF1 内执行一次 ecall。
// 编译同 uart1_fiq.S。全程不使用栈，x2 也作为普通数据寄存器参与检查。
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
    la t0, normal
    csrw mtvec, t0
    csrw mscratch, zero
    li t0, 0x10050000
    la t1, handler
    sw t1, 12(t0)
    fence iorw, iorw
    csrsi 0x7c5, 8
    csrsi 0x7c0, 8

    // RF0 的 xN 写入 N，唯独 x5 用作 UART1 的基地址。x2 恰好为使能值 2。
    .irp n,1,2,3,4,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
        li x\n, \n
    .endr
    li x5, 0x10023000
    csrsi mstatus, 8
    sw x2, 4(x5)
    .rept 60                // 等待时不改动任何通用寄存器
        nop
    .endr

    // 逐个原地减去预期值，避免在检查前借用其他寄存器。
    .irp n,1,2,3,4,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
        addi x\n, x\n, -\n
        bnez x\n, fail
    .endr
    li x6, 0x10023000
    bne x5, x6, fail
    csrr t0, mscratch
    li t1, 2
    bne t0, t1, fail
    csrr t0, 0x7c2
    bnez t0, fail
    li gp, 1
    j finish

normal:
    // ecall 通过 mtvec 进入。普通 mret 应回到 INT3，仍使用 RF1。
    csrr t0, mcause
    li t1, 11
    bne t0, t1, fail
    csrr t0, 0x7c2
    li t1, 0x13
    bne t0, t1, fail
    csrr t0, mepc
    addi t0, t0, 4
    csrw mepc, t0
    csrwi mscratch, 1
    mret

handler:
    li t0, 0x10023000
    sw zero, 4(t0)
    lw t1, 8(t0)
    fence iorw, iorw

    // 两组共享陷入 CSR。此处故意触发异常，先在 RF1 软件保护外层 CSR。
    csrr s0, mepc
    csrr s1, mstatus
    csrr s2, mcause
    csrr s3, 0x343
    ecall
    csrr t0, 0x7c2
    li t1, 0x13
    bne t0, t1, fail
    csrr t0, mscratch
    li t1, 1
    bne t0, t1, fail
    csrw mepc, s0
    csrw mstatus, s1
    csrw mcause, s2
    csrw 0x343, s3

    // RF1 的 x1～x31 全部改写成负值，然后测试写 x0 无效。
    .irp n,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
        li x\n, -\n
    .endr
    li x0, 1
    bnez x0, fail
    csrwi mscratch, 2
    mret
    nop
