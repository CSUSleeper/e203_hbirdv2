# 方案三 · 双 RegFile 与后台硬件压栈

当前实现建立在[公共向量快速中断](E203_FIQ.md)上。用两组原版寄存器堆执行前台指令，同时把被打断的一组写入 DTCM。**进入后 ISR 可以立即使用新组，返回时只读回已被复用的现场。** 最多同时四层 FIQ，含最外层，最多连续抢占三次。

[仿真与波形操作](E203_UART1_FIQ.md) · [控制器 RTL](../rtl/e203/core/e203_hs_ctrl.v) · [EXU 接线](../rtl/e203/core/e203_exu.v) · [CSR 实现](../rtl/e203/core/e203_exu_csr.v)

## 1. 硬件连接

绿色为方案三新增，蓝色为修改，灰色为复用。图中 RF0、RF1 是同一份 `e203_exu_regfile.v` 的两个实例。

```mermaid
flowchart TB
    EXT["独立 16 路输入"] --> SYNC["e203_irq_sync 同步器"]
    DEV["片上外设 / WDG 与 RTC 同步器"] --> ROUTE["e203_subsys_plic 与 EXU 选路"]
    SYNC --> ROUTE
    ROUTE -->|periph_irq 与 fic_irq_mux| FIC["原 FIC"]
    ROUTE -->|plic_irq| PLIC["原 PLIC"]
    FIC -->|fiq / fiq_id| IVT["原 IVT_CTRL / IVT_SRAM"]
    FIC -->|fiq_entry_valid| CMT["Commit / EXCP / Branchslv"]
    IVT -->|ivt_rsp_pc| CMT
    PLIC --> CMT
    CMT -->|pipe_flush 与 PC| IFU["原 IFU"]
    CMT -->|允许嵌套、接纳、返回| FIC
    CMT -->|fiq_enter / fiq_return_req / fiq_return| HS["e203_hs_ctrl"]
    HS -->|hs_can_push / hs_return_ready / hs_pop_busy| CMT
    HS -->|hs_fault| DSP["DISP"]
    DSP --> PIPE["执行与写回"]
    PIPE <-->|前台 2R1W| MUX["EXU 端口选择"]
    MUX -->|当前组 x1 / rs1| IFU
    HS -->|bank_sel| MUX
    HS <-->|后台 rs2 和写口| MUX
    MUX <--> R0["RF0"]
    MUX <--> R1["RF1"]
    CMT <-->|当前 EPC / 陷入与返回| CSR["CSR 与父级快照"]
    CSR -->|fiq_sel| ROUTE
    HS <-->|INSP / hs_csr_*| CSR
    HS <-->|hs2dtcm_icb_*| ARB["e203_dtcm_ctrl 内原仲裁器扩口"]
    LSU["原 LSU"] <--> ARB
    DBG["原外部 DTCM 端口"] <--> ARB
    ARB <--> RAM["原 DTCM SRAM"]
    classDef added fill:#d9f7df,stroke:#277940,color:#123
    classDef changed fill:#dbeeff,stroke:#306da8,color:#123
    classDef base fill:#eeeeee,stroke:#777,color:#123
    class HS,R1 added
    class MUX,CSR,DSP,CMT,ARB,ROUTE changed
    class EXT,SYNC,DEV,FIC,IVT,PLIC,IFU,PIPE,R0,LSU,DBG,RAM base
```

`depth_r` 只在正式接纳或返回时更新，`bank_sel = depth_r[0]`。深度 0、1、2、3、4 依次选 RF0、RF1、RF0、RF1、RF0。前台组的 rs1、rs2、写回和 IFU 的 x1、rs1 始终同组。后台压栈用另一组的 rs2，出栈用另一组的写口。原 RegFile 内部和 x0 逻辑都保留。

### 为什么一个有效位就够

`parent_live_r` 表示当前另一组是否还持有直接父级完整现场。每次进入，刚停止执行的组成为直接父级，位置 1。每次返回，刚退出的子级留在另一组，位置 0。此后若继续返回，更早的现场须从栈中恢复。若此时再次抢占，会重新保存当前组，置 1 的条件再次成立。判断依据是组的归属，组一旦被子级使用，即使子级未改写全部寄存器也按失效处理。严格后进先出、固定两组和压栈未完禁止抢占共同保证这一规则成立。

| 动作 | 前台 | 另一组 | 返回依据 |
|---|---|---|---|
| 主程序 | RF0 | RF1 空闲 | 无活动帧 |
| A 进入 | RF1 执行 A | RF0 保存主程序，后台写第一帧 | 此时直接返回可切回 RF0 |
| B 抢占 A | RF0 执行 B | RF1 保存 A，后台写第二帧 | 主程序原组已复用 |
| B 返回 A | RF1 继续 A | RF0 留下 B | 直接切回，恢复 A 的 CSR 快照 |
| A 返回主程序 | RF0 继续主程序 | RF1 留下 A | 先读第一帧到 RF0，再切回 |

## 2. 软件接口和地址规划

| 地址 | 接口 | 读写与复位 |
|---|---|---|
| `0x7C0` | IER | 低 16 位读写，复位 0。每位使能对应 FIC 源 |
| `0x7C1` | INT_REQ | 低 16 位只读，采样选路后的请求，含被屏蔽电平 |
| `0x7C2` | CUR | 位 4 表示正在服务，位 3..0 为当前编号，空闲为 0 |
| `0x7C3` | ERR | 低 16 位为错误向量隔离位。关对应 IER、修复向量后再使能 |
| `0x7C4` | INSP | 32 位中断栈指针，复位 `0x9000F000`，与 x2 独立 |
| `0x7C5` | FIQ_SEL | 低 16 位读写，复位 0，逐位选择外设去向 |
| `0x10050000`～`0x1005003F` | IVT | 16 个 32 位入口绝对地址，槽 i 地址为基址加 `4 × i`，使用前先配置 |
| `0x9000EC00`～`0x9000EFFF` | 硬件中断栈 | 当前 64 KiB DTCM 内预留 1 KiB。最高 4 KiB 留给其他用途 |

`FIQ_SEL[i]=0` 时片上外设继续接入 PLIC ID `i+1`，FIC INTi 接收 `fic_irq_a[i]` 经独立同步器后的电平。置 1 时片上外设送入 FIC，对应 PLIC 输入被屏蔽，同编号独立引脚被隔离。原 CLINT 通路不经过选路。UART1 的 PLIC 编号为 4，FIC 编号为 3。

| i | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 |
|---|---|---|---|---|---|---|---|---|
| 来源 | WDG | RTC | UART0 | UART1 | UART2 | QSPI0 | QSPI1 | QSPI2 |
| i | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 |
| 来源 | PWM0 | PWM1 | PWM2 | PWM3 | I2C0 | I2C1 | GPIOA | GPIOB |

WDG 和 RTC 复用原子系统同步器。对已选中且已使能的 PWM，常开时钟域中的 `pwm_pending_r` 保持脉冲直到接纳或屏蔽，多次脉冲可合并。其他电平源由外设撤销。FIC 忙或处于服务中时锁住全部路由，外设、独立输入或采样请求为高时锁住对应位。软件应先撤销旧请求，处理完旧的 PLIC pending/claim，空闲时换路并读回确认。路由不会清除 PLIC 内部已记录的请求。

```asm
    csrci mstatus, 8
    li t0, 0x9000f000
    csrw 0x7c4, t0             /* 默认值可省略 */
    li t0, 0x10050000
    la t1, uart1_isr
    sw t1, 12(t0)
    fence iorw, iorw
    csrsi 0x7c5, 8             /* 路由 UART1 */
    csrsi 0x7c0, 8             /* 使能 INT3 */
    csrsi mstatus, 8
```

开启嵌套需要在 ISR 中按需再次执行 `csrsi mstatus, 8`。可用 `csrci mstatus, 8` 保护临界段。当前实现只接受严格更高优先级，即编号更小的请求。中断进入时硬件清 MIE，ISR 不重开时自然禁止抢占。

## 3. 栈帧及 CSR 保护

`E203_HS_REG_COUNT` 当前为 31，涵盖 x1～x31，包括 x2。数量宏描述从 x1 开始的连续区间。若缩减，软件必须保证未保护寄存器不被破坏。`E203_HS_MAX_DEPTH` 当前为 4。软件只可在 FIQ 空闲时将 INSP 写成四字节对齐、能放下第一帧的地址，合法范围为 `0x9000EC7C`～`0x9000F000`。保留完整四层容量至少需要 `0x9000EE20`。不合法的写入维持原值，硬件更新优先。深度到顶或余量不够就停止接纳，不截断回绕，不自动产生新的异常。

设进入前栈顶为 H，分配后为 B。进入当拍令 INSP = B，返回正式生效时恢复 H。压栈按槽号递增，单槽地址为 `H − 4 × 槽号`。实际出栈从 B 向上读，顺序与压栈相反。直接切回也完整释放本帧。

```text
高地址   进入前 H（不包含）
         H -   4   x1       ← 第一笔写
         H -   8   x2 / sp
          ...
         H - 124   x31      ← 第一层帧底
         H - 128   mepc     ┐
         H - 132   mstatus  │ 第 2～4 层额外的父级 CSR
         H - 136   mcause   │
低地址   H - 140   mtval    ┘ 嵌套帧底，出栈第一笔读
```

| 层 | 保存对象 | 本帧字节数 | 默认 INSP 变化 |
|---|---|---:|---|
| 1 | 主程序 GPR | 124 | `0x9000F000 → 0x9000EF84` |
| 2 | 第一层 GPR 与 CSR | 140 | `0x9000EF84 → 0x9000EEF8` |
| 3 | 第二层 GPR 与 CSR | 140 | `0x9000EEF8 → 0x9000EE6C` |
| 4 | 第三层 GPR 与 CSR | 140 | `0x9000EE6C → 0x9000EDE0` |

四层共 `124 + 3 × 140 = 544` 字节。下表偏移以本帧 B 为基准。

| 槽号 | 内容 | 第一层偏移 | 嵌套偏移 |
|---:|---|---:|---:|
| 1 | x1 | `0x78` | `0x88` |
| 2 | x2 | `0x74` | `0x84` |
| 3 | x3 | `0x70` | `0x80` |
| 4 | x4 | `0x6C` | `0x7C` |
| 5 | x5 | `0x68` | `0x78` |
| 6 | x6 | `0x64` | `0x74` |
| 7 | x7 | `0x60` | `0x70` |
| 8 | x8 | `0x5C` | `0x6C` |
| 9 | x9 | `0x58` | `0x68` |
| 10 | x10 | `0x54` | `0x64` |
| 11 | x11 | `0x50` | `0x60` |
| 12 | x12 | `0x4C` | `0x5C` |
| 13 | x13 | `0x48` | `0x58` |
| 14 | x14 | `0x44` | `0x54` |
| 15 | x15 | `0x40` | `0x50` |
| 16 | x16 | `0x3C` | `0x4C` |
| 17 | x17 | `0x38` | `0x48` |
| 18 | x18 | `0x34` | `0x44` |
| 19 | x19 | `0x30` | `0x40` |
| 20 | x20 | `0x2C` | `0x3C` |
| 21 | x21 | `0x28` | `0x38` |
| 22 | x22 | `0x24` | `0x34` |
| 23 | x23 | `0x20` | `0x30` |
| 24 | x24 | `0x1C` | `0x2C` |
| 25 | x25 | `0x18` | `0x28` |
| 26 | x26 | `0x14` | `0x24` |
| 27 | x27 | `0x10` | `0x20` |
| 28 | x28 | `0x0C` | `0x1C` |
| 29 | x29 | `0x08` | `0x18` |
| 30 | x30 | `0x04` | `0x14` |
| 31 | x31 | `0x00` | `0x10` |
| 32 | mepc | — | `0x0C` |
| 33 | mstatus | — | `0x08` |
| 34 | mcause | — | `0x04` |
| 35 | mtval | — | `0x00` |

最外层仍由原始陷入逻辑保存被打断的 PC 和 MIE。嵌套进入时，`hs_csr_save = fiq_enter && fiq_active` 在同一上升沿把父级旧 CSR 采样到 `saved_epc/status/cause/tval`，架构 CSR 同时更新为子级状态。后台读取快照，所以子级改写 CSR 不会污染父级。若需要出栈，先重装快照。`hs_csr_restore = fiq_return && hs_has_parent` 生效的那个上升沿，IFU 接受的目标仍为子级当前 `mepc`，随后架构 CSR 恢复父级值。`mstatus` 恢复本配置实现的 MIE、MPIE，`mtval` 对应源文件中的 `csr_mbadaddr`。最外层返回沿用原 `mret` 行为。`mscratch`、`mie`、IER 等仍为共享状态。

## 4. HS_CTRL 端口和状态机

信号方向相对于 `e203_hs_ctrl`。同一行列出多根信号时，位宽按每根计算。

| 端口 | 方向 | 位宽 | 连接与作用 |
|---|---|---:|---|
| `clk`、`rst_n` | 入 | 1 | EXU 门控时钟、低有效复位 |
| `fiq_enter` | 入 | 1 | Commit 正式接纳，切组并分配 |
| `fiq_return_req` | 入 | 1 | 当前 FIQ 有效 mret，请求恢复，可以保持多拍 |
| `fiq_return` | 入 | 1 | Commit 正式返回，切组并释放 |
| `bank_sel` | 出 | 1 | EXU 的前台寄存器组选择 |
| `hs_can_push` | 出 | 1 | Commit 可开放下一次接纳 |
| `hs_has_parent` | 出 | 1 | 当前深度大于 1，返回需还原 CSR |
| `hs_return_ready` | 出 | 1 | Commit 允许当前 FIQ 的 mret 握手 |
| `hs_busy` | 出 | 1 | 保持 EXU 工作时钟 |
| `hs_push_busy`、`hs_push_done` | 出 | 1 | EXU 观察保存状态、最后一次成功写响应 |
| `hs_pop_busy`、`hs_pop_done` | 出 | 1 | 恢复至提交期间锁住调试进入，读完后指示等待提交 |
| `hs_fault` | 出 | 1 | DISP 停止发射，Commit 锁住调试进入 |
| `csr_insp` | 入 | 32 | CSR 当前指针 |
| `hs_insp_we` | 出 | 1 | CSR 更新使能 |
| `hs_insp_wdata` | 出 | 32 | 分配或释放后的值 |
| `hs_rf_idx` | 出 | 5 | 后台组 rs2 读索引或恢复写索引 |
| `hs_rf_rdata` | 入 | 32 | 后台 rs2 数据 |
| `hs_rf_we` | 出 | 1 | 成功读回应写 GPR |
| `hs_rf_wdata` | 出 | 32 | 后台组恢复数据 |
| `hs_csr_idx` | 出 | 2 | 选择四个父级快照槽 |
| `hs_csr_rdata` | 入 | 32 | 读父级快照 |
| `hs_csr_we` | 出 | 1 | 读回成功写快照，数据由 EXU 直连 ICB 响应 |
| `hs2dtcm_icb_cmd_valid` | 出 | 1 | DTCM 请求有效 |
| `hs2dtcm_icb_cmd_ready` | 入 | 1 | 仲裁器可接收 |
| `hs2dtcm_icb_cmd_addr` | 出 | 16 | DTCM 局部字节地址 |
| `hs2dtcm_icb_cmd_read` | 出 | 1 | 读为 1，写为 0 |
| `hs2dtcm_icb_cmd_wdata` | 出 | 32 | 当前 GPR 或快照 |
| `hs2dtcm_icb_cmd_wmask` | 出 | 4 | 写 `0xF`，读 `0` |
| `hs2dtcm_icb_rsp_valid` | 入 | 1 | 本端口响应有效 |
| `hs2dtcm_icb_rsp_ready` | 出 | 1 | 等待响应时接收 |
| `hs2dtcm_icb_rsp_err` | 入 | 1 | 本字传输错误 |
| `hs2dtcm_icb_rsp_rdata` | 入 | 32 | 恢复读数据 |

```mermaid
stateDiagram-v2
    [*] --> IDLE
    IDLE --> PUSH: fiq_enter
    PUSH --> PUSH: 等仲裁或响应 / 下一字 / 首次出错重试
    PUSH --> IDLE: 最后一笔写成功
    IDLE --> IDLE: 父级有效且 fiq_return
    IDLE --> POP: fiq_return_req 且父级已被复用
    POP --> POP: 等仲裁或响应 / 下一字 / 首次出错重试
    POP --> RET: 最后一笔读成功
    RET --> IDLE: fiq_return
    IDLE --> FAULT: 返回指针非法
    PUSH --> FAULT: 同一字连续两次出错
    POP --> FAULT: 同一字连续两次出错
    FAULT --> IDLE: 复位
```

- `state_r[2:0]` 复位为 IDLE，PUSH、POP、RET、FAULT 编码分别为 1、2、3、4。`depth_r[2:0]`、`parent_live_r`、`count_r[5:0]`、`pending_r`、`retry_r` 均复位为零。任何状态复位均丢弃旧帧，复位后从 RF0 和默认 INSP 开始。
- `pending_r` 只跟踪一笔未完成命令。发出命令后等待对应的响应，只有 `rsp_valid && rsp_ready && !rsp_err` 才能推进。非最后一个字的成功响应可和下一命令同拍。此时保存数据使用下一命令序号，恢复写回使用旧响应序号。背压时该命令继续保持。
- 原 `sirv_gnrl_icb_arbt` 配置非零周期响应，响应 FIFO 记录主设备编号。固定优先级为 LSU、HS、外部访问。先以完整 32 位地址检查栈帧边界，再输出局部地址。连续 LSU 访问可能延长保存时间，固定优先级没有最坏等待上界。
- 进入和退出只由正式事件驱动。`hs_return_ready` 只依赖已经寄存的状态与指针，不依赖 `fiq_return`。`fiq_return_req` 独立于该 ready。Branchslv 同时阻止过早发出重定向与接收应答，DISP 不会在等待期间吞掉 mret。POP 写入后台组，RET 确保最后一个写回先于换组。
- FIC 和 PWM 保持逻辑使用 `clk_aon`。`hs_busy` 纳入 `exu_active`，HS 命令纳入 `dtcm_active`，后续由原 SRAM 控制器及门控延拍维持。即使 ISR 很短或出现 WFI，也能完成后台写响应。
- 同一字发生一次错误会在原地址重试。再失败就保留现有帧，禁止发射及新接纳，等待复位。错误响应不会写入恢复目标。没有总线超时或软件故障恢复指令。

## 5. INT5 抢占与返回实例

以独立引脚为例，配置 `FIQ_SEL[5]=0`、`IVT[5]` 地址 `0x10050014`、`IER[5]=1`、`MIE=1`。若改用片上 QSPI0，则设置 `FIQ_SEL[5]=1`。

1. `u_fic_irq_sync` 独立同步 INT5。FIC 采样电平、检查优先级并锁定编号，IVT_CTRL 获取入口。向量失效、撤销或被更高优先级取代时不切组。
2. EXCP 按原优先级检查长指令异常、调试、AMO、有效 PC 和 OITF。FIQ 在满足条件并完成冲刷握手时发出 `fiq_enter`。本拍更新 `mepc`、`mcause=0x80000015`、MPIE 和 MIE，IFU 重定向。深度到 1，前台为 RF1，INSP 到 `0x9000EF84`。
3. HS 依次从 RF0 读取 x1～x31，写到 `0x9000EFFC` 至 `0x9000EF84`。ISR 已能在 RF1 执行。若 INT5 撤销、没有抢占，最后一个写响应后该层 mret 可直接切回 RF0。
4. 若 ISR 已重开 MIE，压栈期间来的 INT2 需保持请求。第一帧写完，INT2 才能抢占。进入第二层时保存 INT5 的四个 CSR 快照，前台改为 RF0，HS 把 RF1 和快照写到第二帧。INSP 到 `0x9000EEF8`。
5. INT2 清源并执行 mret。DISP 先等 OITF 排空。若写传输未完，`fiq_return_req` 保持，待写完再提交。RF1 和快照仍有效，直接切回，INT2 的 mepc 指向被打断的 INT5 指令，父级恢复 `CUR=0x15`、原 mepc 和其他陷入 CSR。
6. INT5 自身的 mret 发现 RF0 已被 INT2 使用，先将第一帧按 x31～x1 读回 RF0。读完进入 RET，再次通过原冲刷握手返回主程序。INSP 回到 `0x9000F000`。普通异常或普通中断的 mret 不产生这组返回事件。

## 6. 修改范围

搜索 `HYBRID MODIFICATION BEGIN` 和 `HYBRID MODIFICATION END` 可以定位本版 RTL 改动。表中未注明目录的文件位于 `rtl/e203/core/`。

| 文件 | 变更与原因 |
|---|---|
| `e203_hs_ctrl.v`（新增） | 双组归属、深度、后台传输、选择性出栈、边界检查、重试与返回同步 |
| `e203_defines.v` | 集中定义 CSR 地址、栈边界、保存数量和最大层数 |
| `e203_cpu_top.v` | 引入同域外设和路由反馈，保留独立异步输入 |
| `e203_cpu.v` | 转接选路，连接 Core 和原 DTCM 控制器新增的 HS 端口 |
| `e203_core.v` | 将 EXU 的路由和 HS 专用 ICB 引出至 CPU |
| `e203_dtcm_ctrl.v` | 原仲裁器增加一个主端，保留 LSU 与原外部端口，补充门控活动信号 |
| `e203_exu.v` | 实例化 RF1 与 HS，选择前后台读写及 IFU 数据，连接 PWM 保持、路由保护、CSR 和提交级 |
| `e203_exu_csr.v` | 新增 INSP、FIQ_SEL、父级快照，给嵌套返回恢复值优先权 |
| `e203_exu_commit.v` | 使用栈可用性与 MIE 允许抢占，区分 mret 请求和生效 |
| `e203_exu_branchslv.v` | 在现场尚未准备好时同时阻止快速返回的冲刷和握手 |
| `e203_exu_excp.v` | 恢复到提交期间阻止调试进入，避免半恢复状态被打断 |
| `e203_exu_disp.v` | 复用 FIQ mret 的 OITF 排空条件，增加不可恢复故障停发 |
| `rtl/e203/subsys/e203_subsys_main.v` | 连接 CPU 与外设选路 |
| `rtl/e203/subsys/e203_subsys_plic.v` | 复用原中断编号和 WDG/RTC 同步器，逐位屏蔽转给 FIC 的外设 |
| `e203_core.core` | 加入 HS 源文件 |
| `tb/tb_top.v` | 独立异步引脚默认低电平，结束检查跟随当前寄存器组 |

公共 FIC、IVT_CTRL、IVT_SRAM、独立同步器、原 RegFile、IFU、乘除法、原 PLIC 内核和 CLINT 源文件保持原样。三个汇编用例和操作说明见[运行指南](E203_UART1_FIQ.md)。

## 7. 验证记录与边界

| 检查 | 本次结果 |
|---|---|
| VCS 原 Makefile | 在隔离构建目录运行 `make install`、`make compile SIM=vcs` 以及三次 `make run_test`。三个汇编用例均为 `TEST_PASS`，最终 x3 为 1 |
| Icarus 例化 | CPU 顶层 Verilog-2005 检查通过。CPU、SoC、带 FPGA_SOURCE 的 SoC 和 tb_top 的 SystemVerilog 展开通过，Icarus 检查使用 `DISABLE_SV_ASSERTION` |
| Vivado 2019.1 | 生成 mcu200t 时钟 IP 并执行 `synth_design -rtl -top system`，验证 RF0、RF1、HS、DTCM 仲裁器、FIC、IVT_CTRL、IVT_SRAM 和同步器各一份。118 个警告，0 个严重警告，0 个错误。包含原有 IP 端口、外围器件和未使用信号警告 |
| 原有 ISA 用例 | VCS 运行 `rv32ui-p-addi`、`rv32ui-p-lw`、`rv32ui-p-sw`、`rv32mi-p-csr`、`rv32mi-p-breakpoint`、`rv32mi-p-illegal`、`rv32ua-p-amoadd_w`，全部通过 |
| 额外现场检查 | 临时 Icarus 监视器逐次比较进入前和返回后 x1～x31、父级四个 CSR 以及各写槽地址与内容。四层用例 5 次进入、5 次返回、2 次直接切回，171 次写、101 次读。UART1 单层 31 次写、0 次读 |
| 额外引脚与异常测试 | WFI 期间从独立 INT5 引脚唤醒，压栈中提出 INT2，短 ISR 提前请求返回，写 66 字、读 31 字。另测 ISR 中 JALR、软件保护陷入 CSR 的 ECALL 和普通 mret，未误退快速中断 |
| HS 单元定向检查 | 命令背压、延迟响应、首尾字错误重试、连续错误停机、非对齐与越界、最大深度、RET 等待、未完成时复位，均通过 |

额外激励和监视器只在临时目录使用。工程保留可直接运行的三个汇编用例。上述检查覆盖 RTL 行为和层次展开，未做全量 ISA 回归、形式证明、完整综合、布局布线、板上运行或三方案性能面积对比。

### 使用注意与后续验证

- 当前配置为 RV32、32 个整数寄存器、64 KiB DTCM。硬件只检查自己访问的帧地址。链接脚本、软件栈、堆、DMA 和调试写入都必须主动避开预留区。没有新增访问保护单元。
- 每层 ISR 都应先初始化用到的寄存器。新组可能有旧值，也可能尚未初始化。使用 C 函数前需单独建立该层可用的 sp、gp 等运行环境。硬件不提供多套软件栈。原 DTCM 仿真模型会把未初始化的 X 读成零，现场对比使用已知数据。
- 支持的是 FIQ 之间的嵌套。FIQ 内普通可屏蔽中断暂缓，普通同步异常仍共享当前机器态 CSR。普通陷入深度用于配对返回，若 ISR 主动触发普通异常，软件仍须保护可能被覆盖的陷入 CSR。普通中断不切组。
- 本轮检查了提交握手、串行约束和实测背压，未证明任意总线等待下一定取得进展。后续应重点压力测试持续 LSU 与外部 DTCM 争用、抢占恰遇 AMO 或长指令写回、调试请求与恢复同拍、复位跨时钟边界、PWM 连续脉冲、向量错误和各层随机组合。
