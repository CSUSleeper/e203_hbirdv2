// E203 外设中断路由自检。同一 UART1 依次走 PLIC、FIC、PLIC。
// 常规用例只通过真实 APB 寄存器产生 TX FIFO 空中断。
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
    csrw mscratch, zero
    la t0, plic_isr
    csrw mtvec, t0
    csrr t0, 0x7c5
    bnez t0, fail
    li s0, 0x10023000       // UART1
    li s1, 0x10050000       // IVT
    li s2, 0x0c200004       // PLIC claim/complete
    li s3, 0x0c001000       // PLIC pending
    li s4, 0x0c000010       // PLIC ID 4 priority
    li s5, 0x0c002000       // PLIC enable
    la t0, fiq_isr
    sw t0, 12(s1)           // INT3
    sw t0, 32(s1)           // INT8
    fence iorw, iorw
#ifdef PULSE_TEST
    li t0, 0x100
    csrw 0x7c5, t0          // PWM0 -> INT8
    csrr t1, 0x7c5
    bne t0, t1, fail
    csrw 0x7c0, t0
    csrsi mstatus, 8
    wfi                     // 检查器注入单周期 PWM0，等待 FIC 唤醒
    li a0, 16
    jal ra, wait_for_count
    lw t0, 0(s3)
    andi t0, t0, 0x200      // PLIC ID 9 必须没有挂起
    bnez t0, fail
#else
    li t0, 1
    sw t0, 0(s4)
    li t0, 16
    sw t0, 0(s5)
    sw zero, -4(s2)
    fence iorw, iorw
    li t0, 0x800
    csrs mie, t0
    csrsi 0x7c0, 8          // 全程使能 INT3 和 PLIC ID 4
    csrsi mstatus, 8

    li a0, 1
    jal ra, trigger_uart
    csrci mstatus, 8
    csrsi 0x7c5, 8          // 仅改路由，其他外设仍在 PLIC
    csrr t0, 0x7c5
    li t1, 8
    bne t0, t1, fail
    csrsi mstatus, 8
    li a0, 17
    jal ra, trigger_uart
    csrci mstatus, 8
    csrci 0x7c5, 8
    csrr t0, 0x7c5
    bnez t0, fail
    csrsi mstatus, 8
    li a0, 18
    jal ra, trigger_uart
#endif
    csrr t0, 0x7c4
    li t1, 0x9000f000
    bne t0, t1, fail
    li gp, 1
    j finish

trigger_uart:
    li t0, 2
    sw t0, 4(s0)            // UART1.IER[1]，TX FIFO 为空时置位中断
    fence iorw, iorw
wait_for_count:
    csrr t0, mscratch
    bne t0, a0, wait_for_count
    lw t0, 0(s3)
    andi t0, t0, 16
    bnez t0, fail
    ret

plic_isr:
    csrr t3, mcause
    li t4, 0x8000000b
    bne t3, t4, fail
    lw t3, 0(s2)
    li t4, 4
    bne t3, t4, fail
    csrsi 0x7c5, 8          // 外设仍为高，尝试切换应被该位的锁拒绝
    csrr t4, 0x7c5
    bnez t4, fail
    sw zero, 4(s0)
    lw t4, 8(s0)            // 关闭 TX 空使能后读 IIR 清源
    fence iorw, iorw
    sw t3, 0(s2)
    fence iorw, iorw
    csrr t3, mscratch
    addi t3, t3, 1
    csrw mscratch, t3
    mret

fiq_isr:
    csrr t0, mcause
    csrr t1, 0x7c2
#ifdef PULSE_TEST
    li t2, 0x80000018
    li t3, 0x18
#else
    li t2, 0x80000013
    li t3, 0x13
    sw zero, 4(s0)
    lw t4, 8(s0)
    fence iorw, iorw
#endif
    bne t0, t2, fail
    bne t1, t3, fail
    csrr t0, 0x7c5
    csrw 0x7c5, zero        // FIQ 在服期间路由保持
    csrr t1, 0x7c5
    bne t0, t1, fail
    csrr t0, mscratch
    addi t0, t0, 16
    csrw mscratch, t0
    mret

    // IFU 会顺序预取 mret 后的字。用 nop 避免仿真时读到未初始化的 ITCM。
    nop
