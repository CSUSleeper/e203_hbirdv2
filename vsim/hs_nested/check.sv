// 与工程 tb_top 一起展开，只驱动 SoC 的异步输入。每层独立记录进入前的状态。
`define NE tb_top.u_e203_soc_top.u_e203_subsys_top.u_e203_subsys_main.u_e203_cpu_top.u_e203_cpu.u_e203_core.u_e203_exu
`define NC `NE.u_e203_exu_csr
`define NH `NE.u_e203_hs_ctrl
module hs_nested_check;
  reg [15:0] irq = 0;
  integer depth = 0, entries = 0, returns = 0, traps = 0, writes = 0, words = 0;
  integer csr_writes = 0, responses = 0;
  integer n, mode, limit_hits = 0;
  reg [3:0] ids [0:3];
  reg [31:0] target [0:3], sp [0:3], frame [0:3][1:35];
  reg check_return = 0, reported = 0;
  reg [31:0] expected;
  wire [31:0] live_epc = `NC.csr_mepc;
  wire [31:0] live_status = `NC.csr_mstatus;
  wire [31:0] live_cause = `NC.csr_mcause;
  wire [31:0] live_tval = `NC.csr_mbadaddr;
  wire [3:0] id = `NE.fiq_id;
  wire [3:0] cur = `NE.fiq_current_id;

  initial begin
    if (!$value$plusargs("MODE=%d", mode)) $fatal(1,"missing MODE");
    force tb_top.u_e203_soc_top.fic_irq_a = irq;
    wait (`NE.core_wfi === 1'b1);
    repeat (5) @(negedge tb_top.clk);
    irq[5] = 1;
  end

  // 进入后的压栈阶段就拉高下一路，直至对应 mret 开始出栈才撤销当前源。
  // mode 0 两层，1 四层加等待源，2 栈空间不足，3 禁止嵌套，4 低优先级等待。
  always @(negedge tb_top.clk) begin
    if (tb_top.cycle_count > 13000) $fatal(1, "timeout pc=%h", tb_top.pc);
    if (`NE.hs_push_busy) begin
      if (mode == 1) begin
        case (cur)
          5: irq[3] = 1;
          3: irq[2] = 1;
          2: irq[1] = 1;
          1: irq[0] = 1;
        endcase
      end else if (cur == 5) begin
        if (mode == 4) irq[8] = 1;
        else irq[2] = 1;
      end
    end
    if (`NE.hs_pop_busy) irq[cur] = 0;
  end

  always @(posedge tb_top.clk) if (`NE.rst_n) begin
    if (`NH.depth_r !== depth[2:0] || `NE.fiq_active !== (depth != 0) ||
        (depth > 0 && cur !== ids[depth-1])) $fatal(1,"FIC/depth mismatch");
    if (`NE.hs_busy && !`NE.fiq_return && (`NE.pipe_flush_req || (tb_top.i_valid && tb_top.i_ready)))
      $fatal(1,"unexpected flush or issue");
    if (`NE.hs_fault || (`NE.hs_busy && (`NE.rf_wbck_ena || !`NE.oitf_empty)))
      $fatal(1,"unsafe hardware transfer");
    if (check_return) begin
      if (`NE.csr_insp !== sp[depth]) $fatal(1,"INSP mismatch");
      for (n=1; n<=31; n=n+1)
        if (`NE.u_e203_exu_regfile.rf_r[n] !== frame[depth][n]) $fatal(1,"x%0d mismatch", n);
      if (depth > 0 && {live_epc,live_status,live_cause,live_tval} !==
          {frame[depth][32],frame[depth][33],frame[depth][34],frame[depth][35]})
        $fatal(1,"parent CSR mismatch");
      check_return = 0;
    end
    if (depth == 4 && `NE.status_mie_r && `NE.fic_int_req[0]) begin
      if (`NE.hs_can_push || `NE.fiq_pending) $fatal(1,"depth cap");
      limit_hits = limit_hits + 1;
    end
    if (`NE.fiq_enter) begin
      if (depth > 0 && live_status[7:3] !== 5'b00001) $fatal(1,"wrong parent MIE/MPIE");
      $display("ENTER INT%0d level=%0d pc=%h insp=%h",id,depth+1,`NE.cmt_epc,`NE.csr_insp);
      if (depth >= 4 || !`NE.status_mie_r || `NE.hs_busy || !`NE.oitf_empty ||
          (depth > 0 && id >= cur)) $fatal(1,"unsafe entry");
      if (entries == 0 && (depth != 0 || id != 5)) $fatal(1,"first entry");
      if (mode == 1) begin
        case (entries)
          1: if (depth != 1 || id != 3) $fatal(1,"INT3");
          2: if (depth != 2 || id != 2) $fatal(1,"INT2");
          3: if (depth != 3 || id != 1) $fatal(1,"INT1");
          4: if (depth != 3 || id != 0 || returns != 1) $fatal(1,"INT0 not deferred");
        endcase
      end else if (entries == 1 && (id != (mode == 4 ? 8 : 2) || depth != (mode == 0 ? 1 : 0)))
        $fatal(1,"wrong second entry");
      ids[depth] = id;
      target[depth] = `NE.cmt_epc;
      sp[depth] = `NE.csr_insp;
      for (n=1; n<=31; n=n+1) frame[depth][n] = `NE.u_e203_exu_regfile.rf_r[n];
      frame[depth][32] = live_epc;
      frame[depth][33] = live_status;
      frame[depth][34] = live_cause;
      frame[depth][35] = live_tval;
      depth = depth + 1;
      entries = entries + 1;
      words = 0;
    end
    if (`NE.hs2dtcm_icb_cmd_valid && `NE.hs2dtcm_icb_cmd_ready) begin
      words = words + 1;
      n = `NE.hs2dtcm_icb_cmd_read ? (depth == 1 ? 32 : 36) - words : words;
      expected = sp[depth-1] - n*4;
      if (n < 1 || n > 35 || expected < 32'h9000ec00 || expected >= 32'h9000f000 ||
          `NE.hs2dtcm_icb_cmd_addr !== expected[15:0]) $fatal(1,"address mismatch");
      if (!`NE.hs2dtcm_icb_cmd_read && `NE.hs2dtcm_icb_cmd_wdata !== frame[depth-1][n])
        $fatal(1,"saved word %0d mismatch", n);
    end
    if (`NE.hs2dtcm_icb_rsp_valid && `NE.hs2dtcm_icb_rsp_ready) begin
      if (`NE.hs2dtcm_icb_rsp_err) $fatal(1,"unexpected bus error");
      responses = responses + 1;
    end
    if (`NE.hs_push_done) begin
      if (responses != words) $fatal(1,"push response count");
      responses = 0;
      if (words != (depth == 1 ? 31 : 35) ||
          `NE.hs_insp_wdata !== sp[depth-1] - words*4) $fatal(1,"push length");
      words = 0;
    end
    if (`NE.hs_rf_we) writes = writes + 1;
    if (`NE.hs_csr_we) begin
      if (`NE.hs_rf_we || `NE.hs_csr_idx !== 3 - csr_writes) $fatal(1,"CSR slot");
      csr_writes = csr_writes + 1;
    end
    if (`NE.cmt_mret_ena && !`NE.fiq_return) begin
      if (!`NE.hs_csr_restore || `NE.hs_busy || `NE.hs_insp_we) $fatal(1,"ordinary mret");
      traps = traps + 1;
    end
    if (`NE.fiq_return) begin
      $display("RETURN INT%0d level=%0d pc=%h insp=%h",cur,depth,`NE.pipe_flush_pc,`NE.csr_insp);
      if (!`NE.hs_pop_done || words != (depth == 1 ? 31 : 35) || writes != 31 ||
          `NE.pipe_flush_pc !== target[depth-1]) $fatal(1,"wrong return");
      if (responses != words || csr_writes != (depth == 1 ? 0 : 4)) $fatal(1,"pop count");
      responses = 0;
      csr_writes = 0;
      writes = 0;
      words = 0;
      depth = depth - 1;
      returns = returns + 1;
      check_return = 1;
    end
    if (!reported && tb_top.pc_write_to_host_cnt == 1) begin
      reported = 1;
      if (depth || entries != (mode == 1 ? 5 : 2) || returns != entries ||
          traps != entries || (mode == 1 && !limit_hits) || tb_top.x3 !== 1)
        $fatal(1,"incomplete scenario");
      $display("HS_CHECK_PASS mode=%0d entries=%0d returns=%0d traps=%0d",mode,entries,returns,traps);
    end
  end
endmodule
