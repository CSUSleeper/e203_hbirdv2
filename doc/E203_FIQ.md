# E203 公共向量快速中断 RTL

归档的公共版本面向方案一至三。原来的 PLIC、CLINT 和 Debug 通路保留。16 路快速中断共用一张独立的 64 字节向量表。进入和返回复用原有机器态陷入、冲刷及 `mret` 路径。Core 默认禁止嵌套，ISR 仍须自行保护用到的通用寄存器。

## 当前工程的外设中断路由

当前方案一增加了机器态 CSR **FIQ_SEL（0x7C5）**。低 16 位逐源选择外设去向，复位为 0，高 16 位读零、写忽略。原 PLIC 的编号、优先级和 claim/complete 接口保留。CLINT 及 Debug 不经过这个选择器。下文第 1 节起记录归档的公共版本，当前硬件压栈与四层嵌套见 [E203_HS.md](E203_HS.md)。

| FIQ_SEL[i] | 外设 i 的去向 | FIC 的 INTi 取自 |
|---|---|---|
| 0 | PLIC ID i+1 | 原有独立外部输入 `fic_irq_a[i]`，经两级同步 |
| 1 | FIC INTi | 片内外设 i，同编号外部输入被隔离 |

`FIQ_SEL` 选择去向，`IER`（0x7C0）控制 FIC 仲裁使能。选了 FIC 后再清 IER 只会屏蔽快速中断，外设不会自动改走 PLIC。选回 PLIC 时，如果不使用同编号外部引脚的快速中断，也应清对应 IER 位。FPGA 封装的独立输入仍来自 GPIOB[15:0]。若同一物理信号还触发 GPIO 控制器的中断，软件须单独管理两者的使能。

```mermaid
flowchart LR
    SRC["原 16 路外设，含已同步的 WDG / RTC"] --> P{"FIQ_SEL[i]"}
    P -->|0| G["PLIC 网关 ID i+1"]
    P -->|1| M["FIC INTi 输入选择"]
    PIN["外部引脚 i"] --> S["e203_irq_sync"]
    S -->|FIQ_SEL 为 0| M
    M --> F["FIC / IER"]
    G -->|ext_irq| C["EXU 提交级"]
    F --> V["IVT_CTRL"]
    V --> C
```

### 外设、编号和向量表

| 位号 / FIC ID | 外设 | PLIC ID | IVT 地址 |
|---:|---|---:|---|
| 0 | WDG | 1 | `0x1005_0000` |
| 1 | RTC | 2 | `0x1005_0004` |
| 2 | UART0 | 3 | `0x1005_0008` |
| 3 | UART1 | 4 | `0x1005_000C` |
| 4 | UART2 | 5 | `0x1005_0010` |
| 5 | QSPI0 | 6 | `0x1005_0014` |
| 6 | QSPI1 | 7 | `0x1005_0018` |
| 7 | QSPI2 | 8 | `0x1005_001C` |
| 8 | PWM0 | 9 | `0x1005_0020` |
| 9 | PWM1 | 10 | `0x1005_0024` |
| 10 | PWM2 | 11 | `0x1005_0028` |
| 11 | PWM3 | 12 | `0x1005_002C` |
| 12 | I2C0 主机 | 13 | `0x1005_0030` |
| 13 | I2C1 主机 | 14 | `0x1005_0034` |
| 14 | GPIOA 汇总 | 15 | `0x1005_0038` |
| 15 | GPIOB 汇总 | 16 | `0x1005_003C` |

### UART1 软件配置

UART1 对应位 3，掩码为 8。示例假定当前在主程序初始化阶段，UART1 中断源已关闭、旧请求已处理，`uart1_fiq_isr` 和 `config_error` 由应用提供。

```asm
    csrci mstatus, 8
    csrci 0x7c0, 8
    li    t0, 0x10050000
    la    t1, uart1_fiq_isr
    sw    t1, 12(t0)
    fence iorw, iorw
    csrsi 0x7c5, 8           # UART1 -> FIC INT3
    csrr  t0, 0x7c5
    andi  t0, t0, 8
    beqz  t0, config_error
    csrsi 0x7c0, 8           # 允许 INT3 参与仲裁
    csrsi mstatus, 8
    # 再按 UART1 的使用方式打开外设中断
```

切回时先停源，清除 UART 自身的中断条件，退出 ISR 后再执行 `csrci 0x7c0, 8`、`csrci 0x7c5, 8` 并读回确认。普通路径另需配置 PLIC ID 4 的优先级、使能与阈值、`mtvec`、`mie.MEIE` 和 `mstatus.MIE`。运行期间改路时，注意恢复调用前的全局使能状态。对位号 5 至 15 使用寄存器掩码配合 `csrs` / `csrc`，CSR 立即数只有五位。

- FIQ 在服期间，路由写入整体忽略。其他时间如果外设仍拉高请求或有尚未消费的脉冲，对应位保持旧值，空闲位可写。有效写会撤销旧向量查询。写后应读回确认。
- 先停源并处理完 PLIC 已登记的请求，再修改路由。路由选择只影响后续输入，不能撤销已置位的 PLIC pending 或代替 claim/complete。快速 ISR 清外设中断条件后执行 `mret`，无需访问 PLIC claim/complete。
- QSPI1、QSPI2、PWM0～3 输出脉冲。选到 FIC 且 IER 使能时，常开时钟把事件保持到正式接纳。每路最多保留一笔，期间多次脉冲合并，接纳同拍的新脉冲保留，清 IER 可丢弃该路待处理脉冲。其他源和外部引脚仍按电平响应。
- [e203_subsys_plic.v](../rtl/e203/subsys/e203_subsys_plic.v) 在网关前屏蔽改路的输入。[e203_exu_csr.v](../rtl/e203/core/e203_exu_csr.v) 存储路由选择位。[e203_exu.v](../rtl/e203/core/e203_exu.v) 选择同步后的输入并保持短脉冲。`e203_subsys_main`、`e203_cpu_top`、`e203_cpu` 和 `e203_core` 传递 `periph_irq[15:0]` 和 `fiq_sel[15:0]`。宏地址见 `e203_defines.v`。原 `tb_top` 的外部引脚默认保持低电平。

### 路由自检

在工程根目录运行 `python3 vsim/fiq_route/run.py`，使用 Icarus、Python 3.6 及以上和 Nuclei RV32 工具链。支持通过 `CROSS_COMPILE` 指定工具前缀。

[route.S](../vsim/fiq_route/route.S) 通过 UART1 的 APB 寄存器产生三次 TX FIFO 空中断，INT3 和 PLIC ID 4 全程使能。路由依次为 0、8、0，仿真中 `mcause` 依次为 `0x8000000B`、`0x80000013`、`0x8000000B`。普通 ISR 两次读出 ID 4 并完成中断，快速 ISR 只发生一次硬件压栈和返回。[check.sv](../vsim/fiq_route/check.sv) 还在第二个用例向 PWM0 输出注入一拍脉冲，验证 WFI 唤醒、INT8 进入、返回及 PLIC ID 9 未挂起。

## 1. 模块层次与数据流

图中绿色标记新增模块，蓝色标记修改模块，灰色表示复用原逻辑。箭头标出主数据方向。握手返回方向见第 3 节。

```mermaid
flowchart TB
    Pins["外部 INT0 到 INT15"] -->|fic_irq_a| Top["SoC、Subsys、CPU 顶层"]
    Top --> Sync["e203_irq_sync 内独立的 u_fic_irq_sync"]
    subgraph Core["e203_core（修改）"]
        subgraph EXU["e203_exu（修改）"]
            FIC["新增 e203_fic"]
            CSR["e203_exu_csr"]
            CMT["e203_exu_commit"]
            EXCP["e203_exu_excp"]
            DISP["e203_exu_disp"]
            BR["原 e203_exu_branchslv"]
        end
        V["新增 e203_ivt_ctrl"]
        T["新增 e203_ivt_sram 16 × 32"]
        IFU["原 IFU / ifetch"]
        LSU["原 LSU"]
        B["e203_biu"]
    end
    Sync -->|fic_irq_r| FIC
    CSR -->|csr_ier_we 和 csr_ier_wdata| FIC
    FIC -->|使能、请求、故障、当前状态| CSR
    FIC -->|fiq 和 fiq_id| V
    V -->|ivt_rd_cmd| T
    T -->|ivt_rd_rsp| V
    V -->|ivt_rsp_valid 和 ivt_rsp_err| FIC
    V -->|ivt_rsp_pc| EXCP
    FIC -->|fiq_pending、fiq_wakeup、fiq_entry_valid| EXCP
    FIC -->|fiq_active| DISP
    FIC -->|fiq_active| CMT
    CMT -->|允许、阻塞、嵌套、取消、fiq_return| FIC
    EXCP -->|fiq_enter 经 Commit| FIC
    EXCP -->|cmt_epc、cmt_cause、cmt_status_ena| CSR
    CSR -->|csr_epc_r| BR
    BR -->|mret 和分支重定向| CMT
    EXCP -->|陷入目标| CMT
    CMT -->|pipe_flush_req 和目标 PC| IFU
    LSU -->|lsu2biu_icb| B
    B <-->|ivt_icb| T
    B <--> P["原 PPI / PLIC / CLINT / MEM"]
    P -->|原普通 IRQ| EXCP
    classDef added fill:#dbf5e5,stroke:#29835a,color:#123
    classDef changed fill:#dbeeff,stroke:#306da8,color:#123
    classDef base fill:#eeeeee,stroke:#777,color:#123
    class FIC,V,T added
    class Top,Sync,CSR,CMT,EXCP,DISP,B changed
    class Pins,BR,IFU,LSU,P base
```

### 新增的 3 个 RTL 文件

| 文件和例化位置 | 作用及取舍 |
|---|---|
| [e203_fic.v](../rtl/e203/core/e203_fic.v) · `u_e203_exu.u_e203_fic` | 接收同步电平。记录请求、使能、错误隔离、当前编号、父级位图，固定优先级仲裁并管理查表生命周期。放在 EXU 内可直接连接 CSR、提交和发射。 |
| [e203_ivt_ctrl.v](../rtl/e203/core/e203_ivt_ctrl.v) · `u_e203_core.u_e203_ivt_ctrl` | 将锁定的编号转换为表内偏移，控制一笔未完成查询，用 33 位旁路缓存保持结果及错误。 |
| [e203_ivt_sram.v](../rtl/e203/core/e203_ivt_sram.v) · `u_e203_core.u_e203_ivt_sram` | 仲裁专用查表和 BIU 访存。复用 `sirv_1cyc_sram_ctrl`、`sirv_gnrl_ram` 和原有 RAM 门控。位于 Core，独立于 ITCM、DTCM，专用查询不经过 BIU。 |

### 修改的 17 个原有 Verilog 文件

改动用 `// FIQ MODIFICATION BEGIN` 和 `// FIQ MODIFICATION END` 包围。下表无目录前缀的文件均在 `rtl/e203/core/`。

| 文件 | 改动与原因 |
|---|---|
| `rtl/e203/soc/e203_soc_top.v` | 对外提供 `fic_irq_a[15:0]`，传入子系统，无需占用原 PLIC 的源编号。 |
| `rtl/e203/subsys/e203_subsys_top.v` | 透传异步引脚至主子系统，保留原外设连线。 |
| `rtl/e203/subsys/e203_subsys_main.v` | 连接到 CPU 顶层，不并入原外部中断线。 |
| `e203_cpu_top.v` | 提供处理器级 16 位输入，并送入 `e203_cpu`。 |
| `e203_cpu.v` | 把引脚交给 `u_e203_irq_sync`，将其输出单独送至 Core。 |
| `e203_irq_sync.v` | 独立例化 `sirv_gnrl_sync`，`DW=16`、`DP=E203_ASYNC_FF_LEVELS=2`。放在普通 IRQ 可选同步分支外，始终同步这 16 路。 |
| `e203_core.v` | 例化 IVT_CTRL 和 IVT_SRAM，跨 EXU、BIU 连接查询、响应、ICB 和时钟复位。 |
| `e203_exu.v` | 例化 FIC，接入 CSR、Commit、Disp，保留五个上下文事件和状态，`fic_busy` 加入 `exu_active`。 |
| `e203_exu_commit.v` | 生成 Core 许可、临时阻塞、取消、嵌套策略和两种返回信号。按普通陷入与返回配对，防止误退 FIQ。 |
| `e203_exu_excp.v` | 合并唤醒及异步请求，按最终仲裁选入口，生成专属 `fiq_enter` 和中断原因，复用既有 CSR 更新使能。 |
| `e203_exu_disp.v` | FIQ 服务期间的 `mret` 发射前检查 OITF 为空，防止前一笔未完成的访存跨越返回。 |
| `e203_exu_csr.v` | 增加 IER 读改写和三项状态读回，`mcause` 可存原因码低 5 位，保留第 31 位中断标志。 |
| `e203_biu.v` | 给原 `sirv_gnrl_icb_splt` 增加一支，完整接入命令、响应和选路。排除 PPI、MEM 重复命中，IFU 访问仍按外设取指错误处理。 |
| `config.v` | 在当前 PPI 范围内定义 `E203_CFG_IVT_BASE`，便于识别地址布局。 |
| `e203_defines.v` | 定义中断数量、编号位宽、向量表基址和 4 个 CSR 编号。 |
| `fpga/mcu200t/src/system.v` | 用板级 GPIOB 低 16 位的输入采样驱动快速中断，避免新增未约束引脚。 |
| `fpga/ddr200t/src/system.v` | 使用相同板级引脚映射，保留原 GPIO 功能。 |

另在 `e203_core.core` 的 `core` 文件集中加入三个新文件。`e203_soc.core` 依赖该文件集。现有仿真脚本按目录匹配 RTL，无需改动。没有新增或修改 Testbench。

## 2. 软件接口

### 寄存器与地址

| 地址 | 功能 | 位定义、复位与访问 |
|---|---|---|
| CSR `0x7C0` | `IER` | `[15:0]` 每位使能一路，复位 0。支持 CSRRW、CSRRS、CSRRC 及其立即数形式。高 16 位读零、写忽略。 |
| CSR `0x7C1` | `INT_REQ` | `[15:0]` 同步输入再采样一拍，包含被屏蔽的源。复位 0，只读。 |
| CSR `0x7C2` | `CUR` | `[4]` 为 `fiq_active`，`[3:0]` 为 `fiq_current_id`。复位 0，只读。INT0 服务中为 `0x10`。 |
| CSR `0x7C3` | `VEC_FAULT` | `[15:0]` 每位指示该源错误向量被隔离，复位 0，只读。将对应 IER 位写成 0 清除。 |
| MMIO `0x1005_0000–0x1005_003F` | IVT | 第 i 项地址为 `0x10050000 + 4*i`，存储 32 位绝对 ISR 入口。INT0、INT5、INT15 偏移分别为 `0x00`、`0x14`、`0x3C`。 |
| 原有 CSR `0x300`、`0x341`、`0x342` | `mstatus`、`mepc`、`mcause` | FIQ 受 `MIE` 控制。`mcause = 0x80000010 + i`，区分原有 3、7、11 号普通中断。`mepc` 保存待重新执行的 PC。 |

这四个自定义 CSR 使用工程当前空闲的机器态编号。后三个寄存器写入无效果，未新增非法指令检查。`IER` 通过 CSR 写回使能在已提交指令上更新，不增加 ICB 外设。`mie.MEIE/MSIE/MTIE` 只控制原普通中断。

PPI 的原译码覆盖 `0x1000_0000–0x1FFF_FFFF`，`e203_subsys_perips.v` 已列外设窗口没有占用 `0x1005_0000`。BIU 用地址 `[31:6]` 精确匹配，表内 `[5:2]` 选字，`[1:0]` 参与 LSU 字节通道选择。复位只清 `init_r`，不清 SRAM 数据阵列。未初始化读返回零，首次写须完整 `sw`，否则 ICB 返回错误且不修改内容。初始化后支持按字节掩码写。入口 bit 0 必须为 0，允许压缩指令的半字对齐。未配置或奇地址不会触发跳转，隔离后其他源仍可仲裁。软件负责确保偶地址可执行，显式写入的零地址也算已配置。

### 配置 INT5

先禁止该源，在外设端处理旧电平，再写入并确认表项，最后开放局部和全局中断。示例假设 `int5_isr` 由链接器定位到可执行区域，`t0–t2` 可用。

```asm
    li    t0, 0x20
    csrc  0x7c0, t0
    li    t1, 0x10050000
    la    t2, int5_isr
    sw    t2, 20(t1)
    fence iorw, iorw
    lw    t1, 20(t1)
    bne   t1, t2, config_error
    csrs  0x7c0, t0
    csrsi mstatus, 8
```

ISR 使用软件保存并恢复自己会破坏的寄存器，清除外设中断原因，必要时读回外设状态并等待 `INT_REQ[5]` 下降，再执行 `mret`。如需保持输入高电平，可在返回前清 `IER[5]`。单纯读写 `INT_REQ` 不会清除外部请求。更新在线表项须先屏蔽相应源并完成写入屏障，防止使用更新前已采样的入口。

## 3. 新增关键接口

各行按来源 → 接收端标注。斜线分列一组信号，对应位宽顺序相同。`EXCP` 表示 `e203_exu_excp`，`Commit` 表示 `e203_exu_commit`。

| 信号 | 位宽 | 来源 → 接收端 | 作用 |
|---|---|---|---|
| `fic_irq_a` | 16 | SoC 引脚 → Subsys → CPU → `e203_irq_sync` | 各位独立的高有效异步电平。 |
| `fic_irq_r` | 16 | `u_fic_irq_sync` → Core → EXU → FIC | 同步后的最新请求。 |
| `csr_ier_we / csr_ier_wdata` | 1 / 16 | CSR → FIC | 写使能以及 CSR 运算后的新值。 |
| `fic_ier / fic_int_req / fic_vec_fault` | 16 / 16 / 16 | FIC → CSR | 使能、原始采样、错误隔离读回。 |
| `core_fiq_allow / core_fiq_block` | 1 / 1 | Commit → FIC | 全局许可与 AMO、Debug 请求等临时阻塞。 |
| `core_fiq_nest_en` | 1 | Commit → FIC | 允许抢占父级，当前策略关闭。 |
| `core_fiq_kill` | 1 | Commit → FIC | 其他陷入、`mret`、`dret` 作废旧查询。 |
| `fiq_wakeup` | 1 | FIC → Commit → EXCP | 有局部使能的非在服源，参与 WFI 唤醒。 |
| `fiq_pending` | 1 | FIC → Commit → EXCP | 当前存在合格请求，暂缓普通 IRQ。 |
| `fic_busy` | 1 | FIC → EXU | 非空闲时保持 EXU 活跃。 |
| `fiq / fiq_id` | 1 / 4 | FIC → IVT_CTRL，编号也送 EXCP | 查表命令有效与锁定编号，编号直到响应被消费才可更换。 |
| `ivt_req_ready` | 1 | IVT_CTRL → FIC | 查询命令可接受。 |
| `ivt_rd_cmd_valid / ivt_rd_cmd_addr` | 1 / 6 | IVT_CTRL → IVT_SRAM | 专用读命令及表内字节偏移。 |
| `ivt_rd_cmd_ready` | 1 | IVT_SRAM → IVT_CTRL | 接受专用读命令。 |
| `ivt_rd_rsp_valid / ivt_rd_rsp_err / ivt_rd_rsp_rdata` | 1 / 1 / 32 | IVT_SRAM → IVT_CTRL | 读结果、未初始化标志、入口原值。 |
| `ivt_rd_rsp_ready` | 1 | IVT_CTRL → IVT_SRAM | 控制器可接收或暂存响应。 |
| `ivt_rsp_valid / ivt_rsp_err` | 1 / 1 | IVT_CTRL → FIC | 结果有效与错误状态，含对齐检查。 |
| `ivt_rsp_ready` | 1 | FIC → IVT_CTRL | 正式进入、出错或取消时消费结果。 |
| `ivt_rsp_pc` | 32 | IVT_CTRL → EXU → Commit → EXCP | 与所选编号对应的跳转目标。 |
| `fiq_entry_valid` | 1 | FIC → Commit → EXCP | 复核后的有效候选，还未接纳。 |
| `fiq_enter` | 1 | EXCP → Commit → EXU → FIC.`core_fiq_take` | 仅 FIQ 获最终冲刷确认时有效。 |
| `fiq_active` | 1 | FIC → Commit、EXCP、CSR、Disp | 处于快速中断服务期间，含其内部普通异常处理时间。 |
| `fiq_current_id` | 4 | FIC → EXU、CSR | 当前正式在服编号。 |
| `fiq_return_req` | 1 | Commit → EXU，并在 Commit 内参与返回判定 | 属于当前 FIQ 的有效 `mret` 请求，供后续现场切换用。 |
| `fiq_return` | 1 | Commit → EXU → FIC.`core_fiq_done` | 上述请求且 `cmt_mret_ena` 生效，释放当前层。 |
| `ivt_icb_cmd_valid / ivt_icb_cmd_read / ivt_icb_cmd_addr` | 1 / 1 / 32 | BIU → IVT_SRAM | 地址匹配的数据访问，读标志为 1 表示读。 |
| `ivt_icb_cmd_wdata / ivt_icb_cmd_wmask` | 32 / 4 | BIU → IVT_SRAM | 写数据与字节写掩码。 |
| `ivt_icb_cmd_ready` | 1 | IVT_SRAM → BIU | 本拍可接受 ICB 请求。 |
| `ivt_icb_rsp_valid / ivt_icb_rsp_err / ivt_icb_rsp_rdata` | 1 / 1 / 32 | IVT_SRAM → BIU | 响应有效、错误、读数据。 |
| `ivt_icb_rsp_ready` | 1 | BIU → IVT_SRAM | 上游已可接收响应。 |

Core 连线名 `ivt_rd_*` 在两个新模块内部的端口名为 `rd_*`，`ivt_icb_*` 在 RAM 端为 `icb_*`。原有 `clk_aon`、`rst_core`、`test_mode`、`tcm_cgstop` 分别连接到需要它们的控制逻辑。每条命令、响应通道都按上升沿 `valid && ready` 完成握手。字段只在所属通道有效时解释。

## 4. 请求、查表及接纳

1. **采样与仲裁**。独立同步器输出再由 `int_req_r` 每拍记录。`ier_r` 屏蔽禁用源，`vec_fault_r` 屏蔽坏向量，`cur_mask` 和 `parent_mask_r` 排除服务中及被抢占的源。`first_id` 在四组中先选最低有请求的组，再选组内最低编号。INT0 最高。`eligible` 使用同步器末级最新电平，`start` 还要求 `int_req_r[arb_id]` 已记录该源，防止旧采样启动新事务。
2. **查表**。`FIC_IDLE` 在 `start` 锁存 `sel_id_r`，进入 `FIC_REQ`。`fiq` 保持到 `ivt_req_ready`，同拍 SRAM 采样 `{fiq_id,2'b00}`。随后进入 `FIC_WAIT`。IVT_CTRL 的 `busy_r` 禁止再发命令，SRAM 同步读下一拍响应。`sirv_gnrl_bypbuf` 无反压时直通，有反压时缓存错误和地址，让随后命中的 ICB 请求仍能完成。
3. **冲突与取消**。专用读优先于同拍尚未握手的 ICB 命令。`uop_cmd_usr` 随命令记录端口归属、初始化状态和拒写状态，按保存的归属分配响应。若请求撤销、优先级改变、Core 许可消失或上下文切换，旧命令保持协议稳定，`kill_r` 记住失效，旧响应到达后丢弃并重新仲裁。不会把新编号配给旧 PC。只有未作废的错误响应会记故障。
4. **提交与优先级**。查表等待中只预留普通 IRQ 的优先级，处理器仍可执行指令。可提交的长指令异常最优先，其次为符合条件的 Debug 入口，再按原异步中断与 ALU 异常的顺序仲裁。FIQ 向量就绪后优先于普通 IRQ。普通 IRQ 内保留软件、定时器、外部中断顺序。向量尚未就绪时，先发生的同步异常可正常进入并取消旧查询。`irq_flush_req` 必须满足 `oitf_empty`、`alu_excp_i_pc_vld`、无更高优先事件。`amo_wait` 阻止 AMO 中途发起异步冲刷。已进入 OITF 的长指令先排空，可冲刷的执行单元沿用原 `flush_req/flush_pulse` 行为。
5. **服务与返回**。`fiq_enter` 才会更新 `cur_valid_r / cur_id_r`。反复保持高电平不会在同一服务期间重复进入。若退出时仍有效且使能，允许再次响应。普通陷入会增加 `normal_depth_r`，相应的非调试 `mret` 使其减一。当前普通深度非零时不接纳 FIQ，FIQ 服务期间暂缓普通 IRQ。同步异常及 Debug 仍可按原规则抢占。`fiq_return_req` 还要求非 Debug、无普通陷入覆盖、有效 `mret` 且无竞争冲刷。仅与 `cmt_mret_ena` 同时有效才产生 `fiq_return`。原 `pipe_flush_ack` 常为 1，因此本版两种返回事件通常同拍。
6. **嵌套预留**。`FIQ_NEST_SUPPORTED` 为 0，Core 即使在 ISR 内手工重开 MIE 也不允许 FIQ 嵌套。FIC 保留严格更小编号的抢占比较和 16 位父级位图。若未来具备现场保护，抢占时记录旧编号，返回时选择父级位图中编号最小者，正好是最近一层。当前不可仅改开关就启用嵌套。
7. **时钟与复位**。`clk_aon` 是 CPU 门控之前的同源时钟。同步器用 `rst_aon`，三个新模块使用传到 Core 的 `rst_core`，两者来自同一个 `rst_sync_n`。新控制状态复位后为零，FIC 回到空闲。WFI 唤醒由 `fiq_wakeup` 接入 `wfi_irq_req`，可在 MIE 为零时退出 WFI，实际进入仍要求 MIE。`core_wfi` 和 `excp_active` 经原 `e203_clk_ctrl` 控制 IFU、EXU，查表期间 `fic_busy` 维持 EXU 时钟。RAM 阵列沿用 `ram_cs | tcm_cgstop` 和测试模式门控。

## 5. INT5 从外部输入到返回的实测过程

以下地址来自本次在原工程 `tb_top` 上运行的临时程序，时间为该次 VCD 的时间刻度，每个高频时钟周期为 4 个刻度。程序进入 WFI 前已用 `sw/lw` 写回并校验 `[0x10050014] = 0x80000184`，置 `IER=0x0020` 和 `mstatus.MIE=1`。程序在 `0x80000150` 执行 WFI，下一条指令位于 `0x80000154`。这些地址随软件布局改变。

| 波形时刻 | RTL 事件 |
|---|---|
| 19318 | 仿真计数器到 4800，外部 `fic_irq_a[5]` 拉高，原 IFU/EXU 处于 WFI 路径。 |
| 19327 | `e203_irq_sync.u_fic_irq_sync` 两级同步后，`fic_irq_r=0x0020`。`e203_fic` 的 `first_id` 选中 5，`fiq_pending` 置位。 |
| 19331 | `int_req_r[5]` 置位，`fiq_wakeup` 经 EXCP 撤销 `core_wfi`，IFU 恢复取指。 |
| 19335 | `sel_id_r` 锁存 5，`fiq=1`。`e203_ivt_ctrl` 生成偏移 `0x14`，`e203_ivt_sram` 的专用读口选第 5 项。此时 `fiq_active=0`。 |
| 19339 | `ivt_rsp_valid` 与 `fiq_entry_valid` 有效，`ivt_rsp_pc=0x80000184`，等待可接纳边界。 |
| 19343–19347 | `irq_flush_req` 获胜，`irq_taken_ena && fiq_entry_valid` 产生 `fiq_enter`。EXCP 选向量目标，通过 Commit 的 `pipe_flush_*` 送 IFU。`mepc=0x80000154`、`mcause=0x80000015`、`MPIE←MIE`、`MIE←0`，FIC 更新 `fiq_active=1`、`fiq_current_id=5` 并释放响应。 |
| ISR 执行 | 程序从 `0x80000184` 检查 `CUR=0x15`、`mcause`、`mepc`、`mstatus` 及请求位。本次特意让外部电平持续为高，ISR 用 `csrc 0x7C0, s1` 屏蔽 INT5 以防返回后再次进入。 |
| 19447–19451 | `0x800001D0` 处的 `mret` 使 `fiq_return_req` 和 `fiq_return` 有效。`e203_exu_branchslv` 取 `csr_epc_r`，原 CSR 逻辑执行 `MIE←MPIE`、`MPIE←1`。FIC 清在服状态。 |
| 19455 | 提交路径重新看到 PC `0x80000154`，软件检查仅执行一次 ISR、当前状态已清、MIE 已恢复，通过测试。 |

`e203_ifu_ifetch.v` 已有常应答 `pipe_flush_ack` 和延迟重发逻辑。默认 `E203_TIMING_BOOST` 使用 `pipe_flush_pc`，另一条加法器路径传入入口地址和零。`e203_exu_branchslv.v` 本来就能以 `csr_epc_r` 为返回目标。这两个模块及 `e203_ifu.v`、`e203_clk_ctrl.v` 无需改动。此次波形只是单一工作点，不能据此断言最坏中断延迟或布局布线后的频率。

## 6. 检查与仿真

### 编译和展开

- Icarus Verilog 12.0 devel 单独以 Verilog-2005 展开 FIC、IVT_CTRL、IVT_SRAM。IVT_SRAM 的单独编译需要带上原 `e203_clkgate.v`。
- 以工程目录和 `e203_core.core / e203_soc.core` 所列 RTL 分别展开 `e203_cpu_top`、`e203_soc_top`。另以 `FPGA_SOURCE` 展开 SoC，且成功编译原 `tb_top` 的可执行 VVP。检查了展开产物中的同步器、FIC、IVT_CTRL、IVT_SRAM 实例。
- `-Wall` 报告通用 FIFO 数组敏感列表以及既有 APB、AXI 桥的 `i_icb_cmd_size` 悬空提示。它们位于原有模块。没有在新模块或 SoC 新接口发现端口漏接及位宽错误。
- Vivado 2019.1 用工程 `script/ip.tcl` 在临时目录生成 `mmcm`、`reset_sys`，加载 Xilinx 原语，分别对 mcu200t、ddr200t 的 `system` 执行 `synth_design -rtl`。两次 RTL 展开均报告 118 条普通警告、0 条严重警告、0 个错误。首次展开后的实例查询脚本有引号错误，修正后复查，`u_fic_irq_sync`、`u_e203_fic`、`u_e203_ivt_ctrl`、`u_e203_ivt_sram` 各有一处。两份 `system.v` 和 IP 脚本内容一致，目标均为 `xc7a200tfbg484-2`。

可以在工程根目录按以下方式复核模块及顶层展开。Icarus 依原工程选项关闭 SystemVerilog 断言。

```bash
set -e
inc="-Irtl/e203/core -Irtl/e203/perips -Irtl/e203/perips/apb_i2c"
for top in e203_fic e203_ivt_ctrl e203_ivt_sram
do
    iverilog -g2005 -DDISABLE_SV_ASSERTION $inc -tnull -s "$top" \
        "rtl/e203/core/$top.v" rtl/e203/core/e203_clkgate.v rtl/e203/general/*.v
done
iverilog -g2005-sv -DDISABLE_SV_ASSERTION $inc -tnull -s e203_cpu_top \
    rtl/e203/core/*.v rtl/e203/general/*.v rtl/e203/subsys/e203_subsys_nice_core.v
iverilog -g2005-sv -DDISABLE_SV_ASSERTION $inc -tnull -s e203_soc_top \
    rtl/e203/*/*.v rtl/e203/*/*/*.v
```

### 已运行的功能检查

原有 `tb/tb_top.v` 和原有测试程序未修改。8 个既有用例均报告 `TEST_PASS`，其中 `rv32ui-p-addi`、`rv32ui-p-lw`、`rv32ui-p-sw` 覆盖基本运算和访存，`rv32mi-p-csr`、`rv32mi-p-breakpoint`、`rv32mi-p-illegal` 覆盖 CSR 与异常，另有 `rv32um-p-div` 和 `rv32ua-p-amoadd_w`。首次并行运行的 30 秒上限不足，延长后完整运行通过。

另用 Nuclei GCC 生成临时 RV32IMAC 软件，加载到原仿真环境的 ITCM。仅在编译输入流中给原 DUT 的 `fic_irq_a` 连接基于现有 `cycle_count` 的电平，没有写入新的 Testbench。验证软件、VVP、日志、VCD 和板级 IP 生成物在临时目录，未纳入工程。下列 8 次运行各自得到 `TEST_PASS`，并对关键时序查看了波形。

| 场景 | 观察到的结果 |
|---|---|
| `int5` | 未初始化读零，INT5 配表读回、WFI 唤醒、CSR、入口和返回全部符合第 5 节。 |
| `multi` | 同时拉高 INT0、1、2、5、8。INT0 未初始化、INT1 为奇地址，隔离后按 2、5、8 处理。INT2 内执行 `ecall`，软件保护并恢复陷入 CSR，异常自己的 `mret` 未清 FIQ。关闭对应 IER 位能清除故障。 |
| `replay` | 正在查询 INT5 时 INT2 到达，丢弃旧结果。INT2 服务中重开 MIE 再到达 INT0，等 INT2 返回后才处理 INT0，最后处理仍然有效的 INT5。 |
| `race` | 首次字写后字节和半字写正确。MIE 关闭时 INT15 只唤醒。随后短暂请求撤销，旧结果不进入，稳定请求进入并检查 `mcause=0x8000001F`。 |
| `collision` | 调整上例到达时间，专用查询和 `ivt_icb_cmd_valid` 在 20343 同时有效，ICB 在 20347 恢复 ready，向量响应保持到 20363。OITF 在 20359 排空后才出现 `fiq_enter`。ISR 末尾的写操作完成后才返回。 |
| `clint` | 通过 `0x02000000` 置 CLINT 软件中断，同时有 INT5 待处理。开放全局 MIE 后先响应 INT5，随后进入普通 `mtvec`，普通原因码 `0x80000003`，FIC 未误置在服。 |
| `atomic` | DTCM 循环 `amoadd.w` 期间注入 INT5，返回后累计值和软件计数一致。 |
| `amowait` | 再将 INT5 前移到 `amo_wait` 中段。20311 同步输入到达，20327 原子操作退出等待，20331 才发查表命令，20335 接纳。 |

## 7. 使用边界和后续验证

- 本版没有 HS_CTRL、INSP、第二组寄存器、BankSel 或自动现场保存。普通陷入和 FIQ 共享一套标准机器态 CSR。发生嵌套同步异常时，硬件不会恢复外层 `mepc`、`mcause` 和 `mstatus` 的旧值。`normal_depth_r` 仅用于配对，8 位饱和计数要求普通陷入按 `mret` 成对返回，不支持软件无返回地跳出陷入或超过 255 层。
- 输入按持续电平工作。过短脉冲可能在同步前丢失，进入前撤销会取消请求。保持有效时可能反复进入，外设与软件需要约定清源步骤。WFI 唤醒以 CPU 的 `clk_aon` 仍在运行为前提，不涵盖整片停钟或掉电唤醒。
- ICB 窗口用于普通数据读写，无独占成功承诺。原 `sirv_debug_module.v` 有从接口，没有独立的系统总线主口。Debug 可通过让 hart 执行访存指令访问 IVT，NICE 等已接入 LSU 数据通路的请求也可走该译码。没有给外部 DMA 增设直连端口，原 `ext2itcm/ext2dtcm` 只访问各自 TCM。未实测 JTAG 调试器读写。
- 本次针对工程默认 RV32 地址和 16 路配置。两个板级封装复用 GPIOB 输入，须检查实际板卡复用、方向和空闲电平，避免外设同时汇入原 PLIC 和 FIQ 后重复服务。原仿真顶层没有外部 FIQ 驱动，默认 IER 为零。直接运行原测试时不能把悬空引脚读数当作有效请求。
- 仍需覆盖 Debug halt/单步和异常并发、PLIC 真实外设竞争、更多长延迟 NICE 或总线错误、复位打断查询、反压随机化、首次部分写错误、16 路全部排列及将来开启嵌套后的父级恢复。尚未做 CDC 签核、门级仿真、板上验证、完整综合实现、静态时序和面积统计。
