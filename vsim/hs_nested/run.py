#!/usr/bin/env python3
"""复用原 tb_top，独立编译快速中断定向检查，临时产物不写入工程。"""
import os
from pathlib import Path
import re
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PREFIX = os.environ.get("CROSS_COMPILE", "riscv-nuclei-elf-")


def run(args, **options):
    return subprocess.run(args, cwd=str(ROOT), check=True, **options)


def main():
    sources = []
    for manifest in ("e203_core.core", "e203_soc.core"):
        for line in (ROOT / manifest).read_text(encoding="utf-8").splitlines():
            match = re.match(r"\s*-\s+(rtl/\S+\.v)\s*$", line)
            if match:
                sources.append(match.group(1))

    with tempfile.TemporaryDirectory(prefix="hs-nested-") as tmp:
        image = tmp + "/soc.vvp"
        run(["iverilog", "-g2005-sv", "-DDISABLE_SV_ASSERTION", "-Irtl/e203/core",
             "-Irtl/e203/perips", "-Irtl/e203/perips/apb_i2c", "-s", "tb_top",
             "-s", "hs_nested_check", "-o", image] + sources +
            ["tb/tb_top.v", str(HERE / "check.sv")])
        for name, top, modes in [
                ("standard", "0x9000f000", (0, 1, 4)),
                ("edge", "0x9000ee20", (1,)),
                ("space", "0x9000ec7c", (2,)),
                ("masked", "0x9000f000", (3,))]:
            base = tmp + "/" + name
            opts = ["-DKEEP_MASKED"] if name == "masked" else []
            run([PREFIX + "gcc", "-mabi=ilp32", "-march=rv32imac", "-nostdlib",
                 "-nostartfiles", "-Wl,-Ttext=0x80000000", "-Wl,--no-relax",
                 "-DSTACK_TOP=" + top] + opts + [str(HERE / "handler.S"), "-o", base + ".elf"])
            run([PREFIX + "objcopy", "-O", "verilog", "--change-addresses=-0x80000000",
                 base + ".elf", base + ".verilog"])
            for mode in modes:
                print(name, "mode", mode, flush=True)
                sim = subprocess.run(["vvp", image, "+TESTCASE=" + base,
                                      "+MODE=" + str(mode), "+DUMPWAVE=0"],
                                     cwd=tmp, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                     timeout=180, universal_newlines=True)
                if sim.returncode or "TEST_PASS" not in sim.stdout or "HS_CHECK_PASS" not in sim.stdout:
                    raise SystemExit(sim.stdout)
                for line in sim.stdout.splitlines():
                    if line.startswith(("ENTER", "RETURN", "HS_CHECK_PASS")):
                        print(line, flush=True)


if __name__ == "__main__":
    main()
