// FIQ MODIFICATION BEGIN
// 快速中断向量查询。只允许一个未完成请求，编号由 FIC 锁定至响应握手。
`include "e203_defines.v"

module e203_ivt_ctrl (
  input         clk,             // clk_aon，与 FIC 和表的控制端同域
  input         rst_n,           // 低有效复位，清空未完成事务
  input         fiq,             // FIC 发起向量查询，握手前保持
  input  [3:0]  fiq_id,          // FIC 本次锁存的中断编号
  output        ivt_req_ready,   // 已可接收查询，和专用读命令同时握手
  output        ivt_rsp_valid,   // 向量查询结果有效
  input         ivt_rsp_ready,   // FIC 采纳或丢弃本次查询结果
  output        ivt_rsp_err,     // 未配置或入口未按半字对齐
  output [31:0] ivt_rsp_pc,      // 送 EXU 的绝对 ISR 入口地址
  output        rd_cmd_valid,    // 向 IVT_SRAM 提交一次专用读
  input         rd_cmd_ready,    // IVT_SRAM 接纳专用读
  output [5:0]  rd_cmd_addr,     // 表内字节偏移，编号乘 4
  input         rd_rsp_valid,    // SRAM 同步读响应有效
  output        rd_rsp_ready,    // 可以释放 SRAM 读端口
  input         rd_rsp_err,      // 所选表项尚未初始化
  input  [31:0] rd_rsp_rdata     // 所选表项的 32 位数据
);
  // 请求握手沿由 SRAM 采样地址，直到结果被消费前禁止下一笔查询。
  wire busy_r;
  assign rd_cmd_addr   = {fiq_id, 2'b00};
  assign rd_cmd_valid  = fiq & ~busy_r;
  assign ivt_req_ready = rd_cmd_ready & ~busy_r;
  wire issue = rd_cmd_valid & rd_cmd_ready;
  wire finish = ivt_rsp_valid & ivt_rsp_ready;
  sirv_gnrl_dfflr #(1) busy_dfflr (issue | finish, issue, busy_r, clk, rst_n);

  // OITF 可能仍在等同一 SRAM 的 ICB 响应。Core 暂不能接纳时立即缓存
  // 查询结果，避免长指令和向量读互相等待。无反压时旁路直达提交级。
  sirv_gnrl_bypbuf #(.DP(1), .DW(33)) u_vec_rsp (
    .i_vld (rd_rsp_valid),
    .i_rdy (rd_rsp_ready),
    .i_dat ({rd_rsp_err | rd_rsp_rdata[0], rd_rsp_rdata}),
    .o_vld (ivt_rsp_valid),
    .o_rdy (ivt_rsp_ready),
    .o_dat ({ivt_rsp_err, ivt_rsp_pc}),
    .clk   (clk),
    .rst_n (rst_n)
  );
endmodule
// FIQ MODIFICATION END
