// scaler.v - Single-Lane Independent Scaler Unit (Verilog-2005)
//
// Computes 33-bit (acc_in * cfg_scale + round_bias) in 1 registered cycle
// when en (director[4]) is asserted.
// Lanes with acc_in[23:16] == 8'hFF are treated as padding (s1_valid = 0).

module scaler (
  input         clk,
  input         rst_n,
  input         en,

  input  [7:0]  cfg_scale,      // M: 1..255
  input  [4:0]  cfg_shift,      // s: 0..31
  input  [23:0] acc_in,         // 24-bit accumulator from mux

  output reg        shifter_en,
  output reg [32:0] s1_scaled   // 33-bit scaled value
);

  wire [31:0] prod   = acc_in * cfg_scale;
  wire [32:0] bias   = (cfg_shift == 5'd0) ? 33'd0 : (33'd1 << (cfg_shift - 5'd1));
  wire [32:0] sum    = {1'b0, prod} + bias;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      shifter_en <= 1'b0;
      s1_scaled  <= 33'd0;
    end else begin
      shifter_en <= en;
      if (en) begin
        s1_scaled <= sum;
      end
    end
  end

endmodule