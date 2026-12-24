// FIQ MODIFICATION BEGIN
  // VCS MODIFICATION BEGIN
// EIVT 使用 16×64 位单端口同步 SRAM。专用查询返回整项，ICB 按字访问。
  // VCS MODIFICATION END
`include "e203_defines.v"

module e203_ivt_sram (
  input         clk,           // clk_aon，控制器工作时钟
  input         rst_n,         // 低有效复位，重置有效位和响应状态
  input         test_mode,     // 透传至 E203 的 SRAM 门控时钟
  input         tcm_cgstop,    // 沿用原 TCM 关闭时钟门控控制
  input         rd_cmd_valid,  // IVT_CTRL 专用读请求
  output        rd_cmd_ready,  // 接受专用读
  // VCS MODIFICATION BEGIN
  input  [6:0]  rd_cmd_addr,   // 读地址，表内字节偏移
  // VCS MODIFICATION END
  output        rd_rsp_valid,  // 专用读结果有效
  input         rd_rsp_ready,  // IVT_CTRL 可以接收结果
  output        rd_rsp_err,    // 读到了复位后尚未写入的表项
  // VCS MODIFICATION BEGIN
  output [63:0] rd_rsp_rdata,  // 同一行的位图和入口，无分拍拼接
  // VCS MODIFICATION END
  input         icb_cmd_valid, // BIU 数据访问命令有效
  output        icb_cmd_ready, // 当前允许 BIU 命令握手
  input  [31:0] icb_cmd_addr,  // BIU 已译码的物理字节地址
  input         icb_cmd_read,  // 1 读，0 写
  input  [31:0] icb_cmd_wdata, // 写数据，按字节通道对齐
  input  [3:0]  icb_cmd_wmask, // 字节写使能
  output        icb_rsp_valid, // ICB 读写响应有效
  input         icb_rsp_ready, // BIU 可以接收响应
  output        icb_rsp_err,   // 未初始化时拒绝部分字节写
  output [31:0] icb_rsp_rdata  // ICB 读数据，未初始化读零
);
  // 只对尚未被接收的命令仲裁。专用读优先，已接受的 ICB 响应不会被覆盖。
  wire cmd_ready;
  wire cmd_valid = rd_cmd_valid | icb_cmd_valid;
  assign rd_cmd_ready  = cmd_ready;
  assign icb_cmd_ready = cmd_ready & ~rd_cmd_valid;
  // VCS MODIFICATION BEGIN
  wire [6:0] cmd_addr = rd_cmd_valid ? rd_cmd_addr : icb_cmd_addr[6:0];
  wire cmd_read = rd_cmd_valid | icb_cmd_read;
  wire high_word = cmd_addr[2];
  // 两个字独立记录初始化状态。只有两个字都已完成首次 SW 才能取向量。
  // 允许显式空位图，未配置的位图不能被默认为不需保护。
  wire [31:0] init_r;
  wire word_init = init_r[cmd_addr[6:2]];
  wire pair_init = init_r[{cmd_addr[6:3],1'b0}] & init_r[{cmd_addr[6:3],1'b1}];
  wire initialized = rd_cmd_valid ? pair_init : word_init;
  wire reject = ~cmd_read & ~word_init & ~(&icb_cmd_wmask);
  wire init_we = cmd_valid & cmd_ready & ~cmd_read & ~reject;
  wire [31:0] init_nxt = init_r | (32'b1 << cmd_addr[6:2]);
  sirv_gnrl_dfflr #(32) init_dfflr (init_we, init_nxt, init_r, clk, rst_n);
  wire [7:0] byte_mask = high_word ? {icb_cmd_wmask,4'b0} : {4'b0,icb_cmd_wmask};

  // 将 ICB 半行选择随请求保留，响应反压期间不使用下一笔命令的地址。
  wire rsp_valid;
  wire [3:0] rsp_usr;
  wire [63:0] rsp_data;
  wire rsp_rd = rsp_usr[2];
  wire rsp_ready = rsp_rd ? rd_rsp_ready : icb_rsp_ready;
  assign rd_rsp_valid  = rsp_valid & rsp_rd;
  assign icb_rsp_valid = rsp_valid & ~rsp_rd;
  assign rd_rsp_err    = ~rsp_usr[1];
  assign icb_rsp_err   = rsp_usr[0];
  assign rd_rsp_rdata  = rsp_data;
  assign icb_rsp_rdata = ~rsp_usr[1] ? 32'b0 :
                         rsp_usr[3] ? rsp_data[63:32] : rsp_data[31:0];

  wire ram_cs, ram_we, clk_ram;
  wire [3:0] ram_addr;
  wire [7:0] ram_wem;
  wire [63:0] ram_din, ram_dout;
  sirv_1cyc_sram_ctrl #(.DW(64), .MW(8), .AW(7), .AW_LSB(3), .USR_W(4))
  // VCS MODIFICATION END
  u_ivt_ram_ctrl (
    .sram_ctrl_active (),
    .tcm_cgstop       (tcm_cgstop),
    .uop_cmd_valid    (cmd_valid),
    .uop_cmd_ready    (cmd_ready),
    .uop_cmd_read     (cmd_read | reject),
    .uop_cmd_addr     (cmd_addr),
  // VCS MODIFICATION BEGIN
    .uop_cmd_wdata    ({2{icb_cmd_wdata}}),
    .uop_cmd_wmask    (byte_mask),
    .uop_cmd_usr      ({high_word, rd_cmd_valid, initialized, reject}),
  // VCS MODIFICATION END
    .uop_rsp_valid    (rsp_valid),
    .uop_rsp_ready    (rsp_ready),
    .uop_rsp_rdata    (rsp_data),
    .uop_rsp_usr      (rsp_usr),
    .ram_cs           (ram_cs),
    .ram_we           (ram_we),
    .ram_addr         (ram_addr),
    .ram_wem          (ram_wem),
    .ram_din          (ram_din),
    .ram_dout         (ram_dout),
    .clk_ram          (clk_ram),
    .test_mode        (test_mode),
    .clk              (clk),
    .rst_n            (rst_n)
  );

  // 与原有通用 RAM 相同，未使用的关断、深睡、浅睡控制均保持正常工作态。
  // VCS MODIFICATION BEGIN
  sirv_gnrl_ram #(.DP(16), .DW(64), .MW(8), .AW(4), .FORCE_X2ZERO(0))
  // VCS MODIFICATION END
  u_ivt_ram (
    .sd    (1'b0),
    .ds    (1'b0),
    .ls    (1'b0),
    .rst_n (rst_n),
    .clk   (clk_ram),
    .cs    (ram_cs),
    .we    (ram_we),
    .addr  (ram_addr),
    .din   (ram_din),
    .wem   (ram_wem),
    .dout  (ram_dout)
  );
endmodule
// FIQ MODIFICATION END
