// Independent scaler for one output lane.
//
// Calculates (acc_in * cfg_scale + cfg_bias) using a pipelined datapath.
// The result is produced through two registered stages:
//
//   - Stage 1: Multiplies acc_in by cfg_scale using dadda_mul_24x8 and
//     stores the 32-bit product in prod_r.
//
//   - Stage 2: Adds cfg_bias to the stored product using kogge_stone_32
//     and stores the 33-bit result in s1_scaled.
//
// Stage 3 (#9) optimizations:
//
//   - Arithmetic Units:
//     Uses a custom 4-stage FA/HA Dadda multiplier for the 24x8
//     multiplication, followed by a 32-bit Kogge-Stone adder for
//     fast addition.
//
//   - Clock Gating:
//     Both pipeline registers have their own depth-1 Integrated Clock
//     Gating (ICG) cell:
//       * prod_r: 32 flip-flops, enabled by en.
//       * s1_scaled: 33 flip-flops, enabled by en_s1.
//
//     Each stage only captures a new result when its enable is asserted,
//     avoiding unnecessary register switching when the stage is inactive.
//
//   - No Operand Isolation:
//     The arithmetic inputs are not gated when the pipeline is disabled.
//     This is intentional because the clock-gated registers already prevent
//     unused arithmetic results from being captured.
//
//     Adding operand isolation actually made timing worse: the en signal
//     had to drive 4 x 32 + 4 x 63 AND gates through slow fanout buffers.
//     This created a 13.6 ns critical path across the design, so the
//     additional input gating was removed.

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
