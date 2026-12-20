// 复用原 SoC 仿真顶层。UART1 测试仅观测，脉冲测试只在外设输出注入一拍事件。
`define RM tb_top.u_e203_soc_top.u_e203_subsys_top.u_e203_subsys_main
`define RE `RM.u_e203_cpu_top.u_e203_cpu.u_e203_core.u_e203_exu
`define RP `RM.u_e203_subsys_plic.u_sirv_plic_top
module fiq_route_check;
  integer external_count = 0, fast_count = 0, done_count = 0, uart_count = 0;
  reg uart_prev = 0;
  reg reported = 0;
  wire pulse = $test$plusargs("PULSE_TEST");
  wire [15:0] sel = `RM.fiq_sel;
  wire [15:0] src = `RM.periph_irq;
  wire [15:0] plic_in = `RP.plic_irq_i[16:1];
  wire [15:0] fic_in = `RE.u_e203_fic.fic_irq_r;

  initial begin
    if ($test$plusargs("PULSE_TEST")) begin
      wait (`RE.core_wfi === 1'b1);
      repeat (5) @(negedge `RM.hfclk);
      force `RM.pwm_irq_0 = 1'b1;
      @(negedge `RM.hfclk);
      release `RM.pwm_irq_0;
    end
  end

  always @(posedge tb_top.clk) if (`RE.rst_n) begin
    if (tb_top.cycle_count > 11000)
      $fatal(1,"timeout pc=%h sel=%h src=%h count=%h",tb_top.pc,sel,src,`RE.u_e203_exu_csr.csr_mscratch);
    if (`RE.hs_fault || (|(plic_in & (fic_in & sel)))) $fatal(1,"HS fault or double route");
    if (plic_in !== (src & ~sel)) $fatal(1,"PLIC mapping");
    if (src[3] && !uart_prev) begin
      if (sel[3] !== (uart_count == 1)) $fatal(1,"wrong UART1 route");
      uart_count = uart_count + 1;
    end
    uart_prev = src[3];
    if (src[3] && (fic_in[3] !== sel[3] || plic_in[3] !== !sel[3]))
      $fatal(1,"UART1 isolation");
    if (sel[3] && `RP.u_sirv_plic_man.irq_pend_r[4]) $fatal(1,"unexpected pending ID 4");
    if (`RE.cmt_epc_ena) begin
      $display("TRAP sel=%h cause=%h pc=%h",sel,`RE.cmt_cause,`RE.cmt_epc);
      if (`RE.fiq_enter) begin
        if (`RE.fiq_id !== (pulse ? 8 : 3) || !sel[`RE.fiq_id]) $fatal(1,"wrong fast ID");
        fast_count = fast_count + 1;
      end else begin
        if (pulse || `RE.cmt_cause !== 32'h8000000b || sel[3]) $fatal(1,"wrong PLIC trap");
        external_count = external_count + 1;
      end
    end
    if (`RE.fiq_return) done_count = done_count + 1;
    if (tb_top.pc_write_to_host_cnt && !reported) begin
      if (tb_top.x3 !== 1 || fast_count != 1 || done_count != 1 ||
          external_count != (pulse ? 0 : 2) || uart_count != (pulse ? 0 : 3))
        $fatal(1,"counts UART=%0d PLIC=%0d FIC=%0d returns=%0d",uart_count,external_count,fast_count,done_count);
      $display("ROUTE_PASS UART=%0d PLIC=%0d FIC=%0d returns=%0d",uart_count,external_count,fast_count,done_count);
      reported = 1;
    end
  end
endmodule

