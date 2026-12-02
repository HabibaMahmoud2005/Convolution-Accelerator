// scaler.v - Stage 1 of Output Stage: 8-to-4 Mux + Scaler (Verilog-2005)
//
// Selects col c (0..3) or col c+4 (4..7) when [23:16] != 8'hFF,
// then computes 33-bit (acc * M + round_bias) in 1 registered cycle.

module scaler (
  input         clk,
  input         rst_n,
  input         en,

  input  [7:0]   cfg_scale,     // M: 1..255
  input  [4:0]   cfg_shift,     // s: 0..31 (used for round_bias = 2^(s-1))
  input  [191:0] down_pass,     // 8x 24-bit vertical buses from systolic_array

  output reg [3:0]   s1_valid,
  output reg [131:0] s1_scaled  // 4x 33-bit scaled values: s1_scaled[33*k +: 33]
);

  wire [32:0] round_bias = (cfg_shift != 5'd0) ? (33'd1 << (cfg_shift - 5'd1)) : 33'd0;

  wire        lane_v_lo [0:3];
  wire        lane_v_hi [0:3];
  wire        lane_v    [0:3];
  wire [23:0] lane_acc  [0:3];
  wire [31:0] lane_prod [0:3];
  wire [32:0] lane_sum  [0:3];

  genvar k;
  generate
    for (k = 0; k < 4; k = k + 1) begin : gen_scale
      assign lane_v_lo[k] = (down_pass[24*k + 16 +: 8] != 8'hFF);
      assign lane_v_hi[k] = (down_pass[24*(k+4) + 16 +: 8] != 8'hFF);
      assign lane_v[k]    = lane_v_lo[k] || lane_v_hi[k];
      assign lane_acc[k]  = lane_v_lo[k] ? down_pass[24*k +: 24] : down_pass[24*(k+4) +: 24];

      assign lane_prod[k] = lane_acc[k] * cfg_scale;
      assign lane_sum[k]  = {1'b0, lane_prod[k]} + round_bias;
    end
  endgenerate

  integer i;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      s1_valid  <= 4'd0;
      s1_scaled <= 132'd0;
    end else if (en) begin
      for (i = 0; i < 4; i = i + 1) begin
        s1_valid[i]            <= lane_v[i];
        s1_scaled[33*i +: 33]  <= lane_v[i] ? lane_sum[i] : 33'd0;
      end
    end
  end

endmodule
