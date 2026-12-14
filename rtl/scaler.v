// scaler.v - Single-Lane Independent Scaler Unit (Verilog-2005)
//
// Computes 33-bit (acc_in * cfg_scale + cfg_bias) in 2 registered cycles (2-stage pipeline):
//   Stage 1: prod_r     <= acc_in * cfg_scale          (multiply only)
//   Stage 2: s1_scaled  <= prod_r + cfg_bias           (add only)
// The rounding bias 2^(s-1) is NOT computed here: the controller computes it once when the
// job is accepted and holds it stable (cfg_bias) for the whole job.
// en (director[4]) is delayed by 2 cycles and forwarded as shifter_en.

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

  // Stage 1: multiply
  reg        en_s1;
  reg [31:0] prod_r;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      en_s1  <= 1'b0;
      prod_r <= 32'd0;
    end else begin
      en_s1 <= en;
      if (en) begin
        prod_r <= acc_in * cfg_scale;
      end
    end
  end

  // Stage 2: add the pre-computed rounding bias
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      shifter_en <= 1'b0;
      s1_scaled  <= 33'd0;
    end else begin
      shifter_en <= en_s1;
      if (en_s1) begin
        s1_scaled <= {1'b0, prod_r} + {2'b00, cfg_bias};
      end
    end
  end

endmodule