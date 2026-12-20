// Independent shifter and saturator for one output lane.
//
// Takes the 33-bit scaled value, shifts it right by cfg_shift, and clamps
// the result to 255 if it exceeds the 8-bit pixel range.
//
// The operation takes one clock cycle when en (shifter_en) is asserted.
// The same enable signal is forwarded to pix_valid to indicate when the
// output pixel is valid.
//
// Stage 3 (#9) optimization:
//   The 8-bit pixel output register is clock-gated using a depth-1
//   Integrated Clock Gating (ICG) cell. Its clock is disabled whenever
//   en is low, preventing unnecessary switching while no new pixel
//   needs to be produced.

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
