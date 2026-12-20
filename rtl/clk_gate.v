// Clock gating wrapper that prevents glitches when enabling or disabling the clock.
//
// During synthesis, this module is mapped to the Sky130 integrated clock-gating
// cell. During simulation, a negative-level latch is used to model the same behavior.

module clk_gate (
  input  clk,
  input  en,
  output gclk
);

`ifdef SYNTHESIS
  // Use the technology-specific clock-gating cell for the synthesized design.
  sky130_fd_sc_hd__dlclkp_4 u_icg (
    .CLK  (clk),
    .GATE (en),
    .GCLK (gclk)
  );
`else
  // Capture the enable signal only while the clock is low.
  // This keeps the enable stable during the high phase and prevents glitches.
  reg en_latched;
  always @(clk or en) begin
    if (!clk) en_latched <= en;
  end

  // Pass the clock to the gated output only when the latched enable is high.
  assign gclk = clk & en_latched;
`endif

endmodule