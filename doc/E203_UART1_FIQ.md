# E203 方案一 · UART1 快速中断仿真步骤

用 [uart1_fiq.S](../vsim/uart1_fiq.S) 触发一次 UART1 发送 FIFO 空中断，验证 FIC 的 INT3 入口、硬件压栈和 `mret` 出栈返回。程序复用原有的 [tb_top.v](../tb/tb_top.v)，无需外接串口、额外的激励文件或 Python 脚本。

## 1. 进入仿真目录

在已配置 Nuclei GCC、VCS 和 Verdi 的终端里执行。下文所有命令都在同一个 `vsim` 目录下运行。

```bash
cd /home/ICer/ic_prjs/my_e203/vsim
ls uart1_fiq.S
```

## 2. 编译 RTL

```bash
make install
make compile SIM=vcs
```

`make install` 把当前 RTL 和 Testbench 复制到 `install/`，第二条命令生成 `run/simv`。如果只改了汇编程序，且已有本版 RTL 的 `run/simv`，可以直接从第 3 步重跑。

## 3. 编译汇编程序并生成 ITCM 镜像

```bash
riscv-nuclei-elf-gcc -march=rv32imac -mabi=ilp32 -nostdlib \
    -Wl,-Ttext=0x80000000 -Wl,--no-relax \
    uart1_fiq.S -o run/uart1_fiq.elf

riscv-nuclei-elf-objcopy -O verilog --change-addresses=-0x80000000 \
    run/uart1_fiq.elf run/uart1_fiq.verilog

riscv-nuclei-elf-objdump -d run/uart1_fiq.elf > run/uart1_fiq.dump
```

程序的执行地址从 `0x80000000` 开始。生成 `.verilog` 时减去这个基地址，让 `tb_top` 能从 ITCM 数组的第 0 字节加载程序。`.dump` 是反汇编文件，可用来把波形里的 PC 对应到具体指令。

## 4. 运行 VCS 并判断结果

```bash
make run_test SIM=vcs TESTCASE="$PWD/run/uart1_fiq"
```

**保留 `$PWD`，不要给 `TESTCASE` 加文件后缀。** 仿真会切换工作目录，`tb_top` 会自动给这个绝对路径加上 `.verilog`。省略 `TESTCASE` 时，当前 [Makefile](../vsim/Makefile) 默认运行 `helloworld`。

成功时终端和日志 `run/uart1_fiq/uart1_fiq.log` 中会出现以下两行。

```text
The final x3 Reg value:          1
~~~~~~~~~~~~~~~~ TEST_PASS ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
```

程序在 `0x80000086` 循环，原 Testbench 在这里读取 `x3`（`gp`）。本用例成功时写入 1，等待中断超时或检查失败时写入 3。可以单独查看日志中的判定结果。

```bash
grep -E 'TESTCASE=|final x3|TEST_PASS|TEST_FAIL|Time Out|Fatal|Error' run/uart1_fiq/uart1_fiq.log
```

## 5. 打开 Verdi 波形

在图形桌面的终端中选择一种方式即可。通过工程的 `wave` 目标打开 RTL 和波形时执行

```bash
make wave SIM=vcs TESTCASE="$PWD/run/uart1_fiq"
```

这个目标还会调用 GVim 打开 `.dump` 和 `.spike.log`。本用例没有运行 Spike，后者可能显示为空。只想看波形时直接执行

```bash
verdi -ssf run/uart1_fiq/tb_top.fsdb &
```

## 6. 检查中断进入、压栈和返回

在 Verdi 中展开以下层次，将表中的信号添加到波形窗口。先定位 `fiq_enter` 上升沿，再向后看到 `fiq_return`。将寄存器和地址的显示进制设为十六进制。

```text
tb_top
└── u_e203_soc_top
    └── u_e203_subsys_top
        └── u_e203_subsys_main
            └── u_e203_cpu_top
                └── u_e203_cpu
                    └── u_e203_core
                        └── u_e203_exu
                            ├── u_e203_exu_csr
                            └── u_e203_exu_regfile
```

| 阶段 | 所在实例 | 信号 | 预期现象 |
|---|---|---|---|
| 选择通路 | `u_e203_subsys_main` | `fiq_sel[3]`、`uart1_irq` | 路由位先置 1。开启 UART1 发送空中断后，`uart1_irq` 拉高 |
| 查询向量 | `u_e203_exu` | `fiq`、`fiq_id` | 请求有效时编号为 3，向量表项地址为 `0x1005000C` |
| 正式接纳 | `u_e203_exu` | `fiq_enter`、`fiq_active` | `fiq_enter` 出现一次脉冲，随后进入在服状态 |
| 检查原因 | `u_e203_exu_csr` | `csr_mcause` | 值为 `0x80000013`，原因号为 16 + 3 |
| 硬件压栈 | `u_e203_exu` | `hs_push_busy`、`hs_push_done`、`csr_insp` | 保存 x1～x31 共 124 字节，完成后 INSP 从 `0x9000F000` 降至 `0x9000EF84` |
| 执行 ISR | `u_e203_exu_regfile` | `rf_r[9]`（s1） | ISR 关闭 UART1 发送空中断、读 IIR 清源，随后故意把 s1 从 `0x55` 改成 `0xAA` |
| 硬件出栈 | `u_e203_exu` | `fiq_return_req`、`hs_pop_busy`、`hs_pop_done` | `mret` 请求返回，硬件恢复寄存器。此时可看到 s1 恢复为 `0x55` |
| 正式返回 | `u_e203_exu` | `fiq_return`、`csr_insp`、`fiq_active` | `fiq_return` 生效后 INSP 回到 `0x9000F000`，在服状态清零 |

本用例只触发一层中断，主程序用 s1 抽查现场恢复。四层嵌套和父级 CSR 保护的验证方法见[方案一设计与验证记录](E203_HS.md)。

## 7. 重跑与清理

再次运行第 4 步会重建 `run/uart1_fiq/`。如需比较两次波形，请先另存旧的日志和 FSDB。

确认不再需要仿真结果后，可在 `vsim` 下执行 `make clean`。该目标会删除整个 `run/` 和 `install/`，包括其他用例的仿真产物。下次从第 2 步重新编译。
