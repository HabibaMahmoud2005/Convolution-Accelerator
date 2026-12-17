// clk_gate.v - Glitch-Free Integrated Clock Gating (ICG) Cell Wrapper (Verilog-2005)
//
// Maps directly to sky130_fd_sc_hd__dlclkp_4 during synthesis (Yosys/LibreLane defines
// SYNTHESIS), and uses a matching negative-level-latch behavioral model in RTL simulation.

module clk_gate (
  input  clk,
  input  en,
  output gclk
);

`ifdef SYNTHESIS
  sky130_fd_sc_hd__dlclkp_4 u_icg (
    .CLK  (clk),
    .GATE (en),
    .GCLK (gclk)
  );
`else
  reg en_latched;
  always @(clk or en) begin
    if (!clk) en_latched <= en;
  end
  assign gclk = clk & en_latched;
`endif

endmodule
