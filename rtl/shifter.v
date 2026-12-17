// shifter.v - Single-Lane Independent Shifter + Saturator Unit (Verilog-2005)
//
// Shifts 33-bit scaled value right by cfg_shift and clamps to 255
// in 1 registered cycle when en (shifter_en) is asserted, forwarding en to pix_valid.
// Stage 3 (#9): clock-gates the 8-bit pixel register via depth-1 ICG when en == 0.

module shifter (
  input            clk,
  input            rst_n,
  input            en,

  input      [4:0]  cfg_shift,   // s: 0..31
  input      [32:0] scaled,      // 33-bit scaled value

  output reg        pix_valid,
  output reg [7:0]  pixel        // 8-bit saturated pixel
);

  wire [32:0] shifted = scaled >> cfg_shift;
  wire [7:0]  sat_pix = (|shifted[32:8]) ? 8'b11111111 : shifted[7:0];

  wire sh_clk;
  clk_gate u_sh_cg (.clk(clk), .en(en), .gclk(sh_clk));

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) pix_valid <= 1'b0;
    else        pix_valid <= en;
  end

  always @(posedge sh_clk or negedge rst_n) begin
    if (!rst_n) pixel <= 8'd0;
    else        pixel <= sat_pix;
  end

endmodule
