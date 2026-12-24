// VCS MODIFICATION BEGIN
// 方案四的上下文切换引擎。每个活动层保留接纳时的实际位图，
// 编号与父子关系仍归 FIC 管理。单个 RegFile，无影子组、无尾链。
`include "e203_defines.v"

module e203_cse (
  input         clk,              // EXU 时钟，整个搬运阶段保持开启
  input         rst_n,            // 低有效复位，撤销未完成帧
  input         fiq_enter,        // Commit 正式选中向量且完成重定向
  input  [31:0] ivt_rsp_mask,     // 和本次 ISR 入口一起锁存的保护位图
  input         fiq_return_req,   // 区分普通陷入后，当前 FIQ 的有效 mret
  input         fiq_return,       // mret 重定向握手，启动通用寄存器恢复
  output        cse_can_enter,    // 本帧已完成且容量允许建立下一帧
  output        cse_nested,       // 栈顶含父级四个陷入 CSR
  output        cse_return_ready, // 父级控制状态已就绪，可以正式重定向
  output        cse_busy,         // 含 CSR 预读与等待提交，锁住新抢占
  output        cse_saving,       // 允许 EIA 在保存阶段检查写依赖
  output        cse_restoring,    // 返回流可在恢复阶段按依赖提前执行
  output        cse_save_done,    // 本层现场已全部保存，单拍
  output        cse_pop_done,     // 最终释放当前紧凑帧，单拍
  output        cse_fault,        // 同一字连续两次失败或返回越界，冻结至复位
  output [31:0] cse_ready_mask,   // 1 表示此项无待处理的保存或恢复

  input  [31:0] csr_insp,         // 独立栈指针，指向已分配的最低字节
  output        cse_insp_we,      // 仅在进入和实际释放时写入指针
  output [31:0] cse_insp_wdata,   // 向低地址分配，最后一笔恢复成功后释放
  output [4:0]  cse_rf_ridx,      // 本拍待发保存命令的通用寄存器号
  input  [31:0] cse_rf_rdata,     // RegFile 专用保存读数据
  output [4:0]  cse_rf_widx,      // 先前已发读命令对应的恢复目标
  output        cse_rf_we,        // 读响应成功才写回
  output [1:0]  cse_csr_idx,      // 0..3 依次为 mepc、mstatus、mcause、mtval
  input  [31:0] cse_csr_rdata,    // 抢占当拍捕获的父级状态
  output        cse_csr_we,       // 先恢复到暂存，mret 生效才更新架构 CSR

  output        cse2dtcm_icb_cmd_valid, // DTCM 命令请求，未接受时保持
  input         cse2dtcm_icb_cmd_ready, // 仲裁器接收命令
  output [`E203_DTCM_ADDR_WIDTH-1:0] cse2dtcm_icb_cmd_addr, // 局部字节地址
  output        cse2dtcm_icb_cmd_read,  // 1 恢复读，0 保存写
  output [31:0] cse2dtcm_icb_cmd_wdata, // 保存数据
  output [3:0]  cse2dtcm_icb_cmd_wmask, // 写入整字
  input         cse2dtcm_icb_rsp_valid, // 返回本主设备的响应
  output        cse2dtcm_icb_rsp_ready, // 已有命令等待响应
  input         cse2dtcm_icb_rsp_err,   // 本字失败，不推进、不写回
  input  [31:0] cse2dtcm_icb_rsp_rdata, // 返回的 GPR 或父级 CSR 数据
  output [31:0] cse_restore_data        // 对应响应的恢复写数据
);

  localparam IDLE = 3'd0, SAVE = 3'd1, SAVE_CSR = 3'd2, PRE_CSR = 3'd3,
             WAIT_RET = 3'd4, RESTORE = 3'd5, FAULT = 3'd6;
  localparam AW = `E203_DTCM_ADDR_WIDTH;
  localparam integer LEVELS = `E203_CSE_LEVELS;
  localparam [AW-1:0] WORD_BYTES = {{(AW-3){1'b0}},3'd4};
  localparam [AW-1:0] CSR_BYTES = {{(AW-5){1'b0}},5'd16};
  wire [2:0] state_r, depth_r;
  wire idle = state_r == IDLE;
  wire save_gpr = state_r == SAVE;
  wire save_csr = state_r == SAVE_CSR;
  wire pre_csr = state_r == PRE_CSR;
  wire wait_ret = state_r == WAIT_RET;
  assign cse_saving = save_gpr | save_csr;
  assign cse_restoring = state_r == RESTORE;
  assign cse_fault = state_r == FAULT;
  assign cse_busy = ~idle & ~cse_fault;
  assign cse_nested = depth_r > 3'd1;
  wire active = cse_saving | pre_csr | cse_restoring;

  // R1 按层留存。x0 恒为零，不占槽。直到最后一个恢复响应才回收该层。
  // 重新编程 EIVT 不会改变在途帧的解释。深度 0 时不读取非法数组下标。
  wire [31:0] new_mask = {ivt_rsp_mask[31:1], 1'b0};
  wire [30:0] masks [0:LEVELS-1];
  genvar i;
  generate
    for (i=0; i<LEVELS; i=i+1) begin: frame
      sirv_gnrl_dfflr #(31) mask_dfflr
        (fiq_enter & (depth_r == i[2:0]), new_mask[31:1], masks[i], clk, rst_n);
    end
  endgenerate
  wire [2:0] top_index = (|depth_r) ? depth_r - 3'd1 : 3'd0;
  wire [31:0] frame_mask = {masks[top_index], 1'b0};
  wire [2:0] depth_nxt = fiq_enter ? depth_r + 3'd1 : depth_r - 3'd1;
  sirv_gnrl_dfflr #(3) depth_dfflr
    (fiq_enter | cse_pop_done, depth_nxt, depth_r, clk, rst_n);

  // 以八个 4 位小组计算置位数。栈帧只包含实际保存的字，不留空槽。
  function [2:0] bits4;
    input [3:0] a;
    begin
      bits4 = {2'b0,a[0]} + {2'b0,a[1]} + {2'b0,a[2]} + {2'b0,a[3]};
    end
  endfunction
  function [5:0] words;
    input [31:0] mask;
    reg [3:0] g0, g1, g2, g3;
    begin
      g0 = {1'b0,bits4(mask[3:0])} + {1'b0,bits4(mask[7:4])};
      g1 = {1'b0,bits4(mask[11:8])} + {1'b0,bits4(mask[15:12])};
      g2 = {1'b0,bits4(mask[19:16])} + {1'b0,bits4(mask[23:20])};
      g3 = {1'b0,bits4(mask[27:24])} + {1'b0,bits4(mask[31:28])};
      words = {2'b0,g0} + {2'b0,g1} + {2'b0,g2} + {2'b0,g3};
    end
  endfunction
  wire new_nested = |depth_r;
  wire [5:0] new_words = words(new_mask) + (new_nested ? 6'd4 : 6'd0);
  wire [31:0] new_base = csr_insp - {24'b0,new_words,2'b0};
  wire aligned = ~(|csr_insp[1:0]);
  // 查询之前尚无位图，用最坏帧大小做预检，实际分配量由本次位图决定。
  assign cse_can_enter = idle & (depth_r < LEVELS[2:0]) & aligned
                       & (csr_insp <= `E203_CSE_TOP)
                       & (csr_insp >= `E203_CSE_LIMIT + (new_nested ? 32'd140 : 32'd124));
  wire frame_ok = new_nested & aligned & (csr_insp >= `E203_CSE_LIMIT)
                & (csr_insp <= `E203_CSE_TOP);
  wire pre_start = idle & fiq_return_req & cse_nested & frame_ok;
  wire bad_return = idle & fiq_return_req & ~frame_ok;
  // 只依赖已寄存的状态。PRE_CSR 的启动不等待 mret 提交，避免循环等待。
  assign cse_return_ready = (idle & ~cse_nested & frame_ok) | wait_ret;

  // R3 只记录经成功响应确认的项，R2 由 R1 和 R3 直接导出。
  // 进入和真正 mret 各清一次进度。一次只搬运一个方向，两方向共用 R3。
  wire [31:0] progress_r;
  wire [31:0] remaining = frame_mask & ~progress_r;
  // 子级释放后栈顶回到已保存的父帧，不能把刚结束的子级进度套到父级。
  assign cse_ready_mask = (save_gpr | cse_restoring) ? ~remaining : 32'hffff_ffff;
  wire [4:0] issued_idx_r;
  wire [31:0] issued_bit = 32'b1 << issued_idx_r;
  wire [31:0] after_rsp = remaining & ~issued_bit;
  wire [1:0] csr_count_r;
  wire csr_phase = save_csr | pre_csr;
  wire last = csr_phase ? (&csr_count_r) : (~|after_rsp);

  // 非零延迟的 DTCM，至多一笔未完成。上一个成功响应可与下一命令同拍。
  // count、进度、游标都按响应推进，命令握手只锁存响应归属。
  wire pending_r, retry_r;
  assign cse2dtcm_icb_rsp_ready = active & pending_r;
  wire rsp_fire = cse2dtcm_icb_rsp_valid & cse2dtcm_icb_rsp_ready;
  wire rsp_ok = rsp_fire & ~cse2dtcm_icb_rsp_err;
  wire rsp_bad = rsp_fire & cse2dtcm_icb_rsp_err;
  wire advance = rsp_ok & ~last;
  assign cse2dtcm_icb_cmd_valid = active & (~pending_r | advance);
  wire cmd_fire = cse2dtcm_icb_cmd_valid & cse2dtcm_icb_cmd_ready;
  sirv_gnrl_dfflr #(1) pending_dfflr (cmd_fire | rsp_fire, cmd_fire, pending_r, clk, rst_n);
  sirv_gnrl_dfflr #(1) retry_dfflr (rsp_fire, rsp_bad, retry_r, clk, rst_n);
  wire clear_progress = fiq_enter | fiq_return;
  wire gpr_ok = rsp_ok & ~csr_phase;
  sirv_gnrl_dfflr #(32) progress_dfflr
    (clear_progress | gpr_ok, clear_progress ? 32'b0 : (progress_r | issued_bit),
     progress_r, clk, rst_n);

  // 保存取最低编号，恢复取最高编号。只对剩余位中的一个置位项发命令。
  // 尚未接收的命令若遇背压，下拍更新后的 remaining 仍给出同一编号。
  // 分组编码缩短优先级链。恢复方向将位序和索引同时翻转。
  function [4:0] first_one;
    input [31:0] m;
    reg [15:0] half;
    reg [7:0] octet;
    reg [3:0] nibble;
    reg [4:0] idx;
    begin
      idx[4] = ~(|m[15:0]);
      half = idx[4] ? m[31:16] : m[15:0];
      idx[3] = ~(|half[7:0]);
      octet = idx[3] ? half[15:8] : half[7:0];
      idx[2] = ~(|octet[3:0]);
      nibble = idx[2] ? octet[7:4] : octet[3:0];
      idx[1:0] = nibble[0] ? 2'd0 : nibble[1] ? 2'd1 : nibble[2] ? 2'd2 : 2'd3;
      first_one = idx;
    end
  endfunction
  wire [31:0] cmd_mask = pending_r ? after_rsp : remaining;
  wire [31:0] reversed;
  genvar j;
  generate
    for (j=0; j<32; j=j+1) begin: reverse_mask
      assign reversed[j] = cmd_mask[31-j];
    end
  endgenerate
  wire [4:0] cmd_idx = first_one(cse_restoring ? reversed : cmd_mask)
                     ^ {5{cse_restoring}};
  sirv_gnrl_dfflr #(5) idx_dfflr
    (cmd_fire & ~csr_phase, cmd_idx, issued_idx_r, clk, rst_n);
  assign cse_rf_ridx = save_gpr ? cmd_idx : 5'b0;
  assign cse_rf_widx = issued_idx_r;
  assign cse_rf_we = cse_restoring & rsp_ok;
  assign cse_restore_data = cse2dtcm_icb_rsp_rdata;
  wire [1:0] csr_inc = csr_count_r + 2'd1;
  sirv_gnrl_dfflr #(2) csr_count_dfflr
    (fiq_enter | pre_start | (csr_phase & rsp_ok),
     (fiq_enter | pre_start) ? 2'b0 : csr_inc, csr_count_r, clk, rst_n);
  assign cse_csr_idx = pre_csr ? ~csr_count_r : (advance ? csr_inc : csr_count_r);
  assign cse_csr_we = pre_csr & rsp_ok;

  // 栈顶先整体扣减。x1..x31 的选中项按地址递减写入，之后追加父级 CSR。
  // 恢复时从低地址反向读。嵌套先取四个 CSR，再提交 mret 并恢复 GPR。
  wire [AW-1:0] cursor_r;
  wire [AW-1:0] base = csr_insp[AW-1:0];
  wire [AW-1:0] step = cse_saving ? cursor_r - WORD_BYTES : cursor_r + WORD_BYTES;
  wire [AW-1:0] cursor_nxt = fiq_enter ? base - WORD_BYTES :
                             pre_start ? base :
                             fiq_return ? (cse_nested ? base + CSR_BYTES : base) : step;
  sirv_gnrl_dfflr #(AW) cursor_dfflr
    (fiq_enter | pre_start | fiq_return | rsp_ok, cursor_nxt, cursor_r, clk, rst_n);
  assign cse2dtcm_icb_cmd_addr = advance ? step : cursor_r;
  assign cse2dtcm_icb_cmd_read = ~cse_saving;
  assign cse2dtcm_icb_cmd_wdata = save_csr ? cse_csr_rdata : cse_rf_rdata;
  assign cse2dtcm_icb_cmd_wmask = cse_saving ? 4'hf : 4'h0;

  wire save_last = save_gpr & rsp_ok & last;
  wire csr_last = save_csr & rsp_ok & last;
  wire pre_last = pre_csr & rsp_ok & last;
  wire restore_last = cse_restoring & rsp_ok & last;
  wire empty_return = fiq_return & ~(|frame_mask);
  assign cse_save_done = (fiq_enter & ~(|new_words)) | (save_last & ~cse_nested) | csr_last;
  assign cse_pop_done = empty_return | restore_last;
  assign cse_insp_we = fiq_enter | cse_pop_done;
  // 最后一笔 GPR 读地址加 4 即原栈顶。空位图只需归还父级 CSR 空间。
  assign cse_insp_wdata = fiq_enter ? new_base :
                         empty_return ? csr_insp + (cse_nested ? 32'd16 : 32'd0) :
                         {csr_insp[31:AW],cursor_r} + 32'd4;

  // 同一字重试一次。若持续出错，停在当前现场直至复位，不继续发射。
  wire failed = bad_return | (rsp_bad & retry_r);
  wire [2:0] state_nxt = failed ? FAULT :
                         fiq_enter ? ((|new_mask) ? SAVE : (new_nested ? SAVE_CSR : IDLE)) :
                         save_last ? (cse_nested ? SAVE_CSR : IDLE) :
                         csr_last ? IDLE :
                         pre_start ? PRE_CSR :
                         pre_last ? WAIT_RET :
                         fiq_return ? ((|frame_mask) ? RESTORE : IDLE) :
                         restore_last ? IDLE : state_r;
  sirv_gnrl_dfflr #(3) state_dfflr (state_nxt != state_r, state_nxt, state_r, clk, rst_n);
endmodule
// VCS MODIFICATION END
