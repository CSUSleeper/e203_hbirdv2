# 方案三 · 从 UART1 跑到四层嵌套

三个用例均为单文件汇编，使用工程原有的 `tb/tb_top.v`、Makefile 和 Nuclei 工具链。在 SoC 里实际访问 GPIO 和 UART，通过外设自身产生中断。无需接外部串口、修改编译器或在波形里强制内部信号。

| 源文件 | 主要检查 | 通过时的现场传输 |
|---|---|---|
| [uart1_fiq.S](../vsim/uart1_fiq.S) | UART1 经 INT3 进入 RF1，写坏 RF1 的 s1，返回后 RF0 的 s1 仍为 `0x55` | 写 31 字，读 0 字 |
| [uart1_route.S](../vsim/uart1_route.S) | 同一个 UART1 连续走 PLIC → FIC → PLIC，普通中断执行 claim/complete，FIQ 服务中尝试换路会被拒绝 | 仅中间一次写 31 字，读 0 字 |
| [hybrid_nested.S](../vsim/hybrid_nested.S) | 两个 GPIO、三个 UART，实现四层嵌套及第五个请求延后接纳，检查 INSP、父级 CSR 与通用寄存器 | 共写 171 字，读 101 字，直接切回两次 |

## 1. 准备仿真目录

在能使用 VCS、Verdi 和 Nuclei GCC 的终端中执行。下文各段均从同一个 `vsim` 目录执行。

```bash
cd /home/ICer/ic_prjs/my_e203/vsim
command -v vcs verdi riscv-nuclei-elf-gcc riscv-nuclei-elf-objcopy riscv-nuclei-elf-objdump
```

本机交叉工具位于 `/home/ICer/Nuclei_Tools/gcc/bin`。如果终端找不到它们，执行 `export PATH="/home/ICer/Nuclei_Tools/gcc/bin:$PATH"`。

`make install` 会复制 RTL 与测试平台。若以前跑过其他版本，先保存想保留的波形和日志，再执行 `make clean` 清理旧的 `run/` 和 `install/`。首次运行可直接执行下面两行。更改 RTL 或测试平台后需重新安装并编译。

```bash
make install
make compile SIM=vcs
```

## 2. 编译并运行一个用例

以下命令默认跑 UART1 单层。换用例只需将第一行改成 `name=uart1_route` 或 `name=hybrid_nested`，再执行整段。只改汇编时可跳过第 1 节。

```bash
name=uart1_fiq
riscv-nuclei-elf-gcc -march=rv32imac -mabi=ilp32 -nostdlib \
  -Wl,-Ttext=0x80000000 -Wl,--no-relax "$name.S" -o "run/$name.elf"
riscv-nuclei-elf-objcopy -O verilog --change-addresses=-0x80000000 \
  "run/$name.elf" "run/$name.verilog"
riscv-nuclei-elf-objdump -d "run/$name.elf" > "run/$name.dump"
make run_test SIM=vcs TESTCASE="$PWD/run/$name" DUMPWAVE=1
grep -E 'TEST_PASS|TEST_FAIL|Time Out|Error|Fatal|final x3' "run/$name/$name.log"
```

程序链接到 ITCM 起点 `0x80000000`，转换时把地址移到从零开始的字节偏移。`TESTCASE` 使用绝对路径，末尾省略扩展名，测试平台自动追加 `.verilog`。同名用例再次运行时会重建 `run/$name/`。

通过标准为终端和日志中出现 `TEST_PASS`、最终 `x3 = 1`，同时没有断言报错或超时。`make` 的退出码本身不足以判断仿真结果。用例沿用 `tb_top` 的结束协议，在 `0x80000086` 循环，失败路径令 `gp = 3`。测试平台按 `bank_sel` 读取当前组的 `gp`。

## 3. 在 Verdi 看现场切换

```bash
verdi -ssf "run/$name/tb_top.fsdb" &
```

也可用原工程的 `make wave SIM=vcs TESTCASE="$PWD/run/$name"` 打开带源码的波形。反汇编在 `run/$name.dump`。展开层次

```text
tb_top.u_e203_soc_top.u_e203_subsys_top.u_e203_subsys_main
  u_e203_cpu_top.u_e203_cpu.u_e203_core.u_e203_exu
    u_e203_hs_ctrl
    u_e203_exu_csr
    u_e203_exu_regfile
    u_e203_exu_regfile_shadow
```

| 位置 | 建议加入波形的信号 |
|---|---|
| `u_e203_subsys_main` | `periph_irq[3]`、`fiq_sel[3]`、`u_e203_subsys_plic.plic_irq[3]`、`plic_ext_irq` |
| EXU | `fic_irq_mux`、`fiq`、`fiq_id`、`fiq_enter`、`fiq_current_id`、`fiq_active`、`fiq_return_req`、`fiq_return` |
| EXU | `bank_sel`、`i_pc`、`i_valid`、`i_ready`、`nonflush_cmt_ena`、`oitf_empty`、`csr_insp` |
| HS_CTRL | `state_r`、`depth_r`、`parent_live_r`、`direct`、`hs_can_push`、`hs_return_ready`、`hs_push_done`、`hs_pop_done`、`hs_fault` |
| HS_CTRL | `count_r`、`hs_rf_idx`、`hs_rf_we`、`hs_csr_we`、`hs2dtcm_icb_cmd_*`、`hs2dtcm_icb_rsp_*` |
| CSR | `csr_mepc`、`csr_mcause`、`csr_mstatus`、`csr_mbadaddr`、`saved_epc`、`saved_status` |
| RF0 / RF1 | 各组 `rf_r[9]`，即 `s1`。若未记录数组，可看两组的 `wbck_dest_*` 和 EXU 的 `rf_rs1`、`rf_rs2` |

### 单层波形怎么读

1. UART1 基址为 `0x10023000`。`IER` 有两处，UART1 的 `+4` 写 `2` 打开发送空中断，FIC 的 `0x7C0` 置第 3 位使能 INT3。向量槽地址为 `0x1005000C`。
2. 先看 `fiq_enter`，再看 `bank_sel` 从 0 到 1、`csr_insp` 从 `0x9000F000` 到 `0x9000EF84`。实际一次 VCS 波形中，17707 ns 出现进入请求，17711 ns 已在 RF1，17715 ns 的 `i_pc = 0x80000188` 已有 `nonflush_cmt_ena`，直到 17835 ns 才看到 `hs_push_done`。这说明 ISR 的执行和后台压栈重叠。时间仅对应本次构建。
3. ISR 关闭发送空中断并读 IIR。`mcause = 0x80000013`，`CUR = 0x13`。`mret` 使 `fiq_return` 生效，直接回 RF0。检查整个过程没有 `hs2dtcm_icb_cmd_read = 1` 的有效握手。

### 四层波形怎么读

`tb_top` 已把 GPIOA/B 输入接低。用例设置 GPIO 的低电平触发，关闭使能后读 INTSTATUS 清请求。进入序列为 INT15 → INT14 → INT4 → INT3。此时 INT2 也请求，`INT_REQ[2]` 置位，深度仍为 4。INT3 返回 INT4 后，INT2 才能进入第四层。INT3 与 INT2 返回均可直接切回。随后 INT4、INT14、INT15 分别读回 35、35、31 字。

`state_r` 的编码为 0 空闲、1 压栈、2 出栈、3 等待提交、4 故障。数传输次数请统计 `cmd_valid && cmd_ready`，数成功完成次数请统计 `rsp_valid && rsp_ready && !rsp_err`。`fiq_return_req` 可保持多拍，返回次数应统计 `fiq_return`。

## 4. 自己修改选路

```asm
    csrsi 0x7c5, 8       /* UART1 -> FIC INT3 */
    csrsi 0x7c0, 8       /* 允许 FIC INT3 */
    csrsi mstatus, 8     /* MIE */
    /* 关闭外设请求、完成本次返回，并等待通路空闲后换回 */
    csrci 0x7c5, 8       /* UART1 -> PLIC ID4 */
```

位号从 0 开始，`8` 是第 3 位掩码。大于 31 的掩码用 `li` 配合 `csrs` 或 `csrc`。选路前先写向量，切换前处理旧的 PLIC pending 和 claim。切换后读回 `0x7C5`，高电平、活动请求或服务中的保护可能让写入保持旧值。路由切回 PLIC 后，该编号的 FIC 输入重新来自独立引脚。若不使用引脚，可清掉对应的 FIC 使能。

完整的帧布局、时钟和异常条件见[方案三架构说明](E203_HYBRID.md)。
