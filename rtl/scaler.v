// scaler.v - Single-Lane Independent Scaler Unit (Verilog-2005)
//
// Computes 33-bit (acc_in * cfg_scale + cfg_bias) in 2 registered cycles (2-stage pipeline):
//   Stage 1: prod_r    <= dadda_mul_24x8(acc_in, cfg_scale)      (custom CSA tree + KS32)
//   Stage 2: s1_scaled <= kogge_stone_32(prod_r, {1'b0, cfg_bias}) (fast 32-bit prefix add)
// Stage 3 (#9) optimizations:
//   - Custom 4-stage FA/HA Dadda 24x8 multiplier + Kogge-Stone 32-bit adders.
//   - Operand isolation on both stages (muted when en / en_s1 == 0).
//   - Depth-1 ICG clock gating on prod_r (32 FFs) and s1_scaled (33 FFs).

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

  // Stage 1: operand-isolated 24x8 Dadda multiplier
  reg        en_s1;
  reg [31:0] prod_r;

  wire [23:0] mul_a = en ? acc_in    : 24'd0;
  wire [7:0]  mul_b = en ? cfg_scale : 8'd0;
  wire [31:0] prod_w;

  dadda_mul_24x8 u_mul (
    .a    (mul_a),
    .b    (mul_b),
    .prod (prod_w)
  );

  // Stage 2: operand-isolated 32-bit Kogge-Stone adder (+ carry-out -> 33 bits)
  wire [31:0] add_a = en_s1 ? prod_r           : 32'd0;
  wire [31:0] add_b = en_s1 ? {1'b0, cfg_bias} : 32'd0;
  wire [31:0] add_sum;
  wire        add_cout;

  kogge_stone_32 u_add (
    .a    (add_a),
    .b    (add_b),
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
