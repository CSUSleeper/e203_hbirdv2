// 在原 tb_top 上运行，入口由测试驱动设置外部电平。仅使用一组寄存器。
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
    la t0, normal_trap
    csrw mtvec, t0
    li t0, 0x10050000
    la t1, vectors
    li t2, 16
1:
    sw t1, 0(t0)
    addi t0, t0, 4
    addi t1, t1, 4
    addi t2, t2, -1
    bnez t2, 1b
    fence iorw, iorw
    li t0, STACK_TOP
    csrw 0x7c4, t0
    csrr t1, 0x7c4
    bne t0, t1, fail
    li t0, 0xffff
    csrw 0x7c0, t0
    .irp n,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    li x\n, -\n
    .endr
    csrsi mstatus, 8
    wfi
    .rept 32
    nop
    .endr
    csrr t0, 0x7c2
    bnez t0, fail
    csrr t0, 0x7c4
    li t1, STACK_TOP
    bne t0, t1, fail
    csrr t0, mstatus
    andi t0, t0, 0x88
    li t1, 0x88
    bne t0, t1, fail
    li gp, 1
    j finish

// 每个表项指向不同的跳板，ISR 不用软件栈。
vectors:
    .rept 16
    j handler
    .endr
handler:
    csrr a0, 0x7c2
    csrr a1, mcause
    li t0, 0x80000000
    or t0, t0, a0
    bne t0, a1, fail
    csrr a2, mepc
    csrw 0x343, a0
    // 故意在每个 ISR 内产生普通陷入，检验其 mret 不会误弹 FIQ 帧。
    ecall
    csrr t0, mepc
    bne t0, a2, fail
    csrr t0, mcause
    bne t0, a1, fail
    csrr t0, 0x343
    bne t0, a0, fail
    csrr t0, mstatus
    andi t0, t0, 0x88
    li t1, 0x80
    bne t0, t1, fail
    // 父级 MPIE 故意置零，使其不同于普通 mret 的默认置一。
    csrc mstatus, t1
    slli a0, a0, 8
    .irp n,1,2,3,4,5,6,7,8,9,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    addi x\n, a0, \n
    .endr
    // 每个中断号使用独立的 64 字节抢占区，便于检查各层返回 PC。
    la t0, slots
    srli t1, a0, 2
    addi t1, t1, -1024
    add t0, t0, t1
    jr t0
slots:
    .rept 16
#ifndef KEEP_MASKED
    csrsi mstatus, 8
#else
    nop
#endif
    .rept 14
    nop
    .endr
    j resumed
    .endr
resumed:
    csrr t0, mstatus
    andi t0, t0, 0x88
#ifdef KEEP_MASKED
    bnez t0, fail
#else
    li t1, 8
    bne t0, t1, fail
#endif
    csrci mstatus, 8
    li t0, 128
    csrs mstatus, t0
    mret

normal_trap:
    csrr t0, mcause
    li t1, 11
    bne t0, t1, fail
    csrr t0, mepc
    addi t0, t0, 4
    csrw mepc, t0
    mret

    // IFU 会顺序预取 mret 后的字。用 nop 避免仿真时读到未初始化的 ITCM。
    nop
