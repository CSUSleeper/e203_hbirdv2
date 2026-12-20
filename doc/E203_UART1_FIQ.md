# 方案二 · 用 UART1 观察影子寄存器切换

[uart1_fiq.S](../vsim/uart1_fiq.S) 通过 UART1 的发送 FIFO 空中断触发 FIC INT3。程序自行配置向量、产生中断并检查结果。无需串口输入、额外激励或 Python 脚本。

## 1. 进入工程并编译 RTL

在已配置 Nuclei GCC、VCS 和 Verdi 的终端执行。下列步骤都在同一个 `vsim` 目录里完成。

```bash
cd /home/ICer/ic_prjs/my_e203/vsim
ls uart1_fiq.S shadow_switch.S shadow_all.S
make install
make compile SIM=vcs
```

编译结果为 `run/simv`。上述步骤适用于首次运行。若从其他方案切回或修改了 RTL，请先另存需要保留的波形和日志，然后在 `vsim` 下执行 `make clean`，再重新执行两条 make 命令。该清理目标会删除整个 `run/` 和 `install/`。已有当前 RTL 的可执行文件且只修改汇编时，从第 2 步开始即可。

## 2. 编译汇编并运行用例

先运行简单的 UART1 自检。需要测试其他场景时，把第一行改为 `name=shadow_switch` 或 `name=shadow_all`，再执行整个代码块。

```bash
name=uart1_fiq
riscv-nuclei-elf-gcc -march=rv32imac -mabi=ilp32 -nostdlib \
    -Wl,-Ttext=0x80000000 -Wl,--no-relax "$name.S" -o "run/$name.elf"
riscv-nuclei-elf-objcopy -O verilog --change-addresses=-0x80000000 \
    "run/$name.elf" "run/$name.verilog"
riscv-nuclei-elf-objdump -d "run/$name.elf" > "run/$name.dump"
make run_test SIM=vcs TESTCASE="$PWD/run/$name"
```

程序从 ITCM 的 `0x80000000` 执行。生成镜像时减去基址，使第一个字节落在仿真数组的下标 0。`TESTCASE` 使用绝对路径且不带后缀，[tb_top.v](../tb/tb_top.v) 自动附加 `.verilog`。省略 `TESTCASE` 会使用工程默认的 `helloworld`。

每次重跑都会重建 `run/$name/`，同名用例的旧结果会被覆盖。终端和 `run/$name/$name.log` 都应报告 `TEST_PASS`。可用以下命令检查结果。

```bash
grep -E 'TESTCASE=|final x3|TEST_PASS|TEST_FAIL|Time Out|Fatal|Error' "run/$name/$name.log"
```

程序最后跳到 `0x80000086`，Testbench 读取当前组的 `gp`（x3）。成功值为 1，软件检查失败时为 3。如果仿真提前停止，请检查日志中的断言、超时和程序路径。

## 3. 用 Verdi 看波形

在图形终端运行工程的波形目标。保持第 2 步的 `name` 变量不变。

```bash
make wave SIM=vcs TESTCASE="$PWD/run/$name"
```

该目标还会通过 GVim 打开反汇编和 Spike 日志。本例未运行 Spike，后者可能为空。只需要波形时，可以直接打开 FSDB。

```bash
verdi -ssf "run/$name/tb_top.fsdb" &
```

在实例树中找到以下层次。先定位 `fiq_enter`，再观察到 `fiq_return` 之后。地址和数据建议选择十六进制显示。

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
                            ├── u_e203_exu_regfile          RF0
                            └── u_e203_exu_regfile_shadow   RF1
```

| 实例 | 建议观察的信号 | UART1 单次用例的预期现象 |
|---|---|---|
| `u_e203_subsys_main` | `fiq_sel`、`uart1_irq` | 先配置 `0x0008`，再拉高 UART1 请求，ISR 清源后请求撤销 |
| `u_e203_exu` | `fiq`、`fiq_id`、`fiq_entry_valid` | INT3 查表时，RF0 仍是当前组 |
| `u_e203_exu` | `fiq_enter`、`fiq_active`、`bank_sel` | 正式接纳的时钟沿后，当前组从 RF0 切到 RF1 |
| `u_e203_exu_csr` | `csr_mcause`、`csr_mepc` | 中断原因是 `0x80000013`，保存的 PC 用于返回 |
| `u_e203_exu` | `rf0_wen`、`rf1_wen` | 两者互斥，ISR 的写回只进入 RF1 |
| 两个 RegFile | `rf_r[9]`、`rf_r[2]` | 分别对应 s1 和 sp，下表给出实测值 |
| `u_e203_exu` | `fiq_return_req`、`fiq_return`、`bank_sel` | 对应的 `mret` 提交后切回 RF0 |

| 观察点 | RF0 的 s1 / sp | RF1 的 s1 / sp | 当前组 |
|---|---|---|---|
| 主程序已初始化 | `0x55 / 0x90010000` | 首次写入前未定义 | RF0 |
| ISR 已写入 | `0x55 / 0x90010000` | `0xAA / 0x90008000` | RF1 |
| 返回主程序 | `0x55 / 0x90010000` | `0xAA / 0x90008000` | RF0 |

**关键是同时观察两组寄存器。** RF0 的 s1 在整个中断期间一直为 `0x55`。返回时改变的是选中的寄存器组。首次写入前 RF1 的非零寄存器在仿真里可能显示为 `X`。本例给 sp 写入两个不同的标记值，全程未用 sp 访问内存。

## 4. 另外两个纯汇编用例

| 用例 | 预期行为 |
|---|---|
| [shadow_switch.S](../vsim/shadow_switch.S) | UART1 依次走 PLIC、FIC、PLIC。中间的 INT3 触发优先级更高的 UART0 INT2，后者等 INT3 返回后才进入。检查 RF1 的 JALR、DIV、REM 和紧邻 `mret` 的 load 写回 |
| [shadow_all.S](../vsim/shadow_all.S) | RF1 改写 x1～x31，返回后逐个核对 RF0。ISR 内的 `ecall` 产生普通陷入，第一次 `mret` 留在 RF1，第二次才切回 RF0 |

进一步阅读[寄存器切换时序、外设路由和软件约束](E203_SHADOW.md)。
