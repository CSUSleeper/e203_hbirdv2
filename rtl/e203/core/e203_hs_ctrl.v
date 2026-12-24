// HYBRID MODIFICATION BEGIN
// 双寄存器组 + 后台硬件压栈。前台组只归流水线，后台组只归本控制器。
// 进入与返回均以提交级冲刷握手为准，不使用译码或向量查询信号换组。
`include "e203_defines.v"

module e203_hs_ctrl (
  input  clk,                     // EXU 时钟，hs_busy 保持门控开启
  input  rst_n,                   // 低有效复位，复位后丢弃所有旧帧
  input  fiq_enter,               // 快速中断正式接纳
  input  fiq_return_req,          // 当前快速中断的 mret 有效，允许先恢复
  input  fiq_return,              // mret 重定向已握手，可以释放栈帧
  output bank_sel,                // 0 选 RF0，1 选 RF1，另一组供 HS 访问
  output hs_can_push,             // 当前可安全分配一帧，供 Core 限制抢占
  output hs_has_parent,           // 当前帧包含被抢占 ISR 的四个 CSR
  output hs_return_ready,         // 已可提交当前 FIQ 的 mret
  output hs_busy,                 // 保持 EXU 时钟，含等待返回提交
  output hs_push_busy,            // 后台正在保存，前台 ISR 可以执行
  output hs_pop_busy,             // 正在恢复或等待提交，禁止调试打断
  output hs_push_done,            // 最后一笔写响应成功，单拍
  output hs_pop_done,             // 所有读响应已成功，保持到 mret 提交
  output hs_fault,                // 重试仍失败或返回指针非法，冻结至复位

  input  [31:0] csr_insp,         // 独立栈指针，进入后指向当前帧最低地址
  output hs_insp_we,              // 仅在正式进入、返回时写 INSP
  output [31:0] hs_insp_wdata,    // 分配或释放整帧后的地址
  output [4:0] hs_rf_idx,         // 后台组的读地址或读响应对应的写地址
  input  [31:0] hs_rf_rdata,      // 后台组 rs2 端口读数据
  output hs_rf_we,                // 出栈成功的通用寄存器字写使能
  output [31:0] hs_rf_wdata,      // DTCM 返回的现场数据
  output [1:0] hs_csr_idx,        // 0..3 对应 mepc、mstatus、mcause、mtval
  input  [31:0] hs_csr_rdata,     // 父级 CSR 快照，独立于 ISR 正在用的 CSR
  output hs_csr_we,               // 读回快照，实际 CSR 等 mret 提交才恢复

  output hs2dtcm_icb_cmd_valid,   // 一个字命令，背压时保持地址和数据
  input  hs2dtcm_icb_cmd_ready,   // DTCM 仲裁器接收命令
  output [`E203_DTCM_ADDR_WIDTH-1:0] hs2dtcm_icb_cmd_addr, // 局部字节地址
  output hs2dtcm_icb_cmd_read,    // 0 压栈写，1 出栈读
  output [31:0] hs2dtcm_icb_cmd_wdata, // 通用寄存器或 CSR 快照
  output [3:0] hs2dtcm_icb_cmd_wmask,  // 写时四字节全选
  input  hs2dtcm_icb_rsp_valid,   // 属于本控制器的响应
  output hs2dtcm_icb_rsp_ready,   // 仅接收已发命令的响应
  input  hs2dtcm_icb_rsp_err,     // 出错不推进计数，不写寄存器
  input  [31:0] hs2dtcm_icb_rsp_rdata // 出栈读回值
);

  localparam IDLE = 3'd0, PUSH = 3'd1, POP = 3'd2, RET = 3'd3, FAULT = 3'd4;
  localparam [5:0] GPRS = `E203_HS_REG_COUNT;
  wire [2:0] state_r;
  wire idle = state_r == IDLE;
  wire push = state_r == PUSH;
  wire pop  = state_r == POP;
  assign hs_push_busy = push;
  assign hs_pop_done = state_r == RET;
  assign hs_pop_busy = pop | hs_pop_done;
  assign hs_busy = push | hs_pop_busy;
  assign hs_fault = state_r == FAULT;

  // 严格后进先出且只有两组。进入后，另一组一定保存着直接父级。
  // 返回后，另一组是刚退出的子级，更早的现场已被复用，须从 DTCM 取回。
  // 若此时再次抢占，则重新保存当前组，新的直接父级又可以直接切回。
  wire [2:0] depth_r;
  wire parent_live_r;
  wire change = fiq_enter | fiq_return;
  wire [2:0] depth_nxt = fiq_enter ? depth_r + 3'd1 : depth_r - 3'd1;
  sirv_gnrl_dfflr #(3) depth_dfflr (change, depth_nxt, depth_r, clk, rst_n);
  sirv_gnrl_dfflr #(1) live_dfflr (change, fiq_enter, parent_live_r, clk, rst_n);
  assign bank_sel = depth_r[0];
  assign hs_has_parent = depth_r > 3'd1;

  // 先用完整地址检查范围，防止局部地址截断造成回绕。分配时使用进入前的
  // 深度，实际传输和释放时使用进入后的深度。最外层使用原有机器陷入 CSR。
  wire [5:0] next_words = (|depth_r) ? GPRS + 6'd4 : GPRS;
  wire [5:0] frame_words = hs_has_parent ? GPRS + 6'd4 : GPRS;
  wire [31:0] next_size = {24'b0, next_words, 2'b0};
  wire [31:0] frame_size = {24'b0, frame_words, 2'b0};
  wire aligned = ~(|csr_insp[1:0]);
  assign hs_can_push = idle & (depth_r < `E203_HS_MAX_DEPTH) & aligned
                     & (csr_insp <= `E203_HS_TOP) & (csr_insp >= `E203_HS_LIMIT + next_size);
  wire pop_ok = (|depth_r) & aligned & (csr_insp >= `E203_HS_LIMIT)
              & (csr_insp <= `E203_HS_TOP - frame_size);
  assign hs_insp_we = change;
  assign hs_insp_wdata = fiq_enter ? csr_insp - next_size : csr_insp + frame_size;

  // 直接返回不发读命令。短 ISR 的 mret 必须等到后台写响应全部完成。
  // ready 只依赖已寄存状态，不依赖本拍的 mret 握手或有效请求。
  wire direct = idle & parent_live_r & pop_ok;
  assign hs_return_ready = direct | hs_pop_done;
  wire start_pop = idle & fiq_return_req & ~parent_live_r & pop_ok;
  wire bad_return = idle & fiq_return_req & ~pop_ok;
  wire start = fiq_enter | start_pop;

  // DTCM 为非零延迟从设备，最多一笔未完成。成功接收上一个响应时可并发
  // 下一命令。若下一命令未获仲裁，下拍由更新后的 count_r 保持同一命令。
  wire pending_r, retry_r;
  wire [5:0] count_r;
  wire [5:0] count_inc = count_r + 6'd1;
  wire last = count_inc == frame_words;
  assign hs2dtcm_icb_rsp_ready = (push | pop) & pending_r;
  wire rsp_fire = hs2dtcm_icb_rsp_valid & hs2dtcm_icb_rsp_ready;
  wire rsp_ok = rsp_fire & ~hs2dtcm_icb_rsp_err;
  wire rsp_bad = rsp_fire & hs2dtcm_icb_rsp_err;
  wire advance = rsp_ok & ~last;
  assign hs2dtcm_icb_cmd_valid = (push | pop) & (~pending_r | advance);
  wire cmd_fire = hs2dtcm_icb_cmd_valid & hs2dtcm_icb_cmd_ready;
  sirv_gnrl_dfflr #(1) pending_dfflr (cmd_fire | rsp_fire, cmd_fire, pending_r, clk, rst_n);
  sirv_gnrl_dfflr #(1) retry_dfflr (start | rsp_fire, rsp_bad, retry_r, clk, rst_n);
  sirv_gnrl_dfflr #(6) count_dfflr (start | advance, start ? 6'd0 : count_inc, count_r, clk, rst_n);

  // 压栈按 x1..x31、再按四个 CSR 的顺序向低地址写。出栈反序向高地址读。
  // 压栈取数对应本拍命令，出栈写回必须对应旧响应，不能使用预发命令编号。
  wire [5:0] cmd_count = advance ? count_inc : count_r;
  wire [5:0] push_slot = cmd_count + 6'd1;
  wire [5:0] slot = push ? push_slot : frame_words - count_r;
  wire csr_slot = slot > GPRS;
  assign hs_rf_idx = csr_slot ? 5'd0 : slot[4:0];
  assign hs_csr_idx = slot[1:0] - GPRS[1:0] - 2'd1;
  assign hs_rf_we = pop & rsp_ok & ~csr_slot;
  assign hs_csr_we = pop & rsp_ok & csr_slot;
  assign hs_rf_wdata = hs2dtcm_icb_rsp_rdata;
  wire [5:0] offset = push ? frame_words - push_slot : cmd_count;
  wire [31:0] word_addr = csr_insp + {24'b0, offset, 2'b0};
  assign hs2dtcm_icb_cmd_addr = word_addr[`E203_DTCM_ADDR_WIDTH-1:0];
  assign hs2dtcm_icb_cmd_read = pop;
  assign hs2dtcm_icb_cmd_wmask = push ? 4'hf : 4'h0;
  assign hs2dtcm_icb_cmd_wdata = push ? (csr_slot ? hs_csr_rdata : hs_rf_rdata) : 32'b0;

  // 同一字可重试一次。连续失败时保留当前组及 INSP，绝不返回半恢复现场。
  assign hs_push_done = push & rsp_ok & last;
  wire pop_last = pop & rsp_ok & last;
  wire failed = bad_return | (rsp_bad & retry_r);
  wire [2:0] state_nxt = failed ? FAULT :
                          fiq_enter ? PUSH :
                          start_pop ? POP :
                          pop_last ? RET :
                          (hs_push_done | fiq_return) ? IDLE : state_r;
  sirv_gnrl_dfflr #(3) state_dfflr (state_r != state_nxt, state_nxt, state_r, clk, rst_n);
endmodule
// HYBRID MODIFICATION END
