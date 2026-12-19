// scaler.v - Single-Lane Independent Scaler Unit (Verilog-2005)
//
// Computes 33-bit (acc_in * cfg_scale + cfg_bias) in 2 registered cycles (2-stage pipeline):
//   Stage 1: prod_r    <= dadda_mul_24x8(acc_in, cfg_scale)      (custom CSA tree + KS32)
//   Stage 2: s1_scaled <= kogge_stone_32(prod_r, {1'b0, cfg_bias}) (fast 32-bit prefix add)
// Stage 3 (#9) optimizations:
//   - Custom 4-stage FA/HA Dadda 24x8 multiplier + Kogge-Stone 32-bit adders.
//   - Depth-1 ICG clock gating on prod_r (32 FFs, enabled by en) and s1_scaled (33 FFs,
//     enabled by en_s1): each stage's result is only captured when its enable is 1.
//   - No operand isolation: the gated registers above already ignore the arithmetic output
//     while the enable is 0. Isolating the inputs too made `en` drive 4 x 32 + 4 x 63 AND gates
//     through slow fanout buffers: the 13.6 ns critical path of the whole design.

module scaler (
  input             clk,
  input             rst_n,
  input             en,

  input      [7:0]  cfg_scale,   // M: 1..255
  input      [30:0] cfg_bias,    // round bias = (s==0) ? 0 : 2^(s-1), stable for the whole job
  input      [23:0] acc_in,      // 24-bit accumulator from mux

  output reg        shifter_en,
  output reg [32:0] s1_scaled    // 33-bit scaled value
);

  // Stage 1: 24x8 Dadda multiplier (result captured into prod_r only when en == 1)
  reg        en_s1;   // en delayed 1 cycle: prod_r holds a valid product
  reg [31:0] prod_r;  // Registered product acc_in * cfg_scale

  wire [31:0] prod_w;

  dadda_mul_24x8 u_mul (
    .a    (acc_in),
    .b    (cfg_scale),
    .prod (prod_w)
  );

  // Stage 2: 32-bit Kogge-Stone adder (+ carry-out -> 33 bits), captured only when en_s1 == 1
  wire [31:0] add_sum;
  wire        add_cout;

  kogge_stone_32 u_add (
    .a    (prod_r),
    .b    ({1'b0, cfg_bias}),
    .sum  (add_sum),
    .cout (add_cout)
  );

  // Depth-1 clock gating for data registers (control FFs stay on ungated clk)
  wire s1_clk, s2_clk;
  clk_gate u_s1_cg (.clk(clk), .en(en),    .gclk(s1_clk));
  clk_gate u_s2_cg (.clk(clk), .en(en_s1), .gclk(s2_clk));

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      en_s1      <= 1'b0;
      shifter_en <= 1'b0;
    end else begin
      en_s1      <= en;
      shifter_en <= en_s1;
    end
  end

  always @(posedge s1_clk or negedge rst_n) begin
    if (!rst_n) prod_r <= 32'd0;
    else        prod_r <= prod_w;
  end

  always @(posedge s2_clk or negedge rst_n) begin
    if (!rst_n) s1_scaled <= 33'd0;
    else        s1_scaled <= {add_cout, add_sum};
  end

endmodule
