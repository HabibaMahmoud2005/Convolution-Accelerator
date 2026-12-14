// output_stage.v - Output Stage: Mux/Director + 4 Scalers + 4 Shifters (Verilog-2005)
//
// Pipeline:
//   - Combinational 8-to-4 mux + 2-cycle 4x independent scaler.v (mult, then add; enabled by scaler_en)
//   - 1-cycle 4x independent shifter.v (enabled by each scaler's shifter_en)

module output_stage (
  input          clk,
  input          rst_n,

  input  [7:0]   cfg_scale,
  input  [4:0]   cfg_shift,
  input  [30:0]  cfg_bias,      // round bias 2^(s-1), pre-computed once per job by the controller
  input  [191:0] down_pass,

  output [3:0]   pix_valid,
  output [31:0]  pixels
);

  wire        scaler_en;
  wire [95:0] mux_out;

  wire [3:0]  lane_shifter_en;
  wire [32:0] s1_scaled [0:3];

  mux_director u_mux_director (
    .clk       (clk),
    .rst_n     (rst_n),
    .down_pass (down_pass),
    .scaler_en (scaler_en),
    .mux_out   (mux_out)
  );

  genvar k;
  generate
    for (k = 0; k < 4; k = k + 1) begin : gen_lanes
      scaler u_scaler (
        .clk        (clk),
        .rst_n      (rst_n),
        .en         (scaler_en),
        .cfg_scale  (cfg_scale),
        .cfg_bias   (cfg_bias),
        .acc_in     (mux_out[24*k +: 24]),
        .shifter_en (lane_shifter_en[k]),
        .s1_scaled  (s1_scaled[k])
      );

      shifter u_shifter (
        .clk       (clk),
        .rst_n     (rst_n),
        .en        (lane_shifter_en[k]),
        .cfg_shift (cfg_shift),
        .scaled    (s1_scaled[k]),
        .pix_valid (pix_valid[k]),
        .pixel     (pixels[8*k +: 8])
      );
    end
  endgenerate

endmodule