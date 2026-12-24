/* 方案四四层嵌套。GPIOB(15) -> GPIOA(14) -> UART2(4) -> UART1(3)。
 * UART0(2) 在第 4 层提出请求，等 UART1 返回后才可接纳。
 * 每个 ISR 的保护位图和紧凑帧大小不同。mscratch 作为全局完成标志。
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
    .macro vector id, routine, mask
    la t1, \routine
    sw t1, (8 * \id)(t0)
    li t1, \mask
    sw t1, (8 * \id + 4)(t0)
    .endm
    .macro gpio_raise base
    li t0, \base
    li t1, 1
    sw t1, 16(t0)             /* tb_top 两个 GPIO 输入均为 0，配置为低电平 */
    sw t1, 12(t0)
    .endm
    .macro gpio_clear base
    li t0, \base
    sw zero, 12(t0)
    lw t1, 24(t0)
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
    li a0, \tag
    li t6, (2 * \tag)
    csrw 0x343, a0
    csrr s0, mepc
    csrr s1, mstatus
    ori s1, s1, 8
    csrsi mstatus, 8          /* 显式开放更高优先级抢占 */
    .endm
    .macro check_parent id, base, tag
    csrr t0, mepc
    bne s0, t0, fail
    csrr t0, mstatus
    bne s1, t0, fail
    check_csr 0x343, \tag
    check_level \id, \base
    li t0, \tag
    bne a0, t0, fail
    li t0, (2 * \tag)
    bne t6, t0, fail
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
    check_csr 0x7c6, 1
    check_csr 0x7c4, 0x9000f000
    li t0, 0x9000effc
    csrw 0x7c4, t0
    li t0, 0x9000effb         /* 非对齐、容量不足写入均应无效 */
    csrw 0x7c4, t0
    li t0, 0x9000ec00
    csrw 0x7c4, t0
    check_csr 0x7c4, 0x9000effc
    li t0, 0x9000f000
    csrw 0x7c4, t0
    li t0, 0x10050000
    vector 15, isr_b,     0x800007e6  /* x1,2,5..10,31 */
    vector 14, isr_a,     0x800007e4  /* x2,5..10,31 */
    vector  4, isr_uart2, 0x800007e0  /* x5..10,31 */
    vector  3, isr_uart1, 0x800001e4  /* x2,5..8,31 */
    vector  2, isr_uart0, 0x00000660  /* x5,6,9,10 */
    fence iorw, iorw
    li t0, 0xc01c
    csrw 0x7c5, t0
    csrw 0x7c0, t0
    check_csr 0x7c5, 0xc01c
    li ra, 101
    li sp, 102
    li t2, 107
    li s0, 108
    li s1, 109
    li a0, 110
    li t6, 131
    gpio_raise GPIOB
    wfi
    csrsi mstatus, 8
    wait_stage 5
    .irp n,1,2,8,9,10,31
    li t0, (100 + \n)
    bne x\n, t0, fail
    .endr
    check_csr 0x7c2, 0
    check_csr 0x7c3, 0
    check_csr 0x7c4, 0x9000f000
    li gp, 1
    j finish
isr_b:
    li ra, 201
    li sp, 202
    gpio_clear GPIOB
    li t0, 0x9000ee40
    csrw 0x7c4, t0             /* 服务中写栈指针无效 */
    check_level 15, 0x9000efdc
    prepare_parent 0x22
    gpio_raise GPIOA
    wait_stage 4
    check_parent 15, 0x9000efdc, 0x22
    li t0, 202
    bne sp, t0, fail
    csrwi mscratch, 5
    mret
isr_a:
    li sp, 302
    gpio_clear GPIOA
    check_level 14, 0x9000efac
    prepare_parent 0x33
    uart_raise UART2
    wait_stage 3
    check_parent 14, 0x9000efac, 0x33
    li t0, 302
    bne sp, t0, fail
    csrwi mscratch, 4
    mret
isr_uart2:
    uart_clear UART2
    check_level 4, 0x9000ef80
    prepare_parent 0x44
    uart_raise UART1
    wait_stage 2
    check_parent 4, 0x9000ef80, 0x44
    csrwi mscratch, 3
    li t0, 0x10050000
    lw t1, 36(t0)               /* 临近 mret 的长指令必须写回完成 */
    mret
isr_uart1:
    li sp, 502
    li s0, 508
    li t6, 531
    uart_clear UART1
    check_level 3, 0x9000ef58
    csrsi mstatus, 8
    uart_raise UART0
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
    li s1, 609
    li a0, 610
    uart_clear UART0
    check_csr mscratch, 1
    check_level 2, 0x9000ef60  /* 在刚释放的第四层按新位图分配 */
    csrwi mscratch, 2
    mret
    nop
