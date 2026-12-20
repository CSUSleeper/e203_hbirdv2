// 方案一单次中断自检。UART1 发送 FIFO 为空，打开中断即可触发 FIC INT3。
// 使用原 tb_top，无需外部串口输入、额外激励或软件压栈。
// 在 vsim 目录执行以下命令，生成文件都放在 run 目录。
// make install
// make compile SIM=vcs
// riscv-nuclei-elf-gcc -march=rv32imac -mabi=ilp32 -nostdlib -Wl,-Ttext=0x80000000 -Wl,--no-relax uart1_fiq.S -o run/uart1_fiq.elf
// riscv-nuclei-elf-objcopy -O verilog --change-addresses=-0x80000000 run/uart1_fiq.elf run/uart1_fiq.verilog
// make run_test SIM=vcs TESTCASE="$PWD/run/uart1_fiq"
// 波形位于 run/uart1_fiq/tb_top.fsdb，日志中的 TEST_PASS 表示自检通过。

.option norvc
.option norelax
.section .text
.globl _start
_start:
    j main

    .org 0x86               // 原 tb_top 在 PC = 0x80000086 时检查 x3
finish:
    j finish

    .org 0x100
fail:
    li gp, 3                // x3 != 1 表示失败
    j finish

main:
    csrci mstatus, 8        // 配置期间关闭全局中断
    la t0, fail
    csrw mtvec, t0          // 意外进入普通陷入入口则失败
    csrw mscratch, zero     // ISR 完成标志，硬件出栈不会覆盖它

    // 1. 安装 INT3 的向量，将 UART1 接到 FIC 并使能该路。
    li t0, 0x10050000
    la t1, uart1_isr
    sw t1, 12(t0)           // IVT[3] = ISR 入口，偏移 3 × 4 字节
    fence iorw, iorw
    csrsi 0x7c5, 8          // FIQ_SEL[3] = 1
    csrsi 0x7c0, 8          // FIC IER[3] = 1
    li s0, 0x10023000       // UART1 基地址
    li s1, 0x55             // 主程序现场，ISR 会故意改写它
    csrsi mstatus, 8        // MIE = 1

    // 2. 使能 UART1 发送空中断，限次等待，防止丢中断时无限循环。
    li t0, 2
    sw t0, 4(s0)            // UART1 IER[1] = 1
    li t2, 256
wait_irq:
    csrr t0, mscratch
    bnez t0, check_return
    addi t2, t2, -1
    bnez t2, wait_irq
    j fail

check_return:
    // 4. mret 后，通用寄存器和独立中断栈指针都应恢复。
    li t0, 0x55
    bne s1, t0, fail
    csrr t0, 0x7c4          // INSP
    li t1, 0x9000f000       // 当前工程复位栈顶
    bne t0, t1, fail
    li gp, 1                // TEST_PASS
    j finish

uart1_isr:
    // 3. 关闭发送空中断，再读 IIR 清源，避免返回后重新触发。
    sw zero, 4(s0)
    lw t0, 8(s0)
    fence iorw, iorw
    csrr t0, mcause
    li t1, 0x80000013       // 快速中断，原因号 16 + 3
    bne t0, t1, fail
    csrr t0, 0x7c4
    li t1, 0x9000ef84       // 首层已压入 x1～x31，INSP 减少 124 字节
    bne t0, t1, fail
    li s1, 0xaa             // 不手动恢复，交给硬件出栈
    csrrwi t0, mscratch, 1  // 标记已响应，并检查是否重复进入
    bnez t0, fail
    mret
    nop                     // 给 IFU 的顺序预取留一个已初始化的字
