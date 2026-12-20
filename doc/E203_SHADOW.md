# E203 方案二 · 影子寄存器

本版以[公共向量快速中断](E203_FIQ.md)为基础，保留 FIC、IVT_CTRL、IVT_SRAM 和独立同步器。正常执行使用 RF0，快速中断服务使用 RF1。两组各有 32 个 32 位寄存器，x0 恒为零。换组无需复制寄存器，也不会产生硬件压栈访存。工程中没有 HS_CTRL 或 INSP。

第一次运行建议先看 [UART1 仿真步骤](E203_UART1_FIQ.md)。

## 1. 连接关系

```mermaid
flowchart TD
    P["片内外设"] --> R["逐路选择 FIQ_SEL"]
    R -->|位为 0| L["原 PLIC"]
    R -->|位为 1| M["FIC 输入选择与 PWM 请求保持"]
    E["外部 fic_irq_a"] --> S["e203_irq_sync"]
    S -->|位为 0| M
    M --> F["FIC"]
    F -->|fiq 和 fiq_id| V["IVT_CTRL 与 IVT_SRAM"]
    V -->|ISR 入口| C["EXCP 与 Commit"]
    F -->|fiq_entry_valid| C
    C -->|fiq_enter 和 fiq_return| F
    F -->|fiq_active| B["bank_sel"]
    B --> W["写使能分配"]
    B --> D["读数据选择"]
    WB["原 WBCK 仲裁"] --> W
    W -->|rf0_wen| A["RF0"]
    W -->|rf1_wen| H["RF1"]
    A --> D
    H --> D
    D -->|rs1 和 rs2| X["DISP"]
    D -->|rs1 和 x1| I["IFU JALR 预测"]
    C -->|原流水线冲刷与重定向| I
```

## 2. 什么时候换组

在 [e203_exu.v](../rtl/e203/core/e203_exu.v) 中，`bank_sel` 直接取 FIC 已寄存的 `fiq_active`。这个版本只有一层快速中断，两者表达同一个状态。复位清除在服标志并选中 RF0。

| 事件 | 时钟沿后的寄存器组 | 硬件行为 |
|---|---|---|
| FIC 仲裁、查表或取消请求 | RF0 | 尚未接纳，不改变当前组 |
| `fiq_enter` | RF1 | 提交级已接受向量并确认冲刷。原陷入路径更新 `mepc`、`mcause`、`mstatus`，IFU 转向 ISR |
| ISR 执行 | RF1 | 禁止 FIQ 嵌套。即使重新置位 MIE，更高优先级 FIQ 也须等待 |
| ISR 内的普通异常及其 `mret` | RF1 | 原 `normal_depth_r` 配对普通陷入，不产生 `fiq_return` |
| 当前 FIQ 的 `fiq_return_req` | 提交前仍为 RF1 | 有效返回请求自身不触发换组 |
| `fiq_return` | RF0 | 对应的 `mret` 正式提交，IFU 按 `mepc` 返回，RF1 保留已写入的值 |

普通中断、分支预测失败和 Debug 重定向均不能单独触发换组。公共版 [EXCP](../rtl/e203/core/e203_exu_excp.v) 在 FIQ 接纳时检查 OITF 为空、PC 有效、AMO 与调试状态。[DISP](../rtl/e203/core/e203_exu_disp.v) 在 FIQ 期间等待 OITF 为空才发射 `mret`。因此已经发出的长指令可以先写回原组，不需要给 OITF 增加组号。

原 WBCK 仲裁后，写地址和数据同时接到两组，只有当前组获得写使能。两个读地址由两组共用，`rf_rs1`、`rf_rs2` 和 `rf2ifu_x1` 同时选组。`rf2ifu_rs1` 继续取 `rf_rs1`。这样 IFU 计算 `ret` 和以其他寄存器为基址的 JALR 时都使用当前组。

## 3. 软件配置

### 外设路由

`FIQ_SEL` 决定中断源的连接，`bank_sel` 决定当前使用的通用寄存器组。软件只配置前者。后者由硬件自动切换。

| 地址 | 寄存器或区域 | 用途 |
|---|---|---|
| `0x7C0` | IER | 低 16 位独立使能 FIC 请求 |
| `0x7C1` | INT_REQ | 读取 FIC 已采样的请求 |
| `0x7C2` | CUR | 位 4 为在服标志，低 4 位为在服编号 |
| `0x7C3` | VEC_FAULT | 读取故障向量位图 |
| `0x7C5` | FIQ_SEL | 低 16 位可读写，复位为零。方案二不使用 `0x7C4` |
| `0x10050000–0x1005003F` | IVT | 第 i 项地址为基址加 4 × i，存放 ISR 的 32 位绝对地址 |

当 `FIQ_SEL[i]=0`，外设 i 连接 PLIC ID i+1，FIC INTi 取独立外部输入。置 1 后，外设改接 FIC INTi，屏蔽对应 PLIC 网关及同编号外部输入。清 IER 仅屏蔽 FIC 的仲裁资格。CLINT 与 Debug 保持原连接。

| FIC 编号 | 对应片内外设，按编号递增 |
|---|---|
| 0～1 | WDG、RTC |
| 2～4 | UART0、UART1、UART2 |
| 5～7 | QSPI0、QSPI1、QSPI2 |
| 8～11 | PWM0～PWM3 |
| 12～13 | I2C0、I2C1 |
| 14～15 | GPIOA、GPIOB |

外部输入始终经过独立的两级同步器。WDG 和 RTC 使用原 PLIC 封装中的同步器。片内 PWM 的单拍脉冲在 `clk_aon` 上按位保持到接纳或关闭使能，同一位的多个等待事件可能合并。其他电平源应保持到服务程序清源。

改路前先关闭全局中断，停止并清除外设请求，处理完 PLIC 中已挂起或已领取的旧请求。写入 `FIQ_SEL` 后读回确认，再使能目标通路。外设电平、当前 FIC 输入或采样请求有效时对应位保持原值。查表期间和 FIQ 在服期间全部位保持原值。已有 PLIC 挂起记录不会随改路自动清除。

### UART1 示例

主程序把 `uart1_isr` 的地址写到 `0x1005000C`，设置 `FIQ_SEL[3]`、`IER[3]` 和 `mstatus.MIE`。向 `0x10023004` 写 2 打开 UART1 发送空中断。FIC 选中 INT3，正式进入时 `mcause=0x80000013`、`CUR=0x13`。ISR 在 RF1 重新装入外设基址，关闭发送空中断，读 `0x10023008` 清源，最后执行 `mret`。可通过共享的 `mscratch` 或内存向 RF0 传递结果。

### 编写 ISR 时的约束

- RF1 的 x1～x31 沿用原 RegFile 的无复位存储单元，首次读取前必须初始化。不同 FIQ 复用同一组 RF1，后一次进入可能读到上一次留下的值。
- 使用栈、全局指针或线程指针前，要在 RF1 中自行建立 `sp`、`gp` 或 `tp`。使用 C 函数时应由入口代码完成这些准备，并为 ISR 的软件栈分配独立空间。
- 只有通用寄存器分组。若 ISR 内可能发生同步异常，软件须保护会被覆盖的陷入 CSR，普通异常处理程序也应按需保护正在使用的 RF1 寄存器。示例见 [shadow_all.S](../vsim/shadow_all.S)。
- 快速中断之间不允许嵌套。电平源在返回后若仍有效且已使能，可以再次被接纳。

## 4. 修改范围

在 RTL 和 Testbench 中搜索 `// SHADOW MODIFICATION BEGIN` 与 `// SHADOW MODIFICATION END` 可定位改动。

| 文件 | 主要改动 |
|---|---|
| [e203_exu.v](../rtl/e203/core/e203_exu.v) | 复用原 RegFile 新增 RF1，连接读写和预测选择，处理 FIC 输入选择、PWM 保持及改路保护 |
| [e203_exu_csr.v](../rtl/e203/core/e203_exu_csr.v)、[e203_defines.v](../rtl/e203/core/e203_defines.v) | 定义并实现 `FIQ_SEL`，复用原 CSR 指令的读改写与提交许可 |
| [e203_cpu_top.v](../rtl/e203/core/e203_cpu_top.v)、[e203_cpu.v](../rtl/e203/core/e203_cpu.v)、[e203_core.v](../rtl/e203/core/e203_core.v) | 向内传递 16 位 `periph_irq`，向外返回 16 位 `fiq_sel` |
| [e203_subsys_main.v](../rtl/e203/subsys/e203_subsys_main.v)、[e203_subsys_plic.v](../rtl/e203/subsys/e203_subsys_plic.v) | 连接 CPU 和外设，按原 PLIC 编号排列中断并逐路屏蔽 |
| [tb_top.v](../tb/tb_top.v) | 外部 FIQ 引脚默认无激励，按当前组读取 x3，避免 ISR 失败时读错测试结果 |

## 5. 验证范围

- VCS 开启断言，三个纯汇编用例均得到 `TEST_PASS`。单次 UART1 波形显示 RF0 的 s1 在整个 ISR 期间保持 `0x55`，RF1 的 s1 更新为 `0xAA`。连续用例观测到 PLIC ID4 → FIC INT3 → FIC INT2 → PLIC ID4，两次 FIQ 各有独立的进入与返回。
- [shadow_switch.S](../vsim/shadow_switch.S) 在 INT2 等待期间用 20 除以 6，检查商 3 和余数 2 只写入 RF1。原工程的乘除法模块和断言保持原样。负数 DIV、REM 在 VCS 中可能触发原有参考值断言误报，本用例不覆盖负数运算。
- Icarus 展开 CPU、SoC、FPGA 配置和 Testbench。默认 DFF 与可选锁存器两种 RegFile 均通过三个汇编用例。临时激励另外检查了外部 INT5 电平、片内 PWM0 单拍脉冲唤醒 WFI，以及 RF0 保持、写使能互斥和进出时 OITF 为空。
- Vivado 2019.1 对 mcu200t 的 `system` 完成 RTL 展开，确认 RF0、RF1 各一处。报告 118 条普通警告、0 条严重警告、0 个错误。

后续仍需验证 Debug 单步与换组同拍、AMO 各阶段的异步请求、随机复位和并发源。尚未完成综合、布局布线、时序和资源开销对比。不同测试程序的总周期包含启动和自检开销，不能直接用作中断延迟对比。
