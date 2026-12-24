// VCS MODIFICATION BEGIN
// 提前执行互锁。只增加原顺序发射条件，不改变 OITF、流水线握手或指令顺序。
`include "e203_defines.v"
module e203_eia (
  input         eia_enable,       // 关闭时等待整帧，用同一硬件对照基础模式
  input         cse_busy,         // 保存、控制状态预读、等待 mret 或恢复
  input         cse_saving,       // 保存方向，未确认的旧值禁止覆盖
  input         cse_restoring,    // 恢复方向，未写回的寄存器禁止读写
  input         cse_fault,        // 现场不可恢复时停止派遣
  input  [31:0] cse_ready_mask,   // 已完成或无需搬运的寄存器位为 1
  input  [`E203_DECINFO_WIDTH-1:0] info, // 原完整译码结果
  input         bad_instr,        // 取指错误、地址错误、非法指令都等待精确边界
  input         rs1en,            // 当前指令实际需要第一源
  input         rs2en,            // 当前指令实际需要第二源
  input  [4:0]  rs1idx,           // rs1 编号
  input  [4:0]  rs2idx,           // rs2 编号
  input         rdwen,            // 当前指令有目的寄存器
  input  [4:0]  rdidx,            // rd 编号
  output        eia_stall         // 接入 DISP，同时抑制 valid 与 ready
);
  wire [`E203_DECINFO_GRP_WIDTH-1:0] grp = info[`E203_DECINFO_GRP];
  wire alu = grp == `E203_DECINFO_GRP_ALU;
  wire bjp = grp == `E203_DECINFO_GRP_BJP;
  // 只提前放行无外部副作用的整数运算、跳转和条件分支。
  // CSR、访存、AMO、长指令、WFI、异常与屏障均在完整现场上执行。
  wire safe_alu = alu & ~info[`E203_DECINFO_ALU_ECAL]
                     & ~info[`E203_DECINFO_ALU_EBRK] & ~info[`E203_DECINFO_ALU_WFI];
  wire safe_bjp = bjp & ~info[`E203_DECINFO_BJP_MRET] & ~info[`E203_DECINFO_BJP_DRET]
                     & ~info[`E203_DECINFO_BJP_FENCE] & ~info[`E203_DECINFO_BJP_FENCEI];
  wire dst_wait = rdwen & ~cse_ready_mask[rdidx];
  wire src_wait = (rs1en & ~cse_ready_mask[rs1idx]) | (rs2en & ~cse_ready_mask[rs2idx]);
  // 保存期间读的是当前有效值，仅防止提前写坏。恢复阶段还需检查两路读。
  wire early_ok = eia_enable & ~bad_instr & (safe_alu | safe_bjp) & ~dst_wait
                & (cse_saving | (cse_restoring & ~src_wait));
  // 读取父级 CSR 时原 mret 必须持续送到提交端，由 Branchslv 单独等待。
  wire held_mret = ~cse_saving & ~cse_restoring & bjp & info[`E203_DECINFO_BJP_MRET];
  assign eia_stall = cse_fault | (cse_busy & ~held_mret & ~early_ok);
endmodule
// VCS MODIFICATION END
