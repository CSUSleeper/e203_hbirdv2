# 方案四 · VCS 基础版（EIVT + CSE）

本版在上一版基础上移除了 EIA 硬件。保留一组 RegFile、原有 PLIC 和 CLINT、独立的快速中断引脚同步器，以及原来的陷入、冲刷和 `mret` 路径。只需要现有 RISC-V 工具链。上手见 [UART1 纯汇编运行步骤](E203_UART1_FIQ.md)。

本文用 VCS 指代向量引导的上下文切换（Vector-Guided Context Switching）。命令 `SIM=vcs` 中的 vcs 是仿真器名称。

## 1. 本版实现范围

- **EIVT** 在原独立向量 SRAM 中同一行保存 ISR 地址和 GPR 保护位图。16 项各 64 位，硬件查表一次取回两字，软件通过 32 位 ICB 访问。
- **CSE** 在提交端正式接纳 FIQ、PC 重定向生效的同一时钟沿建立栈帧，IFU 同时开始转向 ISR。查询阶段不预压固定寄存器。`mret` 触发反向恢复。
- **整帧等待** 在 SAVE、SAVE_CSR 和 RESTORE 阶段禁止新指令发射。IFU 仍能提前取到目标指令。恢复期间若遇到 JALR，先保留取指响应，等整帧完成后再使用寄存器基址。
- 同时最多四层，含最外层和三次抢占。每个子级额外保护父级的陷入状态。本版使用紧凑帧，未实现 SSF、尾链、影子组或自定义返回指令。

```mermaid
flowchart TB
    P["16 路片上外设"] --> SEL["按位选路 0x7C5"]
    SEL -->|默认| PLIC["原 PLIC"]
    SEL -->|选中外设| FIC["原 FIC"]
    PIN["独立异步引脚"] --> SYNC["独立 u_fic_irq_sync"]
    SYNC -->|未改接外设的位| FIC
    FIC -->|fiq / fiq_id| V["e203_ivt_ctrl"]
    V <-->|整行 64 位| RAM["EIVT · e203_ivt_sram"]
    LSU["原 LSU"] --> BIU["BIU 数据译码"]
    BIU <-->|ICB 32 位| RAM
    V -->|ivt_rsp_pc| COM["Commit / EXCP / Branchslv"]
    V -->|ivt_rsp_mask| CSE["新增 e203_cse"]
    FIC <-->|候选 / take / done| COM
    PLIC --> COM
    COM -->|FIQ 重定向 / mret| IFU["IFU / IFetch"]
    COM -->|fiq_enter / fiq_return_req / fiq_return| CSE
    CSE -->|cse_can_enter / cse_return_ready| COM
    CSE <-->|INSP 和父级陷入状态| CSR["CSR"]
    CSR -->|fiq_sel| SEL
    CSE <-->|保存读 / 恢复写| MUX["EXU 端口选择"]
    MUX <-->|第二读口 / 唯一写口| RF["原单组 RegFile"]
    CSE -->|busy / saving / restoring / fault| DISP["DISP 整帧等待"]
    CSE -->|经 EXU 生成 cse_ifu_wait| IFU
    CSE <-->|cse2dtcm_icb| ARB["原 DTCM 仲裁器扩展"]
    LSU <--> ARB
    EXT["原外部 ICB"] <--> ARB
    ARB <--> DTCM["DTCM"]
```

## 2. 软件接口

### 2.1 EIVT

BIU 只对 PPI 数据访问译码 `0x10050000～0x1005007F`。地址位 6～3 选择中断号，位 2 选择上下半行。原公共版的 `4 × ID` 步长已经失效。

| 地址，i 为 0～15 | 字段 | 使用规则 |
|---|---|---|
| `0x10050000 + 8*i` | 32 位 ISR 绝对地址 | bit 0 必须为 0，允许半字对齐 |
| `0x10050004 + 8*i` | 32 位保护位图 | bit j 选中 xj，bit 0 忽略。x2 与其他 GPR 规则相同 |

**选择位图时，应覆盖 ISR 和所有可能被调用函数会改写且需要保护的寄存器。** 硬件只按表搬运。漏选的寄存器允许被写入，返回时没有旧值可恢复。只读源无需加入。若尚不确定，写 `0xFFFFFFFE` 可保护 x1～x31，写 `0x0000FC00` 则只保护 x10～x15。CSR 不占用这些位。

每个字有独立的初始化标记，复位清除。未初始化的字通过 ICB 读零，第一次写须整字 `sw`，部分写会产生 ICB 错误。初始化完成后支持字节掩码。专用读优先于同拍的新 ICB 命令，已接收的响应保持原归属。`e203_ivt_ctrl` 用 65 位旁路缓冲同时保持错误位、位图和 PC，提交端等待 OITF 时可释放 SRAM。

**两次软件写入不具备原子性。** 修改表项前关闭对应 IER 位，确保旧请求已撤销，写完两字并执行 `fence iorw, iorw` 后再使能。旧查询即使已经发出也会被 FIC 作废。活动帧继续使用进入时采样的位图。首次只写 PC 会引起向量错误，显式整字写 0 位图合法。未配置完整或入口为奇地址时，先关闭对应 IER 位清除隔离，再修表并重新使能。硬件不检查入口是否指向可执行程序。

### 2.2 机器态 CSR

| 地址 | 名称 | 复位值 | 读写规则 |
|---|---|---|---|
| `0x7C0` | IER | 0 | 低 16 位读写，按源使能 |
| `0x7C1` | INT_REQ | 0 | 低 16 位只读，记录选路后的请求采样，含被 IER 屏蔽的源 |
| `0x7C2` | CUR | 0 | bit 4 为活动标志，低 4 位为当前服务编号 |
| `0x7C3` | VEC_FAULT | 0 | 低 16 位只读，关闭对应 IER 位清除该源的向量错误 |
| `0x7C4` | INSP | `0x9000F000` | 32 位独立中断栈指针，受下述边界保护，硬件写优先 |
| `0x7C5` | FIQ_SEL | 0 | 低 16 位按源选择 PLIC 或 FIC，受活动状态锁定 |

上一版的 `0x7C6` 控制寄存器、EIA 模块和生成就绪位图的逻辑已经移除。基础版无需软件选择发射策略。请使用本版的 [vcs_base.S](../vsim/vcs_base.S) 与 [vcs_nested.S](../vsim/vcs_nested.S)，旧用例对该 CSR 的使能值检查不再适用。

当前 DTCM 为 `0x90000000～0x9000FFFF`，容量 64 KiB。栈顶选在末端以下 4 KiB，向下保留 1 KiB，即 `[0x9000EC00, 0x9000F000)`。链接布局、普通栈、堆和外部主设备都须避开此区域，RTL 不提供 MPU 隔离。

最坏用量为 `4 × (31 + 3 × 35) = 544` 字节。软件只可在没有活动 FIQ 时写入 `0x9000EE20～0x9000F000` 之间的整字对齐值，非法写保持原值。复位后无需额外初始化。硬件在进入时一次性扣减实际帧长，在完成恢复时归还。软件可用 `csrr t0, 0x7c4` 读回，用 `csrw 0x7c4, t0` 设置。x2 不参与栈地址计算。

### 2.3 外设选路和嵌套

| bit i | 0 | 1 | 2 | 3 | 4 | 5～7 | 8～11 | 12～13 | 14～15 |
|---|---|---|---|---|---|---|---|---|---|
| 外设 | WDG | RTC | UART0 | UART1 | UART2 | QSPI0～2 | PWM0～3 | I2C0～1 | GPIOA、GPIOB |

- `FIQ_SEL[i]=0` 时，片上外设进入 PLIC ID i+1。FIC 的 INTi 接同步后的独立引脚。`FIQ_SEL[i]=1` 时，外设改接 FIC INTi，该外设对应的 PLIC 输入被屏蔽，原独立引脚不再驱动该位。
- 切换前先撤销外设请求，完成原 PLIC claim/complete 或退出原 FIQ。硬件在向量查询、FIQ 服务或 CSE 忙时锁住全部选路位，存在电平或已采样请求的位也会被锁住。读取 `0x7C5` 确认写入结果。锁定逻辑无法代替 PLIC 驱动清理已有 pending。
- UART1 使用 `csrsi 0x7c5, 8` 切至 FIC，`csrci 0x7c5, 8` 切回。另用 `csrsi 0x7c0, 8` 打开 FIC 使能。编号高于 4 时，用 `li` 装载掩码再用 `csrs` 或 `csrc`，避免超过 CSR 立即数的 5 位范围。
- WDG、RTC 复用原有同步结果。PWM 的短请求在常开时钟域保持到接纳或关闭对应 IER。电平型中断应在返回前撤销源或关闭使能，否则退出后可能重新进入。
- 接纳时由硬件清 MIE。ISR 可用 `csrsi mstatus, 8` 明确允许更高优先级抢占。只有父级保存完成、MIE 开启、层数和空间允许时，严格更小的编号才有资格抢占。普通 IRQ 不抢占活动 FIQ。WFI 唤醒不要求全局 MIE，正式接纳仍要求 MIE。

## 3. CSE 与整帧等待

### 3.1 帧记录和地址顺序

CSE 保留目标位图和内部搬运进度。DISP 只接收阶段及故障信号。

| 含义 | RTL | 更新条件 |
|---|---|---|
| 目标位图 | `masks[depth]`，当前层为 `frame_mask` | `fiq_enter` 锁存 31 个有效位，拼回固定 0 的 x0 位。四层各自保留 |
| 本次进度 | `progress_r[31:0]` | `fiq_enter` 或 `fiq_return` 清零，成功 GPR 响应置对应位 |
| 未完成项 | `remaining = frame_mask & ~progress_r` | 命令已接收但还未成功返回的项仍未完成 |

保存完成前不能接受下一层，故每层只保留进入时锁存的保护位图。各次搬运共用一个进度寄存器。FIC 记录服务编号和父级位图，INSP 记录栈底地址。实际释放子帧后，父帧已经完整。

设进入前 INSP 为 H，选中的 n 个编号为 `i1 < i2 < ... < in`。最外层新 INSP 为 `H - 4n`，嵌套层为 `H - 4n - 16`。保存顺序自上而下，恢复顺序自下而上。

```text
H                 进入前栈顶，不写此地址
H - 4             x[i1]             最小编号
H - 8             x[i2]
...               仅包含选中的寄存器
H - 4n            x[in]             最大编号，最外层帧底
------------------------------------------------------------
H - 4n - 4        父级 mepc          仅嵌套时存在以下四字
H - 4n - 8        父级 mstatus
H - 4n - 12       父级 mcause
H - 4n - 16       父级 mtval         嵌套帧底，新 INSP
```

空位图最外层无需搬运，子级空位图仍含四个父级 CSR。`mtval` 对应原 RTL 的 `mbadaddr`，`mstatus` 按 E203 原有实现恢复 MIE 和 MPIE。最外层的返回 PC 保存在硬件 `mepc`，首次抢占时再捕获这份父级返回状态。`mscratch` 等其他 CSR 不在保护集合内。

### 3.2 状态机与返回边界

```mermaid
stateDiagram-v2
    [*] --> IDLE
    IDLE --> SAVE: fiq_enter 且位图非空
    IDLE --> SAVE_CSR: 嵌套进入且位图为空
    IDLE --> IDLE: 最外层空位图进入或返回
    SAVE --> SAVE_CSR: 嵌套且最后一个 GPR 写成功
    SAVE --> IDLE: 最外层最后一个 GPR 写成功
    SAVE_CSR --> IDLE: 父级四个 CSR 保存完成
    IDLE --> PRE_CSR: 嵌套 fiq_return_req
    PRE_CSR --> WAIT_RET: 四个父级 CSR 已暂存
    WAIT_RET --> RESTORE: fiq_return 且位图非空
    WAIT_RET --> IDLE: fiq_return 且位图为空
    IDLE --> RESTORE: 最外层 fiq_return 且位图非空
    RESTORE --> IDLE: 最后一个 GPR 读回成功
    SAVE --> FAULT: 同一字重试失败
    SAVE_CSR --> FAULT: 同一字重试失败
    PRE_CSR --> FAULT: 同一字重试失败
    RESTORE --> FAULT: 同一字重试失败
    IDLE --> FAULT: 非法返回帧
    FAULT --> IDLE: 复位
```

状态编号依次为 IDLE=0、SAVE=1、SAVE_CSR=2、PRE_CSR=3、WAIT_RET=4、RESTORE=5、FAULT=6。IDLE 表示当前无搬运，ISR 正常执行时也处于 IDLE。`depth_r` 在进入时加一，在 `cse_pop_done` 时减一。

1. DISP 检测 FIQ 中的 `mret`，等待 OITF 排空。Commit 排除普通陷入层、Debug 及更高优先级冲刷，得到 `fiq_return_req`。普通异常自己的 `mret` 不弹 FIQ 帧。
2. 嵌套时 Branchslv 暂停此条 `mret` 的冲刷握手，CSE 直接根据请求进入 PRE_CSR，依次读回父级 mtval、mcause、mstatus、mepc 到暂存。DISP 让这条已送达的 `mret` 继续保持有效，避免双方互等。
3. 最外层无须预读。嵌套时 WAIT_RET 表明父级控制状态已齐。`fiq_return` 在 `mret` 冲刷握手时生效。IFU 使用子级当前 `mepc` 跳回父级，CSR 在同一时钟沿恢复父级快照，FIC 回到父级编号。
4. 返回目标取指和 GPR 恢复并行。`fiq_return` 改变控制流，`cse_pop_done` 释放物理帧。两者之间不会再次接纳中断。空位图时两者可同拍。

### 3.3 发射、寄存器端口与取指

| CSE 阶段 | DISP 行为 | 寄存器和取指通路 |
|---|---|---|
| IDLE | 沿用原发射条件 | 正常读写 |
| SAVE、SAVE_CSR | 全部暂停，包含已取到的第一条 ISR 指令 | 第二读口交给 CSE，第一读口和 x1 仍可供预测使用 |
| PRE_CSR、WAIT_RET | 只维持引发返回的原 `mret` 有效，等 Branchslv 允许提交 | 读回父级 CSR 到暂存，禁止新抢占 |
| RESTORE | 全部暂停，包含返回目标处的第一条指令 | 成功响应复用正常写口。IFU 暂停 JALR 预测 |
| FAULT | 停止发射，等待复位 | 不再产生新搬运 |

[DISP](../rtl/e203/core/e203_exu_disp.v) 在 `disp_condition` 中加入 `~cse_stall`，同步抑制 `disp_i_ready` 和 `disp_o_alu_valid`。原 OITF、WFI 和数据依赖判断仍然生效。最后一个成功响应到来时本拍仍处于搬运状态，下一拍才可发射。最外层显式空位图不经过搬运状态。

[EXU](../rtl/e203/core/e203_exu.v) 使用 `rf_read2_idx` 在正常 rs2 与 `cse_rf_ridx` 之间选择，保存数据由 `rf_rs2` 返回。恢复时 `cse_rf_we` 选中 CSE 的写地址和数据。进入及有效返回时均已排空 OITF，搬运阶段不发射普通指令，前台与硬件恢复互斥。RegFile 与公共版相同，使用原来的两读一写端口。

IFU 的 JALR 在进入 DISP 前就可能读取 x1 或其他 rs1。因此 EXU 输出单比特 `cse_ifu_wait = cse_restoring`，IFetch 将该阶段的 JALR 等待合入 `bpu_wait`。其余指令仍允许取到 IR，原有冲刷优先级保持不变。该策略也会让无需保护的 JALR 基址等到整帧恢复完成。

### 3.4 总线、时钟与错误

- 复用 `sirv_gnrl_icb_arbt`，优先级为 LSU、CSE、外部 ICB。通过原仲裁器的主设备编号 FIFO 分发响应。CSE 先对完整 INSP 做范围检查，再用 DTCM 局部 16 位字节地址，写掩码为 `0xF`。
- CSE 最多一笔未完成传输。命令握手只锁定归属，响应成功才推进游标、进度和写回。允许成功响应和下一命令同拍。命令受阻时保持地址和数据。`rsp_ready` 由已登记的阶段与 `pending_r` 决定，不依赖下一条命令的 ready。
- `exu_active` 包含 `cse_busy`。`dtcm_active` 包含 CSE 命令及原 SRAM 控制器活动。FIC 和 EIVT 沿用常开时钟。进入前保留原 OITF、AMO、调试和冲刷检查，搬运过程中延迟新 FIQ、普通 IRQ 和异步调试进入。
- 同一字出现一次错误时原址重试，连续第二次错误或非法返回帧进入 FAULT。`cse_fault` 单独阻止发射和接纳，直至复位。没有总线超时或故障回滚。复位清控制状态和表初始化位，不擦除 SRAM，启动软件须重新配置表。

## 4. 端口与模块对照

### 4.1 CSE 完整端口

方向以 [e203_cse.v](../rtl/e203/core/e203_cse.v) 为准。同组端口位宽按列出的先后顺序给出，单一位宽适用于组内全部端口。

| 端口 | 方向 | 位宽 | 连接和用途 |
|---|---|---|---|
| `clk`、`rst_n` | 入 | 1 | EXU 时钟和低有效复位 |
| `fiq_enter`、`fiq_return_req`、`fiq_return` | 入 | 1 | Commit 发出的进入、有效返回请求、正式返回 |
| `ivt_rsp_mask` | 入 | 32 | IVT_CTRL 同次查询的 GPR 位图 |
| `cse_can_enter`、`cse_return_ready` | 出 | 1 | Commit 检查新层许可和返回控制状态 |
| `cse_nested` | 出 | 1 | EXU 判断返回时是否复原父级 CSR |
| `cse_busy`、`cse_saving`、`cse_restoring` | 出 | 1 | EXU 和 DISP 的阶段控制，busy 同时参与时钟和接纳控制 |
| `cse_save_done`、`cse_pop_done` | 出 | 1 | 保存完成、帧释放脉冲，接到 EXU 供观察 |
| `cse_fault` | 出 | 1 | Commit、DISP 停止继续执行 |
| `csr_insp` | 入 | 32 | CSR 当前硬件栈顶 |
| `cse_insp_we`、`cse_insp_wdata` | 出 | 1、32 | CSR 硬件更新栈顶 |
| `cse_rf_ridx` | 出 | 5 | RegFile 待保存寄存器号 |
| `cse_rf_rdata` | 入 | 32 | RegFile 第二读口的旧值 |
| `cse_rf_widx`、`cse_rf_we` | 出 | 5、1 | RegFile 恢复目标和写使能 |
| `cse_csr_idx`、`cse_csr_we` | 出 | 2、1 | CSR 暂存槽编号和预读写使能 |
| `cse_csr_rdata` | 入 | 32 | CSR 提供父级旧值 |
| `cse_restore_data` | 出 | 32 | RegFile 或 CSR 暂存的恢复写数据 |
| `cse2dtcm_icb_cmd_valid`、`cse2dtcm_icb_cmd_read` | 出 | 1 | DTCM 仲裁器命令有效和读方向 |
| `cse2dtcm_icb_cmd_ready` | 入 | 1 | DTCM 命令就绪 |
| `cse2dtcm_icb_cmd_addr`、`cse2dtcm_icb_cmd_wdata`、`cse2dtcm_icb_cmd_wmask` | 出 | 16、32、4 | 局部字节地址、写数据、字节使能 |
| `cse2dtcm_icb_rsp_valid`、`cse2dtcm_icb_rsp_err`、`cse2dtcm_icb_rsp_rdata` | 入 | 1、1、32 | DTCM 本端响应及其错误和数据 |
| `cse2dtcm_icb_rsp_ready` | 出 | 1 | CSE 已有待收响应 |

### 4.2 发射控制和跨层信号

| 信号 | 位宽 | 来源 → 接收端 | 用途 |
|---|---|---|---|
| `cse_busy`、`cse_saving`、`cse_restoring`、`cse_fault` | 各 1 | CSE → DISP | 阶段及故障控制 |
| `cse_stall` | 1 | DISP 内部 | 对整帧暂停发射和接收 |
| `rf_read2_idx` | 5 | EXU → RegFile | 第二读口选择前台或 CSE |
| `rf_write_en`、`rf_write_idx`、`rf_write_data` | 1、5、32 | EXU → RegFile | 前台和恢复共用的写口 |
| `periph_irq`、`fiq_sel` | 16 | 子系统 → EXU、CSR → 子系统和 EXU | 原外设请求和选路反馈 |
| `fiq_sel_lock` | 16 | EXU → CSR | 逐位禁止不安全的换路 |
| `rd_cmd_addr`、`rd_rsp_rdata` | 7、64 | IVT_CTRL ↔ IVT_SRAM | 8 字节行偏移和完整表项 |
| `cse_ifu_wait` | 1 | EXU → IFU → IFetch | 防止 JALR 使用未恢复基址 |
| `cse_csr_save`、`cse_csr_restore` | 1 | EXU → CSR | 捕获和原子恢复父级控制状态 |
| `cse_hold_mret` | 1 | Commit → Branchslv | 父级 CSR 预读期间阻止返回握手 |
| `cse_lock` | 1 | Commit → EXCP | 搬运或故障时阻止异步进入 |

### 4.3 与带 EIA 版本的差异

- 删除 `e203_eia.v` 和 `e203_core.core` 中的相应文件项。在 `e203_defines.v` 与 `e203_exu_csr.v` 中删除控制 CSR 的定义、寄存器和读写逻辑。
- `e203_cse.v` 取消对外就绪位图。`e203_exu_disp.v` 使用整帧停顿条件。`e203_exu_commit.v` 仅更新嵌套条件注释，原有接纳和返回事件不变。
- `e203_exu_regfile.v` 恢复公共版的原端口和实现。`e203_exu.v` 加入读写选择器，去除并行写通路。`e203_core.v`、`e203_ifu.v` 和 `e203_ifu_ifetch.v` 将 JALR 等待从逐寄存器改为整帧。
- `vsim/vcs_eia.S` 由 `vsim/vcs_base.S` 替代。`vcs_nested.S` 去掉原控制 CSR 检查，`uart1_fiq.S` 更新注释。新增 `vcs_jalr.S` 验证返回首条间接跳转。其余两份汇编用例沿用原代码。

### 4.4 相对公共快速中断版的模块清单

原文件中的改动用 `VCS MODIFICATION BEGIN` 和 `VCS MODIFICATION END` 标记，公共版本的 `FIQ MODIFICATION` 标记保留。下表无目录前缀的文件位于 `rtl/e203/core/`。

| 文件 | 变更目的 |
|---|---|
| [e203_cse.v](../rtl/e203/core/e203_cse.v) | 新增。按位图分配、保存、反向恢复、重试和释放栈帧 |
| `config.v` | 更新 EIVT 地址范围说明，沿用原基址 |
| `e203_defines.v` | 定义 CSR、四层上限、保留区及容量约束 |
| `e203_biu.v` | 数据访问精确译码 128 字节 |
| `e203_ivt_sram.v` | 原 SRAM 扩到 16×64，区分两个字的初始化、字节掩码和响应半行 |
| `e203_ivt_ctrl.v` | 查询偏移改为 8 倍 ID，旁路缓冲扩宽，输出位图 |
| `e203_cpu_top.v` | CPU 顶层接入片上外设源和选路反馈 |
| `e203_cpu.v` | 透传选路，连接 Core 和 DTCM 控制器的 CSE 专用 ICB |
| `e203_core.v` | 连接新向量位宽、EXU、IFU 等待位、选路和 CSE 总线 |
| `e203_exu.v` | 例化 CSE，连接单组 RF、CSR、Commit、DISP，处理脉冲保持、选路锁和时钟活动 |
| `e203_exu_csr.v` | 新增 INSP、FIQ_SEL 和四个父级控制状态暂存槽，接入嵌套恢复 |
| `e203_exu_regfile.v` | 沿用公共版的两读一写结构，由 EXU 复用端口 |
| `e203_exu_disp.v` | 将整帧停顿加入统一派遣条件 |
| `e203_exu_commit.v` | 控制嵌套许可、返回等待和异步入口锁定 |
| `e203_exu_branchslv.v` | 仅对需要等待的 FIQ 返回抑制冲刷握手 |
| `e203_exu_excp.v` | 现场搬运期间延迟中断和异步 Debug 请求，保留 WFI 唤醒 |
| `e203_ifu.v` | 传递单比特整帧恢复信号 |
| `e203_ifu_ifetch.v` | JALR 预测等待与原 BPU 等待合并 |
| `e203_dtcm_ctrl.v` | 原仲裁器加入 CSE 请求和响应，保留 LSU、外部访问和时钟活动 |
| `rtl/e203/subsys/e203_subsys_main.v` | 连接 CPU 与子系统的 16 路原外设请求和选路反馈 |
| `rtl/e203/subsys/e203_subsys_plic.v` | 导出原外设源，向 PLIC 屏蔽改接 FIC 的输入 |
| `e203_core.core` | 加入 CSE 的 RTL 文件 |
| `tb/tb_top.v` | 原悬空的独立快速中断输入接可驱动的 16 位测试信号，初值为零。外设测试无需强制内部信号 |

`e203_fic.v` 沿用公共版的仲裁、查询取消和父级管理。`e203_irq_sync.v` 的独立引脚同步器、`e203_clk_ctrl.v` 的门控结构、原始译码器和工具链均沿用现有实现。

## 5. 两个具体例子

### 5.1 独立引脚 INT5，保存期间又来 INT2

补充的引脚测试在 WFI 后拉高独立 INT5，INT5 开始保存后撤销 INT5 并拉高 INT2。该测试使用临时驱动，下面给出实际触发顺序。仓库内可以直接运行的外设用例见下一节。

1. `FIQ_SEL=0`，`IER=0x24`。INT5 的 PC 和位图分别写在 `0x10050028`、`0x1005002C`，位图全选。INT2 的地址为 `0x10050010` 和 `0x10050014`，保护位图显式写 0。
2. `fic_irq_a[5]` 经独立同步器送到 FIC，唤醒 WFI。FIC 确认使能、优先级和 Core 许可，锁定 ID 5。查表期间若请求撤销或更高优先级获胜，消费旧响应并重新仲裁，不建立错误帧。
3. EIVT 同拍交付入口和位图。OITF 空、有效 PC、冲刷被接受且 FIQ 获胜后，`fiq_enter` 有效。`mepc` 保存被打断的 PC，`mcause=0x80000015`，`CUR=0x15`，MIE 清零。IFU 转向 ISR，CSE 建立第 1 层。
4. INSP 从 `0x9000F000` 移到 `0x9000EF84`。x1 写 `0x9000EFFC`，x2 写 `0x9000EFF8`，直到 x31 写 `0x9000EF84`。INT5 的首条指令写 x31，DISP 等待整帧保存完成。此时 INT2 已有请求。
5. INT5 显式重开 MIE，INT2 抢占成立。CSE 捕获父级四个旧 CSR，INSP 移到 `0x9000EF74`。子级不写 GPR，仍须保存父级 mepc、mstatus、mcause、mtval。
6. INT2 的 `mret` 先预读四个 CSR，使用当前 mepc 转回 INT5 并恢复父级 CSR 和编号。这层没有 GPR，同拍释放。INT5 再执行 `mret`，IFU 返回主程序，CSE 从 x31 恢复到 x1。最后 INSP 回到 `0x9000F000`。两层合计写 35 字、读 35 字。

### 5.2 仓库中的四层外设用例

[vcs_nested.S](../vsim/vcs_nested.S) 使用两路 GPIO 和三路 UART。每次实际进入后检查 CUR、mcause 和 INSP。各父级还检查返回后的 mepc、mstatus、mtval 和部分 GPR。

| 接纳顺序 | 源 | 同时活动层数 | 位图 | GPR + 父级 CSR 字数 | 新 INSP |
|---|---|---|---|---|---|
| 1 | GPIOB / INT15 | 1 | `0x800007E6` | 9 + 0 | `0x9000EFDC` |
| 2 | GPIOA / INT14 | 2 | `0x800007E4` | 8 + 4 | `0x9000EFAC` |
| 3 | UART2 / INT4 | 3 | `0x800007E0` | 7 + 4 | `0x9000EF80` |
| 4 | UART1 / INT3 | 4 | `0x800001E4` | 6 + 4 | `0x9000EF58` |
| 5 | UART0 / INT2 | 4 | `0x00000660` | 4 + 4 | `0x9000EF60` |

INT2 在 INT3 运行期间到达。此时能读到请求位，但不允许形成第五层。等 INT3 返回 INT4、原第四层完全释放后，INT2 才能建立新的第四层。五次服务合计写入和读回各 50 个字。

## 6. 验证记录与边界

### 6.1 同一镜像的仿真对比

按 [运行说明](E203_UART1_FIQ.md) 编译六份 `.S`。每个用例只生成一次 `.verilog` 镜像，分别加载到本版与改动前的带 EIA 版本。两个版本均使用各自的复位默认值，测试代码均不访问 `0x7C6`。下表为 VCS 的 `tb_top` 整段程序周期，含启动、等待、ISR、自检和结束开销。两版的六个用例均为 `TEST_PASS`，最后 x3 为 1。

| 用例 | 本版 EIVT + CSE | 上版 EIVT + CSE + EIA | 本版多用周期 | 本版栈写 / 读字数 |
|---|---:|---:|---:|---:|
| `uart1_fiq` | 4508 | 4504 | 4 | 6 / 6 |
| `uart1_route` | 4648 | 4646 | 2 | 4 / 4 |
| `vcs_base` | 4695 | 4670 | 25 | 31 / 31 |
| `vcs_jalr` | 4677 | 4664 | 13 | 62 / 62 |
| `vcs_nested` | 5092 | 5071 | 21 | 50 / 50 |
| `vcs_empty` | 4478 | 4478 | 0 | 0 / 0 |

[全寄存器用例](../vsim/vcs_base.S) 的时钟周期为 4 ns。以下从对应信号开始有效量到 `nonflush_cmt_ena` 首次有效且 `i_pc` 等于表中目标的时刻。保存和恢复的最后成功响应分别对应 `cse_save_done` 和 `cse_pop_done`。

| 区间 | 本版 | 上版开启 EIA |
|---|---|---|
| `fiq_enter` 到 ISR 第一条普通提交，PC `0x80000330` | 17839 → 17971 ns，33 拍 | 17839 → 17851 ns，3 拍 |
| `fiq_return` 到返回点第一条普通提交，PC `0x800001E4` | 18239 → 18371 ns，33 拍 | 18187 → 18203 ns，4 拍 |

本版 `cse_save_done` 在 17967 ns 有效，`cse_pop_done` 在 18367 ns 有效。两处首条提交都在相应的最后一字成功响应之后一拍发生。带 EIA 版能提前提交部分指令，后面仍可能等待依赖，两个区间的差值不能直接相加为整段程序节省的周期。这里未测量外部引脚置位至接纳的延迟。

### 6.2 已完成检查

- Icarus 检查 CPU、SoC、FPGA 配置和 `tb_top` 的编译与例化，CPU 另通过 Verilog-2005 模式检查。VCS 在隔离的 `vsim` 目录用 `make install`、`make compile SIM=vcs` 和 `make run_test` 运行用例。
- Vivado 在 mcu200t 的 `system` 顶层执行 `synth_design -rtl`。展开确认 CSE、RegFile、FIC、独立同步器、向量控制器、向量 SRAM 和 DTCM 仲裁器各一个，EIA 实例为零。119 条一般警告，0 条严重警告、0 个错误。
- 临时逐拍检查覆盖所有六个用例的进入和退出配对、逐字栈地址和数据、父级 CSR、写口选择、栈帧释放。保存和恢复期间未观察到普通派遣、前台写回或 OITF 分配。全寄存器用例中，两段各观察到 31 个已有有效指令被阻塞的周期。
- [返回跳转用例](../vsim/vcs_jalr.S) 两次触发 UART1。ISR 把 x1、x5 改为失败入口，专门令 `mepc` 指向 `jalr zero, 0(ra)` 和 `c.jr t0`。观察到两种基址各有 32 拍预测等待，并都跳到了恢复后的地址。ISR 的首条 `add` 同时检查第二读口归还。该用例有意修改返回 PC，正常断点由 `vcs_base` 另行验证。
- 额外使用临时驱动验证 WFI 后独立 INT5 引脚唤醒、保存期间出现 INT2、零位图子级的四个 CSR 保存恢复，以及 ISR 第一条直接为 `mret` 时的整帧等待。
- 原有 ISA 回归 `rv32ui-p-addi`、`rv32ui-p-lw`、`rv32ui-p-sw`、`rv32ui-p-jalr`、`rv32mi-p-csr`、`rv32mi-p-breakpoint`、`rv32mi-p-illegal` 和 `rv32ua-p-amoadd_w` 全部通过。

### 6.3 限制和待验证范围

- 当前配置为 RV32、32 个 GPR、64 KiB DTCM。保护位图由软件维护。普通异常嵌入 ISR 时沿用原普通陷入深度判断，软件仍须保护可能被普通异常覆盖的 CSR。
- 尚未完成布局布线、时序收敛或面积比较。后续比较两版面积时，差异同时包含 EIA 控制逻辑、RegFile 读写端口、CSR 和 IFU 等待通路。单独给旧版控制位写 0 无法反映这些硬件差异。
- 进一步验证可覆盖 Debug、AMO 与长指令边界，多主设备持续争用 DTCM、搬运期间错误重试、复位、EIVT 部分写与并发查表。当前定向测试未覆盖全部组合，也未开展形式化无死锁证明。
