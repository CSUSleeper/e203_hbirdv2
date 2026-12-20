// 方案二单次中断自检。UART1 发送 FIFO 为空，打开中断即可触发 FIC INT3。
// 在 vsim 目录运行，不需要外部激励。详细步骤见 doc/E203_UART1_FIQ.md。
// make install
// make compile SIM=vcs
// riscv-nuclei-elf-gcc -march=rv32imac -mabi=ilp32 -nostdlib -Wl,-Ttext=0x80000000 -Wl,--no-relax uart1_fiq.S -o run/uart1_fiq.elf
// riscv-nuclei-elf-objcopy -O verilog --change-addresses=-0x80000000 run/uart1_fiq.elf run/uart1_fiq.verilog
// make run_test SIM=vcs TESTCASE="$PWD/run/uart1_fiq"

.option norvc
.option norelax
.section .text
.globl _start
_start:
    j main
    .org 0x86              // 原 tb_top 在 PC = 0x80000086 时检查当前组的 x3
finish:
    j finish
    .org 0x100
fail:
    li gp, 3
    j finish

main:
    // 1. 在 RF0 配置 IVT[3]，将 UART1 路由到 FIC。
    csrci mstatus, 8
    la t0, fail
    csrw mtvec, t0
    csrw mscratch, zero    // 两组共享 CSR，用作完成标志
    li t0, 0x10050000
    la t1, uart1_isr
    sw t1, 12(t0)
    fence iorw, iorw
    csrsi 0x7c5, 8         // FIQ_SEL[3] = 1
    csrsi 0x7c0, 8         // FIC IER[3] = 1
    li s0, 0x10023000
    li s1, 0x55            // RF0 的现场
    li sp, 0x90010000
    csrsi mstatus, 8

    // 2. 打开 UART1 发送空中断，限次等待，漏中断时报错。
    li t0, 2
    sw t0, 4(s0)
    li t2, 256
wait_irq:
    csrr t0, mscratch
    bnez t0, check_return
    addi t2, t2, -1
    bnez t2, wait_irq
    j fail

check_return:
    // 4. mret 切回 RF0。RF1 改过的 s1、sp 不能影响主程序。
    li t0, 0x55
    bne s1, t0, fail
    li t0, 0x90010000
    bne sp, t0, fail
    csrr t0, 0x7c2
    bnez t0, fail
    li gp, 1               // TEST_PASS
    j finish

uart1_isr:
    // 3. 现在使用 RF1。独立初始化所需寄存器，不能沿用 RF0 的 UART 地址。
    li s0, 0x10023000
    sw zero, 4(s0)         // 关闭发送空中断，再读 IIR 清源
    lw t0, 8(s0)
    fence iorw, iorw
    csrr t0, mcause
    li t1, 0x80000013      // 原因号 16 + 3
    bne t0, t1, fail
    csrr t0, 0x7c2
    li t1, 0x13            // CUR[4] 有效，CUR[3:0] = 3
    bne t0, t1, fail
    li s1, 0xaa            // RF1 的独立现场，返回时无需恢复
    li sp, 0x90008000      // 本例只检查 sp，不访问软件栈
    csrrwi t0, mscratch, 1
    bnez t0, fail          // 重复进入则失败
    mret
    nop                    // 顺序预取时提供已初始化的指令字
