#!/usr/bin/env python3
"""在原 tb_top 上验证 UART1 双向改路和 PWM0 脉冲保持。"""
import os
from pathlib import Path
import re
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PREFIX = os.environ.get("CROSS_COMPILE", "riscv-nuclei-elf-")


def main():
    sources = []
    for manifest in ("e203_core.core", "e203_soc.core"):
        for line in (ROOT / manifest).read_text(encoding="utf-8").splitlines():
            match = re.match(r"\s*-\s+(rtl/\S+\.v)\s*$", line)
            if match:
                sources.append(match.group(1))

    with tempfile.TemporaryDirectory(prefix="fiq-route-") as tmp:
        image = tmp + "/soc.vvp"
        subprocess.run(["iverilog", "-g2005-sv", "-DDISABLE_SV_ASSERTION",
                        "-Irtl/e203/core", "-Irtl/e203/perips", "-Irtl/e203/perips/apb_i2c",
                        "-s", "tb_top", "-s", "fiq_route_check", "-o", image] +
                       sources + ["tb/tb_top.v", str(HERE / "check.sv")], cwd=str(ROOT), check=True)
        for name in ("uart", "pulse"):
            base = tmp + "/" + name
            pulse = name == "pulse"
            subprocess.run([PREFIX + "gcc", "-mabi=ilp32", "-march=rv32imac",
                            "-nostdlib", "-nostartfiles", "-Wl,-Ttext=0x80000000",
                            "-Wl,--no-relax", str(HERE / "route.S"), "-o", base + ".elf"] +
                           (["-DPULSE_TEST"] if pulse else []), cwd=tmp, check=True)
            subprocess.run([PREFIX + "objcopy", "-O", "verilog", "--change-addresses=-0x80000000",
                            base + ".elf", base + ".verilog"], cwd=tmp, check=True)
            sim = subprocess.run(["vvp", image, "+TESTCASE=" + base, "+DUMPWAVE=0"] +
                                 (["+PULSE_TEST"] if pulse else []), cwd=tmp,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 universal_newlines=True, timeout=180)
            if sim.returncode or "ROUTE_PASS" not in sim.stdout or "TEST_PASS" not in sim.stdout:
                raise SystemExit(sim.stdout)
            for line in sim.stdout.splitlines():
                if line.startswith(("TRAP", "ROUTE_PASS")):
                    print(name, line, flush=True)


if __name__ == "__main__":
    main()
