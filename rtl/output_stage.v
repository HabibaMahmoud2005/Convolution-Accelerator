// output_stage.v - 2-stage Output Rescaler & Saturator (Verilog-2005)
//
// Instantiates:
//   - scaler.v  (Stage 1: 8-to-4 mux + acc * M + round_bias)
//   - shifter.v (Stage 2: >> s + min(., 255))

module output_stage (
  input         clk,
  input         rst_n,
  input         en,

  input  [7:0]   cfg_scale,
  input  [4:0]   cfg_shift,
  input  [191:0] down_pass,

  output [3:0]   pix_valid,
  output [31:0]  pix_data
);

  wire [3:0]   s1_valid;
  wire [131:0] s1_scaled;

  scaler u_scaler (
    .clk       (clk),
    .rst_n     (rst_n),
    .en        (en),
    .cfg_scale (cfg_scale),
    .cfg_shift (cfg_shift),
    .down_pass (down_pass),
    .s1_valid  (s1_valid),
    .s1_scaled (s1_scaled)
  );

  shifter u_shifter (
    .clk       (clk),
    .rst_n     (rst_n),
    .en        (en),
    .cfg_shift (cfg_shift),
    .s1_valid  (s1_valid),
    .s1_scaled (s1_scaled),
    .pix_valid (pix_valid),
    .pix_data  (pix_data)
  );

endmodule
