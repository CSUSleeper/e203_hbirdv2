/* 方案三四层自检。tb_top 的 GPIOA/B 输入均为低电平，可用低电平触发。
 * GPIOB(15) -> GPIOA(14) -> UART2(4) -> UART1(3)
 * UART0(2) 在第 4 层提出请求，必须等 UART1 返回后才可接纳。
 * 全部中断来自 SoC 外设，无需修改 testbench 或强制内部信号。
 */
    .option norvc
    .option norelax
    .section .text
    .globl _start
    .equ GPIOB, 0x10040000
    .equ GPIOA, 0x10012000
    .equ UART2, 0x10033000
    .equ UART1, 0x10023000
    .equ UART0, 0x10013000

    .macro check_csr addr, expected
    csrr t0, \addr
    li t1, \expected
    bne t0, t1, fail
    .endm

    .macro check_level id, base
    check_csr 0x7c2, (0x10 + \id)
    check_csr mcause, (0x80000010 + \id)
    check_csr 0x7c4, \base
    .endm

    .macro gpio_raise base
    li t0, \base
    li t1, 1
    sw t1, 16(t0)             /* INTTYPE0[0]=1，INTTYPE1[0]=0 */
    sw t1, 12(t0)             /* INTEN[0] */
    .endm

    .macro gpio_clear base
    li t0, \base
    sw zero, 12(t0)
    lw t1, 24(t0)             /* 读 INTSTATUS 清中断 */
    .endm

    .macro uart_raise base
    li t0, \base
    li t1, 2
    sw t1, 4(t0)
    .endm

    .macro uart_clear base
    li t0, \base
    sw zero, 4(t0)
    lw t1, 8(t0)
    .endm

    /* 每层用不同的有序数值写满 x1..x31，可发现错位恢复。 */
    .macro mark_regs tag
    .irp n,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    li x\n, (\tag * 16 + \n)
    .endr
    .endm
    .macro check_regs tag
    /* x5..x7 供轮询使用，x8、x9 在 check_parent 中单独校验。 */
    .irp n,1,2,3,4,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    li t0, (\tag * 16 + \n)
    bne x\n, t0, fail
    .endr
    .endm

    /* mscratch 是各层共享的进度标志，未纳入硬件现场。 */
    .macro wait_stage stage
    li t2, 1024
1:  csrr t0, mscratch
    li t1, \stage
    beq t0, t1, 2f
    addi t2, t2, -1
    bnez t2, 1b
    j fail
2:
    .endm

    .macro prepare_parent tag
    mark_regs \tag
    li t0, \tag
    csrw 0x343, t0
    csrr s0, mepc
    csrr s1, mstatus
    ori s1, s1, 8
    csrsi mstatus, 8          /* 主动开放更高优先级抢占 */
    .endm

    .macro check_parent id, base, tag
    csrr t0, mepc
    bne s0, t0, fail
    csrr t0, mstatus
    bne s1, t0, fail
    check_csr 0x343, \tag
    check_level \id, \base
    check_regs \tag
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
    check_csr 0x7c5, 0
    check_csr 0x7c4, 0x9000f000
    li t0, 0x9000effc
    csrw 0x7c4, t0
    li t0, 0x9000effb         /* 非对齐、越界写入均须忽略 */
    csrw 0x7c4, t0
    li t0, 0x9000ec00
    csrw 0x7c4, t0
    check_csr 0x7c4, 0x9000effc
    li t0, 0x9000f000
    csrw 0x7c4, t0
    li t0, 0x10050000
    la t1, isr_b
    sw t1, 60(t0)
    la t1, isr_a
    sw t1, 56(t0)
    la t1, isr_uart2
    sw t1, 16(t0)
    la t1, isr_uart1
    sw t1, 12(t0)
    la t1, isr_uart0
    sw t1, 8(t0)
    fence iorw, iorw
    li t0, 0xc01c
    csrw 0x7c5, t0
    csrw 0x7c0, t0
    check_csr 0x7c5, 0xc01c
    mark_regs 0x11
    gpio_raise GPIOB
    wfi                        /* MIE=0 时先唤醒，随后开 MIE 接纳 */
    csrsi mstatus, 8
    wait_stage 5
    check_regs 0x11
    check_csr 0x7c2, 0
    check_csr 0x7c3, 0
    check_csr 0x7c4, 0x9000f000
    li gp, 1
    j finish

isr_b:
    gpio_clear GPIOB
    /* 与后台压栈并行进行普通 DTCM 访问。 */
    li t0, 0x90000080
    li t1, 0x5a5
    sw t1, 0(t0)
    lw t2, 0(t0)
    bne t2, t1, fail
    li t0, 0x9000ee00
    csrw 0x7c4, t0             /* 服务中禁止修改 INSP */
    check_level 15, 0x9000ef84
    prepare_parent 0x22
    gpio_raise GPIOA
    wait_stage 4
    check_parent 15, 0x9000ef84, 0x22
    csrwi mscratch, 5
    mret

isr_a:
    gpio_clear GPIOA
    check_level 14, 0x9000eef8
    prepare_parent 0x33
    uart_raise UART2
    wait_stage 3
    check_parent 14, 0x9000eef8, 0x33
    csrwi mscratch, 4
    mret

isr_uart2:
    uart_clear UART2
    check_level 4, 0x9000ee6c
    prepare_parent 0x44
    uart_raise UART1
    wait_stage 2
    check_parent 4, 0x9000ee6c, 0x44
    csrwi mscratch, 3
    li t0, 0x90000080
    lw t1, 0(t0)               /* mret 需等长指令写回 */
    mret

isr_uart1:
    uart_clear UART1
    check_level 3, 0x9000ede0
    csrsi mstatus, 8
    uart_raise UART0
    mark_regs 0x55
    li t2, 32
3:  addi t2, t2, -1
    bnez t2, 3b
    csrr t0, 0x7c1
    andi t0, t0, 4
    beqz t0, fail              /* INT2 已请求，但不得形成第五层 */
    check_csr mscratch, 0
    csrwi mscratch, 1
    mret

isr_uart0:
    uart_clear UART0
    check_csr mscratch, 1
    check_level 2, 0x9000ede0  /* 复用刚释放的第四层空间 */
    mark_regs 0x66
    csrwi mscratch, 2
    mret
    nop
