// 方案二进阶自检。用 UART1、UART0 的发送空中断测试改路、两次换组及禁止嵌套。
// 编译方法同 uart1_fiq.S，将文件名和 TESTCASE 改为 shadow_switch。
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
    csrw mscratch, zero     // 预期顺序为 PLIC ID4、INT3、INT2、PLIC ID4
    la t0, plic_isr
    csrw mtvec, t0
    csrr t0, 0x7c5
    bnez t0, fail
    li s0, 0x10023000
    li s1, 0x55
    li s2, 0x90000000
    li s3, 0x135
    li s4, 0x246
    li s5, 0x357
    li t0, 0x321
    sw t0, 0(s2)            // 给 ISR 返回前的最后一次 load 准备数据
    li t0, 0x10050000
    la t1, int3_isr
    sw t1, 12(t0)
    la t1, int2_isr
    sw t1, 8(t0)
    li t0, 0x0c000010       // UART1 的 PLIC ID 为 4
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
    csrsi 0x7c0, 12         // 保持 INT2、INT3 以及 PLIC 全程使能
    csrsi mstatus, 8
    li a0, 1
    jal ra, trigger_uart1

    csrci mstatus, 8
    csrsi 0x7c5, 12         // UART0、UART1 同时改走快速通路
    csrr t0, 0x7c5
    li t1, 12
    bne t0, t1, fail
    csrsi mstatus, 8
    li a0, 3
    jal ra, trigger_uart1
    li t0, 0x55
    bne s1, t0, fail
    li t0, 0x135
    bne s3, t0, fail
    li t0, 0x246
    bne s4, t0, fail
    li t0, 0x357
    bne s5, t0, fail

    csrci mstatus, 8
    csrw 0x7c5, zero
    csrr t0, 0x7c5
    bnez t0, fail
    csrsi mstatus, 8
    li a0, 4
    jal ra, trigger_uart1
    li gp, 1
    j finish

trigger_uart1:
    li t0, 2
    sw t0, 4(s0)
    li t2, 512
wait_irq:
    csrr t0, mscratch
    beq t0, a0, check_pending
    addi t2, t2, -1
    bnez t2, wait_irq
    j fail
check_pending:
    li t0, 0x0c001000
    lw t0, 0(t0)
    andi t0, t0, 24         // 两个 UART 都不能在 PLIC 留下未处理请求
    bnez t0, fail
    ret                     // RF0 的 x1 必须保持

plic_isr:
    // 普通中断仍使用 RF0。仅使用调用方留给此处理程序的 t3～t6。
    csrr t3, mcause
    li t4, 0x8000000b
    bne t3, t4, fail
    li t3, 0x55
    bne s1, t3, fail
    li t3, 0x0c200004
    lw t4, 0(t3)
    li t5, 4
    bne t4, t5, fail
    csrsi 0x7c5, 8          // 仍为高电平的源不能改路
    csrr t5, 0x7c5
    bnez t5, fail
    sw zero, 4(s0)
    lw t5, 8(s0)
    fence iorw, iorw
    sw t4, 0(t3)
    fence iorw, iorw
    csrr t5, mscratch
    addi t5, t5, 1
    bne t5, a0, fail
    csrw mscratch, t5
    mret

int3_isr:
    li s0, 0x10023000
    sw zero, 4(s0)
    lw t0, 8(s0)
    fence iorw, iorw
    csrr t0, mscratch
    li t1, 1
    bne t0, t1, fail
    li s1, 0xaa
    li s2, 0x90000000
    la t5, via_rs1
    jr t5                   // RF1 的普通 JALR 和专用 x1 返回路径
    j fail
via_rs1:
    jal ra, via_x1
    csrw 0x7c5, zero        // 在服期间不得改路
    csrr t0, 0x7c5
    li t1, 12
    bne t0, t1, fail
    csrsi mstatus, 8        // 即使重开 MIE，优先级更高的 INT2 也只能等待
    li t0, 0x10013000
    li t1, 2
    sw t1, 4(t0)
    fence iorw, iorw
    // 在 INT2 等待期间用 20 除以 6，检查商和余数只写入 RF1。
    li t0, 20
    li t1, 6
    div s4, t0, t1
    rem s5, t0, t1
    csrr t0, 0x7c1
    andi t0, t0, 4
    beqz t0, fail
    csrr t0, 0x7c2
    li t1, 0x13
    bne t0, t1, fail
    csrwi mscratch, 2
    lw s3, 0(s2)            // mret 必须等此笔 OITF 写回 RF1 后才能生效
    mret
via_x1:
    ret

int2_isr:
    li t0, 0x10013000
    sw zero, 4(t0)
    lw t1, 8(t0)
    fence iorw, iorw
    csrr t0, mscratch
    li t1, 2
    bne t0, t1, fail
    csrr t0, 0x7c2
    li t1, 0x12
    bne t0, t1, fail
    li t0, 0xaa             // 第二次进入仍能读到 RF1 保留的上次写入值
    bne s1, t0, fail
    li t0, 0x321
    bne s3, t0, fail
    li t0, 3
    bne s4, t0, fail
    li t0, 2
    bne s5, t0, fail
    csrwi mscratch, 3
    mret
    nop
