// FIQ MODIFICATION BEGIN
// E203 公共快速中断控制器。同步器位于 e203_irq_sync，所有输入均已同域。
// 电平由外设撤销。仲裁、查询和真正进入陷入上下文是三个独立事件。
`include "e203_defines.v"

module e203_fic (
  input  clk,                        // CPU 的 clk_aon，WFI 时继续采样
  input  rst_n,                      // 低有效，异步置复位、同步释放
  input  [`E203_FIC_IRQ_NUM-1:0] fic_irq_r, // 已同步的 16 路高有效电平

  input  csr_ier_we,                 // CSR 指令已获提交许可且选中 IER
  input  [15:0] csr_ier_wdata,       // CSR 读改写运算后的低 16 位
  output [15:0] fic_ier,             // 各源独立使能，供 CSR 读回
  output [15:0] fic_int_req,         // 未屏蔽的电平采样值，供 CSR 读回
  output [15:0] fic_vec_fault,       // 未初始化或奇地址表项的故障位
  output fiq_active,                 // 当前存在已正式接纳的 FIQ
  output [3:0] fiq_current_id,       // 已接纳的编号，仅在 fiq_active 时有效

  input  core_fiq_allow,             // Core 的全局许可，含特权及调试条件
  input  core_fiq_nest_en,           // Core 已有安全可抢占的父级现场
  input  core_fiq_block,             // 原子操作等暂时不可打断的区间
  input  core_fiq_take,              // 本次向量被提交级正式采用
  input  core_fiq_done,              // 当前 FIQ 对应的 mret 正式提交
  input  core_fiq_kill,              // 其它陷入或返回使查询上下文失效
  output fiq_wakeup,                 // 唤醒不要求全局 MIE 置位
  output fiq_pending,                // 有可响应的源，查询期间优先于普通 IRQ
  output fiq_entry_valid,            // 入口地址就绪且候选仍有效，送提交级
  output fic_busy,                   // 从锁存编号到消费响应，供时钟控制使用

  output fiq,                        // IVT 查询请求 valid，等待 ready 时保持
  output [`E203_FIC_ID_WIDTH-1:0] fiq_id, // 锁存的查询编号，保持至响应消费
  input  ivt_req_ready,              // IVT_CTRL 可以接收编号
  input  ivt_rsp_valid,              // IVT_CTRL 已返回对应表项
  input  ivt_rsp_err,                // 该表项不可作为入口地址
  output ivt_rsp_ready               // 正式接纳或丢弃，释放该笔响应
);

  // 分四组寻找最低置位编号。输入全零时输出 0，另用有效位区分 INT0。
  function [3:0] first_id;
    input [15:0] req;
    reg [1:0] grp;
    reg [3:0] bits;
    begin
      grp = (|req[3:0])   ? 2'd0 :
            (|req[7:4])   ? 2'd1 :
            (|req[11:8])  ? 2'd2 : 2'd3;
      case (grp)
        2'd0: bits = req[3:0];
        2'd1: bits = req[7:4];
        2'd2: bits = req[11:8];
        default: bits = req[15:12];
      endcase
      first_id = (|req) ? {grp, (bits[0] ? 2'd0 : bits[1] ? 2'd1 :
                                  bits[2] ? 2'd2 : 2'd3)} : 4'b0;
    end
  endfunction

  wire [15:0] int_req_r;
  wire [15:0] ier_r;
  wire [15:0] vec_fault_r;
  wire [15:0] parent_mask_r;
  wire        cur_valid_r;
  wire [3:0]  cur_id_r;
  wire [3:0]  sel_id_r;
  wire        kill_r;

  sirv_gnrl_dffr  #(16) int_req_dffr (fic_irq_r, int_req_r, clk, rst_n);
  sirv_gnrl_dfflr #(16) ier_dfflr (csr_ier_we, csr_ier_wdata, ier_r, clk, rst_n);
  assign fic_int_req    = int_req_r;
  assign fic_ier        = ier_r;
  assign fic_vec_fault  = vec_fault_r;
  assign fiq_active     = cur_valid_r;
  assign fiq_current_id = cur_id_r;

  // 正在处理及被抢占的源不重复进入。撤销请求或修改 IER 都不能弹出父级。
  wire [15:0] cur_mask = cur_valid_r ? (16'b1 << cur_id_r) : 16'b0;
  wire [15:0] enabled = ier_r & ~vec_fault_r & ~parent_mask_r & ~cur_mask;
  assign fiq_wakeup = |(int_req_r & enabled);

  // 编号严格递减才能抢占。INT0 对应的抢占掩码为零。
  wire [15:0] prio_mask = ~cur_valid_r ? 16'hffff :
                          core_fiq_nest_en ? (cur_mask - 16'd1) : 16'b0;
  // 同步器末级的最新电平负责最终复核，避免多等一拍才发现撤销或高优先级请求。
  // 与普通 IRQ 同拍到达时也立即预留优先权。发起查询前要等 INT_REQ 记录该源。
  wire [15:0] eligible = fic_irq_r & enabled & prio_mask;
  wire [3:0]  arb_id   = first_id(eligible);
  assign fiq_pending = core_fiq_allow & ~core_fiq_block & (|eligible);

  localparam FIC_IDLE = 2'd0;
  localparam FIC_REQ  = 2'd1;
  localparam FIC_WAIT = 2'd2;
  wire [1:0] state_r;
  wire idle = (state_r == FIC_IDLE);
  wire waiting = (state_r == FIC_WAIT);
  assign fic_busy = ~idle;
  assign fiq      = (state_r == FIC_REQ);
  assign fiq_id   = sel_id_r;

  // 发出后即使取消也完成原握手，直至旧响应被消费才可复用编号。
  // kill_r 记住短暂失效，旧请求恢复电平也必须重新查表。
  wire start = idle & fiq_pending & int_req_r[arb_id] & ~csr_ier_we
             & ~core_fiq_done & ~core_fiq_kill;
  wire stale = ~fiq_pending | (arb_id != sel_id_r);
  wire cancel = stale | core_fiq_done | core_fiq_kill;
  wire discard = kill_r | cancel;
  wire req_hsked = fiq & ivt_req_ready;
  assign ivt_rsp_ready = waiting & (discard | core_fiq_take | (ivt_rsp_valid & ivt_rsp_err));
  wire rsp_hsked = ivt_rsp_valid & ivt_rsp_ready;

  // take/kill 是提交仲裁的结果，不允许组合反馈到提交候选信号。
  assign fiq_entry_valid = waiting & ivt_rsp_valid & ~ivt_rsp_err & ~kill_r & ~stale;
  wire [1:0] state_nxt = idle ? (start ? FIC_REQ : FIC_IDLE) :
                         fiq ? (req_hsked ? FIC_WAIT : FIC_REQ) :
                         (waiting & ~rsp_hsked) ? FIC_WAIT : FIC_IDLE;
  sirv_gnrl_dfflr #(2) state_dfflr (state_nxt != state_r, state_nxt, state_r, clk, rst_n);
  sirv_gnrl_dfflr #(4) sel_id_dfflr (start, arb_id, sel_id_r, clk, rst_n);
  wire kill_set = fic_busy & cancel;
  sirv_gnrl_dfflr #(1) kill_dfflr (kill_set | rsp_hsked, ~rsp_hsked, kill_r, clk, rst_n);

  // 错误源隔离到软件关闭对应 IER 位，防止坏表项持续占用查询通道。
  wire bad_vec = rsp_hsked & ivt_rsp_err & ~discard;
  wire [15:0] fault_set = bad_vec ? (16'b1 << sel_id_r) : 16'b0;
  wire [15:0] fault_nxt = (vec_fault_r | fault_set) & (csr_ier_we ? csr_ier_wdata : ier_r);
  sirv_gnrl_dfflr #(16) fault_dfflr (bad_vec | csr_ier_we, fault_nxt, vec_fault_r, clk, rst_n);

  // 只在 Core 正式进入或退出时改变服务状态。父级位图不保存 PC 或寄存器现场。
  // 严格高优先级抢占保证父级中编号最小的那一位就是直接父级。
  wire enter = core_fiq_take & fiq_entry_valid;
  wire leave = core_fiq_done & cur_valid_r;
  wire change = enter | leave;
  wire [3:0] parent_id = first_id(parent_mask_r);
  wire [15:0] parent_nxt = enter ? (parent_mask_r | cur_mask) :
                                   (parent_mask_r & ~(16'b1 << parent_id));
  wire [3:0] cur_id_nxt = enter ? sel_id_r : parent_id;
  wire cur_valid_nxt = enter | (|parent_mask_r);
  sirv_gnrl_dfflr #(16) parent_dfflr (change, parent_nxt, parent_mask_r, clk, rst_n);
  sirv_gnrl_dfflr #(4)  cur_id_dfflr (change, cur_id_nxt, cur_id_r, clk, rst_n);
  sirv_gnrl_dfflr #(1)  cur_valid_dfflr (change, cur_valid_nxt, cur_valid_r, clk, rst_n);
endmodule
// FIQ MODIFICATION END
