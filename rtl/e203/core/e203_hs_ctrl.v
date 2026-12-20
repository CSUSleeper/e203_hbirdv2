// HS MODIFICATION BEGIN
// 方案一：向下增长的硬件中断栈。每个时刻最多一笔未响应的字传输。
// INSP 在整帧完成时原子更新，帧内进度只取决于成功的 ICB 响应。
`include "e203_defines.v"

module e203_hs_ctrl (
  input         clk,            // EXU 同源门控时钟，忙期间由 exu_active 保持开启
  input         rst_n,          // 与 Core、DTCM 同步释放的低有效复位
  input         fiq_enter,      // 已确认快速中断重定向，仅此事件可启动压栈
  input         fiq_return_req, // 当前 FIQ 的 mret 已有效，但还没有提交
  input         fiq_return,     // 已完成出栈的 mret 正式提交，释放栈帧
  output        fiq_has_parent, // 当前在服层是否有父级，通知提交级恢复其 CSR
  output [1:0]  hs_csr_idx,     // 0..3 对应 mepc、mstatus、mcause、mtval
  input  [31:0] hs_csr_rdata,   // 抢占前快照，不能用被本次陷入覆盖后的实时 CSR
  output        hs_csr_we,      // 成功读回一个 CSR 字，写暂存区而非直接改架构状态
  input  [31:0] csr_insp,       // 当前完整的硬件栈指针，与 x2 无关
  output        hs_insp_we,     // 写回整帧完成后的 INSP
  output [31:0] hs_insp_wdata,  // 新帧底或恢复后的栈顶
  output        hs_can_push,    // 空闲且整帧可容纳，传给提交级的接纳条件
  output        hs_busy,        // 禁止普通发射，覆盖传输、等待返回和故障
  output        hs_push_busy,   // 正在保存，复用 RegFile 的第二读口
  output        hs_pop_busy,    // 正在恢复或等待 mret，冻结依赖 RF 的预测
  output        hs_push_done,   // 最后一笔写响应成功，本拍写回 INSP
  output        hs_pop_done,    // 所有恢复写入已经生效，保持到 mret 提交
  output        hs_fault,       // 持续错误或非法帧，锁定处理器直到复位
  output [4:0]  hs_rf_idx,      // 压栈为当前命令源号，出栈为当前响应目的号
  input  [31:0] hs_rf_rdata,    // 原 RegFile 第二读口组合读数据
  output        hs_rf_we,       // 仅在出栈读响应成功握手时写寄存器
  output [31:0] hs_rf_wdata,    // 对应目的寄存器的恢复值
  // HS_CTRL 的独立 DTCM 主口。完整地址在控制器校验后才转为 DTCM 内字节偏移。
  output        hs2dtcm_icb_cmd_valid, // 字访问命令有效
  input         hs2dtcm_icb_cmd_ready, // DTCM 仲裁器已接收命令
  output [`E203_DTCM_ADDR_WIDTH-1:0] hs2dtcm_icb_cmd_addr, // DTCM 局部地址
  output        hs2dtcm_icb_cmd_read,  // 1 为出栈读，0 为压栈写
  output [31:0] hs2dtcm_icb_cmd_wdata, // 来自 RegFile 第二读口或父级 CSR 快照
  output [3:0]  hs2dtcm_icb_cmd_wmask, // 4 个字节的写使能
  input         hs2dtcm_icb_rsp_valid, // 本主口的响应有效
  output        hs2dtcm_icb_rsp_ready, // HS_CTRL 可接收响应
  input         hs2dtcm_icb_rsp_err,   // 本次访问出错
  input  [31:0] hs2dtcm_icb_rsp_rdata  // 出栈返回的数据
);
  localparam [5:0]  REG_COUNT  = {1'b0, `E203_HS_REG_COUNT};
  localparam [5:0]  NEST_WORDS = `E203_HS_NEST_WORDS;
  localparam [31:0] FRAME_SIZE = `E203_HS_FRAME_SIZE;
  localparam [31:0] NEST_SIZE  = `E203_HS_NEST_FRAME_SIZE;
  localparam [31:0] STACK_TOP  = `E203_HS_TOP;
  localparam [31:0] STACK_LOW  = `E203_HS_LIMIT;

  localparam [2:0] HS_IDLE   = 3'd0;
  localparam [2:0] HS_PUSH   = 3'd1;
  localparam [2:0] HS_POP    = 3'd2;
  localparam [2:0] HS_RETURN = 3'd3;
  localparam [2:0] HS_FAULT  = 3'd4;
  wire [2:0] state_r;
  wire idle = (state_r == HS_IDLE);
  wire pop  = (state_r == HS_POP);
  assign hs_push_busy = (state_r == HS_PUSH);
  assign hs_pop_done  = (state_r == HS_RETURN);
  assign hs_pop_busy  = pop | hs_pop_done;
  assign hs_fault     = (state_r == HS_FAULT);
  assign hs_busy      = ~idle;

  // 先在完整地址域检查对齐和整帧边界。比较上下界，不让加减回绕绕过检查。
  // 深度与 FIC 在服状态使用完全相同的提交沿。预检时看旧深度，传输时看
  // 已更新的深度。只有正式 mret 才减一，不能随返回请求或读响应提前减。
  wire [2:0] depth_r;
  wire [2:0] depth_nxt = fiq_enter ? depth_r + 3'd1 : depth_r - 3'd1;
  sirv_gnrl_dfflr #(3) depth_dfflr (fiq_enter | fiq_return, depth_nxt, depth_r, clk, rst_n);
  assign fiq_has_parent = (depth_r > 3'd1);
  wire [31:0] next_size  = (|depth_r) ? NEST_SIZE : FRAME_SIZE;
  wire [31:0] frame_size = fiq_has_parent ? NEST_SIZE : FRAME_SIZE;
  wire [5:0] frame_words = fiq_has_parent ? NEST_WORDS : REG_COUNT;
  wire aligned = (csr_insp[1:0] == 2'b00);
  wire push_ok = aligned & (depth_r < `E203_HS_MAX_DEPTH)
               & (csr_insp >= STACK_LOW + next_size) & (csr_insp <= STACK_TOP);
  wire pop_ok  = aligned & (|depth_r)
               & (csr_insp >= STACK_LOW) & (csr_insp <= STACK_TOP - frame_size);
  assign hs_can_push = idle & push_ok;
  wire start_push = idle & fiq_enter;
  wire start_pop  = idle & fiq_return_req;
  wire start = start_push | start_pop;

  // count_r 是已经成功完成的字数。pending_r 对应上一次已握手的命令，
  // 只有匹配的响应成功才推进计数，等待 ready/valid 时不会跳过寄存器。
  wire [5:0] count_r;
  wire pending_r;
  wire retry_r;
  wire active = hs_push_busy | pop;
  wire last = (count_r == frame_words - 6'd1);
  assign hs2dtcm_icb_rsp_ready = active & pending_r;
  wire rsp_fire = hs2dtcm_icb_rsp_valid & hs2dtcm_icb_rsp_ready;
  wire rsp_ok   = rsp_fire & ~hs2dtcm_icb_rsp_err;
  wire rsp_bad  = rsp_fire & hs2dtcm_icb_rsp_err;
  wire advance  = rsp_ok & ~last;
  wire [5:0] count_inc = count_r + 6'd1;
  sirv_gnrl_dfflr #(6) count_dfflr (start | advance, start ? 6'd0 : count_inc,
                                     count_r, clk, rst_n);

  // DTCM 不支持零拍响应。在上一字成功响应的同一拍可提交下一字，
  // 若新命令未被接受，下一拍 count_r 已更新，地址、编号和数据保持不变。
  assign hs2dtcm_icb_cmd_valid = active & (~pending_r | advance);
  wire cmd_fire = hs2dtcm_icb_cmd_valid & hs2dtcm_icb_cmd_ready;
  sirv_gnrl_dfflr #(1) pending_dfflr (cmd_fire | rsp_fire, cmd_fire, pending_r, clk, rst_n);
  wire [5:0] cmd_count = advance ? count_inc : count_r;
  wire [5:0] push_idx = cmd_count + 6'd1;
  wire [5:0] pop_idx  = frame_words - count_r;
  // 写命令看预选编号，读响应看已完成字数。连续握手跨过 RF/CSR 边界时
  // 两个编号可能不同，不能用下一条命令的编号分发本次读响应。
  wire [5:0] slot = hs_push_busy ? push_idx : pop_idx;
  wire csr_slot = slot > REG_COUNT;
  assign hs_csr_idx = slot[1:0] - REG_COUNT[1:0] - 2'd1;
  // 从原 INSP-4 开始，先 x1..xN，再按编号 0..3 写父级 CSR，出栈严格反序。
  wire [31:0] word_addr = pop ? csr_insp + {24'b0, cmd_count, 2'b00}
                              : csr_insp - {24'b0, push_idx, 2'b00};
  assign hs2dtcm_icb_cmd_addr  = word_addr[`E203_DTCM_ADDR_WIDTH-1:0];
  assign hs2dtcm_icb_cmd_read  = pop;
  // 读命令不携带有效写数据。隔离正在恢复的寄存器，保证背压时整包稳定。
  assign hs2dtcm_icb_cmd_wdata = hs_push_busy ? (csr_slot ? hs_csr_rdata : hs_rf_rdata) : 32'b0;
  assign hs2dtcm_icb_cmd_wmask = pop ? 4'b0000 : 4'b1111;
  assign hs_rf_idx   = csr_slot ? 5'd0 : slot[4:0];
  assign hs_csr_we   = pop & rsp_ok & csr_slot;
  assign hs_rf_we    = pop & rsp_ok & ~csr_slot;
  assign hs_rf_wdata = hs2dtcm_icb_rsp_rdata;

  // 保存完成时建立栈帧，恢复后再等原提交级确认，避免早退或重复弹栈。
  assign hs_push_done  = hs_push_busy & rsp_ok & last;
  wire pop_last        = pop & rsp_ok & last;
  wire retire          = hs_pop_done & fiq_return;
  assign hs_insp_we    = hs_push_done | retire;
  assign hs_insp_wdata = hs_push_done ? csr_insp - frame_size : csr_insp + frame_size;

  // DTCM 是可重复写入的普通 SRAM。错误时原字重试一次，不写错误读数据。
  // 连续两次失败时现场可能只恢复了一部分，不允许把它交给 ISR 或主程序。
  sirv_gnrl_dfflr #(1) retry_dfflr (start | rsp_fire, rsp_bad, retry_r, clk, rst_n);
  wire failed = rsp_bad & retry_r;
  reg [2:0] state_nxt;
  always @(*) begin
    state_nxt = state_r;
    case (state_r)
      HS_IDLE: begin
        if (start_push)     state_nxt = push_ok ? HS_PUSH : HS_FAULT;
        else if (start_pop) state_nxt = pop_ok  ? HS_POP  : HS_FAULT;
      end
      HS_PUSH: begin
        if (failed)            state_nxt = HS_FAULT;
        else if (hs_push_done) state_nxt = HS_IDLE;
      end
      HS_POP: begin
        if (failed)        state_nxt = HS_FAULT;
        else if (pop_last) state_nxt = HS_RETURN;
      end
      HS_RETURN: if (retire) state_nxt = HS_IDLE;
      default: state_nxt = HS_FAULT;
    endcase
  end
  sirv_gnrl_dfflr #(3) state_dfflr (state_nxt != state_r, state_nxt, state_r, clk, rst_n);
endmodule
// HS MODIFICATION END
