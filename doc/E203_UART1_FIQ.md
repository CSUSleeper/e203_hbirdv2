# 用纯汇编跑 UART1 快速中断

从 [uart1_fiq.S](../vsim/uart1_fiq.S) 开始。该用例由 UART1 的发送保持寄存器空中断（THRE）触发，使用 SoC 内部真实外设、选路 CSR 和 EIVT。无需串口输入、C 库、SDK、新指令或额外的测试平台。机制细节见 [EIVT、CSE 和 EIA](E203_VCS.md)。

## 1. 编译 RTL

在已加载本机 VCS、Verdi 和 RISC-V 工具链的 Bash 终端中，从工程根目录执行。下文一直在 `vsim` 目录操作。

```bash
cd vsim
command -v vcs verdi riscv-nuclei-elf-gcc riscv-nuclei-elf-objcopy riscv-nuclei-elf-objdump
make install
make compile SIM=vcs
```

`make install` 会复制 RTL 和测试平台。换过版本或工具后，请先保留需要的日志和波形，再执行 `make clean`，然后重新安装、编译。清理会删除整个 `vsim/run` 和 `vsim/install`。目标名是 `compile`，`SIM=vcs` 使用小写。只改汇编时重跑第 2 步即可。

## 2. 编译一份 .S 并加载到 VCS

整段复制即可。切换用例只需改第一行，文件名不带扩展名。示例用一个子 shell 在工具失败时停止，不影响当前终端。

```bash
name=uart1_fiq
(
  set -e
  src=$name
  mode=1
  if [ "$name" = vcs_base ]; then
    src=vcs_eia
    mode=0
  fi
  riscv-nuclei-elf-gcc -march=rv32imac -mabi=ilp32 -nostdlib \
    -Wl,-Ttext=0x80000000 -Wl,--no-relax -DEIA_ON="$mode" \
    "$src.S" -o "run/$name.elf"
  riscv-nuclei-elf-objcopy -O verilog --change-addresses=-0x80000000 \
    "run/$name.elf" "run/$name.verilog"
  riscv-nuclei-elf-objdump -d "run/$name.elf" > "run/$name.dump"
  make run_test SIM=vcs TESTCASE="$PWD/run/$name" DUMPWAVE=1
  log="run/$name/$name.log"
  grep -E 'cycle_count|final x3|TEST_PASS|TEST_FAIL|Time Out|Error|Fatal' "$log"
  if grep -qiE 'TEST_FAIL|Time Out|Error|Fatal' "$log"; then exit 1; fi
  grep -q 'TEST_PASS' "$log"
)
```

`.elf` 的代码起始地址是 `0x80000000`。`objcopy` 把镜像地址移到 ITCM 数组下标 0 处。`TESTCASE` 指向镜像的绝对路径前缀，不带 `.verilog`。仿真会重建 `run/$name/`，同名用例的旧结果会被覆盖。

正常结束时，测试平台观察到结束 PC `0x80000086`、`final x3 Reg value` 为 1 和 `TEST_PASS`。`gp=3` 代表汇编自检失败。若无通过标志，请检查日志，单看 `make` 退出码可能漏掉仿真失败。

## 3. 可选用例

| 第 2 步的 name | 汇编源文件 | 主要检查 |
|---|---|---|
| `uart1_fiq` | [uart1_fiq.S](../vsim/uart1_fiq.S) | INT3 仅保护 x1、x2、x5、x6、x9、x31，INSP 下移 24 字节 |
| `uart1_route` | [uart1_route.S](../vsim/uart1_route.S) | UART1 依次经 PLIC ID4、FIC INT3、PLIC ID4，核对 claim/complete 和活动期间选路锁定 |
| `vcs_eia` | [vcs_eia.S](../vsim/vcs_eia.S) | 全选 31 个 GPR，提前执行，JALR，ISR 内更新位图后仍按原帧返回 |
| `vcs_base` | 同一份 `vcs_eia.S` | `-DEIA_ON=0` 使汇编写 CSR 关闭 EIA，保留相同的 CSE 和 EIVT |
| `vcs_nested` | [vcs_nested.S](../vsim/vcs_nested.S) | 四层抢占，第五个源延后进入，检查父级陷入 CSR 和每帧栈顶 |
| `vcs_empty` | [vcs_empty.S](../vsim/vcs_empty.S) | 位图未写时隔离，补写零位图后响应，最外层零次栈访问 |

## 4. 查看波形

```bash
verdi -ssf "run/$name/tb_top.fsdb" &
```

也可执行 `make wave SIM=vcs TESTCASE="$PWD/run/$name"`。在层次树找到 `u_e203_exu`，按以下顺序观察。反汇编在 `run/$name.dump`。

1. 在 `uart1_fiq` 中，程序写 UART1 基址 `0x10023000` 加 4 的中断使能寄存器，打开 bit 1。`fiq_sel[3]` 和 FIC IER[3] 均为 1。`fiq_id=3`，返回的 `ivt_rsp_mask=0x80000266`。
2. `fiq_enter` 与跳转到 `uart1_isr` 对应。`u_e203_cse.state_r` 进入 1，`csr_insp` 从 `0x9000F000` 变为 `0x9000EFE8`。查看 `cse2dtcm_icb_cmd_*` 和 `cse2dtcm_icb_rsp_*`，应有 6 次成功写响应。
3. `cse_ready_mask` 随响应改变，`u_e203_exu_disp.eia_stall` 对写 x31 的指令拉高。将 `i_pc` 和 `nonflush_cmt_ena` 与 `cse_saving` 对齐可看到前两条指令提前执行。
4. ISR 关闭 THRE 并读 IIR，核对 `mcause=0x80000013`、`0x7C2=0x13`。观察 `fiq_return_req`、`fiq_return` 和状态 5。六个字按相反顺序读回，最后 `cse_pop_done` 释放帧，`csr_insp` 回到初值。
5. 对比 `vcs_eia` 和 `vcs_base` 时，分别量取 `fiq_enter` 到 ISR 首条普通提交、`fiq_return` 到返回点首条普通提交。整段程序的 `cycle_count` 包含启动和自检开销。
